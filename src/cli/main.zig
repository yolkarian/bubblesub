//! `bubblesub-cli`: drives a running bubblesub — the GUI or a headless
//! session — from the shell.
//!
//! Every editor command of bubblesub is a verb (`bubblesub-cli sub-set -t 3
//! --text Hi`); the session runs it on its main thread like a menu click and
//! answers with a JSON envelope (`{"ok":…,"rev":…,"changes":…}`). The client
//! adds the session verbs (`start`, `stop`, `sessions`, `batch`, `watch`,
//! `wait`) and offline help generated from the commands at build time.
//!
//! On Linux a static program without libc: sockets, `poll` and process
//! handling go straight to the kernel, so the binary runs on any distro. On
//! macOS, whose only stable kernel interface is libSystem, the same calls go
//! through libc (`std.posix.system` picks the layer).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sys = std.posix.system;
const errno = std.posix.errno;

const protocol = @import("protocol");
const build_info = @import("build_info");
const cli_data = @import("cli_data");
const reference = @import("reference.zig");

const ErrorCode = protocol.ErrorCode;

const usage_text =
    \\usage: bubblesub-cli [OPTIONS] COMMAND [ARGS...]
    \\
    \\Drives a running bubblesub (the GUI or a headless session) from the shell.
    \\
    \\options (before COMMAND):
    \\  -S, --session NAME   session to use (default: $BUBBLESUB_SESSION, else the only one)
    \\  --format json|text   output format (default: text on a terminal, json otherwise)
    \\  --pretty             indent the JSON output
    \\  --time ms|clock      times in results: milliseconds (default) or H:MM:SS.mmm
    \\  --if-rev REV         run only if the document is still at revision REV
    \\  --dry-run            report what would change; change nothing
    \\  --diff               include the changed lines before and after
    \\  --unsaved fail|save|discard
    \\                       when the command would drop unsaved changes (default: fail)
    \\  --reveal             GUI: select and show the changed lines
    \\  --interactive        GUI: let the command open its dialog for the person
    \\  --timeout SECONDS    how long to wait for the session (default: 30)
    \\  --quiet              leave the changes and the log out of the response
    \\  -h, --help           show this help
    \\
    \\`bubblesub-cli help` lists the commands, `bubblesub-cli help COMMAND` explains one.
    \\exit status: 0 ok, 1 command error, 2 usage, 3 unavailable or canceled, 4 needs
    \\input, 5 conflict or unsaved changes, 6 no session, 7 timeout or busy.
    \\
;

const Format = enum { json, text };

/// Options given before the command.
const Global = struct {
    session: ?[]const u8 = null,
    format: ?Format = null,
    pretty: bool = false,
    time: ?[]const u8 = null,
    if_rev: ?u64 = null,
    dry_run: bool = false,
    diff: bool = false,
    unsaved: ?[]const u8 = null,
    reveal: bool = false,
    interactive: bool = false,
    timeout_ms: u32 = 30_000,
    quiet: bool = false,
    help: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [8192]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_buffer: [2048]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buffer);

    var app: App = .{
        .arena = arena,
        .io = io,
        .environ = init.environ_map,
        .out = &stdout.interface,
        .err = &stderr.interface,
    };
    const status = app.run(if (argv.len > 1) argv[1..] else &.{}) catch |err| blk: {
        app.err.print("bubblesub-cli: {s}\n", .{@errorName(err)}) catch {};
        break :blk 1;
    };
    stdout.interface.flush() catch {};
    stderr.interface.flush() catch {};
    std.process.exit(status);
}

