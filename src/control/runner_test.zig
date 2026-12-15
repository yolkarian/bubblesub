//! Runner tests on a real `Api` with every built-in command registered and
//! the headless GUI installed, i.e. exactly what a headless session runs.

const std = @import("std");
const testing = std.testing;

const api = @import("api");
const cfg = @import("cfg");
const cmd = @import("cmd");
const util = @import("util");

const Runner = @import("runner.zig").Runner;
const BatchItem = @import("runner.zig").BatchItem;
const HeadlessGui = @import("headless_gui.zig").HeadlessGui;

const Fixture = struct {
    config: cfg.Config,
    queue: util.QueueDispatcher,
    api: api.Api,
    gui: HeadlessGui,
    runner: Runner,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        self.config = try cfg.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        // No console echo: the envelopes carry the messages.
        try self.config.opt.put("basic.log_levels", .{ .list = .empty });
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
        errdefer self.api.deinit();
        try cmd.registerCore(&self.api);
        self.gui = .init(testing.allocator, &self.api);
        self.api.gui.setImpl(self.gui.impl());
        try self.api.subs.unload();
        self.runner = .{ .api = &self.api, .gui_session = false };
        self.arena_state = .init(testing.allocator);
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.api.gui.setImpl(null);
        _ = self.queue.drain();
        self.api.deinit();
        self.gui.deinit();
        self.queue.deinit();
        self.config.deinit();
    }

    /// Runs `argv` and parses the envelope.
    fn run(self: *Fixture, argv: []const []const u8, opts: @import("runner.zig").Options) !std.json.ObjectMap {
        const arena = self.arena_state.allocator();
        const text = try self.runner.run(arena, argv, opts);
        _ = self.queue.drain();
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        return value.object;
    }

    fn batch(self: *Fixture, items: []const BatchItem, atomic: bool) !std.json.ObjectMap {
        const arena = self.arena_state.allocator();
        const text = try self.runner.batch(arena, items, atomic, .{});
        _ = self.queue.drain();
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        return value.object;
    }

    fn eventCount(self: *Fixture) usize {
        return self.api.subs.events().len();
    }
};

fn expectOk(envelope: std.json.ObjectMap) !void {
    if (!envelope.get("ok").?.bool) {
        std.debug.print("unexpected failure: {s}: {s}\n", .{ errorCode(envelope), errorMessage(envelope) });
        return error.TestUnexpectedResult;
    }
}

fn errorCode(envelope: std.json.ObjectMap) []const u8 {
    return envelope.get("error").?.object.get("code").?.string;
}

fn indexes(envelope: std.json.ObjectMap, kind: []const u8) []const std.json.Value {
    const changes = envelope.get("changes") orelse return &.{};
    const events = changes.object.get("events") orelse return &.{};
    return events.object.get(kind).?.array.items;
}

test "an edit reports what changed and bumps the revision" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const rev = f.api.subs.revision;
    const inserted = try f.run(&.{ "sub-insert", "--after" }, .{});
    try expectOk(inserted);
    try testing.expectEqual(@as(usize, 1), f.eventCount());
    try testing.expectEqual(@as(i64, 1), indexes(inserted, "inserted")[0].integer);
    try testing.expect(inserted.get("rev").?.integer > rev);

    const set = try f.run(&.{ "sub-set", "-t", "1", "--text", "Hello, world" }, .{});
    try expectOk(set);
    try testing.expectEqualStrings("Hello, world", f.api.subs.events().get(0).text);
    try testing.expectEqual(@as(i64, 1), indexes(set, "modified")[0].integer);
    try testing.expectEqual(@as(usize, 0), indexes(set, "inserted").len);

    // Times print as bare milliseconds and are read back the same way.
    try expectOk(try f.run(&.{ "sub-set", "-t", "1", "-s", "1000", "-e", "2500ms" }, .{}));
    try testing.expectEqual(@as(i64, 1000), f.api.subs.events().get(0).start);
    try testing.expectEqual(@as(i64, 2500), f.api.subs.events().get(0).end);
}

