//! Behaviour tests of the subtitle editing commands, driven through
//! `api.cmd.runCmdlineSync` on the common [`Fixture`] (a real `Api` plus the
//! scriptable [`FakeGui`]).
//!
//! The cases follow the Python commands' observable behaviour: event order,
//! timestamps, text/notes, selection and the number of undo steps each
//! command leaves behind.

const std = @import("std");

const api = @import("api");
const fmt = @import("fmt");
const util = @import("util");

const cmd = @import("root.zig");
const Fixture = @import("common/test_util.zig").Fixture;

const testing = std.testing;

/// Runs a command line and asserts that it succeeded.
fn run(f: *Fixture, cmdline: []const u8) !void {
    const ok = try f.api.cmd.runCmdlineSync(cmdline);
    if (!ok) {
        std.debug.print("command failed: {s}\n", .{cmdline});
        return error.CommandFailed;
    }
}

/// Runs a command line that is expected to fail; returns the log lines.
fn runFailing(f: *Fixture, cmdline: []const u8) !void {
    const ok = try f.api.cmd.runCmdlineSync(cmdline);
    try testing.expect(!ok);
}

fn registerAll(f: *Fixture) !void {
    for (cmd.all) |command| try f.api.cmd.register(command, .core);
}

/// Text of every event, joined with `|`.
fn eventTexts(f: *Fixture, gpa: std.mem.Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    for (f.api.subs.events().slice(), 0..) |event, i| {
        if (i != 0) try aw.writer.writeByte('|');
        try aw.writer.writeAll(event.text);
    }
    return aw.toOwnedSlice();
}

fn expectTexts(f: *Fixture, expected: []const u8) !void {
    const texts = try eventTexts(f, testing.allocator);
    defer testing.allocator.free(texts);
    try testing.expectEqualStrings(expected, texts);
}

/// `start,end` pairs joined with `|`, to compare timing in one assertion.
fn eventTimes(f: *Fixture, gpa: std.mem.Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    for (f.api.subs.events().slice(), 0..) |event, i| {
        if (i != 0) try aw.writer.writeByte('|');
        try aw.writer.print("{d}-{d}", .{ event.start, event.end });
    }
    return aw.toOwnedSlice();
}

fn expectTimes(f: *Fixture, expected: []const u8) !void {
    const times = try eventTimes(f, testing.allocator);
    defer testing.allocator.free(times);
    try testing.expectEqualStrings(expected, times);
}

fn expectSelection(f: *Fixture, expected: []const usize) !void {
    try testing.expectEqualSlices(usize, expected, f.api.subs.selectedIndexes());
}

/// Adds one event and returns it (owned by the list).
fn addEvent(f: *Fixture, fields: fmt.ass.Event.Fields) !*fmt.ass.Event {
    const event = try fmt.ass.Event.create(testing.allocator, fields);
    try f.api.subs.events().append(event);
    return event;
}

fn eventCount(f: *Fixture) usize {
    return f.api.subs.events().len();
}

/// Fresh fixture with every command registered and an empty buffer that has a
/// baseline undo state (so each command's own step can be counted).
fn setup(f: *Fixture) !void {
    try f.init();
    try f.api.subs.unload();
    try registerAll(f);
}

fn teardown(f: *Fixture) void {
    f.deinit();
}

// ---------------------------------------------------------------- sub-insert

test "sub-insert --after creates a default-duration line and selects it" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    try run(&f, "sub-insert --after");
    try testing.expectEqual(@as(usize, 1), f.api.subs.events().len());
    try expectTimes(&f, "0-2000");
    try expectSelection(&f, &.{0});
    // The first style names the new line.
    try testing.expectEqualStrings(f.api.subs.defaultStyleName(), f.api.subs.events().get(0).style_name);

    // After the first line the new one follows it.
    try run(&f, "sub-insert --after");
    try expectTimes(&f, "0-2000|2000-4000");
    try expectSelection(&f, &.{1});
}

