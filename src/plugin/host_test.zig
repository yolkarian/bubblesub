//! Integration tests of the plugin host: they load the real example plugin
//! (`examples/plugin/sub_swap.lua`, whose path the `test-plugin` build step
//! passes in through the `plugin_test_options` build option) and small test
//! scripts from a temporary scripts directory, and drive them through a real
//! `Api`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const util = @import("util");

const host_mod = @import("host.zig");
const Host = host_mod.Host;

const options = @import("plugin_test_options");

const ass = fmt.ass;

/// Path of the example plugin.
const example_plugin_path: []const u8 = options.example_plugin;

/// Collects the `logged` entries so a test can assert on them.
const LogSink = struct {
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    const Entry = struct { level: api.LogLevel, text: []u8 };

    fn onEntry(self: *LogSink, entry: api.LogEntry) void {
        const text = testing.allocator.dupe(u8, entry.text) catch return;
        self.entries.append(testing.allocator, .{ .level = entry.level, .text = text }) catch {
            testing.allocator.free(text);
        };
    }

    fn deinit(self: *LogSink) void {
        for (self.entries.items) |entry| testing.allocator.free(entry.text);
        self.entries.deinit(testing.allocator);
    }

    fn clear(self: *LogSink) void {
        for (self.entries.items) |entry| testing.allocator.free(entry.text);
        self.entries.clearRetainingCapacity();
    }

    /// All logged lines joined by `\n`, for substring checks.
    fn joined(self: *const LogSink, gpa: Allocator) ![]u8 {
        var aw: Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        for (self.entries.items, 0..) |entry, i| {
            if (i != 0) aw.writer.writeByte('\n') catch return error.OutOfMemory;
            aw.writer.writeAll(entry.text) catch return error.OutOfMemory;
        }
        return aw.toOwnedSlice();
    }

    fn count(self: *const LogSink, level: api.LogLevel) usize {
        var n: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.level == level) n += 1;
        }
        return n;
    }
};