test "parse errors carry the usage" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const unknown = try f.run(&.{"no-such-command"}, .{});
    try testing.expectEqualStrings("unknown_command", errorCode(unknown));

    const bad = try f.run(&.{ "sub-set", "--bogus" }, .{});
    try testing.expectEqualStrings("usage", errorCode(bad));
    const usage = bad.get("error").?.object.get("usage").?.string;
    try testing.expect(std.mem.indexOf(u8, usage, "sub-set") != null);
}

test "prompts become needs_input, dialogs interactive_only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const open = try f.run(&.{"open"}, .{});
    try testing.expectEqualStrings("needs_input", errorCode(open));
    try testing.expect(std.mem.indexOf(u8, open.get("error").?.object.get("hint").?.string, "-p") != null);

    const styles = try f.run(&.{"manage-styles"}, .{});
    try testing.expectEqualStrings("interactive_only", errorCode(styles));

    // The policy is the request's only: the GUI default is back afterwards.
    try testing.expectEqual(api.gui.PromptPolicy.interactive, f.api.gui.policy);
}

test "unsaved changes are kept unless the caller says otherwise" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try expectOk(try f.run(&.{ "sub-insert", "--after" }, .{}));
    const refused = try f.run(&.{"new"}, .{});
    try testing.expectEqualStrings("unsaved_changes", errorCode(refused));
    try testing.expectEqual(@as(usize, 1), f.eventCount());

    try expectOk(try f.run(&.{"new"}, .{ .unsaved = .discard }));
    try testing.expectEqual(@as(usize, 0), f.eventCount());
}

test "if-rev refuses to work on a changed document" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const rev: u64 = f.api.subs.revision;
    try expectOk(try f.run(&.{ "sub-insert", "--after" }, .{ .if_rev = rev }));
    const stale = try f.run(&.{ "sub-insert", "--after" }, .{ .if_rev = rev });
    try testing.expectEqualStrings("conflict", errorCode(stale));
    try testing.expectEqual(@as(usize, 1), f.eventCount());
}

test "a dry run reports the changes and restores everything" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const rev = f.api.subs.revision;
    const depth = f.api.undo.depth();
    const dry = try f.run(&.{ "sub-insert", "--after" }, .{ .dry_run = true });
    try expectOk(dry);
    try testing.expect(dry.get("dry_run").?.bool);
    try testing.expectEqual(@as(usize, 1), indexes(dry, "inserted").len);
    try testing.expectEqual(@as(usize, 0), f.eventCount());
    try testing.expectEqual(rev, f.api.subs.revision);
    try testing.expectEqual(depth, f.api.undo.depth());
}

test "a dry run's diff shows the edit it did not make" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try expectOk(try f.run(&.{ "sub-insert", "--after", "--text", "old" }, .{}));
    const dry = try f.run(&.{ "sub-set", "-t", "1", "--text", "new" }, .{ .dry_run = true, .diff = true });
    try expectOk(dry);
    const entry = dry.get("diff").?.array.items[0];
    try testing.expectEqualStrings("old", entry.object.get("before").?.object.get("text").?.string);
    try testing.expectEqualStrings("new", entry.object.get("after").?.object.get("text").?.string);
    try testing.expectEqualStrings("old", f.api.subs.events().get(0).text);

    // An insertion shows the new line, not the one now at its index.
    const insert = try f.run(&.{ "sub-insert", "--at", "0", "--text", "inserted" }, .{ .dry_run = true, .diff = true });
    const inserted = insert.get("diff").?.array.items[0];
    try testing.expectEqualStrings("inserted", inserted.object.get("after").?.object.get("text").?.string);
    try testing.expectEqual(@as(usize, 1), f.eventCount());
}

