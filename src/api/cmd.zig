//! Command infrastructure (port of `bubblesub/api/cmd.py` plus the argparse
//! subset the original commands rely on).
//!
//! Python commands are classes with an `argparse` parser built by
//! `decorate_parser`; here they are plain values with a declarative `args`
//! list ([`ArgSpec`]), optionally grouped into mutually exclusive [`ArgGroup`]s.
//! The parser reproduces CPython's `argparse` behaviour for the subset used by
//! bubblesub (`store`, `store_true`, `store_false`, `store_const`, one optional
//! positional, required options, mutually exclusive groups, `-x=v`, `-x v`,
//! `-xv`, `--long=v`, `--long v`, `--`), including the exact error texts and
//! the usage/help layout (78 column wrapping, help column 24).
//!
//! Parsing is separated from running so the GUI can pre-parse menu items,
//! hotkeys and console history ([`CommandApi.parseCmdline`]) and run them later
//! ([`CommandApi.runInvocation`]); `runCmdline` parses immediately and defers
//! the run through the dispatcher, mirroring `asyncio.ensure_future`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const util = @import("util");
/// The logging API; commands never own it, `Api` does.
const LogApi = @import("log.zig").LogApi;
/// The core API object (owned by `Api`, stable for the program lifetime).
const Api = @import("api.zig").Api;

/// Errors of the command layer, mirroring the Python exception hierarchy:
/// `CommandError` is the base class, the others derive from it
/// (`CommandUnavailable` also derives from `ResourceUnavailable`).
pub const CommandError = error{CommandError};
pub const CommandCanceled = error{CommandCanceled};
pub const CommandUnavailable = error{CommandUnavailable};
pub const CommandNotFound = error{CommandNotFound};
pub const BadInvocation = error{BadInvocation};

/// Default texts of the exceptions that carry a message.
const MSG_CANCELED = "canceled";
const MSG_UNAVAILABLE = "command not available right now";

/// Who registered a command (`CommandApi.CORE_COMMAND` / `USER_COMMAND`).
pub const Origin = enum { core, user };

/// What a command line argument does with its value.
pub const ArgAction = enum { store, store_true, store_false, store_const };

/// Declarative counterpart of one `parser.add_argument(...)` call.
pub const ArgSpec = struct {
    /// Key used by `Context.str()` / `Context.flag()` (argparse `dest`).
    dest: []const u8,
    /// Option strings (`{"-s", "--start"}`); empty for positionals.
    flags: []const []const u8 = &.{},
    action: ArgAction = .store,
    /// Value stored by `.store_const` (Python `const`).
    const_value: []const u8 = "",
    /// argparse default in string form; `null` = `None`.
    default: ?[]const u8 = null,
    /// Whether an *optional* must be given (`required=True`).
    required: bool = false,
    /// `nargs="?"` for a positional.
    optional_positional: bool = false,
    /// Allowed values; validated like argparse `choices`.
    choices: []const []const u8 = &.{},
    /// Display name; defaults to `dest` (positionals) / `DEST` (optionals).
    metavar: ?[]const u8 = null,
    /// Help text shown in `help()`; empty = no text.
    help: []const u8 = "",
    /// Index into `Command.groups` for mutually exclusive arguments.
    group: ?u8 = null,
    /// What the value means; documentation and the CLI schema only (argparse
    /// stores every value as a string either way).
    value_type: ValueType = .auto,

    /// `value_type` with `.auto` resolved: flag actions are `bool`, arguments
    /// with `choices` are `choice`, everything else is a `string`.
    pub fn resolvedType(self: *const ArgSpec) ValueType {
        if (self.value_type != .auto) return self.value_type;
        if (self.action != .store) return .bool;
        if (self.choices.len > 0) return .choice;
        return .string;
    }
};

/// Meaning of an argument value (see `ArgSpec.value_type`).
pub const ValueType = enum {
    /// Derived from the action and the choices (`ArgSpec.resolvedType`).
    auto,
    string,
    int,
    float,
    bool,
    choice,
    /// Subtitle selection: `all`, `selected`, `3`, `1,4`, `2..5`, …
    selection,
    /// Time expression: `1500ms`, `1:23.4`, `+500ms`, `cf`, `s3.e`, …
    time,
    path,
    /// Arithmetic expression; `{}` stands for the current value.
    expr,
    /// ASS color `&HAABBGGRR` or `#RRGGBB[AA]`.
    color,

    pub fn name(self: ValueType) []const u8 {
        return @tagName(self);
    }
};

/// A mutually exclusive group (`parser.add_mutually_exclusive_group`).
pub const ArgGroup = struct {
    /// `required=True`: one of the members must be given.
    required: bool = false,
};

/// Where a command is listed in `help`, the CLI reference and the skill.
pub const Category = enum {
    file,
    edit,
    select,
    undo,
    style,
    info,
    search,
    spell,
    media,
    playback,
    audio_view,
    video_view,
    @"export",
    query,
    gui,
    app,
    /// Commands registered by user plugins.
    plugin,

    pub fn name(self: Category) []const u8 {
        return switch (self) {
            .audio_view => "audio-view",
            .video_view => "video-view",
            else => @tagName(self),
        };
    }

    /// Section title in the generated documentation.
    pub fn title(self: Category) []const u8 {
        return switch (self) {
            .file => "Files",
            .edit => "Editing subtitles",
            .select => "Selection and clipboard",
            .undo => "Undo",
            .style => "Styles",
            .info => "Script info",
            .search => "Search and replace",
            .spell => "Spell checking",
            .media => "Video and audio streams",
            .playback => "Playback",
            .audio_view => "Spectrogram view",
            .video_view => "Video view",
            .@"export" => "Rendering and export",
            .query => "Queries",
            .gui => "GUI layout",
            .app => "Application",
            .plugin => "Plugin commands",
        };
    }
};

/// What a command touches. The CLI reports document changes for every kind
/// but `query`; the generated documentation groups and explains by kind.
pub const Kind = enum {
    /// Reads state only.
    query,
    /// Changes the document: events, styles or script info.
    edit,
    /// Changes session state: selection, playback, views, streams, clipboard.
    state,
    /// GUI presentation only: layout, focus, theme.
    presentation,
    /// Opens a dialog; the CLI offers non-interactive commands instead.
    interactive,
    /// Application level: quitting, reloading commands.
    app,

    pub fn name(self: Kind) []const u8 {
        return @tagName(self);
    }
};

/// A sample invocation shown by `help` and the generated skill.
pub const Example = struct {
    cmdline: []const u8,
    help: []const u8,
};

/// One command (port of `BaseCommand` plus its parser declaration).
pub const Command = struct {
    /// Command names; the first one is the primary name, the rest are aliases.
    names: []const []const u8,
    /// Short description, also the argparse description of the parser.
    help_text: []const u8,
    /// Long description shown under the short help by the `help` command.
    help_text_extra: []const u8 = "",
    /// Whether to suppress the invocation echo, the timing line and warnings.
    silent: bool = false,
    args: []const ArgSpec = &.{},
    groups: []const ArgGroup = &.{},
    /// Built-in commands always set a category; `plugin` is what user
    /// commands get.
    category: Category = .plugin,
    /// Plugin commands are assumed to edit the document.
    kind: Kind = .edit,
    examples: []const Example = &.{},
    /// `is_enabled` property; `null` means always enabled.
    isEnabled: ?*const fn (ctx: *Context) bool = null,
    /// `run()`; returning `error.CommandCanceled` / `error.CommandUnavailable`
    /// / `error.CommandError` (with `ctx.fail`) picks the matching log path.
    run: *const fn (ctx: *Context) anyerror!void,
};

/// One parsed argument value. Mirrors the Python `Namespace` values: `None`,
/// a string, or a bool for flag actions.
pub const Value = union(enum) {
    none,
    string: []const u8,
    boolean: bool,

    /// String form, like Python's `str(value)`; `null` for `None`.
    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .none => null,
            .string => |s| s,
            .boolean => |b| if (b) "True" else "False",
        };
    }
};

/// Parser output (port of the argparse `Namespace`): `dest` → value, in
/// declaration order. Owns the `.string` payloads, which are freed by
/// `deinit`.
pub const ParsedArgs = struct {
    gpa: Allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    pub const Entry = struct {
        dest: []const u8,
        value: Value,
    };

    pub fn deinit(self: *ParsedArgs) void {
        for (self.entries.items) |entry| {
            switch (entry.value) {
                .string => |text| self.gpa.free(text),
                else => {},
            }
        }
        self.entries.deinit(self.gpa);
        self.entries = .empty;
    }

    pub fn get(self: *const ParsedArgs, dest: []const u8) ?Value {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.dest, dest)) return entry.value;
        }
        return null;
    }

    /// Sets a value unconditionally, freeing the string it replaces.
    /// Takes ownership of `.string` payloads.
    pub fn set(self: *ParsedArgs, dest: []const u8, value: Value) Allocator.Error!void {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.dest, dest)) {
                switch (entry.value) {
                    .string => |old| self.gpa.free(old),
                    else => {},
                }
                entry.value = value;
                return;
            }
        }
        try self.entries.append(self.gpa, .{ .dest = dest, .value = value });
    }

    /// argparse's default handling: the first action for a `dest` wins.
    /// Takes ownership of `.string` payloads (freed when ignored).
    pub fn setDefault(self: *ParsedArgs, dest: []const u8, value: Value) Allocator.Error!void {
        if (self.get(dest) != null) {
            switch (value) {
                .string => |text| self.gpa.free(text),
                else => {},
            }
            return;
        }
        try self.set(dest, value);
    }

    /// String value of `dest` (`null` for missing / non-string values).
    pub fn str(self: *const ParsedArgs, dest: []const u8) ?[]const u8 {
        return switch (self.get(dest) orelse return null) {
            .string => |text| text,
            else => null,
        };
    }

    /// Boolean value of `dest` (`false` for missing / non-boolean values).
    pub fn flag(self: *const ParsedArgs, dest: []const u8) bool {
        return switch (self.get(dest) orelse return false) {
            .boolean => |value| value,
            else => false,
        };
    }
};

/// A parsed command line: the command, its arguments and the invocation text
/// (the tokens joined with single spaces, as echoed by the runner).
pub const Invocation = struct {
    command: *const Command,
    /// Owned by the invocation; freed by `CommandApi.freeInvocations`.
    args: ParsedArgs,
    /// Owned by the invocation; freed by `CommandApi.freeInvocations`.
    invocation: []u8,
};

/// Per-run state handed to `Command.run` (port of the `BaseCommand` instance).
pub const Context = struct {
    api: *Api,
    command: *const Command,
    /// How the command was invoked (`" ".join(tokens)`).
    invocation: []const u8,
    /// Per-run arena: everything allocated from it is freed after the run.
    arena: Allocator,
    /// Parsed arguments; `null` only in hand-built test contexts.
    args: ?*const ParsedArgs = null,
    /// Message for `CommandError` / `CommandUnavailable` (arena memory).
    message: []const u8 = "",
    /// Structured output of the run, created by the first [`out`] call.
    result: ?*Result = null,
    /// How [`writeTime`] renders times (`--time` of the CLI).
    time_format: TimeFormat = .ms,

    /// String argument value, like `self.args.<dest>` for string arguments.
    pub fn str(self: *const Context, dest: []const u8) ?[]const u8 {
        const args = self.args orelse return null;
        return args.str(dest);
    }

    /// Boolean argument value, like `self.args.<dest>` for flag arguments.
    pub fn flag(self: *const Context, dest: []const u8) bool {
        const args = self.args orelse return false;
        return args.flag(dest);
    }

    /// Any argument value.
    pub fn value(self: *const Context, dest: []const u8) ?Value {
        const args = self.args orelse return null;
        return args.get(dest);
    }

    /// Reports a command failure (Python `raise CommandError(message)`).
    pub fn fail(self: *const Context, comptime fmt: []const u8, args: anytype) CommandError {
        self.setMessage(fmt, args);
        return error.CommandError;
    }

    /// Reports that the command cannot run right now
    /// (Python `raise CommandUnavailable(message)`).
    pub fn unavailable(self: *const Context, comptime fmt: []const u8, args: anytype) CommandUnavailable {
        self.setMessage(fmt, args);
        return error.CommandUnavailable;
    }

    fn setMessage(self: *const Context, comptime fmt: []const u8, args: anytype) void {
        const ctx: *Context = @constCast(self);
        ctx.message = std.fmt.allocPrint(self.arena, fmt, args) catch
            @as([]const u8, "out of memory");
    }

    /// The recorded message, or `default` when the command did not set one.
    pub fn messageOr(self: *const Context, default: []const u8) []const u8 {
        return if (self.message.len > 0) self.message else default;
    }

    /// The structured result: a JSON object the command adds fields to, e.g.
    /// `const js = try ctx.out(); try js.objectField("path"); try js.write(path);`.
    /// The CLI returns it as `result`; the console shows it for queries.
    pub fn out(self: *Context) (Allocator.Error || Io.Writer.Error)!*std.json.Stringify {
        if (self.result == null) self.result = try Result.create(self.arena);
        return self.result.?.stringify();
    }

    /// Writes `pts` in the run's [`time_format`].
    pub fn writeTime(self: *const Context, js: *std.json.Stringify, pts: i64) Io.Writer.Error!void {
        return writeTimeValue(js, self.time_format, pts);
    }
};

/// Writes `pts` as milliseconds (an integer) or as `HH:MM:SS.mmm`.
pub fn writeTimeValue(js: *std.json.Stringify, format: TimeFormat, pts: i64) Io.Writer.Error!void {
    switch (format) {
        .ms => try js.write(pts),
        .clock => {
            var buffer: [64]u8 = undefined;
            var w: Io.Writer = .fixed(&buffer);
            util.time.msToStr(&w, pts) catch unreachable; // fits in the buffer
            try js.write(w.buffered());
        },
    }
}

/// How results render times: integer milliseconds or `HH:MM:SS.mmm`.
pub const TimeFormat = enum { ms, clock };

/// The JSON object a command writes its structured output into
/// ([`Context.out`]). Lives in the per-run arena.
pub const Result = struct {
    aw: Io.Writer.Allocating,
    js: std.json.Stringify,
    started: bool = false,

    fn create(arena: Allocator) Allocator.Error!*Result {
        const self = try arena.create(Result);
        self.* = .{ .aw = .init(arena), .js = undefined };
        self.js = .{ .writer = &self.aw.writer };
        return self;
    }

    fn stringify(self: *Result) Io.Writer.Error!*std.json.Stringify {
        if (!self.started) {
            self.started = true;
            try self.js.beginObject();
        }
        return &self.js;
    }

    /// Closes the object; `null` when the command wrote nothing.
    fn finish(self: *Result) Io.Writer.Error!?[]const u8 {
        if (!self.started) return null;
        try self.js.endObject();
        return self.aw.written();
    }
};