const App = struct {
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
    global: Global = .{},
    format: Format = .json,
    /// Message of the last usage error.
    problem: []const u8 = "",

    fn run(self: *App, args: []const []const u8) !u8 {
        const index = self.parseGlobal(args) catch return self.usageError(self.problem);
        const is_tty = Io.File.stdout().isTty(self.io) catch false;
        self.format = self.global.format orelse (if (is_tty) .text else .json);
        if (self.global.help or index >= args.len) {
            try self.out.writeAll(usage_text);
            return if (self.global.help) 0 else 2;
        }
        const name = args[index];
        const rest = args[index + 1 ..];
        const verbs = std.StaticStringMap(*const fn (*App, []const []const u8) anyerror!u8).initComptime(.{
            .{ "sessions", cmdSessions },
            .{ "start", cmdStart },
            .{ "stop", cmdStop },
            .{ "batch", cmdBatch },
            .{ "watch", cmdWatch },
            .{ "wait", cmdWait },
            .{ "help", cmdHelp },
            .{ "schema", cmdSchema },
            .{ "skill", cmdSkill },
            .{ "version", cmdVersion },
        });
        if (verbs.get(name)) |verb| return verb(self, rest);
        return self.cmdEditor(args[index..]);
    }

    // -- options ----------------------------------------------------------------

    /// Parses the options before the command; returns the command's index.
    fn parseGlobal(self: *App, args: []const []const u8) error{Usage}!usize {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) return i + 1;
            if (arg.len < 2 or arg[0] != '-') return i;
            var name = arg;
            var inline_value: ?[]const u8 = null;
            if (std.mem.startsWith(u8, arg, "--")) {
                if (std.mem.findScalar(u8, arg, '=')) |eq| {
                    name = arg[0..eq];
                    inline_value = arg[eq + 1 ..];
                }
            }
            const flags = .{
                .{ "--pretty", "pretty" },
                .{ "--dry-run", "dry_run" },
                .{ "--diff", "diff" },
                .{ "--reveal", "reveal" },
                .{ "--interactive", "interactive" },
                .{ "--quiet", "quiet" },
                .{ "--help", "help" },
                .{ "-h", "help" },
            };
            var matched = false;
            inline for (flags) |flag| {
                if (std.mem.eql(u8, name, flag[0])) {
                    if (inline_value != null) return self.usage("{s} takes no value", .{flag[0]});
                    @field(self.global, flag[1]) = true;
                    matched = true;
                }
            }
            if (matched) continue;

            const valued = [_][]const u8{ "-S", "--session", "--format", "--time", "--if-rev", "--unsaved", "--timeout" };
            var known = false;
            for (valued) |option| known = known or std.mem.eql(u8, name, option);
            if (!known) return self.usage("unknown option {s} (options go before the command)", .{arg});
            const value = inline_value orelse blk: {
                i += 1;
                if (i >= args.len) return self.usage("{s} needs a value", .{name});
                break :blk args[i];
            };
            if (std.mem.eql(u8, name, "-S") or std.mem.eql(u8, name, "--session")) {
                self.global.session = value;
            } else if (std.mem.eql(u8, name, "--format")) {
                self.global.format = std.meta.stringToEnum(Format, value) orelse
                    return self.usage("--format: use json or text", .{});
            } else if (std.mem.eql(u8, name, "--time")) {
                if (!std.mem.eql(u8, value, "ms") and !std.mem.eql(u8, value, "clock"))
                    return self.usage("--time: use ms or clock", .{});
                self.global.time = value;
            } else if (std.mem.eql(u8, name, "--if-rev")) {
                self.global.if_rev = std.fmt.parseInt(u64, value, 10) catch
                    return self.usage("--if-rev: expected a revision number, got '{s}'", .{value});
            } else if (std.mem.eql(u8, name, "--unsaved")) {
                const choices = [_][]const u8{ "fail", "save", "discard" };
                var ok = false;
                for (choices) |choice| ok = ok or std.mem.eql(u8, value, choice);
                if (!ok) return self.usage("--unsaved: use fail, save or discard", .{});
                self.global.unsaved = value;
            } else if (std.mem.eql(u8, name, "--timeout")) {
                const seconds = std.fmt.parseFloat(f64, value) catch
                    return self.usage("--timeout: expected seconds, got '{s}'", .{value});
                if (!(seconds > 0 and seconds < 86_400)) return self.usage("--timeout: expected 0 < seconds < 86400", .{});
                self.global.timeout_ms = @intFromFloat(seconds * 1000);
            }
        }
        return i;
    }

    fn usage(self: *App, comptime fmt: []const u8, args: anytype) error{Usage} {
        self.problem = std.fmt.allocPrint(self.arena, fmt, args) catch "invalid arguments";
        return error.Usage;
    }

    fn usageError(self: *App, message: []const u8) !u8 {
        return self.fail("bubblesub-cli", .usage, message, "bubblesub-cli --help shows the options");
    }

    // -- output -----------------------------------------------------------------

    /// Prints a client-side failure as an envelope (JSON) or a message
    /// (text) and returns its exit status.
    fn fail(self: *App, command: []const u8, code: ErrorCode, message: []const u8, hint: ?[]const u8) !u8 {
        if (self.format == .json) {
            try self.printJson(.{
                .ok = false,
                .command = command,
                .@"error" = .{ .code = code.name(), .message = message, .hint = hint },
            });
        } else {
            try self.err.print("error: {s} ({s})\n", .{ message, code.name() });
            if (hint) |text| try self.err.print("hint: {s}\n", .{text});
        }
        return code.exitCode();
    }

    fn printJson(self: *App, value: anytype) !void {
        var js: std.json.Stringify = .{
            .writer = self.out,
            .options = .{ .whitespace = if (self.global.pretty) .indent_2 else .minified, .emit_null_optional_fields = false },
        };
        try js.write(value);
        try self.out.writeByte('\n');
    }

    /// Prints a response envelope; returns the exit status it stands for.
    fn emit(self: *App, envelope: std.json.Value) !u8 {
        const status = exitStatus(envelope);
        switch (self.format) {
            .json => try self.printJson(envelope),
            .text => try self.renderText(envelope),
        }
        return status;
    }

    fn renderText(self: *App, envelope: std.json.Value) !void {
        if (envelope != .object) return self.printJson(envelope);
        const object = envelope.object;
        const ok = if (object.get("ok")) |v| v == .bool and v.bool else false;
        if (!ok) {
            const error_value = object.get("error") orelse return self.printJson(envelope);
            const e = error_value.object;
            try self.err.print("error: {s} ({s})\n", .{ getStr(e, "message"), getStr(e, "code") });
            if (e.get("hint")) |hint| if (hint == .string) try self.err.print("hint: {s}\n", .{hint.string});
            if (e.get("usage")) |text| if (text == .string) try self.err.print("{s}\n", .{text.string});
            try self.renderLog(object, self.err);
            return;
        }
        if (object.get("result")) |result| try self.renderResult(result);
        if (object.get("changes")) |changes| try self.renderChanges(object, changes);
        try self.renderLog(object, self.out);
    }

    /// Text form of a result: `key: value` lines, with lists of flat
    /// objects (lines, styles, sessions, matches) as aligned tables.
    fn renderResult(self: *App, result: std.json.Value) !void {
        switch (result) {
            .string => |text| try self.out.print("{s}\n", .{text}),
            .object => |object| {
                var it = object.iterator();
                while (it.next()) |entry| {
                    const value = entry.value_ptr.*;
                    if (value == .array and isTable(value.array.items)) {
                        try self.out.print("{s}:\n", .{entry.key_ptr.*});
                        try self.renderTable(value.array.items);
                    } else {
                        try self.out.print("{s}: ", .{entry.key_ptr.*});
                        try writeCell(self.out, value);
                        try self.out.writeByte('\n');
                    }
                }
            },
            else => {
                var js: std.json.Stringify = .{ .writer = self.out, .options = .{ .whitespace = .indent_2 } };
                try js.write(result);
                try self.out.writeByte('\n');
            },
        }
    }

    fn renderTable(self: *App, rows: []const std.json.Value) !void {
        const columns = rows[0].object.keys();
        const widths = try self.arena.alloc(usize, columns.len);
        for (columns, 0..) |column, i| widths[i] = column.len;
        for (rows) |row| {
            for (columns, 0..) |column, i| {
                var counter: Io.Writer.Discarding = .init(&.{});
                if (row.object.get(column)) |cell| try writeCell(&counter.writer, cell);
                widths[i] = @min(@max(widths[i], counter.fullCount()), 40);
            }
        }
        for (columns, 0..) |column, i| try self.writePadded(column, if (i + 1 < columns.len) widths[i] else 0);
        try self.out.writeByte('\n');
        for (rows) |row| {
            for (columns, 0..) |column, i| {
                var cell: Io.Writer.Allocating = .init(self.arena);
                if (row.object.get(column)) |value| try writeCell(&cell.writer, value);
                try self.writePadded(cell.written(), if (i + 1 < columns.len) widths[i] else 0);
            }
            try self.out.writeByte('\n');
        }
    }

    /// Writes `text` padded to `width` plus a column gap; width 0 is the
    /// last column (no padding).
    fn writePadded(self: *App, text: []const u8, width: usize) !void {
        if (width == 0) return self.out.writeAll(text);
        try self.out.writeAll(text);
        try self.out.splatByteAll(' ', (width -| text.len) + 2);
    }

    fn renderChanges(self: *App, envelope: std.json.ObjectMap, changes: std.json.Value) !void {
        if (changes != .object) return;
        const rev_before = if (changes.object.get("rev_before")) |v| v.integer else 0;
        const rev = if (envelope.get("rev")) |v| v.integer else 0;
        try self.out.print("changed (rev {d} -> {d}):", .{ rev_before, rev });
        if (changes.object.get("events")) |events| {
            const kinds = [_][]const u8{ "inserted", "modified", "removed" };
            for (kinds) |kind| {
                const list = events.object.get(kind) orelse continue;
                if (list != .array or list.array.items.len == 0) continue;
                try self.out.print(" {s} lines", .{kind});
                for (list.array.items, 0..) |item, i| {
                    if (i == 12) {
                        try self.out.print(" … ({d} in all)", .{list.array.items.len});
                        break;
                    }
                    try self.out.print(" {d}", .{item.integer});
                }
                try self.out.writeByte(';');
            }
        }
        if (changes.object.get("styles") != null) try self.out.writeAll(" styles;");
        if (changes.object.get("info") != null) try self.out.writeAll(" script info;");
        try self.out.writeByte('\n');
    }

    fn renderLog(self: *App, envelope: std.json.ObjectMap, w: *Io.Writer) !void {
        _ = self;
        const log = envelope.get("log") orelse return;
        if (log != .array) return;
        for (log.array.items) |entry| {
            try w.print("{s}: {s}\n", .{ getStr(entry.object, "level"), getStr(entry.object, "text") });
        }
    }

    // -- sessions ---------------------------------------------------------------

    fn runtimeDir(self: *App) ![]u8 {
        return protocol.runtimeDir(self.arena, self.environ);
    }

    /// The live sessions, sorted by name. Records of processes that are gone
    /// are deleted on the way.
    fn liveSessions(self: *App) ![]protocol.SessionRecord {
        const dir_path = try self.runtimeDir();
        var dir = Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return &.{};
        defer dir.close(self.io);
        var live: std.ArrayList(protocol.SessionRecord) = .empty;
        var stale: std.ArrayList(protocol.SessionRecord) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const text = dir.readFileAlloc(self.io, entry.name, self.arena, .limited(64 * 1024)) catch continue;
            const record = std.json.parseFromSliceLeaky(protocol.SessionRecord, self.arena, text, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch continue;
            if (protocol.processExists(record.pid)) {
                try live.append(self.arena, record);
            } else {
                try stale.append(self.arena, record);
            }
        }
        for (stale.items) |record| {
            const record_path = try protocol.recordPath(self.arena, dir_path, record.name);
            Io.Dir.cwd().deleteFile(self.io, record_path) catch {};
            Io.Dir.cwd().deleteFile(self.io, record.socket) catch {};
        }
        std.mem.sort(protocol.SessionRecord, live.items, {}, struct {
            fn lessThan(_: void, a: protocol.SessionRecord, b: protocol.SessionRecord) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        return live.items;
    }

    /// The session to talk to: `--session`, `$BUBBLESUB_SESSION`, else the
    /// only live one. Null after printing why there is none.
    fn resolveSession(self: *App, command: []const u8, status: *u8) !?protocol.SessionRecord {
        const sessions = try self.liveSessions();
        const wanted = self.global.session orelse self.environ.get("BUBBLESUB_SESSION");
        if (wanted) |name| {
            for (sessions) |record| {
                if (std.mem.eql(u8, record.name, name)) return record;
            }
            status.* = try self.fail(command, .no_session, try std.fmt.allocPrint(self.arena, "no session named '{s}' is running", .{name}), "bubblesub-cli sessions lists the running sessions");
            return null;
        }
        if (sessions.len == 1) return sessions[0];
        if (sessions.len == 0) {
            status.* = try self.fail(command, .no_session, "no bubblesub session is running", "start one with `bubblesub-cli start FILE` (headless) or open the bubblesub GUI");
            return null;
        }
        var names: Io.Writer.Allocating = .init(self.arena);
        for (sessions, 0..) |record, i| {
            if (i > 0) try names.writer.writeAll(", ");
            try names.writer.writeAll(record.name);
        }
        status.* = try self.fail(
            command,
            .ambiguous_session,
            try std.fmt.allocPrint(self.arena, "{d} sessions are running: {s}", .{ sessions.len, names.written() }),
            "choose one with --session NAME or BUBBLESUB_SESSION=NAME",
        );
        return null;
    }

    /// Connects to the chosen session; null after printing the failure.
    fn connect(self: *App, command: []const u8, status: *u8) !?Session {
        const record = (try self.resolveSession(command, status)) orelse return null;
        const connection = Connection.open(self.arena, record.socket) catch {
            status.* = try self.fail(
                command,
                .connection,
                try std.fmt.allocPrint(self.arena, "cannot connect to session '{s}' at {s}", .{ record.name, record.socket }),
                "the session may be starting or stopping; bubblesub-cli sessions shows the live ones",
            );
            return null;
        };
        return .{ .record = record, .connection = connection };
    }

    fn deadline(self: *App) i64 {
        return nowMs() + self.global.timeout_ms;
    }

    /// Sends one request and returns its result, or null after printing
    /// the failure.
    fn call(self: *App, session: *Session, command: []const u8, method: []const u8, params: []const u8, until: i64, status: *u8) !?std.json.Value {
        const request = try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}\n", .{ method, params });
        session.connection.writeAll(request) catch {
            status.* = try self.fail(command, .connection, "the session closed the connection", null);
            return null;
        };
        while (true) {
            const line = session.connection.readLine(until) catch |err| {
                status.* = switch (err) {
                    error.Timeout => try self.fail(
                        command,
                        .timeout,
                        "the session did not answer in time",
                        "a dialog open in the GUI holds requests back until it closes; --timeout waits longer",
                    ),
                    else => try self.fail(command, .connection, "the session closed the connection", null),
                };
                return null;
            };
            const value = std.json.parseFromSliceLeaky(std.json.Value, self.arena, line, .{}) catch {
                status.* = try self.fail(command, .internal, "the session sent invalid JSON", null);
                return null;
            };
            if (value != .object) continue;
            if (value.object.get("method") != null) continue; // a notification
            if (value.object.get("error")) |rpc_error| {
                const message = if (rpc_error == .object) getStr(rpc_error.object, "message") else "protocol error";
                status.* = try self.fail(command, .internal, message, null);
                return null;
            }
            return value.object.get("result") orelse {
                status.* = try self.fail(command, .internal, "the session sent no result", null);
                return null;
            };
        }
    }

    fn writeOptions(self: *App, js: *std.json.Stringify) !void {
        const g = self.global;
        try js.beginObject();
        if (g.if_rev) |rev| {
            try js.objectField("if_rev");
            try js.write(rev);
        }
        inline for (.{ "dry_run", "diff", "interactive", "reveal", "quiet" }) |field| {
            if (@field(g, field)) {
                try js.objectField(field);
                try js.write(true);
            }
        }
        if (g.unsaved) |unsaved| {
            try js.objectField("unsaved");
            try js.write(unsaved);
        }
        if (g.time) |time| {
            try js.objectField("time");
            try js.write(time);
        }
        // Relative paths in the arguments are relative to here, not to the
        // session's working directory.
        var cwd_buffer: [4096]u8 = undefined;
        const cwd_len = std.process.currentPath(self.io, &cwd_buffer) catch 0;
        if (cwd_len > 0) {
            try js.objectField("cwd");
            try js.write(cwd_buffer[0..cwd_len]);
        }
        try js.endObject();
    }

    // -- editor commands --------------------------------------------------------

    fn cmdEditor(self: *App, argv: []const []const u8) !u8 {
        const name = argv[0];
        for (argv[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return self.helpFor(name, try self.manifest(false));
        }
        var status: u8 = 0;
        var session = (try self.connect(name, &status)) orelse return status;
        defer session.connection.close();

        var params: Io.Writer.Allocating = .init(self.arena);
        var js: std.json.Stringify = .{ .writer = &params.writer };
        try js.beginObject();
        try js.objectField("argv");
        try js.write(argv);
        try js.objectField("options");
        try self.writeOptions(&js);
        try js.endObject();

        const envelope = (try self.call(&session, name, protocol.Method.run, params.written(), self.deadline(), &status)) orelse return status;
        return self.emit(envelope);
    }

    // -- client verbs -----------------------------------------------------------

    fn cmdSessions(self: *App, rest: []const []const u8) !u8 {
        if (rest.len > 0) return self.usageError("sessions takes no arguments");
        const sessions = try self.liveSessions();
        if (self.format == .text) {
            if (sessions.len == 0) try self.out.writeAll("no session is running\n");
            for (sessions) |record| {
                const pid: u64 = @intCast(record.pid);
                try self.out.print("{s:<16} {s:<9} pid {d:<8} {s}\n", .{ record.name, record.mode, pid, record.file orelse "-" });
            }
            return 0;
        }
        try self.printJson(.{ .ok = true, .command = "sessions", .result = .{ .sessions = sessions } });
        return 0;
    }

    fn cmdStart(self: *App, rest: []const []const u8) !u8 {
        var name: ?[]const u8 = null;
        var gui = false;
        var file: ?[]const u8 = null;
        var passthrough: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "--gui")) {
                gui = true;
            } else if (std.mem.eql(u8, arg, "--name")) {
                i += 1;
                if (i >= rest.len) return self.usageError("start --name needs a value");
                name = rest[i];
            } else if (std.mem.startsWith(u8, arg, "--name=")) {
                name = arg["--name=".len..];
            } else if (std.mem.eql(u8, arg, "--no-media") or std.mem.eql(u8, arg, "--no-video") or std.mem.eql(u8, arg, "--no-config")) {
                try passthrough.append(self.arena, arg);
            } else if (arg.len > 0 and arg[0] == '-') {
                return self.usageError(try std.fmt.allocPrint(self.arena, "start: unknown option {s}", .{arg}));
            } else if (file == null) {
                file = arg;
            } else {
                return self.usageError("start takes one file at most");
            }
        }
        if (name) |n| {
            if (!protocol.isValidSessionName(n)) return self.usageError("start --name: use 1-48 letters, digits, '.', '_' or '-'");
        }
        const program = (try self.findProgram()) orelse return self.fail(
            "start",
            .unavailable,
            "cannot find the bubblesub program",
            "put bubblesub on PATH, next to bubblesub-cli, or in BUBBLESUB_BIN",
        );

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.arena, program);
        if (!gui) try argv.appendSlice(self.arena, &.{ "--headless", "--detach" });
        if (name) |n| try argv.appendSlice(self.arena, &.{ "--name", n });
        try argv.appendSlice(self.arena, passthrough.items);
        if (file) |path| try argv.append(self.arena, path);

        if (gui) return self.startGui(argv.items, name);
        return self.startHeadless(argv.items);
    }

    fn startHeadless(self: *App, argv: []const []const u8) !u8 {
        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| return self.fail("start", .unavailable, try std.fmt.allocPrint(self.arena, "cannot run {s}: {s}", .{ argv[0], @errorName(err) }), null);
        const until = self.deadline();
        const output = readUntilEof(self.arena, child.stdout.?.handle, until) catch "";
        const errors = readUntilEof(self.arena, child.stderr.?.handle, until) catch "";
        const term = child.wait(self.io) catch return self.fail("start", .internal, "lost the started process", null);
        const succeeded = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!succeeded) {
            const message = std.mem.trim(u8, errors, " \n");
            return self.fail("start", .command_error, if (message.len > 0) message else "bubblesub exited before the session was ready", null);
        }
        const session = std.json.parseFromSliceLeaky(std.json.Value, self.arena, std.mem.trim(u8, output, " \n"), .{}) catch
            return self.fail("start", .internal, "bubblesub reported the session in an unexpected format", null);
        if (self.format == .text) {
            try self.out.print("started session {s} (pid {d})\n", .{ getStr(session.object, "name"), session.object.get("pid").?.integer });
            return 0;
        }
        try self.printJson(.{ .ok = true, .command = "start", .result = .{ .session = session } });
        return 0;
    }

    /// `start --gui`: the GUI has no `--detach`; it runs in its own process
    /// group with its output in `<runtime dir>/start-gui.log`, and is ready
    /// once its session record answers.
    fn startGui(self: *App, argv: []const []const u8, name: ?[]const u8) !u8 {
        const dir = try self.runtimeDir();
        const dir_z = try self.arena.dupeSentinel(u8, dir, 0);
        _ = sys.mkdirat(sys.AT.FDCWD, dir_z, 0o700);
        const log_path = try std.fmt.allocPrint(self.arena, "{s}/start-gui.log", .{dir});
        const log = Io.Dir.cwd().createFile(self.io, log_path, .{}) catch
            return self.fail("start", .unavailable, try std.fmt.allocPrint(self.arena, "cannot create {s}", .{log_path}), null);
        defer log.close(self.io);

        const child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
            .pgid = 0,
        }) catch |err| return self.fail("start", .unavailable, try std.fmt.allocPrint(self.arena, "cannot run {s}: {s}", .{ argv[0], @errorName(err) }), null);
        const pid: i64 = child.id.?;

        const until = self.deadline();
        while (nowMs() < until) {
            var wait_status: if (builtin.os.tag == .linux) i32 else c_int = 0;
            const reaped = sys.waitpid(@intCast(pid), &wait_status, sys.W.NOHANG);
            if (errno(reaped) == .SUCCESS and reaped == pid) {
                const text = Io.Dir.cwd().readFileAlloc(self.io, log_path, self.arena, .limited(64 * 1024)) catch "";
                const tail = text[text.len -| 2000..];
                const hint: ?[]const u8 = if (builtin.os.tag == .linux) "is DISPLAY or WAYLAND_DISPLAY set?" else null;
                return self.fail("start", .command_error, try std.fmt.allocPrint(self.arena, "the GUI exited: {s}", .{std.mem.trim(u8, tail, " \n")}), hint);
            }
            for (try self.liveSessions()) |record| {
                const match = if (name) |n| std.mem.eql(u8, record.name, n) else record.pid == pid;
                if (!match or record.pid != pid) continue;
                const connection = Connection.open(self.arena, record.socket) catch continue;
                connection.close();
                if (self.format == .text) {
                    try self.out.print("started GUI session {s} (pid {d})\n", .{ record.name, record.pid });
                    return 0;
                }
                try self.printJson(.{ .ok = true, .command = "start", .result = .{ .session = .{
                    .name = record.name,
                    .pid = record.pid,
                    .socket = record.socket,
                    .log = log_path,
                } } });
                return 0;
            }
            sleepMs(50);
        }
        return self.fail("start", .timeout, "the GUI did not open a session in time", try std.fmt.allocPrint(self.arena, "see {s}", .{log_path}));
    }

    /// `bubblesub` from `$BUBBLESUB_BIN`, next to this program, or `$PATH`.
    fn findProgram(self: *App) !?[]const u8 {
        if (self.environ.get("BUBBLESUB_BIN")) |path| return path;
        if (std.process.executableDirPathAlloc(self.io, self.arena)) |dir| {
            const candidate = try std.fmt.allocPrint(self.arena, "{s}/bubblesub", .{dir});
            if (isExecutable(self.arena, candidate)) return candidate;
        } else |_| {}
        const path_var = self.environ.get("PATH") orelse return null;
        var it = std.mem.splitScalar(u8, path_var, ':');
        while (it.next()) |entry| {
            if (entry.len == 0) continue;
            const candidate = try std.fmt.allocPrint(self.arena, "{s}/bubblesub", .{entry});
            if (isExecutable(self.arena, candidate)) return candidate;
        }
        return null;
    }

    fn cmdStop(self: *App, rest: []const []const u8) !u8 {
        if (rest.len > 0) return self.usageError("stop takes no arguments (use --unsaved before it)");
        var status: u8 = 0;
        var session = (try self.connect("stop", &status)) orelse return status;
        defer session.connection.close();

        var params: Io.Writer.Allocating = .init(self.arena);
        var js: std.json.Stringify = .{ .writer = &params.writer };
        try js.beginObject();
        try js.objectField("argv");
        try js.write(&[_][]const u8{"quit"});
        try js.objectField("options");
        try self.writeOptions(&js);
        try js.endObject();

        const until = self.deadline();
        var envelope = (try self.call(&session, "stop", protocol.Method.run, params.written(), until, &status)) orelse return status;
        if (exitStatus(envelope) != 0) return self.emit(envelope);
        while (protocol.processExists(session.record.pid)) {
            if (nowMs() >= until) return self.fail("stop", .timeout, "the session accepted quit but is still running", null);
            sleepMs(50);
        }
        try envelope.object.put(self.arena, "command", .{ .string = "stop" });
        try envelope.object.put(self.arena, "stopped", .{ .string = session.record.name });
        return self.emit(envelope);
    }

    fn cmdBatch(self: *App, rest: []const []const u8) !u8 {
        var atomic = true;
        var source: ?[]const u8 = null;
        var lines: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "--no-atomic")) {
                atomic = false;
            } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--file")) {
                i += 1;
                if (i >= rest.len) return self.usageError("batch -f needs a file (or - for stdin)");
                source = rest[i];
            } else {
                // Each remaining argument is one command line.
                try lines.append(self.arena, arg);
            }
        }
        if (source != null and lines.items.len > 0) return self.usageError("batch: give either -f FILE or command lines, not both");
        if (lines.items.len == 0) {
            const text = if (source == null or std.mem.eql(u8, source.?, "-")) blk: {
                var buffer: [4096]u8 = undefined;
                var reader = Io.File.stdin().readerStreaming(self.io, &buffer);
                break :blk reader.interface.allocRemaining(self.arena, .limited(16 << 20)) catch
                    return self.fail("batch", .usage, "cannot read the commands from stdin", null);
            } else Io.Dir.cwd().readFileAlloc(self.io, source.?, self.arena, .limited(16 << 20)) catch
                return self.fail("batch", .usage, try std.fmt.allocPrint(self.arena, "cannot read {s}", .{source.?}), null);
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0 or line[0] == '#') continue;
                try lines.append(self.arena, line);
            }
        }
        if (lines.items.len == 0) return self.usageError("batch: no commands given");

        var params: Io.Writer.Allocating = .init(self.arena);
        var js: std.json.Stringify = .{ .writer = &params.writer };
        try js.beginObject();
        try js.objectField("items");
        try js.beginArray();
        for (lines.items, 0..) |line, index| {
            if (line[0] == '[') {
                const item = std.json.parseFromSliceLeaky([]const []const u8, self.arena, line, .{}) catch
                    return self.fail("batch", .usage, try std.fmt.allocPrint(self.arena, "item {d}: a line starting with [ must be a JSON array of strings", .{index + 1}), null);
                try js.write(item);
            } else {
                try js.write(line);
            }
        }
        try js.endArray();
        try js.objectField("atomic");
        try js.write(atomic);
        try js.objectField("options");
        try self.writeOptions(&js);
        try js.endObject();

        var status: u8 = 0;
        var session = (try self.connect("batch", &status)) orelse return status;
        defer session.connection.close();
        const envelope = (try self.call(&session, "batch", protocol.Method.batch, params.written(), self.deadline(), &status)) orelse return status;
        return self.emit(envelope);
    }

    fn cmdWatch(self: *App, rest: []const []const u8) !u8 {
        const topics = [_][]const u8{ "subs", "selection", "playback", "media", "log", "session", "all" };
        for (rest) |topic| {
            var known = false;
            for (topics) |candidate| known = known or std.mem.eql(u8, topic, candidate);
            if (!known) return self.usageError(try std.fmt.allocPrint(self.arena, "watch: unknown topic '{s}' (subs, selection, playback, media, log, session, all)", .{topic}));
        }
        var status: u8 = 0;
        var session = (try self.connect("watch", &status)) orelse return status;
        defer session.connection.close();
        const params = try std.json.Stringify.valueAlloc(self.arena, .{ .topics = if (rest.len > 0) rest else &[_][]const u8{"all"} }, .{});
        _ = (try self.call(&session, "watch", protocol.Method.watch, params, self.deadline(), &status)) orelse return status;
        while (true) {
            const line = session.connection.readLine(null) catch return 0;
            const value = std.json.parseFromSliceLeaky(std.json.Value, self.arena, line, .{}) catch continue;
            const notification = value.object.get("params") orelse continue;
            if (self.format == .text) {
                try self.out.print("{s}: ", .{getStr(notification.object, "topic")});
                var js: std.json.Stringify = .{ .writer = self.out };
                try js.write(notification);
                try self.out.writeByte('\n');
            } else {
                try self.printJson(notification);
            }
            try self.out.flush();
        }
    }

    fn cmdWait(self: *App, rest: []const []const u8) !u8 {
        if (rest.len != 1) return self.usageError("wait needs one condition: media-ready, selection-changed, subs-changed or playback-stopped");
        var status: u8 = 0;
        var session = (try self.connect("wait", &status)) orelse return status;
        defer session.connection.close();
        const params = try std.json.Stringify.valueAlloc(self.arena, .{ .condition = rest[0], .timeout_ms = self.global.timeout_ms }, .{});
        // The session answers the timeout itself; the slack covers the trip.
        const until = self.deadline() + 5_000;
        var envelope = (try self.call(&session, "wait", protocol.Method.wait, params, until, &status)) orelse return status;
        if (envelope == .object) try envelope.object.put(self.arena, "command", .{ .string = "wait" });
        return self.emit(envelope);
    }

    /// The command manifest: built in, or the session's (`--live`, which
    /// includes plugin commands).
    fn manifest(self: *App, live: bool) !std.json.Value {
        if (live) {
            var status: u8 = 0;
            var session = (try self.connect("help", &status)) orelse return error.NoSession;
            defer session.connection.close();
            return (try self.call(&session, "help", protocol.Method.describe, "{}", self.deadline(), &status)) orelse error.NoSession;
        }
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, cli_data.manifest, .{});
    }

    fn cmdHelp(self: *App, rest: []const []const u8) !u8 {
        var live = false;
        var name: ?[]const u8 = null;
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "--live")) live = true else name = arg;
        }
        const data = self.manifest(live) catch |err| switch (err) {
            error.NoSession => return 6,
            else => return err,
        };
        if (name) |command| return self.helpFor(command, data);
        try self.out.writeAll(usage_text);
        try self.out.writeByte('\n');
        try reference.writeOverview(self.out, data);
        return 0;
    }

    fn helpFor(self: *App, name: []const u8, data: std.json.Value) !u8 {
        for (reference.client_commands) |command| {
            if (std.mem.eql(u8, command.name, name)) {
                try self.out.print("usage: bubblesub-cli {s}\n\n{s}\n", .{ command.usage, command.help });
                return 0;
            }
        }
        const command = reference.findCommand(data, name) orelse
            return self.fail("help", .unknown_command, try std.fmt.allocPrint(self.arena, "unknown command '{s}'", .{name}), "bubblesub-cli help lists the commands");
        try reference.writeCommand(self.out, command);
        return 0;
    }

    fn cmdSchema(self: *App, rest: []const []const u8) !u8 {
        var live = false;
        var name: ?[]const u8 = null;
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "--live")) live = true else name = arg;
        }
        const data = self.manifest(live) catch |err| switch (err) {
            error.NoSession => return 6,
            else => return err,
        };
        if (name) |command_name| {
            const command = reference.findCommand(data, command_name) orelse
                return self.fail("schema", .unknown_command, try std.fmt.allocPrint(self.arena, "unknown command '{s}'", .{command_name}), null);
            try self.printJson(command);
            return 0;
        }
        try self.printJson(data);
        return 0;
    }

    fn cmdSkill(self: *App, rest: []const []const u8) !u8 {
        if (rest.len == 0) {
            try self.out.writeAll(cli_data.skill);
            return 0;
        }
        if (rest.len == 1 and std.mem.eql(u8, rest[0], "ass-effects")) {
            try self.out.writeAll(cli_data.ass_effects);
            return 0;
        }
        return self.usageError("usage: skill [ass-effects]");
    }

    fn cmdVersion(self: *App, rest: []const []const u8) !u8 {
        if (rest.len > 0) return self.usageError("version takes no arguments");
        if (self.format == .text) {
            try self.out.print("bubblesub-cli {s} (protocol {d})\n", .{ build_info.version, protocol.version });
            return 0;
        }
        try self.printJson(.{ .ok = true, .command = "version", .result = .{ .cli = build_info.version, .protocol = protocol.version } });
        return 0;
    }
};