test "sub-insert --before and --after clamp to the neighbouring line" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 1000, .end = 3000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 3000, .end = 5000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{1});

    // Before the second line, which starts exactly where the first ends: the
    // 2 s default would overlap, so it is clamped to the previous end.
    try run(&f, "sub-insert --before");
    try expectTimes(&f, "1000-3000|3000-3000|3000-5000");
    try expectSelection(&f, &.{1});

    // Remove it again and insert after the first line instead.
    try run(&f, "sub-delete -t 2");
    try f.api.subs.setSelectedIndexes(&.{0});
    try run(&f, "sub-insert --after");
    try expectTimes(&f, "1000-3000|3000-3000|3000-5000");
    try expectSelection(&f, &.{1});
}

test "sub-insert into an empty file starts at zero" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    try run(&f, "sub-insert --before");
    try expectTimes(&f, "0-2000");

    f.api.subs.events().clear();
    try run(&f, "sub-insert --after");
    try expectTimes(&f, "0-2000");
}

test "sub-insert honours --no-align and subs.default_duration" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    try f.api.cfg.opt.put("subs.default_duration", .{ .integer = 500 });
    try run(&f, "sub-insert --after --no-align");
    try expectTimes(&f, "0-500");
}

// ---------------------------------------------------------------- sub-delete

test "sub-delete removes the target ranges" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    try f.fillEvents(&.{ .{ 0, 100 }, .{ 100, 200 }, .{ 200, 300 }, .{ 300, 400 } });
    try f.api.subs.setSelectedIndexes(&.{ 1, 2 });
    try run(&f, "sub-delete");
    try expectTimes(&f, "0-100|300-400");

    try run(&f, "sub-delete -t 2");
    try testing.expectEqual(@as(usize, 1), f.api.subs.events().len());
    try expectTimes(&f, "0-100");

    try run(&f, "sub-delete -t 1");
    try testing.expectEqual(@as(usize, 0), f.api.subs.events().len());

    // Nothing selected: the command reports itself unavailable.
    try runFailing(&f, "sub-delete");
}

// ----------------------------------------------------------------- sub-clone

test "sub-clone interleaves the copies after their sources" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "a" });
    _ = try addEvent(&f, .{ .start = 100, .end = 200, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    try run(&f, "sub-clone -t all");
    try expectTexts(&f, "a|a|b|b");
    try expectSelection(&f, &.{ 1, 3 });

    try run(&f, "sub-duplicate -t 1");
    try expectTexts(&f, "a|a|a|b|b");
    try expectSelection(&f, &.{1});
}

// ----------------------------------------------------------------- sub-merge

test "sub-merge keeps the first line and extends it to the last end" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "b" });
    _ = try addEvent(&f, .{ .start = 2000, .end = 3000, .text = "c" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    // Only the first two are selected, so the merged line ends at the second
    // one's end; the untouched third line stays.
    try run(&f, "sub-merge");
    try expectTexts(&f, "a|c");
    try expectTimes(&f, "0-2000|2000-3000");
    try expectSelection(&f, &.{0});
}

test "sub-merge --concat uses the separators" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = " a\\N", .note = "n1" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "b ", .note = "n2" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    try run(&f, "sub-merge --concat --separator=space");
    // `strip_whitespace` turns `\N` into a newline, then strips.
    try testing.expectEqualStrings("a b", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("n1 n2", f.api.subs.events().get(0).note);

    // newline keeps the hard break
    f.api.subs.events().clear();
    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });
    try run(&f, "sub-join --concat --separator=newline");
    try testing.expectEqualStrings("a\\Nb", f.api.subs.events().get(0).text);

    // none concatenates verbatim
    f.api.subs.events().clear();
    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a\\N" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });
    try run(&f, "sub-merge --concat --separator=none");
    try testing.expectEqualStrings("a\\Nb", f.api.subs.events().get(0).text);
}

test "sub-merge with one line uses the next one" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try run(&f, "sub-merge --concat --separator=space");
    try expectTexts(&f, "a b");
    try expectTimes(&f, "0-2000");

    // A lone last line has nothing to merge with.
    try runFailing(&f, "sub-merge");
    try expectTexts(&f, "a b");
}

// --------------------------------------------------------- sub-merge-karaoke