/// How a run ended ([`CommandApi.runInvocationOutcome`]).
pub const Status = enum {
    ok,
    /// `is_enabled` returned false.
    disabled,
    canceled,
    unavailable,
    command_error,
    /// Any other error; `Outcome.error_name` names it.
    failed,
};

pub const Outcome = struct {
    status: Status,
    /// User-facing message (memory of the run's arena).
    message: []const u8 = "",
    error_name: []const u8 = "",
    /// The JSON object written through [`Context.out`], if any.
    result: ?[]const u8 = null,
};

/// Who asked for a run; CLI runs are echoed with a `[cli]` prefix.
pub const InvocationOrigin = enum { gui, cli };

pub const RunOptions = struct {
    /// The command's per-run arena; the outcome's strings live there too.
    arena: Allocator,
    origin: InvocationOrigin = .gui,
    time_format: TimeFormat = .ms,
};

/// Why [`CommandApi.parseArgv`] failed.
pub const ParseFailure = struct {
    kind: enum { not_found, bad_invocation } = .bad_invocation,
    /// argparse's message without the `prog: error:` prefix.
    message: []const u8 = "",
    /// The command's `format_usage` text (empty when it was not found).
    usage: []const u8 = "",
};

/// Hook run by `CommandApi.reloadCommands` after the registry is emptied and
/// before `commands_loaded` is emitted; the program re-registers its core
/// commands and plugins there.
pub const ReloadHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) anyerror!void,
};

pub const ParseError = error{ CommandNotFound, BadInvocation, OutOfMemory };

const RegistryEntry = struct {
    origin: Origin,
    command: *const Command,
};

/// The command API (port of `api/cmd.py`'s `CommandApi`).
pub const CommandApi = struct {
    gpa: Allocator,
    io: Io,
    api: *Api,
    log: *LogApi,
    /// Emitted after `reloadCommands` finished re-registering commands.
    commands_loaded: util.Signal(void) = .{},
    registry: std.StringArrayHashMapUnmanaged(RegistryEntry) = .empty,
    /// Message of the last `parseCmdline` failure (`lastMessage()`).
    message: []u8 = &.{},
    reload_hook: ?ReloadHook = null,

    pub fn init(self: *CommandApi, gpa: Allocator, io: Io, api: *Api, log: *LogApi) !void {
        self.* = .{ .gpa = gpa, .io = io, .api = api, .log = log };
    }

    pub fn deinit(self: *CommandApi) void {
        self.registry.deinit(self.gpa);
        self.commands_loaded.deinit(self.gpa);
        self.clearMessage();
        self.* = undefined;
    }

    // ---------------------------------------------------------------- registry

    /// Registers every name of `cmd` (port of `_load_module`'s command part).
    /// Later registrations of the same name replace earlier ones.
    pub fn register(self: *CommandApi, cmd: *const Command, origin: Origin) Allocator.Error!void {
        for (cmd.names) |name| {
            self.log.debug("registering {s} as {s}", .{ primaryName(cmd), name });
            try self.registry.put(self.gpa, name, .{ .origin = origin, .command = cmd });
        }
    }

    /// Removes every command registered with `origin` (port of the registry
    /// half of `_unload_commands`).
    pub fn unregisterOrigin(self: *CommandApi, origin: Origin) void {
        var i: usize = 0;
        while (i < self.registry.count()) {
            const name = self.registry.keys()[i];
            if (self.registry.values()[i].origin != origin) {
                i += 1;
                continue;
            }
            self.log.debug("unregistering {s} as {s}", .{
                primaryName(self.registry.values()[i].command),
                name,
            });
            _ = self.registry.orderedRemove(name);
        }
    }

    /// Removes every registered command (`unload` / `_unload_commands`).
    pub fn unload(self: *CommandApi) void {
        var i: usize = self.registry.count();
        while (i > 0) {
            i -= 1;
            self.log.debug("unregistering {s} as {s}", .{
                primaryName(self.registry.values()[i].command),
                self.registry.keys()[i],
            });
        }
        self.registry.deinit(self.gpa);
        self.registry = .empty;
    }

    /// Looks a command up by any of its names.
    pub fn get(self: *CommandApi, name: []const u8) ?*const Command {
        const entry = self.registry.get(name) orelse return null;
        return entry.command;
    }

    /// All registered commands, unique and sorted by their primary name.
    pub fn all(self: *CommandApi, gpa: Allocator) Allocator.Error![]*const Command {
        return self.collect(gpa, null);
    }

    /// All commands registered with `origin`, unique and sorted by name.
    pub fn allOfOrigin(
        self: *CommandApi,
        gpa: Allocator,
        origin: Origin,
    ) Allocator.Error![]*const Command {
        return self.collect(gpa, origin);
    }

    fn collect(
        self: *CommandApi,
        gpa: Allocator,
        origin: ?Origin,
    ) Allocator.Error![]*const Command {
        var unique: std.ArrayListUnmanaged(*const Command) = .empty;
        defer unique.deinit(gpa);

        outer: for (self.registry.values()) |entry| {
            if (origin) |wanted| {
                if (entry.origin != wanted) continue;
            }
            for (unique.items) |seen| {
                if (seen == entry.command) continue :outer;
            }
            try unique.append(gpa, entry.command);
        }

        const result = try unique.toOwnedSlice(gpa);
        std.mem.sort(*const Command, result, {}, commandLessThan);
        return result;
    }

    /// Installs the hook called by `reloadCommands`.
    pub fn setReloadHook(self: *CommandApi, hook: ?ReloadHook) void {
        self.reload_hook = hook;
    }

    /// Empties the registry, lets the hook re-register core and user commands,
    /// then emits `commands_loaded`.
    pub fn reloadCommands(self: *CommandApi) !void {
        self.unload();
        if (self.reload_hook) |hook| {
            hook.call(hook.ctx) catch |err| {
                self.commands_loaded.emit({});
                return err;
            };
        }
        self.commands_loaded.emit({});
    }

    // ---------------------------------------------------------------- parsing

    /// Splits an invocation into commands and their arguments
    /// (exact port of `split_invocation`, including its quirks: every space
    /// starts a new token, `;` separates commands and empty commands are
    /// kept, quotes only take effect at the start of a token).
    /// The result is owned by the caller; free it with `freeSplitInvocation`.
    pub fn splitInvocation(
        gpa: Allocator,
        text: []const u8,
    ) Allocator.Error![]const []const []const u8 {
        var commands: std.ArrayListUnmanaged(std.ArrayListUnmanaged(std.ArrayListUnmanaged(u8))) = .empty;
        defer {
            for (commands.items) |*command| {
                for (command.items) |*token| token.deinit(gpa);
                command.deinit(gpa);
            }
            commands.deinit(gpa);
        }

        var command: std.ArrayListUnmanaged(std.ArrayListUnmanaged(u8)) = .empty;
        defer {
            for (command.items) |*token| token.deinit(gpa);
            command.deinit(gpa);
        }

        const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
        var rest = trimmed;
        while (rest.len > 0) {
            const char = rest[0];
            rest = rest[1..];

            if (char == '\'' or char == '"') {
                while (rest.len > 0) {
                    const char2 = rest[0];
                    rest = rest[1..];
                    if (char2 == char) break;
                    if (command.items.len > 0) {
                        try command.items[command.items.len - 1].append(gpa, char2);
                    } else {
                        var token: std.ArrayListUnmanaged(u8) = .empty;
                        try token.append(gpa, char2);
                        try command.append(gpa, token);
                    }
                }
                continue;
            }

            if (char == ';') {
                try commands.append(gpa, command);
                command = .empty;
                continue;
            }

            if (char == ' ' or char == '\t') {
                try command.append(gpa, .empty);
                continue;
            }

            if (command.items.len > 0) {
                try command.items[command.items.len - 1].append(gpa, char);
            } else {
                var token: std.ArrayListUnmanaged(u8) = .empty;
                try token.append(gpa, char);
                try command.append(gpa, token);
            }
        }

        // Note: an empty trailing command is dropped like in Python — the
        // `if cmd:` check — but commands pushed by `;` are always kept.
        if (command.items.len > 0) {
            try commands.append(gpa, command);
            command = .empty;
        }

        const result = try gpa.alloc([]const []const u8, commands.items.len);
        errdefer gpa.free(result);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |tokens| {
                for (tokens) |token| gpa.free(token);
                gpa.free(tokens);
            }
        }
        for (commands.items, 0..) |*cmd, i| {
            const tokens = try gpa.alloc([]const u8, cmd.items.len);
            var token_index: usize = 0;
            errdefer {
                for (tokens[0..token_index]) |token| gpa.free(token);
                gpa.free(tokens);
            }
            for (cmd.items) |*token| {
                tokens[token_index] = try token.toOwnedSlice(gpa);
                token_index += 1;
            }
            result[i] = tokens;
            built += 1;
        }
        return result;
    }

    /// Frees a `splitInvocation` result.
    pub fn freeSplitInvocation(
        gpa: Allocator,
        commands: []const []const []const u8,
    ) void {
        for (commands) |tokens| {
            for (tokens) |token| gpa.free(token);
            gpa.free(tokens);
        }
        gpa.free(commands);
    }

    /// Parses a command line into runnable invocations
    /// (port of `parse_cmdline`). On failure returns `error.CommandNotFound`
    /// or `error.BadInvocation` and keeps the user-facing text in
    /// `lastMessage()`; the result is freed with `freeInvocations`.
    pub fn parseCmdline(self: *CommandApi, cmdline: []const u8) ParseError![]Invocation {
        self.clearMessage();

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const commands = try splitInvocation(arena, cmdline);

        var invocations: std.ArrayListUnmanaged(Invocation) = .empty;
        errdefer {
            for (invocations.items) |*invocation| {
                invocation.args.deinit();
                self.gpa.free(invocation.invocation);
            }
            invocations.deinit(self.gpa);
        }

        for (commands) |tokens| {
            if (tokens.len == 0) {
                try self.setMessageFmt("no command named \"\"", .{});
                return error.CommandNotFound;
            }
            const name = tokens[0];
            const cmd = self.get(name) orelse {
                try self.setMessageFmt("no command named \"{s}\"", .{name});
                return error.CommandNotFound;
            };

            switch (try parseCommandArgs(self.gpa, arena, cmd, tokens[1..])) {
                .bad => |inner| {
                    const text = try self.badInvocationText(cmd, inner);
                    self.setMessageOwned(text);
                    return error.BadInvocation;
                },
                .ok => |parsed| {
                    var args = parsed;
                    errdefer args.deinit();
                    const invocation = try std.mem.join(self.gpa, " ", tokens);
                    errdefer self.gpa.free(invocation);
                    try invocations.append(self.gpa, .{
                        .command = cmd,
                        .args = args,
                        .invocation = invocation,
                    });
                },
            }
        }

        return invocations.toOwnedSlice(self.gpa);
    }

    /// `parseCmdline` for GUI code: logs the failure and returns no
    /// invocations instead of raising.
    pub fn parseCmdlineLogged(self: *CommandApi, cmdline: []const u8) []Invocation {
        return self.parseCmdline(cmdline) catch |err| {
            const text = if (self.message.len > 0) self.message else @errorName(err);
            self.log.err("{s}", .{text});
            return &.{};
        };
    }

    /// Frees the result of `parseCmdline` / `parseCmdlineLogged`.
    pub fn freeInvocations(self: *CommandApi, invocations: []Invocation) void {
        for (invocations) |*invocation| {
            invocation.args.deinit();
            self.gpa.free(invocation.invocation);
        }
        if (invocations.len > 0) self.gpa.free(invocations);
    }

    /// Parses one command given as separate tokens: the argv of the CLI, with
    /// no quoting or `;` processing. On failure `failure` explains why (its
    /// strings live in `arena`); the invocation is freed with
    /// [`freeInvocation`].
    pub fn parseArgv(
        self: *CommandApi,
        arena: Allocator,
        tokens: []const []const u8,
        failure: *ParseFailure,
    ) ParseError!Invocation {
        if (tokens.len == 0) {
            failure.* = .{ .kind = .not_found, .message = "no command given" };
            return error.CommandNotFound;
        }
        const cmd = self.get(tokens[0]) orelse {
            failure.* = .{
                .kind = .not_found,
                .message = try std.fmt.allocPrint(arena, "no command named \"{s}\"", .{tokens[0]}),
            };
            return error.CommandNotFound;
        };
        switch (try parseCommandArgs(self.gpa, arena, cmd, tokens[1..])) {
            .bad => |inner| {
                failure.* = .{
                    .message = try arena.dupe(u8, inner),
                    .usage = try usageAllocTop(arena, cmd),
                };
                return error.BadInvocation;
            },
            .ok => |parsed| {
                var args = parsed;
                errdefer args.deinit();
                return .{
                    .command = cmd,
                    .args = args,
                    .invocation = try joinQuoted(self.gpa, tokens),
                };
            },
        }
    }

    /// Frees one invocation of [`parseArgv`].
    pub fn freeInvocation(self: *CommandApi, invocation: *Invocation) void {
        invocation.args.deinit();
        self.gpa.free(invocation.invocation);
    }

    /// Message of the last `parseCmdline` failure ("" when the last parse
    /// succeeded).
    pub fn lastMessage(self: *const CommandApi) []const u8 {
        return self.message;
    }

    /// argparse `format_usage` text of `cmd`; same as the free `usage`.
    pub fn usage(self: *CommandApi, gpa: Allocator, cmd: *const Command) Allocator.Error![]u8 {
        _ = self;
        return usageAllocTop(gpa, cmd);
    }

    /// argparse `format_help` text of `cmd`; same as the free `help`.
    pub fn help(self: *CommandApi, gpa: Allocator, cmd: *const Command) Allocator.Error![]u8 {
        _ = self;
        return helpText(gpa, cmd);
    }

    // ---------------------------------------------------------------- running

    /// Whether the command of `invocation` can run right now
    /// (`BaseCommand.is_enabled`); used for menu item sensitivity.
    pub fn invocationEnabled(self: *CommandApi, invocation: *const Invocation) bool {
        const cmd = invocation.command;
        const is_enabled = cmd.isEnabled orelse return true;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const ctx: Context = .{
            .api = self.api,
            .command = cmd,
            .invocation = invocation.invocation,
            .arena = arena_state.allocator(),
            .args = &invocation.args,
        };
        return is_enabled(@constCast(&ctx));
    }

    /// Runs one invocation synchronously with the full runner semantics.
    /// Returns whether the command ran without problems. The structured
    /// result of a query is logged, which is how the console shows it.
    pub fn runInvocation(self: *CommandApi, invocation: *Invocation) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const outcome = self.runInvocationOutcome(invocation, .{ .arena = arena_state.allocator() });
        if (outcome.result) |json| {
            const cmd = invocation.command;
            if (cmd.kind == .query and !cmd.silent) self.log.info("{s}", .{json});
        }
        return outcome.status == .ok;
    }

    /// Runs one invocation and reports how it went: the echo, the enabled
    /// check, the error classification and the logging of [`runInvocation`],
    /// plus the structured result. `opts.arena` is the command's per-run
    /// arena; the outcome's strings live there.
    pub fn runInvocationOutcome(self: *CommandApi, invocation: *Invocation, opts: RunOptions) Outcome {
        const cmd = invocation.command;
        if (!cmd.silent) switch (opts.origin) {
            .gui => self.log.commandEcho("{s}", .{invocation.invocation}),
            .cli => self.log.commandEcho("[cli] {s}", .{invocation.invocation}),
        };

        const start_time = Io.Timestamp.now(self.io, .real);
        var ctx: Context = .{
            .api = self.api,
            .command = cmd,
            .invocation = invocation.invocation,
            .arena = opts.arena,
            .args = &invocation.args,
            .time_format = opts.time_format,
        };
        const outcome = self.execute(&ctx);

        if (outcome.status == .ok and !cmd.silent) {
            const took_ns = start_time.durationTo(Io.Timestamp.now(self.io, .real)).nanoseconds;
            const took = @as(f64, @floatFromInt(took_ns)) / @as(f64, std.time.ns_per_s);
            self.log.debug("{s}: took {d:.4} s", .{ invocation.invocation, took });
        }
        return outcome;
    }

    /// Port of `run_async`'s body: enabled check, error classification and
    /// logging.
    fn execute(self: *CommandApi, ctx: *Context) Outcome {
        const cmd = ctx.command;

        if (cmd.isEnabled) |is_enabled| {
            if (!is_enabled(ctx)) {
                const message = ctx.messageOr(MSG_UNAVAILABLE);
                if (!cmd.silent) self.log.warn("{s}", .{message});
                return .{ .status = .disabled, .message = message };
            }
        }

        cmd.run(ctx) catch |err| switch (err) {
            error.CommandCanceled => {
                const message = ctx.messageOr(MSG_CANCELED);
                if (!cmd.silent) self.log.warn("{s}", .{message});
                return .{ .status = .canceled, .message = message };
            },
            error.CommandUnavailable, error.ResourceUnavailable => {
                const message = ctx.messageOr(MSG_UNAVAILABLE);
                if (!cmd.silent) self.log.warn("{s}", .{message});
                return .{ .status = .unavailable, .message = message };
            },
            error.GuiUnavailable => {
                // A dialog nobody can answer: a headless session, or a CLI
                // request without `--interactive`. Not a fault of the
                // command; the CLI reports it as `interactive_only`.
                const message = ctx.messageOr("this command needs the GUI");
                if (!cmd.silent) self.log.warn("{s}", .{message});
                return .{ .status = .unavailable, .message = message, .error_name = "GuiUnavailable" };
            },
            error.CommandError => {
                const message = ctx.messageOr("command error");
                self.log.err("problem running {s}:", .{ctx.invocation});
                self.log.err("{s}", .{message});
                return .{ .status = .command_error, .message = message };
            },
            else => {
                self.log.err("problem running {s}:", .{ctx.invocation});
                self.log.err("{s}", .{@errorName(err)});
                return .{ .status = .failed, .message = @errorName(err), .error_name = @errorName(err) };
            },
        };

        const result = if (ctx.result) |r| r.finish() catch null else null;
        return .{ .status = .ok, .result = result };
    }

    /// Parses `cmdline` now (reporting errors through the log) and runs every
    /// command later on the dispatching thread — the counterpart of
    /// `for cmd in parse_cmdline(...): self.run(cmd)` with
    /// `asyncio.ensure_future`.
    pub fn runCmdline(self: *CommandApi, cmdline: []const u8) void {
        const invocations = self.parseCmdlineLogged(cmdline);
        if (invocations.len == 0) {
            self.freeInvocations(invocations);
            return;
        }
        self.api.dispatcher.call(self.gpa, runInvocationsDeferred, .{ self, invocations }) catch {
            self.log.err("cannot schedule {s}: out of memory", .{cmdline});
            self.freeInvocations(invocations);
        };
    }

    fn runInvocationsDeferred(self: *CommandApi, invocations: []Invocation) void {
        for (invocations) |*invocation| {
            _ = self.runInvocation(invocation);
        }
        self.freeInvocations(invocations);
    }

    /// Parses and runs `cmdline` immediately. Returns whether every command
    /// ran without problems; parse errors are returned to the caller.
    pub fn runCmdlineSync(self: *CommandApi, cmdline: []const u8) ParseError!bool {
        const invocations = try self.parseCmdline(cmdline);
        defer self.freeInvocations(invocations);

        var succeeded = true;
        for (invocations) |*invocation| {
            if (!self.runInvocation(invocation)) succeeded = false;
        }
        return succeeded;
    }

    // ---------------------------------------------------------------- messages

    fn clearMessage(self: *CommandApi) void {
        if (self.message.len > 0) self.gpa.free(self.message);
        self.message = &.{};
    }

    fn setMessageFmt(self: *CommandApi, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        self.clearMessage();
        self.message = try std.fmt.allocPrint(self.gpa, fmt, args);
    }

    fn setMessageOwned(self: *CommandApi, text: []u8) void {
        self.clearMessage();
        self.message = text;
    }

    /// `"{prog}: error: {message}\n"` followed by the help text, like
    /// `CommandArgumentParser.error`.
    fn badInvocationText(
        self: *CommandApi,
        cmd: *const Command,
        inner: []const u8,
    ) Allocator.Error![]u8 {
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        aw.writer.print("{s}: error: {s}\n", .{ primaryName(cmd), inner }) catch
            return error.OutOfMemory;
        const text = try helpText(self.gpa, cmd);
        defer self.gpa.free(text);
        aw.writer.print("{s}", .{text}) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }
};