const Session = struct {
    record: protocol.SessionRecord,
    connection: Connection,
};

/// A connection to a session socket: line-delimited JSON over `AF_UNIX`.
const Connection = struct {
    gpa: Allocator,
    fd: i32,
    pending: std.ArrayList(u8) = .empty,

    fn open(gpa: Allocator, path: []const u8) !Connection {
        var address: sys.sockaddr.un = .{ .path = @splat(0) };
        if (path.len >= address.path.len) return error.NameTooLong;
        @memcpy(address.path[0..path.len], path);
        // Darwin's `socket` takes no `SOCK_CLOEXEC`; the client never starts a
        // process while it holds a connection, so nothing could inherit it.
        const flags = if (builtin.os.tag == .linux) sys.SOCK.STREAM | sys.SOCK.CLOEXEC else sys.SOCK.STREAM;
        const rc = sys.socket(sys.AF.UNIX, flags, 0);
        if (errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        errdefer _ = sys.close(fd);
        while (true) {
            const connected = sys.connect(fd, @ptrCast(&address), @sizeOf(sys.sockaddr.un));
            switch (errno(connected)) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.ConnectFailed,
            }
        }
        return .{ .gpa = gpa, .fd = fd };
    }

    fn close(self: Connection) void {
        _ = sys.close(self.fd);
    }

    fn writeAll(self: *Connection, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            // `MSG_NOSIGNAL`: a session that went away must not kill us.
            const rc = sys.sendto(self.fd, rest.ptr, rest.len, sys.MSG.NOSIGNAL, null, 0);
            switch (errno(rc)) {
                .SUCCESS => rest = rest[@intCast(rc)..],
                .INTR => continue,
                else => return error.ConnectionLost,
            }
        }
    }

    /// The next line (without the newline); waits until `until` (monotonic
    /// milliseconds) or forever.
    fn readLine(self: *Connection, until: ?i64) ![]u8 {
        while (true) {
            if (std.mem.findScalar(u8, self.pending.items, '\n')) |newline| {
                const line = try self.gpa.dupe(u8, self.pending.items[0..newline]);
                try self.pending.replaceRange(self.gpa, 0, newline + 1, &.{});
                return line;
            }
            var timeout: i32 = -1;
            if (until) |limit| {
                const remaining = limit - nowMs();
                if (remaining <= 0) return error.Timeout;
                timeout = @intCast(@min(remaining, std.math.maxInt(i32)));
            }
            var fds = [_]sys.pollfd{.{ .fd = self.fd, .events = sys.POLL.IN, .revents = 0 }};
            const ready = sys.poll(&fds, 1, timeout);
            switch (errno(ready)) {
                .SUCCESS => if (ready == 0) return error.Timeout,
                .INTR => continue,
                else => return error.ConnectionLost,
            }
            var chunk: [64 * 1024]u8 = undefined;
            const n = sys.read(self.fd, &chunk, chunk.len);
            switch (errno(n)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return error.ConnectionLost,
            }
            if (n == 0) return error.ConnectionClosed;
            try self.pending.appendSlice(self.gpa, chunk[0..@intCast(n)]);
        }
    }
};