/// A real `Api` on a `QueueDispatcher` plus a plugin host pointed at a
/// temporary scripts directory, with a short timeout and a small memory
/// budget so the limits are cheap to hit.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8 = &.{},
    config: cfg.Config,
    queue: util.QueueDispatcher,
    api: api.Api,
    sink: LogSink = .{},
    host: ?*Host = null,

    const timeout_ms = 200;

    fn init(self: *Fixture) !void {
        self.sink = .{};
        self.host = null;
        self.dir = &.{};
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(testing.io, &buffer);
        self.dir = try testing.allocator.dupe(u8, buffer[0..len]);

        self.config = try cfg.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        try self.api.init(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .args = .{},
            .cfg = &self.config,
            .dispatcher = self.queue.dispatcher(),
            .cache_dir = null,
        });
        // The core commands, so `noop` and `reload-cmds` work like in the
        // program; a reload hook is installed by the tests that need one.
        try @import("cmd").registerCore(&self.api);
        try self.api.log.logged.connect(testing.allocator, &self.sink, LogSink.onEntry);
        self.host = try Host.create(testing.allocator, testing.io, &self.api, .{
            .scripts_dir = self.dir,
            .timeout_ms = timeout_ms,
            .memory_limit = 32 * 1024 * 1024,
        });
    }

    fn deinit(self: *Fixture) void {
        if (self.host) |host| host.destroy();
        self.api.log.logged.disconnect(&self.sink, LogSink.onEntry);
        self.sink.deinit();
        self.api.deinit();
        self.queue.deinit();
        self.config.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    /// Writes a script into the scripts directory.
    fn write(self: *Fixture, name: []const u8, source: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = source });
    }

    fn installExample(self: *Fixture) !void {
        const data = try Io.Dir.cwd().readFileAlloc(testing.io, example_plugin_path, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(data);
        try self.write("sub_swap.lua", data);
    }

    /// Writes `source` as `test.lua` and loads it alone.
    fn load(self: *Fixture, source: []const u8) !void {
        try self.write("test.lua", source);
        self.host.?.reload();
        self.sink.clear();
    }

    /// Replaces the subtitles with plain events holding `texts`.
    fn fill(self: *Fixture, texts: []const []const u8) !void {
        const events = self.api.subs.events();
        events.clear();
        for (texts, 0..) |text, i| {
            const event = try ass.Event.create(testing.allocator, .{
                .start = @as(i64, @intCast(i)) * 1000,
                .end = @as(i64, @intCast(i)) * 1000 + 500,
                .text = text,
                .note = "note",
                .actor = "actor",
                .style_name = "Default",
            });
            try events.append(event);
        }
    }

    fn logText(self: *Fixture) ![]u8 {
        return self.sink.joined(testing.allocator);
    }

    /// Runs `cmdline`, expects it to end with `expected`, and checks that the
    /// log contains `needle`.
    fn expectRun(self: *Fixture, cmdline: []const u8, expected: bool, needle: []const u8) !void {
        self.sink.clear();
        try testing.expectEqual(expected, try self.api.cmd.runCmdlineSync(cmdline));
        const text = try self.logText();
        defer testing.allocator.free(text);
        try expectContains(text, needle);
    }

    /// The JSON result of running the single command `argv`.
    fn result(self: *Fixture, arena: Allocator, argv: []const []const u8) !std.json.Value {
        var failure: api.ParseFailure = .{};
        var invocation = try self.api.cmd.parseArgv(arena, argv, &failure);
        defer self.api.cmd.freeInvocation(&invocation);
        const outcome = self.api.cmd.runInvocationOutcome(&invocation, .{ .arena = arena, .origin = .cli });
        try testing.expectEqual(api.Status.ok, outcome.status);
        return std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.result orelse "{}", .{});
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("\n--- expected to find ---\n{s}\n--- in ---\n{s}\n---\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

// ---------------------------------------------------------------------------
// Loading
// ---------------------------------------------------------------------------

test "a missing scripts directory means no plugins" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    f.host.?.destroy();
    const missing = try std.fs.path.join(testing.allocator, &.{ f.dir, "missing" });
    defer testing.allocator.free(missing);
    f.host = try Host.create(testing.allocator, testing.io, &f.api, .{ .scripts_dir = missing });
    f.host.?.reload();
    try testing.expectEqual(@as(usize, 0), f.host.?.pluginCount());
    try testing.expectEqual(@as(usize, 0), f.host.?.menuItems().len);
    try testing.expectEqual(@as(usize, 0), f.sink.count(.err));
}

test "the example plugin registers its commands as user commands" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());

    const command = f.api.cmd.get("sub-swap-text-note") orelse return error.TestExpectedCommand;
    try testing.expectEqualStrings("Swaps the text and the notes of given subtitles.", command.help_text);
    try testing.expectEqual(@as(usize, 2), command.names.len);
    try testing.expectEqualStrings("swap-text-note", command.names[1]);
    try testing.expectEqual(@as(usize, 1), command.args.len);
    try testing.expectEqualStrings("target", command.args[0].dest);
    try testing.expectEqualStrings("selected", command.args[0].default.?);
    try testing.expectEqual(api.ValueType.selection, command.args[0].value_type);
    try testing.expectEqual(api.Category.plugin, command.category);

    // Aliases and the second command resolve too.
    try testing.expect(f.api.cmd.get("swap-text-note") != null);
    try testing.expectEqual(api.Kind.query, f.api.cmd.get("plugin-line-count").?.kind);

    // Registered as user commands, not core ones.
    const user = try f.api.cmd.allOfOrigin(testing.allocator, .user);
    defer testing.allocator.free(user);
    try testing.expectEqual(@as(usize, 2), user.len);

    // The argument declaration makes argparse work: help lists `-t`.
    const help = try f.api.cmd.help(testing.allocator, command);
    defer testing.allocator.free(help);
    try expectContains(help, "-t, --target");
}

test "scripts load in sorted file name order, each in its own state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Both scripts use the same global: separate states do not share it.
    try f.write("zzz.lua", "shared = (shared or 0) + 1; print('zzz', shared)");
    try f.write("aaa.lua", "shared = (shared or 0) + 1; print('aaa', shared)");
    f.sink.clear();
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 2), f.host.?.pluginCount());
    const text = try f.logText();
    defer testing.allocator.free(text);
    const first = std.mem.find(u8, text, "aaa\t1") orelse return error.TestExpectedLog;
    const second = std.mem.find(u8, text, "zzz\t1") orelse return error.TestExpectedLog;
    try testing.expect(first < second);
}

test "non-plugin files are ignored" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.write("notes.txt", "hello");
    try f.write("old.py", "COMMANDS = []");
    try f.write("old.so", "not a plugin");
    try f.tmp.dir.createDirPath(testing.io, "subdir.lua");
    f.sink.clear();
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 0), f.host.?.pluginCount());
    // Nothing was even attempted: no error was reported.
    try testing.expectEqual(@as(usize, 0), f.sink.count(.err));
}

// ---------------------------------------------------------------------------
// Running commands
// ---------------------------------------------------------------------------