test "a batch is one undo step and rolls back atomically" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const depth = f.api.undo.depth();
    const good = try f.batch(&.{
        .{ .argv = &.{ "sub-insert", "--after" } },
        .{ .argv = &.{ "sub-set", "-t", "1", "--text", "one" } },
        .{ .cmdline = "sub-insert --after; sub-set -t 2 --text two" },
    }, true);
    try expectOk(good);
    try testing.expectEqual(@as(usize, 2), f.eventCount());
    try testing.expectEqual(depth + 1, f.api.undo.depth());
    try testing.expectEqual(@as(usize, 4), good.get("results").?.array.items.len);

    const failing = try f.batch(&.{
        .{ .argv = &.{ "sub-delete", "-t", "1" } },
        .{ .argv = &.{ "sub-set", "-t", "5", "--text", "nope" } },
    }, true);
    try testing.expect(!failing.get("ok").?.bool);
    try testing.expectEqual(@as(i64, 2), failing.get("failed_index").?.integer);
    try testing.expect(failing.get("rolled_back").?.bool);
    try testing.expectEqual(@as(usize, 2), f.eventCount());
    try testing.expectEqualStrings("one", f.api.subs.events().get(0).text);

    // A typo anywhere: nothing runs at all.
    const typo = try f.batch(&.{
        .{ .argv = &.{ "sub-delete", "-t", "1" } },
        .{ .argv = &.{ "sub-sett", "-t", "1" } },
    }, true);
    try testing.expectEqualStrings("unknown_command", errorCode(typo));
    try testing.expectEqual(@as(usize, 2), f.eventCount());
}

test "queries page through the lines and pick fields" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try expectOk(try f.batch(&.{
        .{ .cmdline = "sub-insert --after; sub-insert --after; sub-insert --after" },
        .{ .cmdline = "sub-set -t 3 --text third" },
    }, true));

    const first = try f.run(&.{ "sub-list", "--limit", "2" }, .{});
    try expectOk(first);
    const page = first.get("result").?.object;
    try testing.expectEqual(@as(i64, 3), page.get("total").?.integer);
    try testing.expectEqual(@as(i64, 2), page.get("count").?.integer);
    try testing.expectEqual(@as(i64, 2), page.get("next_offset").?.integer);
    try testing.expectEqual(@as(i64, 1), page.get("events").?.array.items[0].object.get("index").?.integer);
    // A query takes no snapshot: no `changes`.
    try testing.expect(first.get("changes") == null);

    const rest = try f.run(&.{ "sub-list", "--offset", "2", "--fields", "index,text,cps" }, .{});
    const last = rest.get("result").?.object;
    try testing.expect(last.get("next_offset").? == .null);
    const event = last.get("events").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 3), event.get("index").?.integer);
    try testing.expectEqualStrings("third", event.get("text").?.string);
    try testing.expect(event.get("cps") != null);
    try testing.expect(event.get("start") == null);

    const bad = try f.run(&.{ "sub-list", "--fields", "index,bogus" }, .{});
    try testing.expectEqualStrings("command_error", errorCode(bad));

    const state = try f.run(&.{"state"}, .{});
    const info = state.get("result").?.object;
    try testing.expectEqual(@as(i64, 3), info.get("events").?.integer);
    try testing.expect(info.get("dirty").?.bool);
}

fn texts(f: *Fixture) ![]const []const u8 {
    const arena = f.arena_state.allocator();
    const events = f.api.subs.events();
    const out = try arena.alloc([]const u8, events.len());
    for (out, 0..) |*text, i| text.* = events.get(i).text;
    return out;
}