/// Reads `fd` until end of file or `until`.
fn readUntilEof(arena: Allocator, fd: i32, until: i64) ![]u8 {
    var data: std.ArrayList(u8) = .empty;
    while (true) {
        const remaining = until - nowMs();
        if (remaining <= 0) return error.Timeout;
        var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.IN, .revents = 0 }};
        const ready = sys.poll(&fds, 1, @intCast(@min(remaining, std.math.maxInt(i32))));
        switch (errno(ready)) {
            .SUCCESS => if (ready == 0) return error.Timeout,
            .INTR => continue,
            else => return error.ReadFailed,
        }
        var chunk: [4096]u8 = undefined;
        const n = sys.read(fd, &chunk, chunk.len);
        switch (errno(n)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => return error.ReadFailed,
        }
        if (n == 0) return data.items;
        try data.appendSlice(arena, chunk[0..@intCast(n)]);
    }
}

fn isExecutable(arena: Allocator, path: []const u8) bool {
    const path_z = arena.dupeSentinel(u8, path, 0) catch return false;
    return errno(sys.faccessat(sys.AT.FDCWD, path_z, sys.X_OK, 0)) == .SUCCESS;
}

fn nowMs() i64 {
    var ts: sys.timespec = undefined;
    _ = sys.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn sleepMs(ms: i64) void {
    const ts: sys.timespec = .{ .sec = @intCast(@divTrunc(ms, 1000)), .nsec = @intCast(@mod(ms, 1000) * 1_000_000) };
    _ = sys.nanosleep(&ts, null);
}

/// Whether `items` is a non-empty list of objects with scalar values.
fn isTable(items: []const std.json.Value) bool {
    if (items.len == 0) return false;
    for (items) |item| {
        if (item != .object) return false;
        for (item.object.values()) |value| switch (value) {
            .object, .array => return false,
            else => {},
        };
    }
    return true;
}

/// A value on one line: strings raw (line breaks shown as `\N`, like ASS),
/// numbers and booleans as JSON, lists and objects as compact JSON.
fn writeCell(w: *Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .string => |text| {
            for (text) |char| {
                if (char == '\n') try w.writeAll("\\N") else try w.writeByte(char);
            }
        },
        .null => try w.writeAll("-"),
        else => {
            var js: std.json.Stringify = .{ .writer = w };
            try js.write(value);
        },
    }
}