test "the example command swaps text and notes in one undo step" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{ "alpha", "beta", "gamma" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 2 });
    try f.installExample();
    f.host.?.reload();
    f.sink.clear();

    // A loaded file starts with one undo state (`_on_subtitles_load`).
    try testing.expect(f.api.undo.push());
    const depth_before = f.api.undo.depth();
    try testing.expect(try f.api.cmd.runCmdlineSync("sub-swap-text-note"));

    const events = f.api.subs.events();
    try testing.expectEqualStrings("note", events.get(0).text);
    try testing.expectEqualStrings("alpha", events.get(0).note);
    try testing.expectEqualStrings("beta", events.get(1).text);
    try testing.expectEqualStrings("note", events.get(1).note);
    try testing.expectEqualStrings("note", events.get(2).text);
    try testing.expectEqualStrings("gamma", events.get(2).note);

    // A single undo step restores both lines (and the previous selection).
    try testing.expectEqual(depth_before + 1, f.api.undo.depth());
    try f.api.undo.undo();
    try testing.expectEqualStrings("alpha", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("note", f.api.subs.events().get(0).note);
    try testing.expectEqualStrings("gamma", f.api.subs.events().get(2).text);
    try testing.expectEqualStrings("note", f.api.subs.events().get(2).note);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, f.api.subs.selectedIndexes());

    // The command selected the lines it changed.
    try f.api.undo.redo();
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, f.api.subs.selectedIndexes());

    // The script's log lines went through the host logger.
    try f.expectRun("sub-swap-text-note --target=all", true, "swapped text and notes in 3 subtitle(s)");
}

test "the example command honours -t and reports identical text and note" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{ "alpha", "beta" });
    // The second line already has identical text and note, so swapping it is a
    // no-op.
    try f.api.subs.events().get(1).setNote("beta");
    try f.installExample();
    f.host.?.reload();

    // Both lines: only the first one actually changes.
    try f.expectRun("sub-swap-text-note --target=1,2", true, "swapped text and notes in 1 subtitle(s)");
    try testing.expectEqualStrings("note", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("alpha", f.api.subs.events().get(0).note);
    try testing.expectEqualStrings("beta", f.api.subs.events().get(1).text);
    try testing.expectEqualStrings("beta", f.api.subs.events().get(1).note);
    try testing.expectEqualSlices(usize, &.{0}, f.api.subs.selectedIndexes());

    // The second line alone has nothing to swap: the command fails with the
    // script's message and no traceback.
    try f.expectRun("sub-swap-text-note --target=2", false, "the text and the note are identical in every line");
    const text = try f.logText();
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "stack traceback") == null);
}

test "an invalid target is a user error" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.installExample();
    f.host.?.reload();

    try f.expectRun("sub-swap-text-note --target=bogus", false, "bogus");
    try testing.expectEqualStrings("alpha", f.api.subs.events().get(0).text);
}

test "unknown arguments are rejected by the generated parser" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    f.host.?.reload();

    try testing.expectError(error.BadInvocation, f.api.cmd.parseCmdline("sub-swap-text-note --bogus"));
    try expectContains(f.api.cmd.lastMessage(), "sub-swap-text-note: error: unrecognized arguments: --bogus");
}

test "a returned table becomes the structured result" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{ "alpha", "beta" });
    try f.installExample();
    f.host.?.reload();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const counted = try f.result(arena, &.{"plugin-line-count"});
    try testing.expectEqual(@as(i64, 2), counted.object.get("events").?.integer);
    try testing.expectEqual(@as(i64, 0), counted.object.get("selected").?.integer);

    const swapped = try f.result(arena, &.{ "sub-swap-text-note", "-t", "all" });
    const lines = swapped.object.get("swapped").?.array.items;
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqual(@as(i64, 1), lines[0].integer);
    try testing.expectEqual(@as(i64, 2), lines[1].integer);
}

test "results: nesting, key order and values JSON cannot hold" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "nested", run = function()
        \\  return { b = { 1, 2.5, "x", true }, a = { inner = { } }, c = "é" }
        \\end }
        \\bubblesub.command { names = "bad-value", run = function() return { f = print } end }
        \\bubblesub.command { names = "bad-array", run = function() return { 1, 2 } end }
        \\bubblesub.command { names = "bad-scalar", run = function() return 42 end }
        \\bubblesub.command { names = "cycle", run = function()
        \\  local t = { }; t.self = t; return { t = t }
        \\end }
    );

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var failure: api.ParseFailure = .{};
    var invocation = try f.api.cmd.parseArgv(arena, &.{"nested"}, &failure);
    defer f.api.cmd.freeInvocation(&invocation);
    const outcome = f.api.cmd.runInvocationOutcome(&invocation, .{ .arena = arena, .origin = .cli });
    try testing.expectEqual(api.Status.ok, outcome.status);
    // Sorted keys; an empty table is an empty array.
    try testing.expectEqualStrings(
        \\{"a":{"inner":[]},"b":[1,2.5,"x",true],"c":"é"}
    , outcome.result.?);

    try f.expectRun("bad-value", false, "the result can only hold");
    try f.expectRun("bad-array", false, "not an array");
    try f.expectRun("bad-scalar", false, "run must return nil or a table");
    try f.expectRun("cycle", false, "nests too deeply");
}