test "the command extensions for scripts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // sub-insert --at keeps time order and fills the line in.
    try expectOk(try f.run(&.{ "sub-insert", "--at", "5000", "--duration", "1000", "--text", "B" }, .{}));
    try expectOk(try f.run(&.{ "sub-insert", "--at", "1000", "--text", "A", "--actor", "Ann" }, .{}));
    try expectOk(try f.run(&.{ "sub-insert", "--at", "9000", "--text", "C" }, .{}));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "B", "C" }), try texts(&f));
    const b = f.api.subs.events().get(1);
    try testing.expectEqual(@as(i64, 5000), b.start);
    try testing.expectEqual(@as(i64, 6000), b.end);
    try testing.expectEqualStrings("Ann", f.api.subs.events().get(0).actor);

    // --literal keeps braces; templates still see the old values.
    try expectOk(try f.run(&.{ "sub-set", "-t", "1", "--literal", "--text", "{\\i1}A{\\i0}" }, .{}));
    try testing.expectEqualStrings("{\\i1}A{\\i0}", f.api.subs.events().get(0).text);
    try expectOk(try f.run(&.{ "sub-set", "-t", "2", "--text", "{text}!", "--duration", "500", "--margin-vertical", "40", "--effect", "fx" }, .{}));
    try testing.expectEqualStrings("B!", b.text);
    try testing.expectEqual(@as(i64, 5500), b.end);
    try testing.expectEqual(@as(i32, 40), b.margin_vertical);
    try testing.expectEqualStrings("fx", b.effect);
    const both = try f.run(&.{ "sub-set", "-t", "2", "-e", "6000", "--duration", "500" }, .{});
    try testing.expectEqualStrings("usage", errorCode(both));

    // sub-shift --by is relative even without a sign; --to anchors the first line.
    try expectOk(try f.run(&.{ "sub-shift", "-t", "all", "--by", "100" }, .{}));
    try testing.expectEqual(@as(i64, 1100), f.api.subs.events().get(0).start);
    try expectOk(try f.run(&.{ "sub-shift", "-t", "2..3", "--to", "6000" }, .{}));
    try testing.expectEqual(@as(i64, 6000), b.start);
    try testing.expectEqual(@as(i64, 10000), f.api.subs.events().get(2).start);

    // sub-move --to-line, clamped to the end of the list.
    try expectOk(try f.run(&.{ "sub-move", "-t", "1", "--to-line", "3" }, .{}));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "B!", "C", "{\\i1}A{\\i0}" }), try texts(&f));

    // A dry run cannot take back a save or an undo.
    const save = try f.run(&.{ "save-as", "-p", "x.ass" }, .{ .dry_run = true });
    try testing.expectEqualStrings("usage", errorCode(save));
    const undo = try f.run(&.{"undo"}, .{ .dry_run = true });
    try testing.expectEqualStrings("usage", errorCode(undo));
}

test "lines can be picked by time" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectOk(try f.run(&.{ "sub-insert", "--at", "1000", "--duration", "2000", "--text", "A" }, .{}));
    try expectOk(try f.run(&.{ "sub-insert", "--at", "2500", "--duration", "2000", "--text", "B" }, .{}));
    try expectOk(try f.run(&.{ "sub-insert", "--at", "8000", "--duration", "1000", "--text", "C" }, .{}));

    const overlap = (try f.run(&.{ "sub-list", "-t", "at=2600", "--fields", "index" }, .{})).get("result").?.object;
    try testing.expectEqual(@as(i64, 2), overlap.get("total").?.integer);
    const later = (try f.run(&.{ "sub-list", "-t", "at=0:08.500", "--fields", "text" }, .{})).get("result").?.object;
    try testing.expectEqualStrings("C", later.get("events").?.array.items[0].object.get("text").?.string);

    try expectOk(try f.run(&.{ "sub-select", "nearest=6500" }, .{}));
    try testing.expectEqualDeep(@as([]const usize, &.{2}), f.api.subs.selectedIndexes());

    const bad = try f.run(&.{ "sub-list", "-t", "at=soon" }, .{});
    try testing.expectEqualStrings("command_error", errorCode(bad));
}

