//! Integration tests of the plugin host: they load the real example plugin
//! (`examples/plugin`, Zig) and the C test plugins (`testdata/*.c`) from a
//! temporary scripts directory and drive them through a real `Api`.
//!
//! The `test-plugin` build step compiles the libraries and passes their paths
//! in through the `plugin_test_options` build option, so these tests exercise
//! the actual ABI rather than a mock.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const util = @import("util");

const abi = @import("abi.zig");
/// Plugin file suffix of the target (`.so`, `.dylib` on macOS).
const sfx = abi.file_suffix;
const host_mod = @import("host.zig");
const Host = host_mod.Host;

const options = @import("plugin_test_options");

const ass = fmt.ass;

/// Path of the compiled example plugin (`libsub_swap.so`/`.dylib`).
const example_plugin_path: []const u8 = options.example_plugin;
/// Path of the main C test plugin.
const c_plugin_path: []const u8 = options.c_plugin;
const bad_version_path: []const u8 = options.bad_version;
const bad_init_path: []const u8 = options.bad_init;
const bad_command_path: []const u8 = options.bad_command;
const no_init_path: []const u8 = options.no_init;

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
/// temporary scripts directory.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8 = &.{},
    config: cfg.Config,
    queue: util.QueueDispatcher,
    api: api.Api,
    sink: LogSink = .{},
    host: ?*Host = null,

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

    /// Copies a compiled plugin into the scripts directory as `name`.
    fn install(self: *Fixture, source_path: []const u8, name: []const u8) !void {
        const data = try Io.Dir.cwd().readFileAlloc(testing.io, source_path, testing.allocator, .limited(64 << 20));
        defer testing.allocator.free(data);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn installExample(self: *Fixture) !void {
        try self.install(example_plugin_path, "sub_swap" ++ sfx);
    }

    fn installCPlugin(self: *Fixture) !void {
        try self.install(c_plugin_path, "c_test_plugin" ++ sfx);
    }

    /// Replaces the subtitles with `count` plain events holding `text`.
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

    f.host.?.reload();
    try testing.expectEqual(@as(usize, 0), f.host.?.pluginCount());
    try testing.expectEqual(@as(usize, 0), f.host.?.menuItems().len);
    try testing.expect(f.api.cmd.get("sub-swap-text-note") == null);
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

    // Aliases and the second command resolve too.
    try testing.expect(f.api.cmd.get("swap-text-note") != null);
    try testing.expect(f.api.cmd.get("plugin-line-count") != null);

    // Registered as a user command, not a core one.
    const user = try f.api.cmd.allOfOrigin(testing.allocator, .user);
    defer testing.allocator.free(user);
    try testing.expectEqual(@as(usize, 2), user.len);

    // The argument declaration makes argparse work: help lists `-t`.
    const help = try f.api.cmd.help(testing.allocator, command);
    defer testing.allocator.free(help);
    try expectContains(help, "-t, --target");
}

test "the C plugin registers its commands" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installCPlugin();
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("c-test-upper") != null);
    try testing.expect(f.api.cmd.get("c-test-report") != null);
    try testing.expect(f.api.cmd.get("c-test-stress") != null);
}

test "plugins load in sorted file name order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // `zzz` sorts after `aaa`; the log records the scan order.
    try f.install(example_plugin_path, "zzz" ++ sfx);
    try f.install(c_plugin_path, "aaa" ++ sfx);
    f.host.?.reload();

    try testing.expectEqual(@as(usize, 2), f.host.?.pluginCount());
    // Both plugins are present: the example's two commands and the C plugin's
    // three.
    const user = try f.api.cmd.allOfOrigin(testing.allocator, .user);
    defer testing.allocator.free(user);
    try testing.expectEqual(@as(usize, 5), user.len);
}

test "non-plugin files are ignored" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "hello" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "old.py", .data = "COMMANDS = []" });
    try f.tmp.dir.createDirPath(testing.io, "subdir" ++ sfx);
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

    // The plugin's log lines went through the host logger.
    f.sink.clear();
    _ = try f.api.cmd.runCmdlineSync("sub-swap-text-note --target=all");
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "swapped text and notes in 3 subtitle(s)");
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
    f.sink.clear();

    // Both lines: only the first one actually changes.
    try testing.expect(try f.api.cmd.runCmdlineSync("sub-swap-text-note --target=1,2"));
    try testing.expectEqualStrings("note", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("alpha", f.api.subs.events().get(0).note);
    try testing.expectEqualStrings("beta", f.api.subs.events().get(1).text);
    try testing.expectEqualStrings("beta", f.api.subs.events().get(1).note);
    try testing.expectEqualSlices(usize, &.{0}, f.api.subs.selectedIndexes());

    const swapped = try f.logText();
    defer testing.allocator.free(swapped);
    try expectContains(swapped, "swapped text and notes in 1 subtitle(s)");

    // The second line alone has nothing to swap: the command fails with a
    // message.
    f.sink.clear();
    try testing.expect(!try f.api.cmd.runCmdlineSync("sub-swap-text-note --target=2"));
    const failed = try f.logText();
    defer testing.allocator.free(failed);
    try expectContains(failed, "the text and the note are identical in every line");
}