// ---------------------------------------------------------------- argparse

/// Result of parsing one command's arguments: either the parsed namespace or
/// the inner error message (without the `prog: error:` prefix and help).
const ParseOutcome = union(enum) {
    ok: ParsedArgs,
    bad: []const u8,
};

/// Number of values an action consumes.
const Nargs = enum { one, optional, zero };

fn nargsOf(arg: *const ArgSpec) Nargs {
    if (arg.flags.len > 0) {
        return switch (arg.action) {
            .store => .one,
            else => .zero,
        };
    }
    return if (arg.optional_positional) .optional else .one;
}

fn isEnabledPositional(arg: *const ArgSpec) bool {
    return arg.flags.len == 0 and !arg.optional_positional;
}

fn primaryName(cmd: *const Command) []const u8 {
    return if (cmd.names.len > 0) cmd.names[0] else "";
}

fn commandLessThan(_: void, lhs: *const Command, rhs: *const Command) bool {
    return std.mem.lessThan(u8, primaryName(lhs), primaryName(rhs));
}

/// The tokens joined with spaces, quoting the ones `splitInvocation` would
/// otherwise split or strip (whitespace, `;`, quotes, empty tokens), so the
/// echo of a CLI invocation can be pasted into the console.
fn joinQuoted(gpa: Allocator, tokens: []const []const u8) Allocator.Error![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    for (tokens, 0..) |token, i| {
        if (i > 0) aw.writer.writeByte(' ') catch return error.OutOfMemory;
        const needs_quotes = token.len == 0 or
            std.mem.findAny(u8, token, " \t;'\"") != null;
        if (!needs_quotes) {
            aw.writer.writeAll(token) catch return error.OutOfMemory;
            continue;
        }
        // A quote character opens a literal run up to the same character, so
        // a token that contains single quotes is wrapped in double ones.
        const quote: u8 = if (std.mem.findScalar(u8, token, '\'') != null) '"' else '\'';
        aw.writer.print("{c}{s}{c}", .{ quote, token, quote }) catch return error.OutOfMemory;
    }
    return aw.toOwnedSlice();
}

/// Display name of an action, as used by argparse error messages
/// (`_get_action_name`).
fn actionNameAlloc(gpa: Allocator, arg: *const ArgSpec) Allocator.Error![]u8 {
    if (arg.flags.len > 0) return std.mem.join(gpa, "/", arg.flags);
    if (arg.metavar) |metavar| return gpa.dupe(u8, metavar);
    return gpa.dupe(u8, arg.dest);
}

/// Default metavar: `DEST.upper()` for options, `dest` for positionals, or
/// `{a,b,c}` when the argument has choices (`_metavar_formatter`).
fn metavarAlloc(arena: Allocator, arg: *const ArgSpec) Allocator.Error![]u8 {
    if (arg.metavar) |metavar| return arena.dupe(u8, metavar);
    if (arg.choices.len > 0) {
        const joined = try std.mem.join(arena, ",", arg.choices);
        defer arena.free(joined);
        return std.fmt.allocPrint(arena, "{{{s}}}", .{joined});
    }
    if (arg.flags.len > 0) {
        const upper = try arena.dupe(u8, arg.dest);
        for (upper) |*char| char.* = std.ascii.toUpper(char.*);
        return upper;
    }
    return arena.dupe(u8, arg.dest);
}

/// `HelpFormatter._format_args`: how the value(s) of an action are spelled.
fn formatArgsAlloc(arena: Allocator, arg: *const ArgSpec) Allocator.Error![]u8 {
    const metavar = try metavarAlloc(arena, arg);
    return switch (nargsOf(arg)) {
        .one => metavar,
        .optional => std.fmt.allocPrint(arena, "[{s}]", .{metavar}),
        .zero => arena.dupe(u8, ""),
    };
}

/// `HelpFormatter._format_action_invocation`.
fn invocationAlloc(arena: Allocator, arg: *const ArgSpec) Allocator.Error![]u8 {
    if (arg.flags.len == 0) return metavarAlloc(arena, arg);
    const flags = try std.mem.join(arena, ", ", arg.flags);
    if (nargsOf(arg) == .zero) return flags;
    const value = try formatArgsAlloc(arena, arg);
    return std.fmt.allocPrint(arena, "{s} {s}", .{ flags, value });
}