test "failures are classified like the built-in commands' ones" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.load(
        \\local function cmd(name, run, extra)
        \\  local spec = extra or { }
        \\  spec.names = name; spec.run = run
        \\  bubblesub.command(spec)
        \\end
        \\cmd("t-fail", function(ctx) ctx:fail("asked to fail") end)
        \\cmd("t-unavailable", function(ctx) ctx:unavailable("asked to be unavailable") end)
        \\cmd("t-cancel", function(ctx) ctx:cancel() end)
        \\cmd("t-error", function(ctx) local t = nil; return t.field end)
        \\cmd("t-raise", function(ctx) error({ }) end)
        \\cmd("t-silent", function(ctx) bubblesub.events.remove(1) end, { silent = true })
        \\cmd("t-caught", function(ctx)
        \\  local ok, err = pcall(ctx.fail, ctx, "inner")
        \\  bubblesub.log("caught: " .. tostring(err))
        \\end)
    );

    try f.expectRun("t-fail", false, "problem running t-fail:");
    try f.expectRun("t-fail", false, "asked to fail");
    try f.expectRun("t-unavailable", false, "asked to be unavailable");
    try f.expectRun("t-cancel", false, "canceled");

    // A Lua error carries the position and a traceback.
    try f.expectRun("t-error", false, "test.lua:9: attempt to index a nil value");
    try f.expectRun("t-error", false, "stack traceback");
    try f.expectRun("t-raise", false, "(error object is a table value)");

    // A failure caught by the script's own `pcall` is just a value.
    try f.expectRun("t-caught", true, "caught: inner");

    // A silent command does not echo its invocation.
    f.sink.clear();
    try testing.expect(try f.api.cmd.runCmdlineSync("t-silent"));
    const text = try f.logText();
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "t-silent") == null);
    try testing.expectEqual(@as(usize, 0), f.api.subs.events().len());
}

test "scripts insert, change and remove subtitles" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.load(
        \\bubblesub.command { names = "t-edit", run = function(ctx)
        \\  local E = bubblesub.events
        \\  E.insert(E.count() + 1, { text = "appended", start = 100, ["end"] = 200, layer = 3 })
        \\  E.insert(1, { text = "first", comment = true, actor = "me" })
        \\  E.set(2, { text = "ALPHA", margin_left = 7, effect = "fx", style = "Other" })
        \\  local alpha = E.get(2)
        \\  assert(alpha.text == "ALPHA" and alpha.note == "note" and alpha.margin_left == 7)
        \\  assert(alpha.start == 0 and alpha["end"] == 500 and alpha.style == "Other")
        \\  bubblesub.selection.set({ 3, 1 })
        \\end }
        \\bubblesub.command { names = "t-clear", run = function(ctx)
        \\  bubblesub.events.remove(1, bubblesub.events.count())
        \\end }
        \\bubblesub.command { names = "t-bad", args = { { "case" } }, run = function(ctx)
        \\  local E = bubblesub.events
        \\  if ctx.args.case == "field" then E.set(1, { txt = "x" }) end
        \\  if ctx.args.case == "type" then E.set(1, { text = "x", start = "soon" }) end
        \\  if ctx.args.case == "index" then E.get(E.count() + 1) end
        \\  if ctx.args.case == "remove" then E.remove(1, 99) end
        \\  if ctx.args.case == "selection" then bubblesub.selection.set({ 0 }) end
        \\end }
    );

    try testing.expect(try f.api.cmd.runCmdlineSync("t-edit"));
    const events = f.api.subs.events();
    try testing.expectEqual(@as(usize, 3), events.len());
    try testing.expectEqualStrings("first", events.get(0).text);
    try testing.expect(events.get(0).is_comment);
    try testing.expectEqualStrings("me", events.get(0).actor);
    // The default style of the file.
    try testing.expectEqualStrings(f.api.subs.defaultStyleName(), events.get(0).style_name);
    try testing.expectEqualStrings("ALPHA", events.get(1).text);
    try testing.expectEqualStrings("fx", events.get(1).effect);
    try testing.expectEqual(@as(i32, 7), events.get(1).margin_left);
    try testing.expectEqualStrings("appended", events.get(2).text);
    try testing.expectEqual(@as(i64, 200), events.get(2).end);
    try testing.expectEqual(@as(i32, 3), events.get(2).layer);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, f.api.subs.selectedIndexes());

    // Invalid calls fail without changing anything.
    try f.expectRun("t-bad field", false, "unknown event field \"txt\"");
    try f.expectRun("t-bad type", false, "event field \"start\" must be an integer");
    try f.expectRun("t-bad index", false, "no subtitle #4 (there are 3)");
    try f.expectRun("t-bad remove", false, "cannot remove 99 subtitles from #1");
    try f.expectRun("t-bad selection", false, "item 1 is not a subtitle index");
    try testing.expectEqualStrings("first", f.api.subs.events().get(0).text);
    try testing.expectEqual(@as(usize, 3), f.api.subs.events().len());

    try testing.expect(try f.api.cmd.runCmdlineSync("t-clear"));
    try testing.expectEqual(@as(usize, 0), f.api.subs.events().len());
}