test "sub-merge-karaoke inserts \\k tags with one decimal" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a", .note = "1" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2050, .text = "b", .note = "2" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    try run(&f, "sub-merge-karaoke");
    try testing.expectEqualStrings("{\\k100.0}a{\\k105.0}b", f.api.subs.events().get(0).text);
    try testing.expectEqualStrings("12", f.api.subs.events().get(0).note);
    try expectTimes(&f, "0-2050");
    try expectSelection(&f, &.{0});
}

test "sub-merge-karaoke --invisible inserts alpha fades" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 1500, .end = 3000, .text = "b" });
    _ = try addEvent(&f, .{ .start = 3000, .end = 4000, .text = "c" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1, 2 });

    try run(&f, "sub-join-karaoke --invisible");
    try testing.expectEqualStrings(
        "a{\\alpha&HFF&\\t(500,500,\\alpha&H00&)}b{\\alpha&HFF&\\t(2000,2000,\\alpha&H00&)}c",
        f.api.subs.events().get(0).text,
    );
    try expectTimes(&f, "1000-4000");
}

test "sub-merge-karaoke without a target reports unavailable" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    try runFailing(&f, "sub-merge-karaoke");
}

test "sub-merge-karaoke on a non-contiguous selection matches the python command" {
    // Python: `idx = subs[0].index; del events[idx + 1 : idx + len(subs)]` —
    // the count of *selected* lines is removed right after the first one,
    // regardless of the gaps in the selection (see
    // `bubblesub/cmd/karaoke.py`). The expected values below were produced by
    // running the Python command on the same input:
    //   [0, 2]       "{\\k50.0}a{\\k50.0}c"  (0..2500), then "c", "d" remain
    //   [1, 3]       "a", "{\\k50.0}b{\\k50.0}d" (1000..3500), "d"
    //   [0, 1]       "{\\k50.0}a{\\k50.0}b"  (0..1500), then "c", "d"
    //   [2, 3]       "{\\k50.0}c{\\k50.0}d"  (2000..3500), "a" then "b"
    const Case = struct {
        selection: []const usize,
        texts: []const u8,
        times: []const u8,
    };
    const cases = [_]Case{
        .{ .selection = &.{ 0, 2 }, .texts = "{\\k50.0}a{\\k50.0}c|c|d", .times = "0-2500|2000-2500|3000-3500" },
        .{ .selection = &.{ 1, 3 }, .texts = "a|{\\k50.0}b{\\k50.0}d|d", .times = "0-500|1000-3500|3000-3500" },
        .{ .selection = &.{ 0, 1 }, .texts = "{\\k50.0}a{\\k50.0}b|c|d", .times = "0-1500|2000-2500|3000-3500" },
        .{ .selection = &.{ 2, 3 }, .texts = "a|b|{\\k50.0}c{\\k50.0}d", .times = "0-500|1000-1500|2000-3500" },
    };

    for (cases) |case| {
        var f: Fixture = undefined;
        try setup(&f);
        defer teardown(&f);

        _ = try addEvent(&f, .{ .start = 0, .end = 500, .text = "a", .note = "0" });
        _ = try addEvent(&f, .{ .start = 1000, .end = 1500, .text = "b", .note = "1" });
        _ = try addEvent(&f, .{ .start = 2000, .end = 2500, .text = "c", .note = "2" });
        _ = try addEvent(&f, .{ .start = 3000, .end = 3500, .text = "d", .note = "3" });
        try f.api.subs.setSelectedIndexes(case.selection);

        try run(&f, "sub-merge-karaoke");
        try expectTexts(&f, case.texts);
        try expectTimes(&f, case.times);
        // The merged line is `subs[0]`, i.e. the first *selected* index.
        try expectSelection(&f, &.{case.selection[0]});
    }
}

test "sub-merge-karaoke on a single line keeps it and deletes nothing" {
    // `del events[idx + 1 : idx + 1]` is a no-op in Python.
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 500, .text = "a", .note = "0" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 1500, .text = "b", .note = "1" });
    try f.api.subs.setSelectedIndexes(&.{1});

    try run(&f, "sub-merge-karaoke");
    try expectTexts(&f, "a|{\\k50.0}b");
    try expectTimes(&f, "0-500|1000-1500");
    try expectSelection(&f, &.{1});
}