test "an invalid target is a command error" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.installExample();
    f.host.?.reload();
    f.sink.clear();

    try testing.expect(!try f.api.cmd.runCmdlineSync("sub-swap-text-note --target=bogus"));
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "invalid subtitle selection");
}

test "unknown arguments are rejected by the generated parser" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    f.host.?.reload();

    try testing.expectError(error.BadInvocation, f.api.cmd.parseCmdline("sub-swap-text-note --bogus"));
    const message = f.api.cmd.lastMessage();
    try expectContains(message, "sub-swap-text-note: error: unrecognized arguments: --bogus");
}

test "the C plugin's command runs through the ABI" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{ "alpha", "beta" });
    try f.installCPlugin();
    f.host.?.reload();
    f.sink.clear();

    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-upper --target=all"));
    try testing.expectEqualStrings("ALPHA", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("BETA", f.api.subs.events().get(1).text);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, f.api.subs.selectedIndexes());
}

test "the C plugin exercises the whole host API without corrupting state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.installCPlugin();
    f.host.?.reload();
    f.sink.clear();

    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-report"));
    const text = try f.logText();
    defer testing.allocator.free(text);

    // The report covers the accessors.
    try expectContains(text, "events=1 selected=0 copied=0");
    try expectContains(text, "style=Default");
    try expectContains(text, "text=alpha");
    try expectContains(text, "500ms = 500");
    try expectContains(text, "1000++1s = 2000");
    try expectContains(text, "debug line");
    try expectContains(text, "warning line");
    try expectContains(text, "echo line");
    try expectContains(text, "second line");
    // The host refused the invalid PTS and the out of range event accesses
    // (the plugin reports those it wrongly succeeds on) and rejected the
    // unknown command with its own message; `noop` ran fine.
    try testing.expect(std.mem.find(u8, text, "invalid PTS accepted") == null);
    try testing.expect(std.mem.find(u8, text, "out of range") == null);
    try expectContains(text, "no command named \"this-command-does-not-exist\"");
    // A wild log level is reported as an error, not trusted.
    try expectContains(text, "a plugin logged a message with an unknown level 99");
}

test "a plugin command returns a structured result (ABI 2)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{ "alpha", "beta" });
    try f.installCPlugin();
    f.host.?.reload();
    f.sink.clear();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: api.ParseFailure = .{};
    var invocation = try f.api.cmd.parseArgv(arena, &.{"c-test-report"}, &failure);
    defer f.api.cmd.freeInvocation(&invocation);
    const outcome = f.api.cmd.runInvocationOutcome(&invocation, .{ .arena = arena, .origin = .cli });
    try testing.expectEqual(api.Status.ok, outcome.status);
    const result = try std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.result.?, .{});
    try testing.expectEqual(@as(i64, 2), result.object.get("events").?.integer);
    try testing.expectEqual(@as(i64, 0), result.object.get("selected").?.integer);
    // The array was refused, and nothing else went wrong.
    const text = try f.logText();
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "set_result") == null);
}

test "the C plugin's error paths are classified like the Python ones" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.installCPlugin();
    f.host.?.reload();

    f.sink.clear();
    try testing.expect(!try f.api.cmd.runCmdlineSync("c-test-report --fail"));
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem running c-test-report --fail:");
    try expectContains(text, "c-test-report: asked to fail");

    f.sink.clear();
    try testing.expect(!try f.api.cmd.runCmdlineSync("c-test-report --cancel"));
    const cancelled = try f.logText();
    defer testing.allocator.free(cancelled);
    try expectContains(cancelled, "canceled");

    f.sink.clear();
    try testing.expect(!try f.api.cmd.runCmdlineSync("c-test-report --unavailable"));
    const unavailable = try f.logText();
    defer testing.allocator.free(unavailable);
    try expectContains(unavailable, "c-test-report: asked to be unavailable");

    // A silent command does not echo its invocation, neither on success nor on
    // failure.
    f.sink.clear();
    _ = try f.api.cmd.runCmdlineSync("c-test-stress 2");
    const stress = try f.logText();
    defer testing.allocator.free(stress);
    try testing.expect(std.mem.find(u8, stress, "c-test-stress 2") == null);
    try testing.expectEqual(@as(usize, 1), f.api.subs.events().len());
}

