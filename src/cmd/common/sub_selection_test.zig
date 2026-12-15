//! Tests of `SubtitlesSelection`: the port of
//! `bubblesub/tests/cmd/common/test_sub_selection.py` (every case) plus the
//! index-syntax edge cases verified against the Python implementation.

const std = @import("std");
const api = @import("api");
const cmd_common = @import("root.zig");
const SubtitlesSelection = cmd_common.SubtitlesSelection;
const testing = std.testing;

const Fixture = @import("test_util.zig").Fixture;

/// Builds `count` events starting every 100 ms (`start = i * 100`,
/// `end = i * 100 + 50`), exactly like the Python test fixture.
fn makeApi(f: *Fixture, count: usize, selection: []const usize, current_pts: i64) !void {
    f.api.subs.events().clear();
    for (0..count) |i| {
        const start: i64 = @intCast(i * 100);
        const event = try @import("fmt").ass.Event.create(testing.allocator, .{
            .start = start,
            .end = start + 50,
        });
        try f.api.subs.events().append(event);
    }
    try f.api.subs.setSelectedIndexes(selection);
    f.api.playback.current_pts = current_pts;
}

/// Compares `get_all_indexes()` with the expected list.
fn expectIndexes(f: *Fixture, expr: []const u8, expected: []const usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var selection: SubtitlesSelection = .{ .api = &f.api, .target = expr };
    const actual = try selection.getAllIndexes(arena);
    testing.expectEqualSlices(usize, expected, actual) catch |err| {
        std.debug.print("target {s}: expected {any}, got {any}\n", .{ expr, expected, actual });
        return err;
    };
}

test "get_all_indexes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // The Python test table: `expr, sub_count, sub_selection, current_pts,
    // expected_indexes` (`sub_selection = null` means "no selection").
    const Case = struct {
        expr: []const u8,
        sub_count: usize,
        selection: ?[]const usize,
        current_pts: ?i64,
        expected: []const usize,
    };
    const cases = [_]Case{
        // basic
        .{ .expr = "none", .sub_count = 3, .selection = null, .current_pts = null, .expected = &.{} },
        .{ .expr = "all", .sub_count = 3, .selection = null, .current_pts = null, .expected = &.{ 0, 1, 2 } },
        .{ .expr = "selected", .sub_count = 3, .selection = &.{}, .current_pts = null, .expected = &.{} },
        .{ .expr = "selected", .sub_count = 3, .selection = &.{0}, .current_pts = null, .expected = &.{0} },
        .{ .expr = "selected", .sub_count = 3, .selection = &.{ 1, 2 }, .current_pts = null, .expected = &.{ 1, 2 } },
        // first/last
        .{ .expr = "first", .sub_count = 3, .selection = null, .current_pts = null, .expected = &.{0} },
        .{ .expr = "last", .sub_count = 3, .selection = null, .current_pts = null, .expected = &.{2} },
        .{ .expr = "first", .sub_count = 0, .selection = null, .current_pts = null, .expected = &.{} },
        .{ .expr = "last", .sub_count = 0, .selection = null, .current_pts = null, .expected = &.{} },
        // specific
        .{ .expr = "1", .sub_count = 2, .selection = null, .current_pts = null, .expected = &.{0} },
        .{ .expr = "2", .sub_count = 2, .selection = null, .current_pts = null, .expected = &.{1} },
        .{ .expr = "0", .sub_count = 2, .selection = null, .current_pts = null, .expected = &.{} },
        .{ .expr = "3", .sub_count = 2, .selection = null, .current_pts = null, .expected = &.{} },
        // comma
        .{ .expr = "1,2", .sub_count = 2, .selection = null, .current_pts = null, .expected = &.{ 0, 1 } },
        .{ .expr = "0,3", .sub_count = 2, .selection = null, .current_pts = null, .expected = &.{} },
        // ranges
        .{ .expr = "2..4", .sub_count = 5, .selection = null, .current_pts = null, .expected = &.{ 1, 2, 3 } },
        .{ .expr = "0..2", .sub_count = 5, .selection = null, .current_pts = null, .expected = &.{ 0, 1 } },
        .{ .expr = "4..6", .sub_count = 5, .selection = null, .current_pts = null, .expected = &.{ 3, 4 } },
        .{ .expr = "4..2", .sub_count = 5, .selection = null, .current_pts = null, .expected = &.{ 1, 2, 3 } },
        // above/below selection
        .{ .expr = "one-above", .sub_count = 3, .selection = &.{ 1, 2 }, .current_pts = null, .expected = &.{0} },
        .{ .expr = "one-above", .sub_count = 3, .selection = &.{}, .current_pts = 0, .expected = &.{0} },
        .{ .expr = "one-above", .sub_count = 3, .selection = &.{}, .current_pts = 1, .expected = &.{0} },
        .{ .expr = "one-above", .sub_count = 3, .selection = &.{}, .current_pts = 100, .expected = &.{1} },
        .{ .expr = "one-above", .sub_count = 3, .selection = &.{}, .current_pts = 101, .expected = &.{1} },
        .{ .expr = "one-below", .sub_count = 3, .selection = &.{ 0, 1 }, .current_pts = null, .expected = &.{2} },
        .{ .expr = "one-below", .sub_count = 3, .selection = &.{}, .current_pts = 0, .expected = &.{0} },
        .{ .expr = "one-below", .sub_count = 3, .selection = &.{}, .current_pts = 1, .expected = &.{1} },
        .{ .expr = "one-below", .sub_count = 3, .selection = &.{}, .current_pts = 100, .expected = &.{1} },
        .{ .expr = "one-below", .sub_count = 3, .selection = &.{}, .current_pts = 101, .expected = &.{2} },
    };

    for (cases) |case| {
        try makeApi(&f, case.sub_count, case.selection orelse &.{}, case.current_pts orelse 0);
        try expectIndexes(&f, case.expr, case.expected);
    }
}