// --------------------------------------------------------- sub-split-karaoke

test "sub-split-karaoke creates one line per syllable" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "{\\k10}a{\\k20}b", .note = "n" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try run(&f, "sub-split-karaoke");
    try expectTexts(&f, "a|b");
    try expectTimes(&f, "0-100|100-300");
    try testing.expectEqualStrings("n", f.api.subs.events().get(0).note);
    try testing.expectEqualStrings("", f.api.subs.events().get(1).note);
    try expectSelection(&f, &.{ 0, 1 });

    // The end never exceeds the original end.
    f.api.subs.events().clear();
    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "{\\k10}a{\\k20}b" });
    try f.api.subs.setSelectedIndexes(&.{0});
    try run(&f, "sub-split-karaoke");
    try expectTexts(&f, "a|b");
    try expectTimes(&f, "0-100|100-100");
}

test "sub-split-karaoke skips lines without karaoke tags" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "plain" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try run(&f, "sub-split-karaoke");
    try expectTexts(&f, "plain");
    try expectSelection(&f, &.{});
}

test "sub-split-karaoke reports malformed tags as a command error" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "{\\k10}a{\\bogus}" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try runFailing(&f, "sub-split-karaoke");
    try expectTexts(&f, "{\\k10}a{\\bogus}");
}

// -------------------------------------------------------------- sub-split

test "sub-split cuts the target lines at the position" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 2000, .end = 4000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    try run(&f, "sub-split --no-align -p 500ms");
    try expectTimes(&f, "0-500|500-1000|2000-4000");
    try expectTexts(&f, "a|a|b");
    try expectSelection(&f, &.{ 0, 1 });

    // A position outside every line changes nothing.
    try run(&f, "sub-split --no-align -p 1500ms");
    try expectTimes(&f, "0-500|500-1000|2000-4000");
}

// -------------------------------------------------------------- sub-move

test "sub-move --above moves the selected ranges up" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "a" });
    _ = try addEvent(&f, .{ .start = 100, .end = 200, .text = "b" });
    _ = try addEvent(&f, .{ .start = 200, .end = 300, .text = "c" });
    try f.api.subs.setSelectedIndexes(&.{2});

    try run(&f, "sub-move --above");
    try expectTexts(&f, "a|c|b");
    try expectSelection(&f, &.{1});

    // The first line cannot move further up.
    try runFailing(&f, "sub-move --above -t 1");
    try expectTexts(&f, "a|c|b");
}

test "sub-move --below moves the selected ranges down" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "a" });
    _ = try addEvent(&f, .{ .start = 100, .end = 200, .text = "b" });
    _ = try addEvent(&f, .{ .start = 200, .end = 300, .text = "c" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try run(&f, "sub-move --below");
    try expectTexts(&f, "b|a|c");
    try expectSelection(&f, &.{1});

    try runFailing(&f, "sub-move --below -t 3");
    try expectTexts(&f, "b|a|c");
}

test "sub-move --gui asks for the target line" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "a" });
    _ = try addEvent(&f, .{ .start = 100, .end = 200, .text = "b" });
    _ = try addEvent(&f, .{ .start = 200, .end = 300, .text = "c" });
    try f.api.subs.setSelectedIndexes(&.{0});

    f.gui.move_position = 2;
    try run(&f, "sub-move --gui");
    try expectTexts(&f, "b|c|a");
    try expectSelection(&f, &.{2});
    try testing.expectEqualSlices(usize, &.{0}, f.gui.move_indexes.items);

    // Dismissing the dialog cancels the command.
    f.gui.move_position = null;
    try runFailing(&f, "sub-move --gui -t 1");
    try expectTexts(&f, "b|c|a");
}

// -------------------------------------------------------------- sub-sort