test "arguments reach ctx.args with their types" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command {
        \\  names = "t-args",
        \\  args = {
        \\    { "count", "-n", type = "int", default = 3 },
        \\    { "ratio", "--ratio", type = "float" },
        \\    { "loud", "--loud", action = "store_true" },
        \\    { "mode", "--mode", choices = { "a", "b" }, default = "a" },
        \\    { "name", optional = true },
        \\  },
        \\  run = function(ctx)
        \\    local a = ctx.args
        \\    bubblesub.log(("%s %s %s %s %s %s"):format(ctx.name, math.type(a.count), a.count,
        \\      tostring(a.ratio), tostring(a.loud), a.mode))
        \\    bubblesub.log("name=" .. tostring(a.name))
        \\  end,
        \\}
    );

    try f.expectRun("t-args", true, "t-args integer 3 nil false a");
    try f.expectRun("t-args", true, "name=nil");
    try f.expectRun("t-args -n 7 --ratio=0.5 --loud --mode=b someone", true, "t-args integer 7 0.5 true b");
    try f.expectRun("t-args someone", true, "name=someone");
    try testing.expectError(error.BadInvocation, f.api.cmd.parseCmdline("t-args --mode=c"));
}

test "bubblesub.run runs command lines inside the same undo step" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{ "alpha", "beta" });
    try f.load(
        \\bubblesub.command { names = "t-nested", run = function(ctx)
        \\  bubblesub.events.set(1, { text = "one" })
        \\  assert(bubblesub.run("sub-set --text=two -t 2"))
        \\  local ok, message = bubblesub.run("this-command-does-not-exist")
        \\  bubblesub.log(("nested: %s %s"):format(tostring(ok), message))
        \\end }
    );
    try testing.expect(f.api.undo.push());
    const depth_before = f.api.undo.depth();

    try f.expectRun("t-nested", true, "nested: false");
    try f.expectRun("t-nested", true, "this-command-does-not-exist");
    try testing.expectEqualStrings("one", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("two", f.api.subs.events().get(1).text);
    // Two runs of the command: two undo steps, none for the nested `sub-set`.
    try testing.expectEqual(depth_before + 1, f.api.undo.depth());
    try f.api.undo.undo();
    try testing.expectEqualStrings("alpha", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("beta", f.api.subs.events().get(1).text);
}

test "ctx:time evaluates time expressions" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "t-time", args = { { "expr" } }, run = function(ctx)
        \\  bubblesub.log(("time=%d"):format(ctx:time(ctx.args.expr, 1000)))
        \\end }
    );
    try f.expectRun("t-time 500ms", true, "time=500");
    try f.expectRun("t-time +1s", true, "time=2000");
    try f.expectRun("t-time nonsense", false, "nonsense");
}

// ---------------------------------------------------------------------------
// Sandbox and limits
// ---------------------------------------------------------------------------

test "scripts get no file, process, module or debug access" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "t-sandbox", run = function(ctx)
        \\  for _, name in ipairs({ "io", "os", "package", "require", "debug", "dofile", "loadfile" }) do
        \\    assert(_G[name] == nil, name .. " is available")
        \\  end
        \\  -- Text chunks load (with an explicit environment too) ...
        \\  assert(load("return 1 + 1")() == 2)
        \\  assert(load("return x", "chunk", "b", { x = 5 })() == 5)
        \\  -- ... precompiled ones do not, whatever mode is asked for.
        \\  local chunk, message = load(string.dump(function() end), "dumped", "b")
        \\  assert(chunk == nil)
        \\  print("binary:", message)
        \\  print("libraries:", type(string.format), type(table.concat), type(math.floor),
        \\    type(utf8.len), type(coroutine.wrap), utf8.len("字幕"))
        \\end }
    );
    try f.expectRun("t-sandbox", true, "binary:\tattempt to load a binary chunk (mode is 't')");
    try f.expectRun("t-sandbox", true, "libraries:\tfunction\tfunction\tfunction\tfunction\tfunction\t2");
}