test "styles and script info" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectOk(try f.run(&.{ "sub-insert", "--at", "0", "--text", "x" }, .{}));
    const styles = f.api.subs.styles();
    const base = styles.get(0).name;

    try expectOk(try f.run(&.{ "style-add", "Sign", "--from", base, "--alignment", "8", "--bold", "yes", "--primary-color", "#FFFF00" }, .{}));
    const sign = styles.getByName("Sign").?;
    try testing.expectEqual(@as(i32, 8), sign.alignment);
    try testing.expect(sign.bold);
    try testing.expectEqual(@as(u8, 0), sign.primary_color.blue);
    try testing.expectEqualStrings("already_exists", if (std.mem.indexOf(u8, errorMessage(try f.run(&.{ "style-add", "Sign" }, .{})), "already exists") != null) "already_exists" else "missing");

    try expectOk(try f.run(&.{ "style-set", "Sign", "--size", "60", "--outline", "2.5" }, .{}));
    try testing.expectEqual(@as(i32, 60), sign.font_size);
    try testing.expectEqualStrings("unavailable", errorCode(try f.run(&.{ "style-set", "Sign" }, .{})));
    try testing.expectEqualStrings("command_error", errorCode(try f.run(&.{ "style-set", "Nope", "--size", "1" }, .{})));

    // Renaming follows the lines; deleting a used style needs a decision.
    try expectOk(try f.run(&.{ "sub-set", "-t", "1", "--style", "Sign" }, .{}));
    try expectOk(try f.run(&.{ "style-rename", "Sign", "Title" }, .{}));
    try testing.expectEqualStrings("Title", f.api.subs.events().get(0).style_name);
    try testing.expectEqualStrings("command_error", errorCode(try f.run(&.{ "style-delete", "Title" }, .{})));
    try expectOk(try f.run(&.{ "style-clone", "Title", "Title2" }, .{}));
    try testing.expectEqualStrings("Title2", styles.get(2).name);
    try expectOk(try f.run(&.{ "style-move", "Title2", "--to", "1" }, .{}));
    try testing.expectEqualStrings("Title2", styles.get(0).name);
    try expectOk(try f.run(&.{ "style-delete", "Title", "--replace-with", "Title2" }, .{}));
    try testing.expectEqualStrings("Title2", f.api.subs.events().get(0).style_name);
    try testing.expect(styles.getByName("Title") == null);

    // Script info.
    try expectOk(try f.run(&.{ "info-set", "Title", "Episode 1" }, .{}));
    try testing.expectEqualStrings("Episode 1", f.api.subs.scriptInfo().get("Title").?);
    try expectOk(try f.run(&.{ "info-unset", "Title" }, .{}));
    try testing.expect(f.api.subs.scriptInfo().get("Title") == null);
    try expectOk(try f.run(&.{ "info-set-resolution", "640", "360" }, .{}));
    const size_before = styles.get(0).font_size;
    try expectOk(try f.run(&.{ "info-set-resolution", "1280", "720", "--rescale" }, .{}));
    try testing.expectEqualStrings("1280", f.api.subs.scriptInfo().get("PlayResX").?);
    try testing.expectEqual(size_before * 2, styles.get(0).font_size);
}

fn errorMessage(envelope: std.json.ObjectMap) []const u8 {
    return envelope.get("error").?.object.get("message").?.string;
}