test "sub-sort orders every style" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    const build = struct {
        fn call(fixture: *Fixture) !void {
            fixture.api.subs.events().clear();
            _ = try addEvent(fixture, .{ .start = 300, .end = 400, .text = "c", .actor = "z", .style_name = "B", .layer = 2 });
            _ = try addEvent(fixture, .{ .start = 100, .end = 500, .text = "a", .actor = "y", .style_name = "C", .layer = 1 });
            _ = try addEvent(fixture, .{ .start = 200, .end = 300, .text = "b", .actor = "x", .style_name = "A", .layer = 3 });
            try fixture.api.subs.setSelectedIndexes(&.{ 0, 1, 2 });
        }
    };

    try build.call(&f);
    try run(&f, "sub-sort");
    try expectTexts(&f, "a|b|c");

    try build.call(&f);
    try run(&f, "sub-sort --style=end");
    try expectTexts(&f, "b|c|a");

    try build.call(&f);
    try run(&f, "sub-sort -s actor");
    try expectTexts(&f, "b|a|c");

    try build.call(&f);
    try run(&f, "sub-sort -s style");
    try expectTexts(&f, "b|c|a");

    try build.call(&f);
    try run(&f, "sub-sort -s layer");
    try expectTexts(&f, "a|c|b");
}

test "sub-sort sorts each selected run separately" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 100, .end = 200, .text = "a" });
    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "b" });
    _ = try addEvent(&f, .{ .start = 500, .end = 600, .text = "c" });
    _ = try addEvent(&f, .{ .start = 400, .end = 500, .text = "d" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1, 2, 3 });

    try run(&f, "sub-sort");
    try expectTexts(&f, "b|a|d|c");

    // An empty file disables the command.
    f.api.subs.events().clear();
    try runFailing(&f, "sub-sort");
}

// ------------------------------------------------------------ sub-stretch

test "sub-stretch rescales the whole selection" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 3000, .end = 4000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    try run(&f, "sub-stretch --no-align -s 0ms -e 1000ms");
    try expectTimes(&f, "0-500|1000-1500");
    try expectTexts(&f, "a|b");

    // A single line has nowhere to scale to (Python divided by zero).
    f.api.subs.events().clear();
    _ = try addEvent(&f, .{ .start = 10, .end = 20, .text = "a" });
    try f.api.subs.setSelectedIndexes(&.{0});
    try runFailing(&f, "sub-stretch --no-align -s 0ms -e 1000ms");
    try expectTimes(&f, "10-20");
}

// -------------------------------------------------------------- sub-shift

test "sub-shift adds the relative delta from the dialog" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 2000, .end = 3000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    f.gui.shift = .{ .value = 500, .is_relative = true };
    try run(&f, "sub-shift --no-align");
    try expectTimes(&f, "1500-2500|2500-3500");
    try testing.expectEqual(@as(usize, 1), f.gui.shift_requests);

    // An absolute time moves the first line to that time.
    f.gui.shift = .{ .value = 100, .is_relative = false };
    try run(&f, "sub-shift --no-align");
    try expectTimes(&f, "100-1100|1100-2100");

    // A negative delta works too.
    f.gui.shift = .{ .value = -100, .is_relative = true };
    try run(&f, "sub-shift --no-align");
    try expectTimes(&f, "0-1000|1000-2000");

    // Dismissing the dialog cancels.
    f.gui.shift = null;
    try runFailing(&f, "sub-shift");
    try expectTimes(&f, "0-1000|1000-2000");
}

// ---------------------------------------------------------------- sub-set

test "sub-set updates every parameter" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "old", .note = "n", .actor = "act", .style_name = "Style" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try run(&f, "sub-set --text=new --note=n2 --actor=a2 --style=s2 --comment --layer=7");
    const event = f.api.subs.events().get(0);
    try testing.expectEqualStrings("new", event.text);
    try testing.expectEqualStrings("n2", event.note);
    try testing.expectEqualStrings("a2", event.actor);
    try testing.expectEqualStrings("s2", event.style_name);
    try testing.expect(event.is_comment);
    try testing.expectEqual(@as(i32, 7), event.layer);

    try run(&f, "sub-set --no-comment");
    try testing.expect(!f.api.subs.events().get(0).is_comment);

    try run(&f, "sub-set --no-align -s 500ms -e 1500ms");
    try expectTimes(&f, "500-1500");

    // Relative timestamps use the current values as their origin.
    try run(&f, "sub-set --no-align -s +100ms -e=-100ms");
    try expectTimes(&f, "600-1400");
}