/// The parser state for one invocation.
const Parser = struct {
    gpa: Allocator,
    arena: Allocator,
    cmd: *const Command,
    tokens: []const []const u8,
    args: ParsedArgs,
    seen: []bool,
    seen_non_default: []bool,
    /// Indexes into `cmd.args` of the positional actions, in declaration order.
    positionals: []const usize = &.{},
    extras: std.ArrayListUnmanaged([]const u8) = .empty,
    /// `O` for an option, `A` for an argument and `-` for `--`.
    pattern: []const u8 = &.{},
    /// Inner error message (already formatted, arena memory).
    err_message: []const u8 = "",
    taken: bool = false,

    fn init(
        gpa: Allocator,
        arena: Allocator,
        cmd: *const Command,
        tokens: []const []const u8,
    ) Allocator.Error!Parser {
        var self: Parser = .{
            .gpa = gpa,
            .arena = arena,
            .cmd = cmd,
            .tokens = tokens,
            .args = .{ .gpa = gpa },
            .seen = try arena.alloc(bool, cmd.args.len),
            .seen_non_default = try arena.alloc(bool, cmd.args.len),
        };
        @memset(self.seen, false);
        @memset(self.seen_non_default, false);

        var positionals: std.ArrayListUnmanaged(usize) = .empty;
        for (cmd.args, 0..) |arg, i| {
            if (arg.flags.len == 0) try positionals.append(arena, i);
        }
        self.positionals = positionals.items;

        errdefer self.args.deinit();
        try self.initDefaults();
        return self;
    }

    fn deinit(self: *Parser) void {
        if (!self.taken) self.args.deinit();
        self.extras.deinit(self.gpa);
    }

    fn initDefaults(self: *Parser) Allocator.Error!void {
        for (self.cmd.args) |arg| {
            const value: Value = switch (arg.action) {
                .store, .store_const => if (arg.default) |default|
                    .{ .string = try self.gpa.dupe(u8, default) }
                else
                    .none,
                .store_true => if (arg.default) |default|
                    .{ .string = try self.gpa.dupe(u8, default) }
                else
                    .{ .boolean = false },
                .store_false => if (arg.default) |default|
                    .{ .string = try self.gpa.dupe(u8, default) }
                else
                    .{ .boolean = true },
            };
            try self.args.setDefault(arg.dest, value);
        }
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) ParseError {
        self.err_message = std.fmt.allocPrint(self.arena, fmt, args) catch return error.OutOfMemory;
        return error.BadInvocation;
    }

    fn failAction(self: *Parser, action: ?usize, comptime fmt: []const u8, args: anytype) ParseError {
        const message = std.fmt.allocPrint(self.arena, fmt, args) catch return error.OutOfMemory;
        if (action) |index| {
            const name = actionNameAlloc(self.arena, &self.cmd.args[index]) catch return error.OutOfMemory;
            return self.fail("argument {s}: {s}", .{ name, message });
        }
        return self.fail("{s}", .{message});
    }

    fn specAt(self: *Parser, index: usize) *const ArgSpec {
        return &self.cmd.args[index];
    }

    fn parse(self: *Parser) ParseError!void {
        const count = self.tokens.len;

        const pattern = try self.arena.alloc(u8, count);
        self.pattern = pattern;
        const matches = try self.arena.alloc(?OptMatch, count);
        @memset(matches, null);

        var index: usize = 0;
        while (index < count) : (index += 1) {
            const token = self.tokens[index];
            if (std.mem.eql(u8, token, "--")) {
                pattern[index] = '-';
                index += 1;
                while (index < count) : (index += 1) pattern[index] = 'A';
                break;
            }
            switch (try self.parseOptional(token)) {
                .positional => pattern[index] = 'A',
                .option => |match| {
                    pattern[index] = 'O';
                    matches[index] = match;
                },
                .unknown => {
                    pattern[index] = 'O';
                    matches[index] = .{ .none = true };
                },
            }
        }

        var next_positional: usize = 0;
        var start_index: usize = 0;

        var max_option_index: ?usize = null;
        var i: usize = count;
        while (i > 0) {
            i -= 1;
            if (pattern[i] == 'O') {
                max_option_index = i;
                break;
            }
        }

        while (max_option_index) |max| {
            if (start_index > max) break;

            var next_option = start_index;
            while (next_option <= max and pattern[next_option] != 'O') next_option += 1;

            if (start_index != next_option) {
                const positionals_end = try self.consumePositionals(start_index, &next_positional);
                if (positionals_end > start_index) {
                    start_index = positionals_end;
                    continue;
                }
                start_index = positionals_end;
            }

            if (pattern[start_index] != 'O') {
                while (start_index < next_option) : (start_index += 1) {
                    try self.extras.append(self.gpa, self.tokens[start_index]);
                }
            }

            start_index = try self.consumeOptional(start_index, matches[start_index].?, pattern);
        }

        var stop_index = try self.consumePositionals(start_index, &next_positional);
        while (stop_index < count) : (stop_index += 1) {
            try self.extras.append(self.gpa, self.tokens[stop_index]);
        }

        try self.checkRequirements();
    }

    // -------------------------------------------------- optional recognition

    fn parseOptional(self: *Parser, token: []const u8) ParseError!OptLookup {
        if (token.len == 0) return .positional;
        if (token[0] != '-') return .positional;

        if (self.findOption(token)) |match| return .{ .option = match };
        if (token.len == 1) return .positional;

        if (std.mem.findScalar(u8, token, '=')) |eq| {
            const name = token[0..eq];
            if (self.findOption(name)) |match| {
                return .{ .option = .{
                    .action = match.action,
                    .option_string = name,
                    .sep = "=",
                    .explicit = token[eq + 1 ..],
                } };
            }
        }

        switch (try self.optionTuples(token)) {
            .match => |match| return .{ .option = match },
            // argparse reports the ambiguity only when the option is consumed.
            .ambiguous => |options| return .{ .option = .{ .ambiguous = options } },
            .none => {},
        }

        if (isNegativeNumber(token)) return .positional;
        if (std.mem.findScalar(u8, token, ' ') != null) return .positional;
        return .unknown;
    }

    fn findOption(self: *Parser, name: []const u8) ?OptMatch {
        for (self.cmd.args, 0..) |arg, i| {
            for (arg.flags) |option| {
                if (std.mem.eql(u8, option, name)) {
                    return .{ .action = i, .option_string = option };
                }
            }
        }
        return null;
    }

    /// `ArgumentParser._get_option_tuples`: abbreviation and `-xv` handling.
    fn optionTuples(self: *Parser, token: []const u8) ParseError!OptTuples {
        var options: std.ArrayListUnmanaged([]const u8) = .empty;
        defer options.deinit(self.arena);
        var matches: std.ArrayListUnmanaged(OptMatch) = .empty;
        defer matches.deinit(self.arena);

        if (token.len >= 2 and token[0] == '-' and token[1] == '-') {
            const eq = std.mem.findScalar(u8, token, '=');
            const prefix = if (eq) |index| token[0..index] else token;
            for (self.cmd.args, 0..) |arg, i| {
                for (arg.flags) |option| {
                    if (std.mem.startsWith(u8, option, prefix)) {
                        try options.append(self.arena, option);
                        try matches.append(self.arena, .{
                            .action = i,
                            .option_string = option,
                            .sep = if (eq != null) "=" else null,
                            .explicit = if (eq) |index| token[index + 1 ..] else null,
                        });
                    }
                }
            }
        } else if (token.len >= 2 and token[0] == '-') {
            const eq = std.mem.findScalar(u8, token, '=');
            const prefix = if (eq) |index| token[0..index] else token;
            const short_prefix = token[0..2];
            const short_explicit = token[2..];

            for (self.cmd.args, 0..) |arg, i| {
                for (arg.flags) |option| {
                    if (std.mem.eql(u8, option, short_prefix)) {
                        try options.append(self.arena, option);
                        try matches.append(self.arena, .{
                            .action = i,
                            .option_string = option,
                            .sep = "",
                            .explicit = short_explicit,
                        });
                    } else if (std.mem.startsWith(u8, option, prefix)) {
                        try options.append(self.arena, option);
                        try matches.append(self.arena, .{
                            .action = i,
                            .option_string = option,
                            .sep = if (eq != null) "=" else null,
                            .explicit = if (eq) |index| token[index + 1 ..] else null,
                        });
                    }
                }
            }
        }

        if (matches.items.len == 0) return .none;
        if (matches.items.len == 1) return .{ .match = matches.items[0] };

        // The caller formats the ambiguity message; keep the option strings.
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        for (options.items) |option| try names.append(self.arena, option);
        return .{ .ambiguous = try names.toOwnedSlice(self.arena) };
    }

    // -------------------------------------------------- consumption

    fn matchArgument(self: *Parser, action: usize, pattern: []const u8) ParseError!usize {
        return switch (nargsOf(self.specAt(action))) {
            .zero => 0,
            .optional => if (pattern.len > 0 and pattern[0] == 'A') 1 else 0,
            .one => if (pattern.len > 0 and pattern[0] == 'A')
                1
            else
                self.failAction(action, "expected one argument", .{}),
        };
    }

    fn consumeOptional(
        self: *Parser,
        start_index: usize,
        match: OptMatch,
        pattern: []const u8,
    ) ParseError!usize {
        if (match.none) {
            try self.extras.append(self.gpa, self.tokens[start_index]);
            return start_index + 1;
        }

        if (match.ambiguous.len > 0) {
            const joined = try std.mem.join(self.arena, ", ", match.ambiguous);
            return self.fail("ambiguous option: {s} could match {s}", .{
                self.tokens[start_index],
                joined,
            });
        }

        var option_string = match.option_string;
        var explicit: ?[]const u8 = match.explicit;
        var sep = match.sep;
        var action = match.action;

        var taken: std.ArrayListUnmanaged(OptMatch) = .empty;
        defer taken.deinit(self.arena);
        var stop: usize = start_index + 1;

        while (true) {
            if (explicit) |explicit_arg| {
                const arg_count = try self.matchArgument(action, "A");
                if (arg_count == 0 and option_string.len > 1 and option_string[1] != '-' and explicit_arg.len > 0) {
                    if ((sep != null and sep.?.len > 0) or explicit_arg[0] == '-') {
                        return self.failAction(
                            action,
                            "ignored explicit argument '{s}'",
                            .{explicit_arg},
                        );
                    }
                    try taken.append(self.arena, .{
                        .action = action,
                        .option_string = option_string,
                    });

                    const char = option_string[0];
                    const next_option = try std.fmt.allocPrint(self.arena, "{c}{c}", .{
                        char,
                        explicit_arg[0],
                    });
                    if (self.findOption(next_option)) |next| {
                        action = next.action;
                        option_string = next.option_string;
                        var remainder = explicit_arg[1..];
                        if (remainder.len == 0) {
                            explicit = null;
                            sep = null;
                        } else if (remainder[0] == '=') {
                            sep = "=";
                            remainder = remainder[1..];
                            explicit = remainder;
                        } else {
                            sep = "";
                            explicit = remainder;
                        }
                    } else {
                        const extra = try std.fmt.allocPrint(self.arena, "{c}{s}", .{
                            char,
                            explicit_arg,
                        });
                        try self.extras.append(self.gpa, extra);
                        stop = start_index + 1;
                        break;
                    }
                } else if (arg_count == 1) {
                    stop = start_index + 1;
                    try taken.append(self.arena, .{
                        .action = action,
                        .option_string = option_string,
                        .explicit = explicit_arg,
                    });
                    break;
                } else {
                    return self.failAction(
                        action,
                        "ignored explicit argument '{s}'",
                        .{explicit_arg},
                    );
                }
            } else {
                const start = start_index + 1;
                const arg_count = try self.matchArgument(action, pattern[start..]);
                stop = start + arg_count;
                try taken.append(self.arena, .{
                    .action = action,
                    .option_string = option_string,
                    .tokens = self.tokens[start..stop],
                });
                break;
            }
        }

        for (taken.items) |item| {
            if (item.tokens.len == 0 and item.explicit == null) {
                try self.takeAction(item.action, &.{});
            } else if (item.explicit) |explicit_arg| {
                const values = try self.arena.alloc([]const u8, 1);
                values[0] = explicit_arg;
                try self.takeAction(item.action, values);
            } else {
                try self.takeAction(item.action, item.tokens);
            }
        }
        return stop;
    }

    fn consumePositionals(self: *Parser, start_index: usize, next_positional: *usize) ParseError!usize {
        const base = next_positional.*;
        const pattern = self.patternSlice(start_index);

        const counts = try self.matchPartial(base, self.positionals[base..], pattern);
        var cursor = start_index;
        for (counts, 0..) |count, k| {
            const action_index = self.positionals[base + k];
            const tokens = self.tokens[cursor .. cursor + count];
            cursor += count;

            var values = tokens;
            if (tokens.len > 0 and std.mem.findScalar(u8, pattern[0 .. cursor - start_index], '-') != null) {
                // Strip the first `--` from the positional values.
                var out = try self.arena.alloc([]const u8, tokens.len);
                var written: usize = 0;
                var skipped = false;
                for (tokens) |token| {
                    if (!skipped and std.mem.eql(u8, token, "--")) {
                        skipped = true;
                        continue;
                    }
                    out[written] = token;
                    written += 1;
                }
                values = out[0..written];
            }
            try self.takeAction(action_index, values);
        }
        next_positional.* += counts.len;
        return cursor;
    }

    fn patternSlice(self: *Parser, start_index: usize) []const u8 {
        return self.pattern[start_index..];
    }

    /// `_match_arguments_partial`: try to match as many positionals as
    /// possible, then drop trailing empty matches when an option follows.
    fn matchPartial(
        self: *Parser,
        first_action: usize,
        actions: []const usize,
        pattern: []const u8,
    ) ParseError![]usize {
        _ = first_action;
        var count = actions.len;
        while (count > 0) : (count -= 1) {
            var out = try self.arena.alloc(usize, count);
            if (self.matchSeq(actions[0..count], pattern, 0, 0, out)) {
                // `if match.end() < len(pattern) and pattern[match.end()] == 'O'`
                const end = endOfMatch(out);
                if (end < pattern.len and pattern[end] == 'O') {
                    var len = out.len;
                    while (len > 0 and out[len - 1] == 0) len -= 1;
                    return out[0..len];
                }
                return out;
            }
        }
        return &.{};
    }

    fn endOfMatch(counts: []const usize) usize {
        var total: usize = 0;
        for (counts) |count| total += count;
        return total;
    }

    fn matchSeq(
        self: *Parser,
        actions: []const usize,
        pattern: []const u8,
        position: usize,
        cursor: usize,
        out: []usize,
    ) bool {
        if (actions.len == 0) return position <= pattern.len;

        const arg = self.specAt(actions[0]);
        var leading_dashes: usize = 0;
        while (position + leading_dashes < pattern.len and
            pattern[position + leading_dashes] == '-') : (leading_dashes += 1)
        {}

        // Greedy order, like a backtracking regex.
        var dashes = leading_dashes;
        while (true) {
            const after_leading = position + dashes;
            switch (nargsOf(arg)) {
                .zero => {
                    out[cursor] = dashes;
                    if (self.matchSeq(actions[1..], pattern, after_leading, cursor + 1, out)) return true;
                },
                .one => {
                    if (after_leading < pattern.len and pattern[after_leading] == 'A') {
                        var trailing: usize = 0;
                        const after_arg = after_leading + 1;
                        while (after_arg + trailing < pattern.len and
                            pattern[after_arg + trailing] == '-') : (trailing += 1)
                        {}
                        var extra = trailing;
                        while (true) {
                            out[cursor] = dashes + 1 + extra;
                            if (self.matchSeq(
                                actions[1..],
                                pattern,
                                after_arg + extra,
                                cursor + 1,
                                out,
                            )) return true;
                            if (extra == 0) break;
                            extra -= 1;
                        }
                    }
                },
                .optional => {
                    // Variant 1: the optional value is present.
                    if (after_leading < pattern.len and pattern[after_leading] == 'A') {
                        var trailing: usize = 0;
                        const after_arg = after_leading + 1;
                        while (after_arg + trailing < pattern.len and
                            pattern[after_arg + trailing] == '-') : (trailing += 1)
                        {}
                        var extra = trailing;
                        while (true) {
                            out[cursor] = dashes + 1 + extra;
                            if (self.matchSeq(
                                actions[1..],
                                pattern,
                                after_arg + extra,
                                cursor + 1,
                                out,
                            )) return true;
                            if (extra == 0) break;
                            extra -= 1;
                        }
                    }
                    // Variant 2: no value.
                    out[cursor] = dashes;
                    if (self.matchSeq(actions[1..], pattern, after_leading, cursor + 1, out)) return true;
                },
            }
            if (dashes == 0) break;
            dashes -= 1;
        }
        return false;
    }

    fn checkRequirements(self: *Parser) ParseError!void {
        var required: std.ArrayListUnmanaged([]const u8) = .empty;
        defer required.deinit(self.arena);

        for (self.cmd.args, 0..) |arg, i| {
            if (self.seen[i]) continue;
            const is_required = if (arg.flags.len > 0) arg.required else isEnabledPositional(&arg);
            if (is_required) {
                try required.append(self.arena, try actionNameAlloc(self.arena, &arg));
            }
        }
        if (required.items.len > 0) {
            const joined = try std.mem.join(self.arena, ", ", required.items);
            return self.fail("the following arguments are required: {s}", .{joined});
        }

        for (self.cmd.groups, 0..) |group, group_index| {
            if (!group.required) continue;
            var satisfied = false;
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            defer names.deinit(self.arena);
            for (self.cmd.args, 0..) |arg, action_index| {
                const in_group = if (arg.group) |g| @as(usize, g) == group_index else false;
                if (!in_group) continue;
                try names.append(self.arena, try actionNameAlloc(self.arena, &arg));
                if (self.seen_non_default[action_index]) satisfied = true;
            }
            if (names.items.len == 0) continue;
            if (!satisfied) {
                const joined = try std.mem.join(self.arena, " ", names.items);
                return self.fail("one of the arguments {s} is required", .{joined});
            }
        }

        if (self.extras.items.len > 0) {
            const joined = try std.mem.join(self.arena, " ", self.extras.items);
            return self.fail("unrecognized arguments: {s}", .{joined});
        }
    }

    fn takeAction(self: *Parser, action: usize, values: []const []const u8) ParseError!void {
        self.seen[action] = true;

        const arg = self.specAt(action);
        const value = try self.actionValue(action, values);
        errdefer if (value) |parsed| switch (parsed) {
            .string => |text| self.gpa.free(text),
            else => {},
        };

        if (arg.flags.len > 0 or values.len > 0) {
            self.seen_non_default[action] = true;
            if (arg.group) |group_index| {
                if (@as(usize, group_index) < self.cmd.groups.len) {
                    for (self.cmd.args, 0..) |other, other_index| {
                        if (other_index == action) continue;
                        const other_group = if (other.group) |g| g else continue;
                        if (other_group != group_index) continue;
                        if (!self.seen_non_default[other_index]) continue;
                        const conflict_name = try actionNameAlloc(self.arena, &other);
                        return self.failAction(
                            action,
                            "not allowed with argument {s}",
                            .{conflict_name},
                        );
                    }
                }
            }
        }

        if (value) |parsed| try self.args.set(arg.dest, parsed);
    }

    fn actionValue(self: *Parser, action: usize, values: []const []const u8) ParseError!?Value {
        const arg = self.specAt(action);
        switch (arg.action) {
            .store_true => return .{ .boolean = true },
            .store_false => return .{ .boolean = false },
            .store_const => return .{ .string = try self.gpa.dupe(u8, arg.const_value) },
            .store => {},
        }

        if (values.len == 0) {
            // An absent optional positional keeps its default.
            return null;
        }

        const value = values[0];
        if (arg.choices.len > 0) {
            var valid = false;
            for (arg.choices) |choice| {
                if (std.mem.eql(u8, choice, value)) {
                    valid = true;
                    break;
                }
            }
            if (!valid) {
                const joined = try std.mem.join(self.arena, ", ", arg.choices);
                return self.failAction(
                    action,
                    "invalid choice: '{s}' (choose from {s})",
                    .{ value, joined },
                );
            }
        }
        return .{ .string = try self.gpa.dupe(u8, value) };
    }
};