test "a runaway command is stopped by the timeout, even through pcall" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "t-loop", run = function(ctx) while true do end end }
        \\bubblesub.command { names = "t-swallow", run = function(ctx)
        \\  while true do pcall(function() while true do end end) end
        \\end }
        \\bubblesub.command { names = "t-coroutine", run = function(ctx)
        \\  local co = coroutine.wrap(function() while true do end end)
        \\  co()
        \\end }
        \\bubblesub.command { names = "t-quick", run = function(ctx) bubblesub.log("still alive") end }
    );
    try f.expectRun("t-loop", false, "test.lua:1: the plugin ran for longer than 0.2 s");
    try f.expectRun("t-swallow", false, "the plugin ran for longer than 0.2 s");
    try f.expectRun("t-coroutine", false, "the plugin ran for longer than 0.2 s");
    // The state is still usable afterwards.
    try f.expectRun("t-quick", true, "still alive");
}

test "a script that loops while loading is stopped and skipped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.write("loop.lua", "while true do end");
    try f.installExample();
    f.sink.clear();
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem loading module loop:");
    try expectContains(text, "the plugin ran for longer than");
}

test "a script cannot allocate beyond its memory budget" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "t-hog", run = function(ctx)
        \\  local big = ("x"):rep(64 * 1024 * 1024)
        \\end }
        \\bubblesub.command { names = "t-quick", run = function(ctx) bubblesub.log("still alive") end }
    );
    try f.expectRun("t-hog", false, "not enough memory");
    try f.expectRun("t-quick", true, "still alive");
}

test "declarations and edits are only possible at the right time" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.load(
        \\saved = nil
        \\bubblesub.command { names = "t-keep", run = function(ctx) saved = ctx end }
        \\bubblesub.command { names = "t-stale", run = function(ctx) saved:fail("late") end }
        \\bubblesub.command { names = "t-declare", run = function(ctx)
        \\  bubblesub.command { names = "late", run = function() end }
        \\end }
        \\bubblesub.command { names = "t-menu", run = function(ctx) bubblesub.menu("Late", "noop") end }
        \\bubblesub.command { names = "t-look",
        \\  enabled = function(ctx) bubblesub.events.set(1, { text = "changed" }); return true end,
        \\  run = function(ctx) end }
    );

    try testing.expect(try f.api.cmd.runCmdlineSync("t-keep"));
    try f.expectRun("t-stale", false, "this ctx belongs to a command that has finished");
    try f.expectRun("t-declare", false, "bubblesub.command can only be called while the script loads");
    try f.expectRun("t-menu", false, "bubblesub.menu can only be called while the script loads");

    // `enabled` may look but not touch: the error disables the command.
    f.sink.clear();
    const invocations = try f.api.cmd.parseCmdline("t-look");
    defer f.api.cmd.freeInvocations(invocations);
    try testing.expect(!f.api.cmd.invocationEnabled(&invocations[0]));
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem checking whether t-look is enabled:");
    try expectContains(text, "bubblesub.events.set is not available in enabled()");
    try testing.expectEqualStrings("alpha", f.api.subs.events().get(0).text);
}

// ---------------------------------------------------------------------------
// enabled
// ---------------------------------------------------------------------------

test "enabled decides whether a command can run" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "t-needs-subs",
        \\  enabled = function(ctx) return bubblesub.events.count() > 0 end,
        \\  run = function(ctx) bubblesub.log("ran") end }
    );
    const command = f.api.cmd.get("t-needs-subs").?;
    try testing.expect(command.isEnabled != null);

    const invocations = try f.api.cmd.parseCmdline("t-needs-subs");
    defer f.api.cmd.freeInvocations(invocations);
    try testing.expect(!f.api.cmd.invocationEnabled(&invocations[0]));

    try f.fill(&.{"alpha"});
    try testing.expect(f.api.cmd.invocationEnabled(&invocations[0]));
    try f.expectRun("t-needs-subs", true, "ran");
}