test "sub-set expands the {text} style templates" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "old", .note = "n", .actor = "act", .style_name = "Style" });
    try f.api.subs.setSelectedIndexes(&.{0});

    try run(&f, "sub-set --text={text}! --note=[{actor}] --actor={style} --style={note}");
    const event = f.api.subs.events().get(0);
    try testing.expectEqualStrings("old!", event.text);
    try testing.expectEqualStrings("[act]", event.note);
    try testing.expectEqualStrings("Style", event.actor);
    try testing.expectEqualStrings("n", event.style_name);

    // An unknown field is reported like Python's KeyError.
    try runFailing(&f, "sub-set --text={nope}");

    // An empty selection reports itself unavailable.
    f.api.subs.events().clear();
    try runFailing(&f, "sub-set --text=x");
}

// ------------------------------------------------------------- sub-select

test "sub-select resolves every expression" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    try f.fillEvents(&.{ .{ 0, 50 }, .{ 100, 150 }, .{ 200, 250 }, .{ 300, 350 } });

    try run(&f, "sub-select all");
    try expectSelection(&f, &.{ 0, 1, 2, 3 });

    try run(&f, "sub-select 2..3");
    try expectSelection(&f, &.{ 1, 2 });

    try run(&f, "sub-select first");
    try expectSelection(&f, &.{0});

    try run(&f, "sub-select last");
    try expectSelection(&f, &.{3});

    try run(&f, "sub-select none");
    try expectSelection(&f, &.{});

    // `one-above` / `one-below` follow the selection.
    if (eventCount(&f) > 0) {
        try f.api.subs.setSelectedIndexes(&.{2});
        try run(&f, "sub-select one-above");
        try expectSelection(&f, &.{1});
        try run(&f, "sub-select one-below");
        try expectSelection(&f, &.{2});
    }

    try runFailing(&f, "sub-select bogus");
}

// ------------------------------------------------------------- clipboard

test "sub-copy writes text, notes, times and whole events" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 1000, .end = 2500, .text = "a", .note = "n1" });
    _ = try addEvent(&f, .{ .start = 3000, .end = 4000, .text = "b", .note = "n2" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    try run(&f, "sub-copy --subject=text");
    try testing.expectEqualStrings("a\nb", f.gui.clipboard_written.?);

    try run(&f, "sub-copy -s notes");
    try testing.expectEqualStrings("n1\nn2", f.gui.clipboard_written.?);

    try run(&f, "sub-copy -s times");
    try testing.expectEqualStrings("00:00:01.000 - 00:00:02.500\n00:00:03.000 - 00:00:04.000", f.gui.clipboard_written.?);

    try run(&f, "sub-copy");
    const ass = f.gui.clipboard_written.?;
    try testing.expect(std.mem.startsWith(u8, ass, "[Events]\n"));
    try testing.expect(std.mem.find(
        u8,
        ass,
        "Dialogue: 0,0:00:01.00,0:00:02.50,,,0,0,0,,{TIME:1000,2500}a{NOTE:n1}",
    ) != null);

    // Nothing selected: unavailable.
    try f.api.subs.setSelectedIndexes(&.{});
    try runFailing(&f, "sub-copy");
}

test "sub-paste inserts the clipboard events before or after the origin" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "a" });
    _ = try addEvent(&f, .{ .start = 200, .end = 300, .text = "b" });

    // Round trip through the clipboard.
    try f.api.subs.setSelectedIndexes(&.{0});
    try run(&f, "sub-copy");

    f.gui.clipboard = f.gui.clipboard_written.?;
    try f.api.subs.setSelectedIndexes(&.{1});
    try run(&f, "sub-paste --after");
    try expectTexts(&f, "a|b|a");
    try expectTimes(&f, "0-100|200-300|0-100");
    try expectSelection(&f, &.{2});

    try f.api.subs.setSelectedIndexes(&.{0});
    try run(&f, "sub-paste --before");
    try expectTexts(&f, "a|a|b|a");
    try expectSelection(&f, &.{0});

    // Into an empty file: the origin does not need to exist.
    f.api.subs.events().clear();
    f.api.subs.selected_indexes.clearRetainingCapacity();
    try run(&f, "sub-paste --before");
    try expectTexts(&f, "a");
    try expectTimes(&f, "0-100");

    // An empty clipboard is reported as unavailable.
    f.gui.clipboard = null;
    try runFailing(&f, "sub-paste --before");
}