const OptMatch = struct {
    /// Set for option-like tokens that match no declared option; argparse
    /// keeps them as extra arguments (`(None, arg_string, None, None)`).
    none: bool = false,
    /// Matching option strings when the token is ambiguous
    /// (`ambiguous option: ... could match ...`); reported on consumption.
    ambiguous: []const []const u8 = &.{},
    action: usize = 0,
    option_string: []const u8 = "",
    sep: ?[]const u8 = null,
    explicit: ?[]const u8 = null,
    tokens: []const []const u8 = &.{},
};

const OptLookup = union(enum) {
    positional,
    unknown,
    option: OptMatch,
};

const OptTuples = union(enum) {
    none,
    match: OptMatch,
    ambiguous: []const []const u8,
};

/// `--`-prefixed matching for negative numbers (`_negative_number_matcher`).
fn isNegativeNumber(token: []const u8) bool {
    if (token.len < 2 or token[0] != '-') return false;
    var index: usize = 1;
    var digits: usize = 0;
    while (index < token.len and std.ascii.isDigit(token[index])) : (index += 1) digits += 1;
    if (index == token.len) return digits > 0;
    if (token[index] != '.') return false;
    index += 1;
    var fraction: usize = 0;
    while (index < token.len and std.ascii.isDigit(token[index])) : (index += 1) fraction += 1;
    return index == token.len and digits + fraction > 0;
}

/// Parses one command's arguments (port of `parser.parse_args()` including
/// `CommandArgumentParser.error`).
fn parseCommandArgs(
    gpa: Allocator,
    arena: Allocator,
    cmd: *const Command,
    tokens: []const []const u8,
) Allocator.Error!ParseOutcome {
    var parser = try Parser.init(gpa, arena, cmd, tokens);
    defer parser.deinit();

    parser.parse() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CommandNotFound => unreachable,
        error.BadInvocation => {
            const message = if (parser.err_message.len > 0)
                parser.err_message
            else
                "invalid invocation";
            return .{ .bad = message };
        },
    };

    parser.taken = true;
    return .{ .ok = parser.args };
}

// ---------------------------------------------------------------- text output

/// Wrapped text lines (`textwrap.wrap` for whitespace-separated words).
const Lines = struct {
    gpa: Allocator,
    items: [][]u8 = &.{},

    fn deinit(self: *Lines) void {
        for (self.items) |line| self.gpa.free(line);
        if (self.items.len > 0) self.gpa.free(self.items);
        self.items = &.{};
    }
};

fn wrapText(gpa: Allocator, text: []const u8, width: usize) Allocator.Error!Lines {
    var lines: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (lines.items) |line| gpa.free(line);
        lines.deinit(gpa);
    }

    var current: std.ArrayListUnmanaged(u8) = .empty;
    defer current.deinit(gpa);

    // `textwrap` splits on whitespace runs ([`std.mem.tokenizeAny`]).
    const effective_width = @max(width, 1);
    var words = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    while (words.next()) |word| {
        if (current.items.len == 0) {
            if (word.len <= effective_width) {
                try current.appendSlice(gpa, word);
                continue;
            }
            // Break a word longer than the whole line, like textwrap.
            var rest = word;
            while (rest.len > effective_width) {
                try lines.append(gpa, try gpa.dupe(u8, rest[0..effective_width]));
                rest = rest[effective_width..];
            }
            try current.appendSlice(gpa, rest);
            continue;
        }

        if (current.items.len + 1 + word.len <= effective_width) {
            try current.append(gpa, ' ');
            try current.appendSlice(gpa, word);
            continue;
        }

        try lines.append(gpa, try gpa.dupe(u8, current.items));
        current.clearRetainingCapacity();

        if (word.len <= effective_width) {
            try current.appendSlice(gpa, word);
        } else {
            var rest = word;
            while (rest.len > effective_width) {
                try lines.append(gpa, try gpa.dupe(u8, rest[0..effective_width]));
                rest = rest[effective_width..];
            }
            try current.appendSlice(gpa, rest);
        }
    }

    if (current.items.len > 0) {
        try lines.append(gpa, try gpa.dupe(u8, current.items));
    }

    return .{ .gpa = gpa, .items = try lines.toOwnedSlice(gpa) };
}

/// Layout constants of CPython's `HelpFormatter` for an 80 column terminal.
const HELP_WIDTH: usize = 78;
const HELP_INDENT: usize = 2;
const MAX_HELP_POSITION: usize = 24;

const GroupRange = struct { start: usize, end: usize };

/// Contiguous runs of actions belonging to each mutually exclusive group, in
/// the order given by `order` (argparse requires the members to be adjacent,
/// otherwise the group is skipped).
fn findGroupRanges(
    arena: Allocator,
    cmd: *const Command,
    order: []const usize,
) Allocator.Error![]?GroupRange {
    const ranges = try arena.alloc(?GroupRange, cmd.groups.len);
    @memset(ranges, null);

    for (cmd.groups, 0..) |_, group_index| {
        const wanted: u8 = @intCast(group_index);
        var members: std.ArrayListUnmanaged(usize) = .empty;
        defer members.deinit(arena);
        for (order, 0..) |action_index, position| {
            if (cmd.args[action_index].group) |g| {
                if (g == wanted) try members.append(arena, position);
            }
        }
        if (members.items.len == 0) continue;

        const start = members.items[0];
        var contiguous = true;
        for (members.items, 0..) |position, k| {
            if (position != start + k) {
                contiguous = false;
                break;
            }
        }
        if (!contiguous) continue;
        ranges[group_index] = .{ .start = start, .end = start + members.items.len };
    }
    return ranges;
}

/// One action's usage part (`_get_actions_usage_parts`).
fn usagePartAlloc(arena: Allocator, arg: *const ArgSpec, in_group: bool) Allocator.Error![]u8 {
    if (arg.flags.len == 0) {
        const part = try formatArgsAlloc(arena, arg);
        if (in_group and part.len >= 2 and part[0] == '[' and part[part.len - 1] == ']') {
            return arena.dupe(u8, part[1 .. part.len - 1]);
        }
        return part;
    }

    const option_string = arg.flags[0];
    var part: []const u8 = option_string;
    if (nargsOf(arg) != .zero) {
        const value = try formatArgsAlloc(arena, arg);
        part = try std.fmt.allocPrint(arena, "{s} {s}", .{ option_string, value });
    }
    if (!arg.required and !in_group) {
        return std.fmt.allocPrint(arena, "[{s}]", .{part});
    }
    return arena.dupe(u8, part);
}

/// Builds the `usage: ...` line for `cmd` (argparse `format_usage`), ending
/// with a single newline.
fn usageAlloc(arena: Allocator, cmd: *const Command) Allocator.Error![]u8 {
    const prefix = "usage: ";
    const prog = primaryName(cmd);

    var order: std.ArrayListUnmanaged(usize) = .empty;
    defer order.deinit(arena);
    for (cmd.args, 0..) |arg, i| {
        if (arg.flags.len > 0) try order.append(arena, i);
    }
    const optional_count = order.items.len;
    for (cmd.args, 0..) |arg, i| {
        if (arg.flags.len == 0) try order.append(arena, i);
    }

    const ranges = try findGroupRanges(arena, cmd, order.items);

    const parts = try arena.alloc(?[]const u8, order.items.len);
    for (order.items, 0..) |action_index, position| {
        const arg = &cmd.args[action_index];
        const in_group = if (arg.group) |g| blk: {
            if (@as(usize, g) >= ranges.len) break :blk false;
            const range = ranges[g] orelse break :blk false;
            break :blk position >= range.start and position < range.end;
        } else false;
        parts[position] = try usagePartAlloc(arena, arg, in_group);
    }

    // Merge the groups, latest ranges first like `sorted(inserts, reverse=True)`.
    var group_index = cmd.groups.len;
    while (group_index > 0) {
        group_index -= 1;
        const range = ranges[group_index] orelse continue;
        var group_parts: std.ArrayListUnmanaged([]const u8) = .empty;
        defer group_parts.deinit(arena);
        var first_position: ?usize = null;
        for (range.start..range.end) |position| {
            const part = parts[position] orelse continue;
            if (first_position == null) first_position = position;
            try group_parts.append(arena, part);
        }
        if (group_parts.items.len == 0) continue;

        const required = cmd.groups[group_index].required;
        const open: []const u8 = if (required) (if (group_parts.items.len > 1) "(" else "") else "[";
        const close: []const u8 = if (required) (if (group_parts.items.len > 1) ")" else "") else "]";
        const joined = try std.mem.join(arena, " | ", group_parts.items);
        const merged = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ open, joined, close });

        parts[first_position.?] = merged;
        for (range.start..range.end) |position| {
            if (position != first_position.?) parts[position] = null;
        }
    }

    // `pos_start`: number of surviving optional parts.
    var positions: std.ArrayListUnmanaged([]const u8) = .empty;
    defer positions.deinit(arena);
    var positional_start: usize = 0;
    for (parts, 0..) |maybe_part, position| {
        if (position == optional_count) positional_start = positions.items.len;
        const part = maybe_part orelse continue;
        try positions.append(arena, part);
    }
    if (optional_count >= parts.len) positional_start = positions.items.len;

    const prog_and_parts = if (positions.items.len > 0)
        try std.fmt.allocPrint(arena, "{s} {s}", .{ prog, try std.mem.join(arena, " ", positions.items) })
    else
        try arena.dupe(u8, prog);

    if (prefix.len + prog_and_parts.len <= HELP_WIDTH) {
        return std.fmt.allocPrint(arena, "{s}{s}\n", .{ prefix, prog_and_parts });
    }

    const optional_parts = positions.items[0..positional_start];
    const positional_parts = positions.items[positional_start..];

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(arena);

    if (prefix.len + prog.len <= (HELP_WIDTH * 3) / 4) {
        const indent = try arena.alloc(u8, prefix.len + prog.len + 1);
        @memset(indent, ' ');
        if (optional_parts.len > 0) {
            var first: std.ArrayListUnmanaged([]const u8) = .empty;
            defer first.deinit(arena);
            try first.append(arena, prog);
            try first.appendSlice(arena, optional_parts);
            try appendLines(arena, &lines, first.items, indent, prefix);
            try appendLines(arena, &lines, positional_parts, indent, null);
        } else if (positional_parts.len > 0) {
            var first: std.ArrayListUnmanaged([]const u8) = .empty;
            defer first.deinit(arena);
            try first.append(arena, prog);
            try first.appendSlice(arena, positional_parts);
            try appendLines(arena, &lines, first.items, indent, prefix);
        } else {
            try lines.append(arena, prog);
        }
    } else {
        const indent = try arena.alloc(u8, prefix.len);
        @memset(indent, ' ');
        var all: std.ArrayListUnmanaged([]const u8) = .empty;
        defer all.deinit(arena);
        try all.appendSlice(arena, optional_parts);
        try all.appendSlice(arena, positional_parts);
        try appendLines(arena, &lines, all.items, indent, null);
        if (lines.items.len > 1) {
            lines.clearRetainingCapacity();
            try appendLines(arena, &lines, optional_parts, indent, null);
            try appendLines(arena, &lines, positional_parts, indent, null);
        }
        try lines.insert(arena, 0, prog);
    }

    const body = try std.mem.join(arena, "\n", lines.items);
    return std.fmt.allocPrint(arena, "{s}{s}\n", .{ prefix, body });
}

/// `get_lines` from `HelpFormatter._format_usage`.
fn appendLines(
    arena: Allocator,
    lines: *std.ArrayListUnmanaged([]const u8),
    parts: []const []const u8,
    indent: []const u8,
    prefix: ?[]const u8,
) Allocator.Error!void {
    var line: std.ArrayListUnmanaged([]const u8) = .empty;
    defer line.deinit(arena);

    var line_len: usize = if (prefix) |p| p.len - 1 else indent.len - 1;
    const first_index = lines.items.len;

    for (parts) |part| {
        if (line_len + 1 + part.len > HELP_WIDTH and line.items.len > 0) {
            try lines.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{
                indent,
                try std.mem.join(arena, " ", line.items),
            }));
            line.clearRetainingCapacity();
            line_len = indent.len - 1;
        }
        try line.append(arena, part);
        line_len += part.len + 1;
    }
    if (line.items.len > 0) {
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{
            indent,
            try std.mem.join(arena, " ", line.items),
        }));
    }
    if (prefix != null and lines.items.len > first_index) {
        lines.items[first_index] = lines.items[first_index][indent.len..];
    }
}