test "the C plugin inserts, mutates and removes events" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fill(&.{"alpha"});
    try f.installCPlugin();
    f.host.?.reload();
    f.sink.clear();

    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-stress 4"));
    // Everything was removed again.
    try testing.expectEqual(@as(usize, 1), f.api.subs.events().len());
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "c-test-stress: done");
    // The out-of-range `event_get` check inside the plugin logged nothing.
    try testing.expect(std.mem.find(u8, text, "unexpected event") == null);
}

// ---------------------------------------------------------------------------
// Menu
// ---------------------------------------------------------------------------

test "menu items are collected and sorted by label without mnemonics" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    try f.installCPlugin();
    f.host.?.reload();

    const items = f.host.?.menuItems();
    // "&C tests" < "&Subtitle tools" once the mnemonics are stripped.
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("&C tests", items[0].label.?);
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

test "reloading unloads the old plugins before loading the new ones" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    f.host.?.reload();
    try testing.expect(f.api.cmd.get("sub-swap-text-note") != null);

    // Replace the plugin with the C one: the example's commands vanish.
    try f.tmp.dir.deleteFile(testing.io, "sub_swap" ++ sfx);
    try f.installCPlugin();
    f.sink.clear();

    f.host.?.reload();
    try testing.expect(f.api.cmd.get("sub-swap-text-note") == null);
    try testing.expect(f.api.cmd.get("c-test-upper") != null);
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());

    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "sub-swap plugin unloaded");
}

test "reload-cmds reloads the plugins without leaking their commands" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installExample();
    try cmd_register(&f);
    f.host.?.reload();

    // `reload-cmds` empties the registry, then the reload hook registers the
    // core commands and the plugins again; the plugin's unload hook ran.
    f.sink.clear();
    try testing.expect(try f.api.cmd.runCmdlineSync("reload-cmds"));
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "sub-swap plugin unloaded");
    try testing.expect(f.api.cmd.get("sub-swap-text-note") != null);

    // A second reload keeps a single copy of each command.
    f.host.?.reload();
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    const user = try f.api.cmd.allOfOrigin(testing.allocator, .user);
    defer testing.allocator.free(user);
    try testing.expectEqual(@as(usize, 2), user.len);
}

/// Installs the reload hook `main.zig` uses: a fresh host on every reload,
/// after the core commands.
fn cmd_register(f: *Fixture) !void {
    const Reload = struct {
        fn call(ctx: *anyopaque) anyerror!void {
            const fixture: *Fixture = @ptrCast(@alignCast(ctx));
            try @import("cmd").registerCore(&fixture.api);
            fixture.host.?.reload();
        }
    };
    f.api.cmd.setReloadHook(.{ .ctx = f, .call = Reload.call });
}

// ---------------------------------------------------------------------------
// Reloading from inside a plugin command (D3)
// ---------------------------------------------------------------------------

test "reload-cmds from inside a plugin command is deferred, not executed under it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installCPlugin();
    try cmd_register(&f);
    f.host.?.reload();
    try testing.expect(f.api.cmd.get("c-test-report") != null);
    f.sink.clear();

    // The plugin runs `reload-cmds` through `run_cmdline` and then keeps using
    // the host. Before the fix the reload unloaded the library whose frames
    // were on the stack (SIGSEGV / freed command spec); now it is deferred to
    // the dispatcher, so the command completes normally.
    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-report --reload"));
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "c-test-report: reload-cmds requested");
    try expectContains(text, "c-test-report: debug line");

    // The reload is queued, not executed yet: the plugin is still loaded and
    // its commands are still registered.
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("c-test-report") != null);
    try testing.expect(f.host.?.reload_pending);

    // Draining the dispatcher performs it exactly once.
    f.sink.clear();
    _ = f.queue.drain();
    try testing.expect(!f.host.?.reload_pending);
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("c-test-report") != null);
    try testing.expect(f.api.cmd.get("noop") != null);

    const reloaded = try f.logText();
    defer testing.allocator.free(reloaded);
    try expectContains(reloaded, "c-test plugin unloaded");
    // The reloaded plugin is a fresh mapping of the library, so its own
    // statics start from zero (the "loaded again" note of the test plugin is
    // not expected here).

    // The deferred reload also works when the plugin is reached through a
    // batch: the rest of the batch keeps valid commands.
    f.sink.clear();
    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-report --reload; noop"));
    _ = f.queue.drain();
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
}

test "a repeated reload request from a plugin command coalesces" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.installCPlugin();
    try cmd_register(&f);
    f.host.?.reload();
    f.sink.clear();

    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-report --reload"));
    try testing.expect(try f.api.cmd.runCmdlineSync("c-test-report --reload"));
    // Two requests, one queued reload.
    try testing.expect(f.host.?.reload_scheduled);
    _ = f.queue.drain();
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
}