test "sub-paste-into sets texts, notes and times" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 100, .text = "a", .note = "x" });
    _ = try addEvent(&f, .{ .start = 100, .end = 200, .text = "b", .note = "y" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });

    f.gui.clipboard = "one\ntwo\n\n";
    try run(&f, "sub-paste-into --subject=text");
    try expectTexts(&f, "one|two");

    f.gui.clipboard = "n1\nn2";
    try run(&f, "sub-paste-into -s notes");
    try testing.expectEqualStrings("n1", f.api.subs.events().get(0).note);
    try testing.expectEqualStrings("n2", f.api.subs.events().get(1).note);

    f.gui.clipboard = "00:00:01.000 - 00:00:02.000\n00:00:03.000 - 00:00:04.000";
    try run(&f, "sub-paste-into -s times");
    try expectTimes(&f, "1000-2000|3000-4000");

    // A size mismatch is a hard error.
    f.gui.clipboard = "only-one";
    try runFailing(&f, "sub-paste-into -s text");
    try expectTexts(&f, "one|two");

    // An empty clipboard is only logged.
    f.gui.clipboard = null;
    try run(&f, "sub-paste-into -s text");
    try expectTexts(&f, "one|two");

    // Malformed times are rejected without touching the events.
    f.gui.clipboard = "bad - times\n00:00:03.000 - 00:00:04.000";
    try runFailing(&f, "sub-paste-into -s times");
    try expectTimes(&f, "1000-2000|3000-4000");
}

// ----------------------------------------------------------------- undo

test "each editing command leaves exactly one undo step" {
    var f: Fixture = undefined;
    try setup(&f);
    defer teardown(&f);

    _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "a" });
    _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "b" });
    try f.api.subs.setSelectedIndexes(&.{ 0, 1 });
    // The baseline: the state with the two events in place.
    try testing.expect(f.api.undo.push());
    const baseline = f.api.undo.depth();

    try run(&f, "sub-set --text=x");
    try testing.expectEqual(baseline + 1, f.api.undo.depth());
    try expectTexts(&f, "x|x");

    try f.api.undo.undo();
    try expectTexts(&f, "a|b");

    try f.api.undo.redo();
    try expectTexts(&f, "x|x");

    // A command that changes nothing does not grow the stack.
    try run(&f, "sub-set --text=x");
    try testing.expectEqual(baseline + 1, f.api.undo.depth());

    // Several commands in one cmdline are separate undo steps.
    f.api.subs.events().clear();
    try f.api.subs.setSelectedIndexes(&.{});
    try testing.expect(f.api.undo.push());
    const empty = f.api.undo.depth();
    try run(&f, "sub-insert --after; sub-insert --after");
    try testing.expectEqual(empty + 2, f.api.undo.depth());
}

test "every editing command undoes in a single step" {
    // `sub-copy` is read-only and pushes nothing (Python has no
    // `undo.capture()` there either).
    const commands = [_][]const u8{
        "sub-clone -t 1",
        "sub-delete -t 1",
        "sub-merge -t all",
        "sub-move --below -t 1",
        "sub-sort -t all",
        "sub-split --no-align -p 1500ms",
        "sub-insert --after",
        "sub-set --text=x",
        "sub-shift --no-align",
        "sub-stretch --no-align -t all -s 0ms -e 500ms",
        "sub-merge-karaoke -t all",
        "sub-split-karaoke -t 1",
        "sub-paste --before",
    };

    for (commands) |cmdline| {
        var f: Fixture = undefined;
        try setup(&f);
        defer teardown(&f);

        // Out of order, so that `sub-sort` has something to do.
        _ = try addEvent(&f, .{ .start = 1000, .end = 2000, .text = "a" });
        _ = try addEvent(&f, .{ .start = 0, .end = 1000, .text = "b" });
        try f.api.subs.setSelectedIndexes(&.{0});
        f.gui.shift = .{ .value = 100, .is_relative = true };
        // An ASS section for `sub-paste`, plain text for `sub-paste-into`.
        f.gui.clipboard = "[Events]\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\nDialogue: 0,0:00:00.00,0:00:01.00,,,0,0,0,,c";
        // Give every command something to do.
        var baseline_texts: []const u8 = "a|b";
        if (std.mem.startsWith(u8, cmdline, "sub-split-karaoke")) {
            try f.api.subs.events().get(0).setText("{\\k10}a");
            baseline_texts = "{\\k10}a|b";
        }
        try testing.expect(f.api.undo.push());
        const before = f.api.undo.depth();

        const ok = try f.api.cmd.runCmdlineSync(cmdline);
        if (!ok) {
            std.debug.print("command failed: {s}\n", .{cmdline});
            return error.CommandFailed;
        }
        try testing.expectEqual(before + 1, f.api.undo.depth());
        try f.api.undo.undo();
        try expectTexts(&f, baseline_texts);
    }
}