fn getStr(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

/// Exit status of an envelope: 0 when `ok`, else the error code's.
fn exitStatus(envelope: std.json.Value) u8 {
    if (envelope != .object) return ErrorCode.internal.exitCode();
    const ok = envelope.object.get("ok") orelse return ErrorCode.internal.exitCode();
    if (ok == .bool and ok.bool) return 0;
    const error_value = envelope.object.get("error") orelse return ErrorCode.internal.exitCode();
    if (error_value != .object) return ErrorCode.internal.exitCode();
    const code = ErrorCode.fromName(getStr(error_value.object, "code")) orelse return ErrorCode.internal.exitCode();
    return code.exitCode();
}

test "global options stop at the command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var environ: std.process.Environ.Map = .init(arena_state.allocator());
    var discard: Io.Writer.Discarding = .init(&.{});
    var app: App = .{
        .arena = arena_state.allocator(),
        .io = std.testing.io,
        .environ = &environ,
        .out = &discard.writer,
        .err = &discard.writer,
    };
    const args = [_][]const u8{ "-S", "ep01", "--dry-run", "--unsaved=discard", "--timeout", "2.5", "sub-set", "--dry-run", "-t", "1" };
    try std.testing.expectEqual(@as(usize, 6), try app.parseGlobal(&args));
    try std.testing.expectEqualStrings("ep01", app.global.session.?);
    try std.testing.expect(app.global.dry_run);
    try std.testing.expectEqualStrings("discard", app.global.unsaved.?);
    try std.testing.expectEqual(@as(u32, 2500), app.global.timeout_ms);

    try std.testing.expectError(error.Usage, app.parseGlobal(&.{"--unsaved=maybe"}));
    try std.testing.expectError(error.Usage, app.parseGlobal(&.{ "--bogus", "sub-set" }));
}

test "exit status follows the error code" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"ok\":true}", .{});
    try std.testing.expectEqual(@as(u8, 0), exitStatus(ok));
    const conflict = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"ok\":false,\"error\":{\"code\":\"conflict\"}}", .{});
    try std.testing.expectEqual(@as(u8, 5), exitStatus(conflict));
    const needs_input = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"ok\":false,\"error\":{\"code\":\"needs_input\"}}", .{});
    try std.testing.expectEqual(@as(u8, 4), exitStatus(needs_input));
}

test "the embedded manifest and skill match this build" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), cli_data.manifest, .{});
    try std.testing.expect(reference.findCommand(manifest, "sub-set") != null);
    try std.testing.expect(std.mem.startsWith(u8, cli_data.skill, "---\nname: bubblesub-cli\n"));
    try std.testing.expect(std.mem.startsWith(u8, cli_data.ass_effects, "# ASS effects"));
}