/// Appends one help row (`HelpFormatter._format_action`).
fn appendRow(
    gpa: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    header: []const u8,
    help_text: []const u8,
    help_position: usize,
    action_width: isize,
    help_width: usize,
) Allocator.Error!void {
    try out.appendNTimes(gpa, ' ', HELP_INDENT);

    if (help_text.len == 0) {
        try out.appendSlice(gpa, header);
        try out.append(gpa, '\n');
        return;
    }

    var indent_first: usize = 0;
    if (@as(isize, @intCast(header.len)) <= action_width) {
        try out.appendSlice(gpa, header);
        try out.appendNTimes(gpa, ' ', @intCast(action_width -
            @as(isize, @intCast(header.len)) + 2));
    } else {
        try out.appendSlice(gpa, header);
        try out.append(gpa, '\n');
        indent_first = help_position;
    }

    var lines = try wrapText(gpa, help_text, help_width);
    defer lines.deinit();

    if (lines.items.len == 0) {
        if (indent_first == 0) try out.append(gpa, '\n');
        return;
    }

    try out.appendNTimes(gpa, ' ', indent_first);
    try out.appendSlice(gpa, lines.items[0]);
    try out.append(gpa, '\n');
    for (lines.items[1..]) |line| {
        try out.appendNTimes(gpa, ' ', help_position);
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
}

/// argparse `format_help` for `cmd`: usage, description, positional arguments
/// and options, with the exact CPython layout.
fn helpText(gpa: Allocator, cmd: *const Command) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);

    try out.appendSlice(gpa, try usageAlloc(arena, cmd));
    try out.append(gpa, '\n');

    if (cmd.help_text.len > 0) {
        var description = try wrapText(gpa, cmd.help_text, HELP_WIDTH);
        defer description.deinit();
        for (description.items, 0..) |line, i| {
            if (i > 0) try out.append(gpa, '\n');
            try out.appendSlice(gpa, line);
        }
        try out.appendSlice(gpa, "\n\n");
    }

    var optionals: usize = 0;
    for (cmd.args) |arg| {
        if (arg.flags.len > 0) optionals += 1;
    }
    const positional_count = cmd.args.len - optionals;

    var header_lengths: usize = 0;
    for (cmd.args) |arg| {
        const header = try invocationAlloc(arena, &arg);
        header_lengths = @max(header_lengths, header.len + HELP_INDENT);
    }
    const help_position: usize = @min(header_lengths + 2, MAX_HELP_POSITION);
    // Signed: with no actions the Python width may go negative.
    const action_width: isize = @as(isize, @intCast(help_position)) -
        @as(isize, HELP_INDENT) - 2;
    const help_width: usize = @max(HELP_WIDTH -| help_position, 11);

    if (positional_count > 0) {
        try out.append(gpa, '\n');
        try out.appendSlice(gpa, "positional arguments:\n");
        for (cmd.args) |arg| {
            if (arg.flags.len > 0) continue;
            try appendRow(
                gpa,
                &out,
                try invocationAlloc(arena, &arg),
                arg.help,
                help_position,
                action_width,
                help_width,
            );
        }
        try out.append(gpa, '\n');
    }

    if (optionals > 0) {
        try out.append(gpa, '\n');
        try out.appendSlice(gpa, "options:\n");
        for (cmd.args) |arg| {
            if (arg.flags.len == 0) continue;
            try appendRow(
                gpa,
                &out,
                try invocationAlloc(arena, &arg),
                arg.help,
                help_position,
                action_width,
                help_width,
            );
        }
        try out.append(gpa, '\n');
    }

    // `_long_break_matcher.sub('\n\n', ...)` then `.strip('\n') + '\n'`.
    var result: std.ArrayListUnmanaged(u8) = .empty;
    defer result.deinit(gpa);
    var run: usize = 0;
    for (out.items) |char| {
        if (char == '\n') {
            run += 1;
            continue;
        }
        if (run > 0) {
            try result.appendNTimes(gpa, '\n', @min(run, 2));
            run = 0;
        }
        try result.append(gpa, char);
    }
    if (run > 0) try result.appendNTimes(gpa, '\n', @min(run, 2));

    var begin: usize = 0;
    while (begin < result.items.len and result.items[begin] == '\n') begin += 1;
    var end = result.items.len;
    while (end > begin and result.items[end - 1] == '\n') end -= 1;

    var trimmed = try gpa.dupe(u8, result.items[begin..end]);
    errdefer gpa.free(trimmed);
    const final = try gpa.alloc(u8, trimmed.len + 1);
    @memcpy(final[0..trimmed.len], trimmed);
    final[trimmed.len] = '\n';
    gpa.free(trimmed);
    trimmed = final;
    return trimmed;
}

/// `usage(gpa, cmd)`: argparse `format_usage` text (ends with a newline).
pub fn usage(gpa: Allocator, cmd: *const Command) Allocator.Error![]u8 {
    return usageAllocTop(gpa, cmd);
}

fn usageAllocTop(gpa: Allocator, cmd: *const Command) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const text = try usageAlloc(arena_state.allocator(), cmd);
    return gpa.dupe(u8, text);
}

/// `help(gpa, cmd)`: argparse `format_help` text (ends with a newline).
pub fn help(gpa: Allocator, cmd: *const Command) Allocator.Error![]u8 {
    return helpText(gpa, cmd);
}

const testing = std.testing;
const cfg_mod = @import("cfg");
const log_mod = @import("log.zig");

// ------------------------------------------------------------------ tests

/// Environment for runner tests: a real `Api` on a `QueueDispatcher`.
const Harness = struct {
    cfg: cfg_mod.Config,
    queue: util.QueueDispatcher,
    api: Api,

    fn init(self: *Harness) !void {
        self.cfg = try cfg_mod.Config.init(testing.allocator, testing.io);
        self.queue = .init(testing.allocator, testing.io);
        try self.api.init(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .args = .{},
            .cfg = &self.cfg,
            .dispatcher = self.queue.dispatcher(),
            .cache_dir = null,
        });
    }

    fn deinit(self: *Harness) void {
        self.api.deinit();
        self.queue.deinit();
        self.cfg.deinit();
    }

    fn cmd(self: *Harness) *CommandApi {
        return &self.api.cmd;
    }
};

const LogCollector = struct {
    gpa: Allocator = testing.allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    const Entry = struct { level: log_mod.LogLevel, text: []u8 };

    fn onEntry(self: *LogCollector, entry: log_mod.LogEntry) void {
        const text = self.gpa.dupe(u8, entry.text) catch return;
        self.entries.append(self.gpa, .{ .level = entry.level, .text = text }) catch {
            self.gpa.free(text);
            return;
        };
    }

    fn deinit(self: *LogCollector) void {
        self.clear();
        self.entries.deinit(self.gpa);
    }

    /// Drops the collected lines, freeing their text.
    fn clear(self: *LogCollector) void {
        for (self.entries.items) |entry| self.gpa.free(entry.text);
        self.entries.clearRetainingCapacity();
    }

    fn levelTexts(self: *const LogCollector, gpa: Allocator, level: log_mod.LogLevel) ![][]const u8 {
        var texts: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.entries.items) |entry| {
            if (entry.level == level) try texts.append(gpa, entry.text);
        }
        return texts.toOwnedSlice(gpa);
    }
};

/// State observed by the fake commands.
const State = struct {
    var runs: usize = 0;
    var echo: [128]u8 = undefined;
    var echo_len: usize = 0;
    var start: [128]u8 = undefined;
    var start_len: usize = 0;
    var clear: bool = false;
    var mode: [128]u8 = undefined;
    var mode_len: usize = 0;

    fn reset() void {
        runs = 0;
        echo_len = 0;
        start_len = 0;
        clear = false;
        mode_len = 0;
    }

    fn store(buffer: []u8, len: *usize, value: []const u8) void {
        const count = @min(buffer.len, value.len);
        @memcpy(buffer[0..count], value[0..count]);
        len.* = count;
    }
};

const Fake = struct {
    fn ok(ctx: *Context) anyerror!void {
        State.runs += 1;
        State.store(&State.echo, &State.echo_len, ctx.invocation);
        State.clear = ctx.flag("clear");
        if (ctx.str("start")) |value| State.store(&State.start, &State.start_len, value);
        if (ctx.str("mode")) |value| State.store(&State.mode, &State.mode_len, value);
    }

    fn silentOk(ctx: *Context) anyerror!void {
        _ = ctx;
        State.runs += 1;
    }

    fn fail(ctx: *Context) anyerror!void {
        _ = ctx;
        State.runs += 1;
        return error.Boom;
    }

    fn canceled(ctx: *Context) anyerror!void {
        _ = ctx;
        return error.CommandCanceled;
    }

    fn unavailable(ctx: *Context) anyerror!void {
        return ctx.unavailable("no video loaded", .{});
    }

    fn commandFail(ctx: *Context) anyerror!void {
        return ctx.fail("invalid value {d}", .{7});
    }

    fn resourceUnavailable(ctx: *Context) anyerror!void {
        _ = ctx;
        return error.ResourceUnavailable;
    }

    fn disabled(ctx: *Context) anyerror!void {
        _ = ctx;
        State.runs += 1;
    }

    fn notEnabled(ctx: *Context) bool {
        _ = ctx;
        return false;
    }
};

const arg_clear: ArgSpec = .{
    .dest = "clear",
    .flags = &.{ "-c", "--clear" },
    .action = .store_true,
    .help = "clear the thing",
};
const arg_start: ArgSpec = .{
    .dest = "start",
    .flags = &.{ "-s", "--start" },
    .help = "start time",
};
const arg_file: ArgSpec = .{
    .dest = "file",
    .help = "input file",
};

const arg_quiet: ArgSpec = .{
    .dest = "quiet",
    .flags = &.{ "-q", "--quiet" },
    .action = .store_true,
    .help = "be quiet",
};
const arg_before: ArgSpec = .{
    .dest = "dir",
    .flags = &.{"--before"},
    .action = .store_const,
    .const_value = "before",
    .help = "paste before origin",
    .group = 0,
};
const arg_after: ArgSpec = .{
    .dest = "dir",
    .flags = &.{"--after"},
    .action = .store_const,
    .const_value = "after",
    .help = "paste after origin",
    .group = 0,
};
const arg_dest: ArgSpec = .{
    .dest = "dest",
    .optional_positional = true,
    .help = "where",
};

const cmd_basic: Command = .{
    .names = &.{"basic"},
    .help_text = "Does something useful.",
    .args = &.{ arg_clear, arg_start, arg_file },
    .run = Fake.ok,
};

const cmd_group: Command = .{
    .names = &.{"grp"},
    .help_text = "Does something useful.",
    .args = &.{ arg_quiet, arg_before, arg_after, arg_dest },
    .groups = &.{.{ .required = true }},
    .run = Fake.ok,
};

const cmd_noop: Command = .{
    .names = &.{"noop"},
    .help_text = "Does nothing.",
    .run = Fake.ok,
};

// ------------------------------------------------------- splitInvocation

test "cmd: splitInvocation matches the Python test table" {
    const Case = struct { input: []const u8, expected: []const []const []const u8 };
    const cases = [_]Case{
        .{ .input = "derp", .expected = &.{&.{"derp"}} },
        .{ .input = " derp  ", .expected = &.{&.{"derp"}} },
        .{ .input = "herp;derp", .expected = &.{ &.{"herp"}, &.{"derp"} } },
        .{ .input = "herp derp", .expected = &.{&.{ "herp", "derp" }} },
        .{ .input = "herp \"derp\"", .expected = &.{&.{ "herp", "derp" }} },
        .{ .input = "\"herp derp\"", .expected = &.{&.{"herp derp"}} },
        .{ .input = "\"herp\";\"derp\"", .expected = &.{ &.{"herp"}, &.{"derp"} } },
        .{ .input = "\"herp;derp\"", .expected = &.{&.{"herp;derp"}} },
        .{ .input = "\"herp'derp\"", .expected = &.{&.{"herp'derp"}} },
        .{ .input = "\"herp\"'\"'\"derp\"", .expected = &.{&.{"herp\"derp"}} },
        .{ .input = "\"herp\" \"derp\"", .expected = &.{&.{ "herp", "derp" }} },
        .{ .input = "\"herp\"\"derp\"", .expected = &.{&.{"herpderp"}} },
        .{ .input = "\"herp\"\"derp", .expected = &.{&.{"herpderp"}} },
    };

    for (cases) |case| {
        const actual = try CommandApi.splitInvocation(testing.allocator, case.input);
        defer CommandApi.freeSplitInvocation(testing.allocator, actual);

        try testing.expectEqual(case.expected.len, actual.len);
        for (case.expected, actual) |expected_tokens, actual_tokens| {
            try testing.expectEqual(expected_tokens.len, actual_tokens.len);
            for (expected_tokens, actual_tokens) |expected, real| {
                try testing.expectEqualStrings(expected, real);
            }
        }
    }
}

fn expectTokens(actual: []const []const u8, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "cmd: splitInvocation keeps the Python quirks" {
    {
        // Every space starts a new token, even repeated ones.
        const actual = try CommandApi.splitInvocation(testing.allocator, "a  b");
        defer CommandApi.freeSplitInvocation(testing.allocator, actual);
        try testing.expectEqual(@as(usize, 1), actual.len);
        try expectTokens(actual[0], &.{ "a", "", "b" });
    }
    {
        // A semicolon always terminates a command, even an empty one — but the
        // empty trailing command after the last `;` is dropped.
        const actual = try CommandApi.splitInvocation(testing.allocator, ";;");
        defer CommandApi.freeSplitInvocation(testing.allocator, actual);
        try testing.expectEqual(@as(usize, 2), actual.len);
        try testing.expectEqual(@as(usize, 0), actual[0].len);
        try testing.expectEqual(@as(usize, 0), actual[1].len);

        const single = try CommandApi.splitInvocation(testing.allocator, ";");
        defer CommandApi.freeSplitInvocation(testing.allocator, single);
        try testing.expectEqual(@as(usize, 1), single.len);
        try testing.expectEqual(@as(usize, 0), single[0].len);

        const spaced = try CommandApi.splitInvocation(testing.allocator, "a ;");
        defer CommandApi.freeSplitInvocation(testing.allocator, spaced);
        try testing.expectEqual(@as(usize, 1), spaced.len);
        try expectTokens(spaced[0], &.{ "a", "" });
    }
    {
        // A trailing semicolon does not create an empty command.
        const actual = try CommandApi.splitInvocation(testing.allocator, "a;");
        defer CommandApi.freeSplitInvocation(testing.allocator, actual);
        try testing.expectEqual(@as(usize, 1), actual.len);
        try expectTokens(actual[0], &.{"a"});
    }
    {
        // Empty input yields no commands.
        const actual = try CommandApi.splitInvocation(testing.allocator, "   ");
        defer CommandApi.freeSplitInvocation(testing.allocator, actual);
        try testing.expectEqual(@as(usize, 0), actual.len);
    }
    {
        // Quotes inside a token are literal.
        const actual = try CommandApi.splitInvocation(testing.allocator, "a\"b\"");
        defer CommandApi.freeSplitInvocation(testing.allocator, actual);
        try expectTokens(actual[0], &.{"ab"});
    }
}

// ------------------------------------------------------------- usage/help

test "cmd: usage text matches argparse" {
    const Case = struct { cmd: *const Command, expected: []const u8 };
    const cases = [_]Case{
        .{ .cmd = &cmd_basic, .expected = "usage: basic [-c] [-s START] file\n" },
        .{ .cmd = &cmd_group, .expected = "usage: grp [-q] (--before | --after) [dest]\n" },
        .{ .cmd = &cmd_noop, .expected = "usage: noop\n" },
    };
    for (cases) |case| {
        const text = try usage(testing.allocator, case.cmd);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case.expected, text);
    }
}