test "index syntax" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try makeApi(&f, 5, &.{}, 0);

    const Case = struct { expr: []const u8, expected: []const usize };
    const cases = [_]Case{
        .{ .expr = "1,2,3", .expected = &.{ 0, 1, 2 } },
        .{ .expr = "1...2", .expected = &.{ 0, 1 } },
        .{ .expr = "1..3,5", .expected = &.{ 0, 1, 2, 4 } },
        .{ .expr = "1..2,4..5", .expected = &.{ 0, 1, 3, 4 } },
        .{ .expr = "0..0", .expected = &.{} },
        .{ .expr = "5..1", .expected = &.{ 0, 1, 2, 3, 4 } },
        // Zero is skipped for single indexes but kept in ranges; duplicates
        // are kept too (Python appends blindly).
        .{ .expr = "1,1", .expected = &.{ 0, 0 } },
        .{ .expr = "01", .expected = &.{0} },
        .{ .expr = "1,0", .expected = &.{0} },
        .{ .expr = "0,0", .expected = &.{} },
    };
    for (cases) |case| try expectIndexes(&f, case.expr, case.expected);

    // Out-of-file indexes are filtered out by `get_all_indexes`.
    try makeApi(&f, 2, &.{}, 0);
    try expectIndexes(&f, "3", &.{});
    try expectIndexes(&f, "0,3", &.{});
    try expectIndexes(&f, "1,2", &.{ 0, 1 });
    try expectIndexes(&f, "2..4", &.{1});
}

test "unknown targets are rejected" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try makeApi(&f, 3, &.{}, 0);

    const targets = [_][]const u8{
        "",    " 1", "1 ",        "1,",   "..1", "1..",        "1-2",     "-1",              "+1",
        "1.2", "1 ", "ONE-ABOVE", "all ", "ALL", "one-above ", "ask-num", "selected-events",
    };
    for (targets) |target| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var selection: SubtitlesSelection = .{ .api = &f.api, .target = target };
        try testing.expectError(error.UnknownSelectionTarget, selection.getAllIndexes(arena_state.allocator()));
        try testing.expectEqualStrings(
            try std.fmt.allocPrint(arena_state.allocator(), "unknown selection target: \"{s}\"", .{target}),
            selection.message,
        );
        // `makes_sense` cannot raise: an unknown target is simply unavailable.
        try testing.expect(!selection.makesSense());
    }

    // `1..2..3` is index syntax Python cannot interpret (`AssertionError`).
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var selection: SubtitlesSelection = .{ .api = &f.api, .target = "1..2..3" };
    try testing.expectError(error.MalformedIndexList, selection.getAllIndexes(arena_state.allocator()));
    try testing.expect(!selection.makesSense());
}