test "a command without enabled is always enabled" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    f.host.?.reload();

    const command = f.api.cmd.get("sub-swap-text-note").?;
    try testing.expect(command.isEnabled == null);

    const invocations = try f.api.cmd.parseCmdline("sub-swap-text-note");
    defer f.api.cmd.freeInvocations(invocations);
    try testing.expectEqual(@as(usize, 1), invocations.len);
    try testing.expect(f.api.cmd.invocationEnabled(&invocations[0]));
}

// ---------------------------------------------------------------------------
// bubblesub.re
// ---------------------------------------------------------------------------

test "regular expressions go through PCRE2" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load(
        \\bubblesub.command { names = "t-re", run = function(ctx)
        \\  local re = bubblesub.re
        \\  local m = re.find("(\\w+)=(\\d+)?", "key=12 x=")
        \\  bubblesub.log(("find %d %d %s %s %s"):format(m.start, m.stop, m.text, m[1], m[2]))
        \\  local all = re.find_all("\\{[^}]*\\}", "{\\b1}字幕{\\i1}")
        \\  bubblesub.log(("all %d %s %s %d"):format(#all, all[1].text, all[2].text, all[2].start))
        \\  local x = re.find_all("(\\w+)=(\\d+)?", "a=1 b=")
        \\  bubblesub.log(("missing %s"):format(tostring(x[2][2])))
        \\  local text, count = re.replace("A", "banana", "o", { ignore_case = true })
        \\  bubblesub.log(("replace %s %d"):format(text, count))
        \\  bubblesub.log(("literal %s"):format(re.replace("$.", "1$.2", "#", { literal = true })))
        \\  bubblesub.log(("none %s"):format(tostring(re.find("z", "abc"))))
        \\end }
        \\bubblesub.command { names = "t-re-bad", run = function(ctx) bubblesub.re.find("(", "x") end }
    );
    try f.expectRun("t-re", true, "find 1 6 key=12 key 12");
    try f.expectRun("t-re", true, "all 2 {\\b1} {\\i1} 12");
    try f.expectRun("t-re", true, "missing false");
    try f.expectRun("t-re", true, "replace bonono 3");
    try f.expectRun("t-re", true, "literal 1#2");
    try f.expectRun("t-re", true, "none nil");
    try f.expectRun("t-re-bad", false, "missing closing parenthesis at offset 1");
}

// ---------------------------------------------------------------------------
// Menu
// ---------------------------------------------------------------------------

test "menu items are collected and sorted by label without mnemonics" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    try f.write("other.lua",
        \\bubblesub.menu("&Checks/Run noop", "noop")
    );
    f.host.?.reload();

    const items = f.host.?.menuItems();
    // "&Checks" < "&Subtitle tools" once the mnemonics are stripped.
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("&Checks", items[0].label.?);
    try testing.expectEqualStrings("&Subtitle tools", items[1].label.?);

    const subtitles = items[1];
    try testing.expectEqual(@as(usize, 4), subtitles.children.items.len);
    try testing.expectEqualStrings("&Swap text and notes", subtitles.children.items[0].label.?);
    try testing.expectEqualStrings("sub-swap-text-note", subtitles.children.items[0].cmdline.?);
    try testing.expectEqual(cfg.MenuItemType.separator, subtitles.children.items[2].type);
    try testing.expectEqualStrings("plugin-line-count", subtitles.children.items[3].cmdline.?);

    // Every menu command line parses and resolves.
    for (subtitles.children.items) |child| {
        if (child.type == .separator) continue;
        const invocations = try f.api.cmd.parseCmdline(child.cmdline.?);
        f.api.cmd.freeInvocations(invocations);
    }

    // `current_menu_items` sees the same tree as the UI does.
    try testing.expectEqual(items.ptr, host_mod.currentMenuItems().ptr);
}

// ---------------------------------------------------------------------------
// Reload
// ---------------------------------------------------------------------------

test "reloading replaces the old scripts with the current files" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.load("bubblesub.command { names = 'old-cmd', run = function() end }");
    try testing.expect(f.api.cmd.get("old-cmd") != null);

    try f.load("bubblesub.command { names = 'new-cmd', run = function() end }");
    try testing.expect(f.api.cmd.get("old-cmd") == null);
    try testing.expect(f.api.cmd.get("new-cmd") != null);
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
}

test "reload-cmds reloads the plugins without leaking their commands" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    try installReloadHook(&f);
    f.host.?.reload();

    // `reload-cmds` empties the registry, then the reload hook registers the
    // core commands and the plugins again.
    try testing.expect(try f.api.cmd.runCmdlineSync("reload-cmds"));
    try testing.expect(f.api.cmd.get("sub-swap-text-note") != null);

    // A second reload keeps a single copy of each command.
    f.host.?.reload();
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    const user = try f.api.cmd.allOfOrigin(testing.allocator, .user);
    defer testing.allocator.free(user);
    try testing.expectEqual(@as(usize, 2), user.len);
}