test "cmd: help text matches argparse" {
    const expected_basic =
        "usage: basic [-c] [-s START] file\n" ++
        "\n" ++
        "Does something useful.\n" ++
        "\n" ++
        "positional arguments:\n" ++
        "  file               input file\n" ++
        "\n" ++
        "options:\n" ++
        "  -c, --clear        clear the thing\n" ++
        "  -s, --start START  start time\n";

    const expected_group =
        "usage: grp [-q] (--before | --after) [dest]\n" ++
        "\n" ++
        "Does something useful.\n" ++
        "\n" ++
        "positional arguments:\n" ++
        "  dest         where\n" ++
        "\n" ++
        "options:\n" ++
        "  -q, --quiet  be quiet\n" ++
        "  --before     paste before origin\n" ++
        "  --after      paste after origin\n";

    const expected_noop = "usage: noop\n\nDoes nothing.\n";

    inline for (.{
        .{ &cmd_basic, expected_basic },
        .{ &cmd_group, expected_group },
        .{ &cmd_noop, expected_noop },
    }) |case| {
        const text = try help(testing.allocator, case[0]);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case[1], text);
    }
}

const arg_recursive: ArgSpec = .{
    .dest = "recursive",
    .flags = &.{ "-r", "--recursive" },
    .action = .store_true,
    .help = "recurse into directories",
};
const arg_start_time: ArgSpec = .{
    .dest = "start",
    .flags = &.{ "-s", "--start" },
    .metavar = "TIME",
    .help = "start time of the operation in milliseconds",
};
const arg_end_time: ArgSpec = .{
    .dest = "end",
    .flags = &.{ "-e", "--end" },
    .metavar = "TIME",
    .help = "end time of the operation in milliseconds",
};
const arg_mode: ArgSpec = .{
    .dest = "mode",
    .flags = &.{ "-m", "--mode" },
    .choices = &.{ "show", "hide", "toggle" },
    .default = "show",
    .help = "what to do with the widget",
};
const arg_source_file: ArgSpec = .{
    .dest = "source_file",
    .help = "input subtitle file path",
};
const arg_target_file: ArgSpec = .{
    .dest = "target_file",
    .optional_positional = true,
    .help = "output subtitle file path",
};

const cmd_wrap: Command = .{
    .names = &.{"some-long-command-name"},
    .help_text = "Does something useful.",
    .args = &.{ arg_recursive, arg_start_time, arg_end_time, arg_mode, arg_source_file, arg_target_file },
    .run = Fake.ok,
};

test "cmd: usage wraps long lines like argparse" {
    const expected =
        "usage: some-long-command-name [-r] [-s TIME] [-e TIME] [-m {show,hide,toggle}]\n" ++
        "                              source_file [target_file]\n";
    const text = try usage(testing.allocator, &cmd_wrap);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "cmd: help wraps long invocations like argparse" {
    const expected =
        "usage: some-long-command-name [-r] [-s TIME] [-e TIME] [-m {show,hide,toggle}]\n" ++
        "                              source_file [target_file]\n" ++
        "\n" ++
        "Does something useful.\n" ++
        "\n" ++
        "positional arguments:\n" ++
        "  source_file           input subtitle file path\n" ++
        "  target_file           output subtitle file path\n" ++
        "\n" ++
        "options:\n" ++
        "  -r, --recursive       recurse into directories\n" ++
        "  -s, --start TIME      start time of the operation in milliseconds\n" ++
        "  -e, --end TIME        end time of the operation in milliseconds\n" ++
        "  -m, --mode {show,hide,toggle}\n" ++
        "                        what to do with the widget\n";
    const text = try help(testing.allocator, &cmd_wrap);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

const arg_required_start: ArgSpec = .{
    .dest = "start",
    .flags = &.{ "-s", "--start" },
    .required = true,
    .help = "start",
};
const cmd_required: Command = .{
    .names = &.{"required"},
    .help_text = "Requires things.",
    .args = &.{ arg_required_start, .{ .dest = "file", .help = "file" } },
    .run = Fake.ok,
};

test "cmd: usage marks required options without brackets" {
    const text = try usage(testing.allocator, &cmd_required);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("usage: required -s START file\n", text);
}

const arg_above: ArgSpec = .{
    .dest = "reverse",
    .flags = &.{"--above"},
    .action = .store_true,
    .help = "search forward",
    .group = 0,
};
const arg_below: ArgSpec = .{
    .dest = "reverse",
    .flags = &.{"--below"},
    .action = .store_false,
    .help = "search backward",
    .group = 0,
};
const cmd_bools: Command = .{
    .names = &.{"search"},
    .help_text = "Searches.",
    .args = &.{ arg_above, arg_below },
    .groups = &.{.{ .required = true }},
    .run = Fake.ok,
};

test "cmd: help of flag-only mutually exclusive group" {
    const expected =
        "usage: search (--above | --below)\n" ++
        "\n" ++
        "Searches.\n" ++
        "\n" ++
        "options:\n" ++
        "  --above  search forward\n" ++
        "  --below  search backward\n";
    const text = try help(testing.allocator, &cmd_bools);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "cmd: help of an optional positional" {
    const cmd: Command = .{
        .names = &.{"help"},
        .help_text = "Lists available commands.",
        .args = &.{.{ .dest = "cmd", .optional_positional = true, .help = "command name to get help for" }},
        .run = Fake.ok,
    };
    const expected =
        "usage: help [cmd]\n" ++
        "\n" ++
        "Lists available commands.\n" ++
        "\n" ++
        "positional arguments:\n" ++
        "  cmd  command name to get help for\n";
    const text = try help(testing.allocator, &cmd);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

// --------------------------------------------------------------- parsing

fn str(value: []const u8) Value {
    return .{ .string = value };
}

fn flag(value: bool) Value {
    return .{ .boolean = value };
}

const absent: Value = .none;

fn expectValue(actual: Value, expected: Value) !void {
    switch (expected) {
        .none => try testing.expect(actual == .none),
        .string => |text| {
            try testing.expect(actual == .string);
            try testing.expectEqualStrings(text, actual.string);
        },
        .boolean => |value| {
            try testing.expect(actual == .boolean);
            try testing.expectEqual(value, actual.boolean);
        },
    }
}

fn expectParsed(
    cmd: *const Command,
    tokens: []const []const u8,
    checks: anytype,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try parseCommandArgs(testing.allocator, arena_state.allocator(), cmd, tokens)) {
        .bad => |message| {
            std.debug.print("unexpected parse error for {any}: {s}\n", .{ tokens, message });
            return error.TestUnexpectedResult;
        },
        .ok => |parsed_const| {
            var parsed = parsed_const;
            defer parsed.deinit();
            inline for (checks) |check| {
                try expectValue(parsed.get(check[0]) orelse Value.none, check[1]);
            }
        },
    }
}

fn expectParseError(
    cmd: *const Command,
    tokens: []const []const u8,
    expected_inner: []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try parseCommandArgs(testing.allocator, arena_state.allocator(), cmd, tokens)) {
        .ok => |parsed_const| {
            var parsed = parsed_const;
            parsed.deinit();
            std.debug.print("unexpected parse success for {any}\n", .{tokens});
            return error.TestUnexpectedResult;
        },
        .bad => |message| try testing.expectEqualStrings(expected_inner, message),
    }
}

test "cmd: parses store and store_true arguments" {
    try expectParsed(&cmd_basic, &.{"f"}, .{
        .{ "file", str("f") },
        .{ "clear", flag(false) },
        .{ "start", absent },
    });
    try expectParsed(&cmd_basic, &.{ "-c", "f" }, .{
        .{ "clear", flag(true) },
        .{ "start", absent },
    });
    try expectParsed(&cmd_basic, &.{ "-s", "1", "f" }, .{.{ "start", str("1") }});
    try expectParsed(&cmd_basic, &.{ "-s1", "f" }, .{.{ "start", str("1") }});
    try expectParsed(&cmd_basic, &.{ "--start=1", "f" }, .{.{ "start", str("1") }});
    try expectParsed(&cmd_basic, &.{ "--start", "1", "-c", "f" }, .{
        .{ "start", str("1") },
        .{ "clear", flag(true) },
    });
}

test "cmd: parses concatenated short flags" {
    const cmd: Command = .{
        .names = &.{"flags"},
        .help_text = "",
        .args = &.{
            .{ .dest = "x", .flags = &.{"-x"}, .action = .store_true },
            .{ .dest = "v", .flags = &.{"-v"}, .action = .store_true },
        },
        .run = Fake.ok,
    };
    try expectParsed(&cmd, &.{"-xv"}, .{
        .{ "x", flag(true) },
        .{ "v", flag(true) },
    });
}

test "cmd: store_false and store_const" {
    try expectParsed(&cmd_bools, &.{"--above"}, .{.{ "reverse", flag(true) }});
    try expectParsed(&cmd_bools, &.{"--below"}, .{.{ "reverse", flag(false) }});
    try expectParsed(&cmd_group, &.{"--before"}, .{.{ "dir", str("before") }});
    try expectParsed(&cmd_group, &.{ "--after", "x" }, .{
        .{ "dir", str("after") },
        .{ "dest", str("x") },
    });
}

test "cmd: optional positionals and defaults" {
    try expectParsed(&cmd_wrap, &.{"a"}, .{
        .{ "mode", str("show") },
        .{ "recursive", flag(false) },
        .{ "source_file", str("a") },
        .{ "target_file", absent },
    });
    try expectParsed(&cmd_wrap, &.{ "a", "b" }, .{
        .{ "source_file", str("a") },
        .{ "target_file", str("b") },
    });
    try expectParsed(&cmd_wrap, &.{ "-m", "hide", "a" }, .{.{ "mode", str("hide") }});
    try expectParsed(&cmd_wrap, &.{ "--mode=toggle", "a" }, .{.{ "mode", str("toggle") }});
    try expectParsed(&cmd_wrap, &.{ "-mhide", "a" }, .{.{ "mode", str("hide") }});
}

test "cmd: one optional positional consumes the only value before a required one" {
    const cmd: Command = .{
        .names = &.{"mix"},
        .help_text = "",
        .args = &.{
            .{ .dest = "first", .optional_positional = true },
            .{ .dest = "second" },
        },
        .run = Fake.ok,
    };
    try expectParsed(&cmd, &.{"A"}, .{
        .{ "first", absent },
        .{ "second", str("A") },
    });
    try expectParsed(&cmd, &.{ "A", "B" }, .{
        .{ "first", str("A") },
        .{ "second", str("B") },
    });
    try expectParseError(&cmd, &.{ "A", "B", "C" }, "unrecognized arguments: C");
}

test "cmd: double dash separates options from positionals" {
    try expectParsed(&cmd_basic, &.{ "--", "-f" }, .{.{ "file", str("-f") }});
    // `--` does not satisfy the required group, exactly like argparse.
    try expectParseError(&cmd_group, &.{ "x", "--", "y" }, "one of the arguments --before --after is required");
    try expectParsed(&cmd_group, &.{ "--before", "--", "y" }, .{
        .{ "dir", str("before") },
        .{ "dest", str("y") },
    });
    try expectParsed(&cmd_basic, &.{ "-c", "--", "-s" }, .{
        .{ "clear", flag(true) },
        .{ "file", str("-s") },
    });
}

test "cmd: negative numbers are treated as positionals" {
    const cmd: Command = .{
        .names = &.{"neg"},
        .help_text = "",
        .args = &.{
            .{ .dest = "start", .flags = &.{"-s"} },
            .{ .dest = "value" },
        },
        .run = Fake.ok,
    };
    try expectParsed(&cmd, &.{"-5"}, .{.{ "value", str("-5") }});
}

const arg_start2: ArgSpec = .{
    .dest = "start",
    .flags = &.{"--start"},
    .help = "start",
};
const arg_status: ArgSpec = .{
    .dest = "status",
    .flags = &.{"--status"},
    .help = "status",
};

const cmd_abbrev: Command = .{
    .names = &.{"abbrev"},
    .help_text = "",
    .args = &.{ arg_start2, arg_status },
    .run = Fake.ok,
};

test "cmd: long options may be abbreviated like argparse" {
    try expectParsed(&cmd_abbrev, &.{ "--star", "1" }, .{
        .{ "start", str("1") },
        .{ "status", absent },
    });
    try expectParseError(&cmd_abbrev, &.{ "--sta", "1" }, "ambiguous option: --sta could match --start, --status");
    try expectParseError(&cmd_abbrev, &.{"--statt"}, "unrecognized arguments: --statt");
    try expectParsed(&cmd_basic, &.{ "--cle", "f" }, .{.{ "clear", flag(true) }});
    try expectParseError(&cmd_basic, &.{ "-c1", "f" }, "unrecognized arguments: -1");
}

test "cmd: two double dashes treat the second one as a value" {
    try expectParsed(&cmd_basic, &.{ "--", "--" }, .{.{ "file", str("--") }});
    try expectParseError(&cmd_basic, &.{ "f", "--", "--" }, "unrecognized arguments: --");
}

test "cmd: argument errors match argparse texts" {
    try expectParseError(&cmd_basic, &.{}, "the following arguments are required: file");
    try expectParseError(&cmd_basic, &.{"-s"}, "argument -s/--start: expected one argument");
    try expectParseError(&cmd_basic, &.{ "-s", "-c", "f" }, "argument -s/--start: expected one argument");
    try expectParseError(&cmd_basic, &.{ "f", "x" }, "unrecognized arguments: x");
    try expectParseError(&cmd_basic, &.{ "-c=1", "f" }, "argument -c/--clear: ignored explicit argument '1'");
    try expectParseError(&cmd_basic, &.{ "--nope", "f" }, "unrecognized arguments: --nope");
    try expectParseError(&cmd_wrap, &.{ "-m", "x", "a" }, "argument -m/--mode: invalid choice: 'x' (choose from show, hide, toggle)");
    try expectParseError(&cmd_wrap, &.{ "a", "b", "c" }, "unrecognized arguments: c");
    try expectParseError(&cmd_required, &.{}, "the following arguments are required: -s/--start, file");
    try expectParseError(&cmd_required, &.{"f"}, "the following arguments are required: -s/--start");
    try expectParseError(&cmd_required, &.{ "-s", "1" }, "the following arguments are required: file");
    try expectParseError(&cmd_group, &.{}, "one of the arguments --before --after is required");
    try expectParseError(&cmd_group, &.{ "--before", "--after" }, "argument --after: not allowed with argument --before");
    try expectParseError(&cmd_bools, &.{}, "one of the arguments --above --below is required");
    try expectParseError(&cmd_bools, &.{ "--above", "--below" }, "argument --below: not allowed with argument --above");
    try expectParseError(&cmd_noop, &.{"a"}, "unrecognized arguments: a");
    try expectParseError(&cmd_group, &.{"x"}, "one of the arguments --before --after is required");
}

// ------------------------------------------------------------- registry

test "cmd: registry: register, aliases, get, all and unregisterOrigin" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    const aliased: Command = .{
        .names = &.{ "one", "uno" },
        .help_text = "First.",
        .run = Fake.ok,
    };
    const other: Command = .{
        .names = &.{"two"},
        .help_text = "Second.",
        .run = Fake.ok,
    };

    try cmd_api.register(&aliased, .core);
    try cmd_api.register(&other, .user);

    try testing.expect(cmd_api.get("one").? == &aliased);
    try testing.expect(cmd_api.get("uno").? == &aliased);
    try testing.expect(cmd_api.get("two").? == &other);
    try testing.expect(cmd_api.get("three") == null);

    const all_cmds = try cmd_api.all(testing.allocator);
    defer testing.allocator.free(all_cmds);
    try testing.expectEqual(@as(usize, 2), all_cmds.len);
    try testing.expect(all_cmds[0] == &aliased);
    try testing.expect(all_cmds[1] == &other);

    const core_cmds = try cmd_api.allOfOrigin(testing.allocator, .core);
    defer testing.allocator.free(core_cmds);
    try testing.expectEqual(@as(usize, 1), core_cmds.len);
    try testing.expect(core_cmds[0] == &aliased);

    cmd_api.unregisterOrigin(.core);
    try testing.expect(cmd_api.get("one") == null);
    try testing.expect(cmd_api.get("uno") == null);
    try testing.expect(cmd_api.get("two").? == &other);

    cmd_api.unload();
    try testing.expect(cmd_api.get("two") == null);
    const none = try cmd_api.all(testing.allocator);
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

const ReloadState = struct {
    var calls: usize = 0;

    fn hook(ctx: *anyopaque) anyerror!void {
        const api: *CommandApi = @ptrCast(@alignCast(ctx));
        calls += 1;
        try api.register(&cmd_noop, .core);
    }
};

test "cmd: reloadCommands calls the hook and emits commands_loaded" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    ReloadState.calls = 0;
    cmd_api.setReloadHook(.{ .ctx = cmd_api, .call = ReloadState.hook });

    const Counter = struct {
        var emits: usize = 0;
        fn onLoaded(self: *@This()) void {
            _ = self;
            emits += 1;
        }
    };
    Counter.emits = 0;
    var counter: Counter = .{};
    try cmd_api.commands_loaded.connect(testing.allocator, &counter, Counter.onLoaded);
    defer cmd_api.commands_loaded.disconnect(&counter, Counter.onLoaded);

    try cmd_api.register(&cmd_basic, .core);
    try cmd_api.reloadCommands();

    try testing.expectEqual(@as(usize, 1), ReloadState.calls);
    try testing.expectEqual(@as(usize, 1), Counter.emits);
    try testing.expect(cmd_api.get("basic") == null);
    try testing.expect(cmd_api.get("noop").? == &cmd_noop);
}

// ------------------------------------------------------------- parseCmdline

test "cmd: parseCmdline builds invocations and joins the tokens" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    const invocations = try cmd_api.parseCmdline("basic -c -s 12 myfile");
    defer cmd_api.freeInvocations(invocations);

    try testing.expectEqual(@as(usize, 1), invocations.len);
    try testing.expect(invocations[0].command == &cmd_basic);
    try testing.expectEqualStrings("basic -c -s 12 myfile", invocations[0].invocation);
    try testing.expect(invocations[0].args.flag("clear"));
    try testing.expectEqualStrings("12", invocations[0].args.str("start").?);
    try testing.expectEqualStrings("myfile", invocations[0].args.str("file").?);
    try testing.expectEqualStrings("", cmd_api.lastMessage());
}