test "makes_sense" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Empty file: only the targets that do not need lines make sense.
    try makeApi(&f, 0, &.{}, 0);
    for ([_][]const u8{ "all", "none" }) |target| {
        var selection: SubtitlesSelection = .{ .api = &f.api, .target = target };
        try testing.expect(selection.makesSense());
    }
    for ([_][]const u8{ "first", "last", "one-above", "one-below", "ask-number", "ask-time", "selected", "1" }) |target| {
        var selection: SubtitlesSelection = .{ .api = &f.api, .target = target };
        testing.expect(!selection.makesSense()) catch |err| {
            std.debug.print("target {s} should not make sense in an empty file\n", .{target});
            return err;
        };
    }

    // With lines, everything but a missing selection and out-of-range indexes
    // makes sense.
    try makeApi(&f, 3, &.{}, 0);
    for ([_][]const u8{ "first", "last", "one-above", "one-below", "ask-number", "ask-time", "1", "3", "1..2" }) |target| {
        var selection: SubtitlesSelection = .{ .api = &f.api, .target = target };
        testing.expect(selection.makesSense()) catch |err| {
            std.debug.print("target {s} should make sense\n", .{target});
            return err;
        };
    }
    for ([_][]const u8{ "selected", "0", "4", "0..0" }) |target| {
        var selection: SubtitlesSelection = .{ .api = &f.api, .target = target };
        testing.expect(!selection.makesSense()) catch |err| {
            std.debug.print("target {s} should not make sense\n", .{target});
            return err;
        };
    }

    try makeApi(&f, 3, &.{1}, 0);
    var selected: SubtitlesSelection = .{ .api = &f.api, .target = "selected" };
    try testing.expect(selected.makesSense());
}

test "get_indexes drops stale indexes and get_subtitles returns events" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try makeApi(&f, 3, &.{ 0, 2 }, 0);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var selection: SubtitlesSelection = .{ .api = &f.api, .target = "all" };
    const indexes = try selection.getIndexes(arena);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, indexes);

    const events = try selection.getSubtitles(arena);
    try testing.expectEqual(@as(usize, 3), events.len);
    try testing.expectEqual(@as(i64, 100), events[1].start);

    var selected: SubtitlesSelection = .{ .api = &f.api, .target = "selected" };
    const selected_events = try selected.getSubtitles(arena);
    try testing.expectEqual(@as(usize, 2), selected_events.len);
    try testing.expectEqual(@as(i64, 200), selected_events[1].start);
}

test "ask-number asks for a 1-based line number" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try makeApi(&f, 5, &.{ 1, 3 }, 0);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var selection: SubtitlesSelection = .{ .api = &f.api, .target = "ask-number" };
    f.gui.ask_number = null;
    try testing.expectError(error.CommandCanceled, selection.getAllIndexes(arena));
    try testing.expectEqual(@as(usize, 1), f.gui.number_requests.items.len);
    const request = f.gui.number_requests.items[0];
    try testing.expectEqualStrings("Line number to jump to:", request.label);
    try testing.expectEqual(@as(i64, 1), request.min);
    try testing.expectEqual(@as(i64, 5), request.max);
    try testing.expectEqual(@as(i64, 2), request.value);

    f.gui.ask_number = 4;
    const indexes = try selection.getAllIndexes(arena);
    try testing.expectEqualSlices(usize, &.{3}, indexes);

    // Without a selection the dialog starts at 0 (no `setIntValue` call).
    try makeApi(&f, 5, &.{}, 0);
    f.gui.number_requests.clearRetainingCapacity();
    f.gui.ask_number = 1;
    _ = try selection.getAllIndexes(arena);
    try testing.expectEqual(@as(i64, 0), f.gui.number_requests.items[0].value);

    // An empty file never asks.
    try makeApi(&f, 0, &.{}, 0);
    f.gui.number_requests.clearRetainingCapacity();
    const empty = try selection.getAllIndexes(arena);
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expectEqual(@as(usize, 0), f.gui.number_requests.items.len);
}

test "ask-time picks the line whose centre is closest" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try makeApi(&f, 3, &.{}, 0);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var selection: SubtitlesSelection = .{ .api = &f.api, .target = "ask-time" };
    f.gui.ask_time = null;
    try testing.expectError(error.CommandCanceled, selection.getAllIndexes(arena));
    const request = f.gui.time_requests.items[0];
    try testing.expectEqual(@as(i64, 0), request.value);
    try testing.expect(!request.relative_checked);
    try testing.expect(!request.show_radio);

    // Centres are 25, 125, 225 ms; 130 is closest to the second line.
    f.gui.ask_time = .{ .value = 130, .is_relative = false };
    try testing.expectEqualSlices(usize, &.{1}, try selection.getAllIndexes(arena));

    f.gui.ask_time = .{ .value = -1000, .is_relative = false };
    try testing.expectEqualSlices(usize, &.{0}, try selection.getAllIndexes(arena));

    f.gui.ask_time = .{ .value = 1_000_000, .is_relative = false };
    try testing.expectEqualSlices(usize, &.{2}, try selection.getAllIndexes(arena));

    // The dialog starts at the first selected line's start.
    try makeApi(&f, 3, &.{2}, 0);
    f.gui.time_requests.clearRetainingCapacity();
    f.gui.ask_time = .{ .value = 0, .is_relative = false };
    _ = try selection.getAllIndexes(arena);
    try testing.expectEqual(@as(i64, 200), f.gui.time_requests.items[0].value);

    // An empty file never asks.
    try makeApi(&f, 0, &.{}, 0);
    f.gui.time_requests.clearRetainingCapacity();
    const empty = try selection.getAllIndexes(arena);
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expectEqual(@as(usize, 0), f.gui.time_requests.items.len);
}