// ------------------------------------------------- out of memory (D4)

/// A fresh event list holding four lines `a`..`d` (`start = i * 1000`,
/// `end = start + 500`), built with `gpa`.
fn buildList(gpa: std.mem.Allocator) !*fmt.ass.EventList {
    const list = try fmt.ass.EventList.create(gpa);
    errdefer list.destroy();
    for ("abcd", 0..) |char, i| {
        var text_buf: [1]u8 = .{char};
        const event = try fmt.ass.Event.create(gpa, .{
            .start = @as(i64, @intCast(i)) * 1000,
            .end = @as(i64, @intCast(i)) * 1000 + 500,
            .text = &text_buf,
            .note = "n",
        });
        errdefer event.destroy();
        try list.append(event);
    }
    return list;
}

/// Texts of the list joined with `|`.
fn listTexts(gpa: std.mem.Allocator, list: *const fmt.ass.EventList) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    for (list.slice(), 0..) |event, i| {
        if (i != 0) try aw.writer.writeByte('|');
        try aw.writer.writeAll(event.text);
    }
    return aw.toOwnedSlice();
}

test "sub-sort releases its clones when an allocation fails" {
    const sort = @import("sub_sort.zig");
    // `checkAllAllocationFailures` runs the body once per possible failing
    // allocation and compares the allocator's bytes before/after: a leaked
    // clone or list slot shows up as a byte mismatch (and the test allocator
    // catches it too).
    const Impl = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const list = try buildList(gpa);
            defer list.destroy();
            try sort.sortRange(gpa, list, .start, 0, list.len());
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Impl.run, .{});
}

test "sub-move releases its clones when the final insertion fails" {
    const move = @import("sub_move.zig");
    const Impl = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const list = try buildList(gpa);
            defer list.destroy();
            var out: std.ArrayListUnmanaged(*fmt.ass.Event) = .empty;
            defer out.deinit(gpa);
            const ranges = [_]util.Range{
                .{ .start = 2, .count = 1 },
                .{ .start = 0, .count = 1 },
            };
            try move.moveRangesTo(gpa, list, &ranges, 1, &out);
            // The copies are owned by the list once the insertion succeeded.
            try testing.expectEqual(@as(usize, 4), list.len());
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Impl.run, .{});
}

test "sub-paste releases the pasted events when the insertion fails" {
    const clipboard = @import("sub_clipboard.zig");
    const Impl = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const list = try buildList(gpa);
            defer list.destroy();
            // The events a paste would have parsed out of the clipboard: they
            // are detached and owned by nobody else.
            var events: std.ArrayListUnmanaged(*fmt.ass.Event) = .empty;
            defer events.deinit(gpa);
            var text_buf: [1]u8 = .{'x'};
            try events.ensureTotalCapacity(gpa, 2);
            var made: usize = 0;
            errdefer for (events.items[0..made]) |event| event.destroy();
            for (0..2) |_| {
                const event = try fmt.ass.Event.create(gpa, .{ .text = &text_buf });
                events.appendAssumeCapacity(event);
                made += 1;
            }
            try clipboard.insertPasted(list, 1, events.items);
            try testing.expectEqual(@as(usize, 6), list.len());
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Impl.run, .{});
}

test {
    std.testing.refAllDecls(@This());
}