test "cmd: parseCmdline reports unknown commands and bad invocations" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    try testing.expectError(error.CommandNotFound, cmd_api.parseCmdline("nothing"));
    try testing.expectEqualStrings("no command named \"nothing\"", cmd_api.lastMessage());

    try testing.expectError(error.BadInvocation, cmd_api.parseCmdline("basic"));
    const expected = "basic: error: the following arguments are required: file\n" ++
        "usage: basic [-c] [-s START] file\n" ++
        "\n" ++
        "Does something useful.\n" ++
        "\n" ++
        "positional arguments:\n" ++
        "  file               input file\n" ++
        "\n" ++
        "options:\n" ++
        "  -c, --clear        clear the thing\n" ++
        "  -s, --start START  start time\n";
    try testing.expectEqualStrings(expected, cmd_api.lastMessage());

    // An empty command (from `;;`) cannot be looked up.
    try testing.expectError(error.CommandNotFound, cmd_api.parseCmdline(";;"));
    try testing.expectEqualStrings("no command named \"\"", cmd_api.lastMessage());
}

test "cmd: parseCmdlineLogged logs the failure and returns nothing" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    const invocations = cmd_api.parseCmdlineLogged("nothing");
    defer cmd_api.freeInvocations(invocations);

    try testing.expectEqual(@as(usize, 0), invocations.len);
    try testing.expectEqual(@as(usize, 1), collector.entries.items.len);
    try testing.expectEqual(log_mod.LogLevel.err, collector.entries.items[0].level);
    try testing.expectEqualStrings("no command named \"nothing\"", collector.entries.items[0].text);
}

test "cmd: runCmdlineSync runs immediately and reports failures" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    State.reset();
    try testing.expect(try cmd_api.runCmdlineSync("basic -s 3 f"));
    try testing.expectEqual(@as(usize, 1), State.runs);
    try testing.expectEqualStrings("basic -s 3 f", State.echo[0..State.echo_len]);
    try testing.expectEqualStrings("3", State.start[0..State.start_len]);

    const failing: Command = .{
        .names = &.{"failing"},
        .help_text = "",
        .run = Fake.fail,
    };
    try cmd_api.register(&failing, .core);
    try testing.expect(!try cmd_api.runCmdlineSync("failing"));

    try testing.expectError(error.CommandNotFound, cmd_api.runCmdlineSync("nope"));
}

test "cmd: runCmdline defers the run through the dispatcher" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);
    try cmd_api.register(&cmd_noop, .core);

    State.reset();
    cmd_api.runCmdline("basic f; noop");
    try testing.expectEqual(@as(usize, 0), State.runs);

    _ = harness.queue.drain();
    try testing.expectEqual(@as(usize, 2), State.runs);
}

test "cmd: invocationEnabled follows the command predicate" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    const disabled: Command = .{
        .names = &.{"disabled"},
        .help_text = "",
        .isEnabled = Fake.notEnabled,
        .run = Fake.disabled,
    };
    try cmd_api.register(&disabled, .core);
    try cmd_api.register(&cmd_noop, .core);

    const disabled_invocations = try cmd_api.parseCmdline("disabled");
    defer cmd_api.freeInvocations(disabled_invocations);
    try testing.expect(!cmd_api.invocationEnabled(&disabled_invocations[0]));

    const enabled_invocations = try cmd_api.parseCmdline("noop");
    defer cmd_api.freeInvocations(enabled_invocations);
    try testing.expect(cmd_api.invocationEnabled(&enabled_invocations[0]));
}

// ---------------------------------------------------------------- runner

test "cmd: runner echoes the invocation and logs the timing line" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    State.reset();
    const invocations = try cmd_api.parseCmdline("basic -s=5 f");
    defer cmd_api.freeInvocations(invocations);

    try testing.expect(cmd_api.runInvocation(&invocations[0]));
    try testing.expectEqual(@as(usize, 1), State.runs);

    try testing.expectEqual(@as(usize, 2), collector.entries.items.len);
    try testing.expectEqual(log_mod.LogLevel.cmd_echo, collector.entries.items[0].level);
    try testing.expectEqualStrings("basic -s=5 f", collector.entries.items[0].text);
    try testing.expectEqual(log_mod.LogLevel.debug, collector.entries.items[1].level);
    try testing.expect(std.mem.startsWith(u8, collector.entries.items[1].text, "basic -s=5 f: took "));
    try testing.expect(std.mem.endsWith(u8, collector.entries.items[1].text, " s"));
}

test "cmd: silent commands neither echo nor log timings" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    const silent: Command = .{
        .names = &.{"silent"},
        .help_text = "",
        .silent = true,
        .run = Fake.silentOk,
    };
    try cmd_api.register(&silent, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    State.reset();
    const invocations = try cmd_api.parseCmdline("silent");
    defer cmd_api.freeInvocations(invocations);

    try testing.expect(cmd_api.runInvocation(&invocations[0]));
    try testing.expectEqual(@as(usize, 1), State.runs);
    try testing.expectEqual(@as(usize, 0), collector.entries.items.len);
}

test "cmd: disabled commands warn instead of running" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    const disabled: Command = .{
        .names = &.{"disabled"},
        .help_text = "",
        .isEnabled = Fake.notEnabled,
        .run = Fake.disabled,
    };
    try cmd_api.register(&disabled, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    State.reset();
    const invocations = try cmd_api.parseCmdline("disabled");
    defer cmd_api.freeInvocations(invocations);

    try testing.expect(!cmd_api.runInvocation(&invocations[0]));
    try testing.expectEqual(@as(usize, 0), State.runs);

    try testing.expectEqual(@as(usize, 2), collector.entries.items.len);
    try testing.expectEqual(log_mod.LogLevel.cmd_echo, collector.entries.items[0].level);
    try testing.expectEqual(log_mod.LogLevel.warning, collector.entries.items[1].level);
    try testing.expectEqualStrings("command not available right now", collector.entries.items[1].text);
}

test "cmd: canceled and unavailable commands warn with their message" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    const canceled: Command = .{ .names = &.{"canceled"}, .help_text = "", .run = Fake.canceled };
    const unavailable: Command = .{ .names = &.{"unavailable"}, .help_text = "", .run = Fake.unavailable };
    const resource: Command = .{ .names = &.{"resource"}, .help_text = "", .run = Fake.resourceUnavailable };
    try cmd_api.register(&canceled, .core);
    try cmd_api.register(&unavailable, .core);
    try cmd_api.register(&resource, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    inline for (.{
        .{ "canceled", "canceled" },
        .{ "unavailable", "no video loaded" },
        .{ "resource", "command not available right now" },
    }) |case| {
        collector.clear();
        const invocations = try cmd_api.parseCmdline(case[0]);
        defer cmd_api.freeInvocations(invocations);
        try testing.expect(!cmd_api.runInvocation(&invocations[0]));
        try testing.expectEqual(@as(usize, 2), collector.entries.items.len);
        try testing.expectEqual(log_mod.LogLevel.warning, collector.entries.items[1].level);
        try testing.expectEqualStrings(case[1], collector.entries.items[1].text);
    }
}

test "cmd: command errors log the message and generic errors log the error name" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();

    const bad: Command = .{ .names = &.{"bad"}, .help_text = "", .run = Fake.commandFail };
    const boom: Command = .{ .names = &.{"boom"}, .help_text = "", .run = Fake.fail };
    try cmd_api.register(&bad, .core);
    try cmd_api.register(&boom, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    {
        const invocations = try cmd_api.parseCmdline("bad");
        defer cmd_api.freeInvocations(invocations);
        try testing.expect(!cmd_api.runInvocation(&invocations[0]));
        try testing.expectEqual(@as(usize, 3), collector.entries.items.len);
        try testing.expectEqual(log_mod.LogLevel.err, collector.entries.items[1].level);
        try testing.expectEqualStrings("problem running bad:", collector.entries.items[1].text);
        try testing.expectEqualStrings("invalid value 7", collector.entries.items[2].text);
    }

    collector.clear();
    {
        const invocations = try cmd_api.parseCmdline("boom");
        defer cmd_api.freeInvocations(invocations);
        try testing.expect(!cmd_api.runInvocation(&invocations[0]));
        try testing.expectEqual(@as(usize, 3), collector.entries.items.len);
        try testing.expectEqualStrings("problem running boom:", collector.entries.items[1].text);
        try testing.expectEqualStrings("Boom", collector.entries.items[2].text);
    }
}

test "cmd: deferred runs free their invocations and keep the log order" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    State.reset();
    cmd_api.runCmdline("basic f");
    try testing.expectEqual(@as(usize, 0), State.runs);
    _ = harness.queue.drain();
    try testing.expectEqual(@as(usize, 1), State.runs);
    try testing.expect(collector.entries.items.len >= 2);
    try testing.expectEqual(log_mod.LogLevel.cmd_echo, collector.entries.items[0].level);
    try testing.expectEqualStrings("basic f", collector.entries.items[0].text);
}

test "cmd: runCmdline reports parse errors without queueing anything" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    var collector: LogCollector = .{};
    defer collector.deinit();
    try harness.api.log.logged.connect(testing.allocator, &collector, LogCollector.onEntry);

    cmd_api.runCmdline("missing");
    try testing.expectEqual(@as(usize, 0), harness.queue.drain());
    try testing.expectEqual(@as(usize, 1), collector.entries.items.len);
    try testing.expectEqual(log_mod.LogLevel.err, collector.entries.items[0].level);
}

test "cmd: multiple commands in one cmdline run in order" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const cmd_api = harness.cmd();
    try cmd_api.register(&cmd_basic, .core);

    State.reset();
    try testing.expect(try cmd_api.runCmdlineSync("basic f; basic -c g"));
    try testing.expectEqual(@as(usize, 2), State.runs);
    try testing.expect(State.clear);
    try testing.expectEqualStrings("basic -c g", State.echo[0..State.echo_len]);
}