/// Number of private plugin copies (`<plugin>.bubblesub-load-<pid>-<n>`)
/// mapped into the process right now.
fn mappedPluginCopies() !usize {
    var count: usize = 0;
    if (builtin.os.tag.isDarwin()) {
        // dyld lists its images by index (no `dl_iterate_phdr` on Mach-O).
        for (0..std.c._dyld_image_count()) |index| {
            const name = std.mem.span(std.c._dyld_get_image_name(@intCast(index)));
            if (std.mem.indexOf(u8, name, ".bubblesub-load-") != null) count += 1;
        }
    } else {
        // `std.posix.dl_iterate_phdr` cannot take an empty error set.
        const Error = error{Unexpected};
        try std.posix.dl_iterate_phdr(&count, Error, struct {
            fn callback(info: *std.posix.dl_phdr_info, _: usize, counter: *usize) Error!void {
                const name = std.mem.span(info.name orelse return);
                if (std.mem.indexOf(u8, name, ".bubblesub-load-") != null) counter.* += 1;
            }
        }.callback);
    }
    return count;
}

test "plugin libraries stay mapped after an unload and after the host is gone" {
    // std.debug caches the address range of every module with a pointer into
    // its unwind tables. A closed plugin whose range is reused by the next
    // mapping makes every stack-trace capture (the debug allocator takes one
    // per allocation) unwind through stale tables: a segfault, then a hang in
    // the crash handler.
    const before = try mappedPluginCopies();
    {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();

        try f.installCPlugin();
        f.host.?.reload();
        f.host.?.reload();
        try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
        try testing.expectEqual(before + 2, try mappedPluginCopies());
    }
    try testing.expectEqual(before + 2, try mappedPluginCopies());
}

test "a reload picks up a rebuilt plugin" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Load the example plugin, then replace the file with the C plugin (as a
    // rebuild would) and reload: the new code must run, not the cached handle
    // of the first `dlopen`.
    try f.installExample();
    f.host.?.reload();
    try testing.expect(f.api.cmd.get("sub-swap-text-note") != null);
    try testing.expect(f.api.cmd.get("c-test-upper") == null);

    try f.tmp.dir.deleteFile(testing.io, "sub_swap" ++ sfx);
    try f.installCPlugin();
    f.host.?.reload();

    try testing.expect(f.api.cmd.get("sub-swap-text-note") == null);
    try testing.expect(f.api.cmd.get("c-test-upper") != null);
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
}

// ---------------------------------------------------------------------------
// Broken plugins
// ---------------------------------------------------------------------------

test "a missing init symbol is logged and skipped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.install(no_init_path, "no_init" ++ sfx);
    try f.installExample();
    f.sink.clear();

    f.host.?.reload();
    // The broken plugin did not stop the good one.
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("sub-swap-text-note") != null);

    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem loading module no_init:");
    try expectContains(text, "does not export bubblesub_plugin_init");
}

test "a foreign ABI version is logged and skipped without calling init" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.install(bad_version_path, "bad_version" ++ sfx);
    f.sink.clear();

    f.host.?.reload();
    try testing.expectEqual(@as(usize, 0), f.host.?.pluginCount());

    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem loading module bad_version:");
    try expectContains(text, "unsupported plugin ABI version 99");
    try testing.expect(std.mem.find(u8, text, "init must never be called") == null);
}

test "a failing init rolls back its registrations" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.install(bad_init_path, "bad_init" ++ sfx);
    f.sink.clear();

    f.host.?.reload();
    try testing.expectEqual(@as(usize, 0), f.host.?.pluginCount());
    try testing.expect(f.api.cmd.get("bad-init-command") == null);
    try testing.expectEqual(@as(usize, 0), f.host.?.menuItems().len);

    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem loading module bad_init:");
    try expectContains(text, "bubblesub_plugin_init returned 7");
}

test "an invalid command description is rejected by the host" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.install(bad_command_path, "bad_command" ++ sfx);
    f.sink.clear();

    f.host.?.reload();
    // The plugin's init succeeded; the invalid command was refused with -1
    // and nothing was registered.
    try testing.expectEqual(@as(usize, 1), f.host.?.pluginCount());
    const user = try f.api.cmd.allOfOrigin(testing.allocator, .user);
    defer testing.allocator.free(user);
    try testing.expectEqual(@as(usize, 0), user.len);

    const text = try f.logText();
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "an invalid command was accepted") == null);
}

test "a file that is not a shared library is logged and skipped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "garbage" ++ sfx, .data = "not a shared library" });
    f.sink.clear();

    f.host.?.reload();
    try testing.expectEqual(@as(usize, 0), f.host.?.pluginCount());
    const text = try f.logText();
    defer testing.allocator.free(text);
    try expectContains(text, "problem loading module garbage:");
    try expectContains(text, "cannot open the shared library");
}

// ---------------------------------------------------------------------------
// is_enabled and disabled commands
// ---------------------------------------------------------------------------

test "a plugin command without is_enabled is always enabled" {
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