test "one-above and one-below at the edges" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Selection at the first line: `one-above` clamps to 0.
    try makeApi(&f, 3, &.{0}, 0);
    var above: SubtitlesSelection = .{ .api = &f.api, .target = "one-above" };
    try testing.expectEqualSlices(usize, &.{0}, try above.getAllIndexes(arena));

    // Selection at the last line: `one-below` clamps to the last index.
    try makeApi(&f, 3, &.{2}, 0);
    var below: SubtitlesSelection = .{ .api = &f.api, .target = "one-below" };
    try testing.expectEqualSlices(usize, &.{2}, try below.getAllIndexes(arena));

    // Playhead past the end: `one-above` picks the last line, `one-below`
    // falls back to the first.
    try makeApi(&f, 3, &.{}, 1000);
    try testing.expectEqualSlices(usize, &.{2}, try above.getAllIndexes(arena));
    try testing.expectEqualSlices(usize, &.{0}, try below.getAllIndexes(arena));

    // Playhead before the start: `one-above` picks the last line (nothing
    // starts before it), `one-below` the first.
    f.api.playback.current_pts = -100;
    try testing.expectEqualSlices(usize, &.{2}, try above.getAllIndexes(arena));
    try testing.expectEqualSlices(usize, &.{0}, try below.getAllIndexes(arena));

    // An empty file returns index 0 (Python's `len(events) - 1`).
    try makeApi(&f, 0, &.{}, 0);
    try testing.expectEqualSlices(usize, &.{0}, try above.getAllIndexes(arena));
    try testing.expectEqualSlices(usize, &.{0}, try below.getAllIndexes(arena));
}

test "equal start times prefer the later line for one-above" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Two lines share the same start: Python sorts by start (stable) reversed,
    // so `first()` sees the later line first.
    f.api.subs.events().clear();
    for ([_][2]i64{ .{ 100, 150 }, .{ 100, 200 }, .{ 300, 350 } }) |times| {
        try f.api.subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{
            .start = times[0],
            .end = times[1],
        }));
    }
    try f.api.subs.setSelectedIndexes(&.{});
    f.api.playback.current_pts = 150;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var above: SubtitlesSelection = .{ .api = &f.api, .target = "one-above" };
    try testing.expectEqualSlices(usize, &.{1}, try above.getAllIndexes(arena_state.allocator()));
}

test "note targets step through the lines with a note" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Notes on lines 2 and 4 (indexes 1 and 3) of five.
    try makeApi(&f, 5, &.{}, 0);
    try f.api.subs.events().get(1).setNote("check the name");
    try f.api.subs.events().get(3).setNote("timing?");

    try expectIndexes(&f, "with-note", &.{ 1, 3 });
    // Without a selection: the first and the last line with a note.
    try expectIndexes(&f, "note-below", &.{1});
    try expectIndexes(&f, "note-above", &.{3});

    // From the selection; the line with a note itself is not "below" it.
    try f.api.subs.setSelectedIndexes(&.{1});
    try expectIndexes(&f, "note-below", &.{3});
    try expectIndexes(&f, "note-above", &.{});
    try f.api.subs.setSelectedIndexes(&.{ 2, 4 });
    try expectIndexes(&f, "note-below", &.{});
    try expectIndexes(&f, "note-above", &.{1});

    // Nothing further: the GUI's hotkey is unavailable instead of clearing
    // the selection, while listing the notes of a file without any is fine.
    var below: SubtitlesSelection = .{ .api = &f.api, .target = "note-below" };
    var above: SubtitlesSelection = .{ .api = &f.api, .target = "note-above" };
    var with_note: SubtitlesSelection = .{ .api = &f.api, .target = "with-note" };
    try testing.expect(!below.makesSense());
    try testing.expect(above.makesSense());
    try f.api.subs.events().get(1).setNote("");
    try f.api.subs.events().get(3).setNote("");
    try testing.expect(!above.makesSense());
    try testing.expect(with_note.makesSense());
    try expectIndexes(&f, "with-note", &.{});
}