test "find and replace" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectOk(try f.run(&.{ "sub-insert", "--at", "0", "--text", "the colour of the sea" }, .{}));
    try expectOk(try f.run(&.{ "sub-insert", "--at", "3000", "--text", "Colour me\\Nsurprised" }, .{}));
    try expectOk(try f.run(&.{ "sub-insert", "--at", "6000", "--text", "nothing here" }, .{}));

    const found = (try f.run(&.{ "sub-find", "colour", "--select" }, .{})).get("result").?.object;
    try testing.expectEqual(@as(i64, 2), found.get("count").?.integer);
    try testing.expectEqualStrings("Colour", found.get("matches").?.array.items[1].object.get("match").?.string);
    try testing.expectEqualDeep(@as([]const usize, &.{ 0, 1 }), f.api.subs.selectedIndexes());
    const exact = (try f.run(&.{ "sub-find", "colour", "--case-sensitive" }, .{})).get("result").?.object;
    try testing.expectEqual(@as(i64, 1), exact.get("count").?.integer);
    try testing.expectEqualStrings("command_error", errorCode(try f.run(&.{ "sub-find", "(", "--regex" }, .{})));

    // Literal replacement keeps backslashes; regex replacement expands groups.
    try expectOk(try f.run(&.{ "sub-replace", "colour", "color" }, .{}));
    try testing.expectEqualStrings("the color of the sea", f.api.subs.events().get(0).text);
    try expectOk(try f.run(&.{ "sub-replace", "--regex", "(\\w+) me", "\\1 you", "-t", "2" }, .{}));
    try testing.expectEqualStrings("color you\\Nsurprised", f.api.subs.events().get(1).text);
    try testing.expectEqualStrings("unavailable", errorCode(try f.run(&.{ "sub-replace", "zebra", "x" }, .{})));
}

test "position and transform tags" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectOk(try f.run(&.{ "sub-insert", "--at", "0", "--text", "{\\b1\\frz10}Hello" }, .{}));
    const event = f.api.subs.events().get(0);

    try expectOk(try f.run(&.{ "sub-tag", "-t", "1", "--pos", "640,80", "--frz", "15" }, .{}));
    try testing.expect(std.mem.indexOf(u8, event.text, "\\pos(640.00,80.00)") != null);
    try testing.expect(std.mem.indexOf(u8, event.text, "\\frz15.0") != null);
    try testing.expect(std.mem.indexOf(u8, event.text, "\\frz10") == null);
    try testing.expect(std.mem.endsWith(u8, event.text, "\\b1}Hello"));

    try expectOk(try f.run(&.{ "sub-tag", "-t", "1", "--clear", "pos,frz" }, .{}));
    try testing.expectEqualStrings("{\\b1}Hello", event.text);
    try testing.expectEqualStrings("command_error", errorCode(try f.run(&.{ "sub-tag", "-t", "1", "--pos", "640" }, .{})));
    try testing.expectEqualStrings("unavailable", errorCode(try f.run(&.{ "sub-tag", "-t", "1" }, .{})));
}

test "options" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const got = (try f.run(&.{ "option-get", "subs.default_duration" }, .{})).get("result").?.object;
    try testing.expect(got.get("value").? == .integer);

    try expectOk(try f.run(&.{ "option-set", "subs.default_duration", "1500" }, .{}));
    try testing.expectEqual(@as(i64, 1500), f.api.cfg.opt.getInt("subs.default_duration"));
    try expectOk(try f.run(&.{ "sub-insert", "--after" }, .{}));
    const event = f.api.subs.events().get(0);
    try testing.expectEqual(@as(i64, 1500), event.end - event.start);

    try testing.expectEqualStrings("command_error", errorCode(try f.run(&.{ "option-set", "subs.default_duration", "long" }, .{})));
    try testing.expectEqualStrings("command_error", errorCode(try f.run(&.{ "option-get", "no.such.option" }, .{})));
    // Nothing without a video, and the message says what to do.
    const frames = try f.run(&.{"video-frames"}, .{});
    try testing.expectEqualStrings("unavailable", errorCode(frames));
}

test "a disabled command says how to enable it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const seek = try f.run(&.{ "seek", "-p", "1000" }, .{});
    try testing.expectEqualStrings("unavailable", errorCode(seek));
    try testing.expect(std.mem.indexOf(u8, seek.get("error").?.object.get("hint").?.string, "load-video") != null);

    try expectOk(try f.run(&.{ "show-widget", "spectrogram", "--mode", "hide" }, .{}));
    const zoom = try f.run(&.{ "audio-zoom-view", "-d", "2" }, .{});
    try testing.expect(std.mem.indexOf(u8, zoom.get("error").?.object.get("hint").?.string, "show-widget spectrogram") != null);
}