/// Installs the reload hook `main.zig` uses: the core commands, then the
/// plugins.
fn installReloadHook(f: *Fixture) !void {
    const Reload = struct {
        fn call(ctx: *anyopaque) anyerror!void {
            const fixture: *Fixture = @ptrCast(@alignCast(ctx));
            try @import("cmd").registerCore(&fixture.api);
            fixture.host.?.reload();
        }
    };
    f.api.cmd.setReloadHook(.{ .ctx = f, .call = Reload.call });
}

test "reload-cmds from inside a plugin command is deferred, not executed under it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try installReloadHook(&f);
    try f.load(
        \\bubblesub.command { names = "t-reload", run = function(ctx)
        \\  assert(bubblesub.run("reload-cmds"))
        \\  -- The state is still alive and usable after the request.
        \\  bubblesub.log("after reload: " .. bubblesub.events.count())
        \\  return { ok = true }
        \\end }
    );

    // Closing the state that runs the command would crash; the reload is
    // queued instead, and the command completes normally.
    try f.expectRun("t-reload", true, "after reload: 0");
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("t-reload") != null);
    try testing.expect(f.host.?.reload_pending);

    // Draining the dispatcher performs it, picking up the changed file.
    try f.write("test.lua", "bubblesub.command { names = 't-reloaded', run = function() end }");
    _ = f.queue.drain();
    try testing.expect(!f.host.?.reload_pending);
    try testing.expect(f.api.cmd.get("t-reload") == null);
    try testing.expect(f.api.cmd.get("t-reloaded") != null);
    try testing.expect(f.api.cmd.get("noop") != null);
}

test "a repeated reload request from a plugin command coalesces" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try installReloadHook(&f);
    try f.load(
        \\bubblesub.command { names = "t-reload", run = function(ctx)
        \\  assert(bubblesub.run("reload-cmds; reload-cmds"))
        \\end }
    );

    try testing.expect(try f.api.cmd.runCmdlineSync("t-reload"));
    try testing.expect(try f.api.cmd.runCmdlineSync("t-reload; noop"));
    // Four requests, one queued reload.
    try testing.expect(f.host.?.reload_scheduled);
    try testing.expectEqual(@as(usize, 1), f.queue.drain());
    try testing.expect(!f.host.?.reload_scheduled);
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
}

// ---------------------------------------------------------------------------
// Broken scripts
// ---------------------------------------------------------------------------

test "broken scripts are logged and skipped, the others still load" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    try f.write("syntax.lua", "bubblesub.command {");
    try f.write("runtime.lua",
        \\bubblesub.command { names = "half-declared", run = function() end }
        \\error("gave up")
    );
    try f.write("no_run.lua", "bubblesub.command { names = 'no-run' }");
    try f.write("bad_arg.lua",
        \\bubblesub.command { names = "bad-arg", args = { { "x", "--x", type = "number" } }, run = function() end }
    );
    try f.write("bad_name.lua", "bubblesub.command { names = 'has space', run = function() end }");
    try f.write("bad_menu.lua", "bubblesub.menu('A//B', 'noop')");
    try f.write("binary.lua", "\x1bLua garbage");
    f.sink.clear();
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("sub-swap-text-note") != null);
    // Nothing a failed script declared survives.
    try testing.expect(f.api.cmd.get("half-declared") == null);
    try testing.expect(f.api.cmd.get("no-run") == null);
    try testing.expect(f.api.cmd.get("bad-arg") == null);
    try testing.expectEqual(@as(usize, 1), f.host.?.menuItems().len);

    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem loading module syntax:\nsyntax.lua:1:");
    try expectContains(text, "problem loading module runtime:\nruntime.lua:2: gave up");
    try expectContains(text, "command \"no-run\": 'run' must be a function");
    try expectContains(text, "command \"bad-arg\", argument \"x\": unknown type \"number\"");
    try expectContains(text, "invalid command name \"has space\"");
    try expectContains(text, "invalid menu path \"A//B\"");
    try expectContains(text, "problem loading module binary:\nattempt to load a binary chunk");
}

// ---------------------------------------------------------------------------
// Host teardown
// ---------------------------------------------------------------------------

test "destroying the host unloads the plugins and frees their commands" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    f.host.?.reload();
    const host = f.host.?;
    f.host = null;

    // The commands are user commands: `destroy` drops them.
    host.destroy();
    try testing.expect(f.api.cmd.get("sub-swap-text-note") == null);
    try testing.expect(host_mod.currentHost() == null);
}
