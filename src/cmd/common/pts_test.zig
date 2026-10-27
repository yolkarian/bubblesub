//! Tests of the `Pts` expression language: the port of
//! `bubblesub/tests/cmd/common/test_pts.py` (every case) plus the extra
//! syntax forms the golden corpus checked against the Python implementation.

const std = @import("std");
const api = @import("api");
const cmd_common = @import("root.zig");
const Pts = cmd_common.Pts;
const testing = std.testing;

const Fixture = @import("test_util.zig").Fixture;

/// One expected outcome: a PTS or the exact Python error message.
const Expected = union(enum) {
    value: i64,
    /// `error.CommandError` with this message in `Pts.message`.
    message: []const u8,
    /// `error.CommandCanceled` (the `ask` dialog was dismissed).
    canceled,
};

/// `_assert_pts_value`: evaluates `expr` and compares.
fn expectPts(f: *Fixture, expr: []const u8, origin: ?i64, expected: Expected) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pts: Pts = .{ .api = &f.api, .expr = expr };
    const result = pts.get(arena, origin, false);
    switch (expected) {
        .value => |value| {
            const actual = try result;
            testing.expectEqual(value, actual) catch |err| {
                std.debug.print("expr {s} (origin {?d}): expected {d}, got {d}\n", .{ expr, origin, value, actual });
                return err;
            };
        },
        .message => |message| {
            try testing.expectError(error.CommandError, result);
            testing.expectEqualStrings(message, pts.message) catch |err| {
                std.debug.print("expr {s} (origin {?d}): expected message\n  {s}\ngot\n  {s}\n", .{
                    expr, origin, message, pts.message,
                });
                return err;
            };
        },
        .canceled => try testing.expectError(error.CommandCanceled, result),
    }
}

/// The error message of a parse failure, character for character.
fn syntaxError(comptime near: usize, comptime rest: []const u8) []const u8 {
    return std.fmt.comptimePrint("syntax error near {d}: {s}", .{ near, rest });
}

// ---------------------------------------------------------------------------
// test_basic_arithmetic
// ---------------------------------------------------------------------------

test "basic arithmetic" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const Case = struct { expr: []const u8, origin: ?i64, expected: Expected };
    const cases = [_]Case{
        .{ .expr = "", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '' (line 1, column 1).") } },
        .{ .expr = "", .origin = 25, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '' (line 1, column 1).") } },
        .{ .expr = "+", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'right_hand' didn't match at '' (line 1, column 2).") } },
        .{ .expr = "+", .origin = 25, .expected = .{ .message = syntaxError(1, "Rule 'right_hand' didn't match at '' (line 1, column 2).") } },
        .{ .expr = "0ms+", .origin = null, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with '+' (line 1, column 4).") } },
        .{ .expr = "0ms+", .origin = 25, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with '+' (line 1, column 4).") } },
        .{ .expr = "0ms++", .origin = null, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with '++' (line 1, column 4).") } },
        .{ .expr = "0ms++", .origin = 25, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with '++' (line 1, column 4).") } },
        .{ .expr = "500ms", .origin = null, .expected = .{ .value = 500 } },
        .{ .expr = "500ms", .origin = 25, .expected = .{ .value = 500 } },
        .{ .expr = "+500ms", .origin = null, .expected = .{ .value = 500 } },
        .{ .expr = "+500ms", .origin = 25, .expected = .{ .value = 525 } },
        .{ .expr = "-500ms", .origin = null, .expected = .{ .value = -500 } },
        .{ .expr = "-500ms", .origin = 25, .expected = .{ .value = -475 } },
        .{ .expr = "0ms+500ms", .origin = null, .expected = .{ .value = 500 } },
        .{ .expr = "0ms+500ms", .origin = 25, .expected = .{ .value = 500 } },
        .{ .expr = "25ms+500ms", .origin = null, .expected = .{ .value = 525 } },
        .{ .expr = "25ms+500ms", .origin = 25, .expected = .{ .value = 525 } },
        .{ .expr = "500ms-25ms", .origin = null, .expected = .{ .value = 475 } },
        .{ .expr = "500ms-25ms", .origin = 25, .expected = .{ .value = 475 } },
        .{ .expr = "500", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '500' (line 1, column 1).") } },
        .{ .expr = "500", .origin = 0, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '500' (line 1, column 1).") } },
        .{ .expr = "ms", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at 'ms' (line 1, column 1).") } },
        .{ .expr = "ms", .origin = 0, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at 'ms' (line 1, column 1).") } },
        .{ .expr = "cfcf", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with 'cf' (line 1, column 3).") } },
        .{ .expr = "cfcf", .origin = 0, .expected = .{ .message = syntaxError(2, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with 'cf' (line 1, column 3).") } },
        .{ .expr = "0 ms", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "0ms + 0ms", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "0ms  +  0ms", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "  0ms  +  0ms  ", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "1s", .origin = null, .expected = .{ .value = 1000 } },
        .{ .expr = "+1s", .origin = null, .expected = .{ .value = 1000 } },
        .{ .expr = "+1 s", .origin = 1, .expected = .{ .value = 1001 } },
        .{ .expr = "+1.5 s", .origin = null, .expected = .{ .value = 1500 } },
        .{ .expr = "2m", .origin = null, .expected = .{ .value = 120_000 } },
        .{ .expr = "2 m", .origin = null, .expected = .{ .value = 120_000 } },
        .{ .expr = "2.5 m", .origin = null, .expected = .{ .value = 150_000 } },
        .{ .expr = "2m3s", .origin = null, .expected = .{ .value = 123_000 } },
        .{ .expr = "2 m 3 s", .origin = null, .expected = .{ .value = 123_000 } },
        .{ .expr = "2.5 m 3.5 s", .origin = null, .expected = .{ .value = 153_500 } },
        .{ .expr = "1", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1' (line 1, column 1).") } },
        .{ .expr = "01", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '01' (line 1, column 1).") } },
        .{ .expr = ":01", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at ':01' (line 1, column 1).") } },
        .{ .expr = "1:23", .origin = null, .expected = .{ .value = 83000 } },
        .{ .expr = "12:34", .origin = null, .expected = .{ .value = 754_000 } },
        .{ .expr = "1:23:45", .origin = null, .expected = .{ .value = 5_025_000 } },
        .{ .expr = "12:34:56", .origin = null, .expected = .{ .value = 45_296_000 } },
        .{ .expr = "12:34:56.1", .origin = null, .expected = .{ .value = 45_296_100 } },
        .{ .expr = "12:34:56.1234", .origin = null, .expected = .{ .value = 45_296_123 } },
        .{ .expr = "000:01", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '000:01' (line 1, column 1).") } },
    };

    for (cases) |case| try expectPts(&f, case.expr, case.origin, case.expected);
}

test "basic arithmetic: extra syntax forms" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const Case = struct { expr: []const u8, origin: ?i64, expected: Expected };
    const cases = [_]Case{
        // Unary operators on milliseconds, spaces around them.
        .{ .expr = "+ 5", .origin = null, .expected = .{ .message = syntaxError(3, "Rule <Literal 'ms'> didn't match at '' (line 1, column 4).") } },
        .{ .expr = "- 0ms", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "-0ms", .origin = 8, .expected = .{ .value = 8 } },
        .{ .expr = "+-500ms", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'right_hand' didn't match at '-500ms' (line 1, column 2).") } },
        .{ .expr = "-+500ms", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'right_hand' didn't match at '+500ms' (line 1, column 2).") } },
        .{ .expr = "--1s", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'right_hand' didn't match at '-1s' (line 1, column 2).") } },
        .{ .expr = "++1s", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'right_hand' didn't match at '+1s' (line 1, column 2).") } },
        // A bare `+`/`-` at the end never matches (the whole text is parsed).
        .{ .expr = "1s+", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with '+' (line 1, column 3).") } },
        // Milliseconds only take integers.
        .{ .expr = "0.5ms", .origin = null, .expected = .{ .message = syntaxError(4, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with 's' (line 1, column 5).") } },
        .{ .expr = "1.5ms", .origin = null, .expected = .{ .message = syntaxError(4, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with 's' (line 1, column 5).") } },
        // Frames and keyframes are integers, too.
        .{ .expr = "1.5f", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1.5f' (line 1, column 1).") } },
        .{ .expr = "1.5kf", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1.5kf' (line 1, column 1).") } },
        // Only one time unit can follow itself.
        .{ .expr = "1 s 1 s", .origin = null, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' 1 s' (line 1, column 4).") } },
        .{ .expr = "1m 1m", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' 1m' (line 1, column 3).") } },
        .{ .expr = "1 s 2 ms", .origin = null, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' 2 ms' (line 1, column 4).") } },
        .{ .expr = "0 ms 1 s", .origin = null, .expected = .{ .message = syntaxError(4, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' 1 s' (line 1, column 5).") } },
        .{ .expr = "1 s 0 ms", .origin = null, .expected = .{ .message = syntaxError(3, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' 0 ms' (line 1, column 4).") } },
        // Colon times need two-digit seconds.
        .{ .expr = "1:2", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1:2' (line 1, column 1).") } },
        .{ .expr = "1:2:3", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1:2:3' (line 1, column 1).") } },
        .{ .expr = "1:23:4", .origin = null, .expected = .{ .message = syntaxError(4, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ':4' (line 1, column 5).") } },
        .{ .expr = "123:45", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '123:45' (line 1, column 1).") } },
        .{ .expr = "1:23.5", .origin = null, .expected = .{ .value = 83_500 } },
        .{ .expr = "1:23.456", .origin = null, .expected = .{ .value = 83_456 } },
        .{ .expr = "1:23.456789", .origin = null, .expected = .{ .value = 83_456 } },
        .{ .expr = "1:23:", .origin = null, .expected = .{ .message = syntaxError(4, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ':' (line 1, column 5).") } },
        .{ .expr = "1:", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1:' (line 1, column 1).") } },
        .{ .expr = ":", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at ':' (line 1, column 1).") } },
        .{ .expr = "1.2.3s", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1.2.3s' (line 1, column 1).") } },
        .{ .expr = "0x10ms", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '0x10ms' (line 1, column 1).") } },
        .{ .expr = "1e3ms", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '1e3ms' (line 1, column 1).") } },
        // Subtitle expressions require a boundary.
        .{ .expr = "s1", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'end' didn't match at '' (line 1, column 3).") } },
        .{ .expr = "s1.", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'end' didn't match at '.' (line 1, column 3).") } },
        .{ .expr = "s1.sx", .origin = null, .expected = .{ .message = syntaxError(4, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with 'x' (line 1, column 5).") } },
        .{ .expr = "as", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'end' didn't match at 's' (line 1, column 2).") } },
        .{ .expr = "av", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'end' didn't match at '' (line 1, column 3).") } },
        .{ .expr = "a", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'end' didn't match at '' (line 1, column 2).") } },
        .{ .expr = "s+1.s", .origin = null, .expected = .{ .message = syntaxError(1, "Rule 'integer' didn't match at '+1.s' (line 1, column 2).") } },
        // Whitespace-only input.
        .{ .expr = "  ", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '' (line 1, column 1).") } },
        .{ .expr = "\t", .origin = null, .expected = .{ .message = syntaxError(0, "Rule 'line' didn't match at '' (line 1, column 1).") } },
        // Trailing whitespace is stripped before parsing.
        .{ .expr = "5ms ", .origin = null, .expected = .{ .value = 5 } },
        .{ .expr = "5 ms", .origin = null, .expected = .{ .value = 5 } },
        // Frames and colon times only compose through explicit operators.
        .{ .expr = "1f 1f", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' 1f' (line 1, column 3).") } },
        .{ .expr = "cf cf", .origin = null, .expected = .{ .message = syntaxError(2, "Rule 'line' matched in its entirety, but it didn't consume all the text. The non-matching portion of the text begins with ' cf' (line 1, column 3).") } },
        // `dsd` spelled out.
        .{ .expr = "default_duration", .origin = null, .expected = .{ .value = 2000 } },
        .{ .expr = "min", .origin = null, .expected = .{ .value = 0 } },
        // `av` / `a` boundaries; the manager has no audio view here, so the
        // values are the zeroed defaults.
        .{ .expr = "a.s", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "a.e", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "av.s", .origin = null, .expected = .{ .value = 0 } },
        .{ .expr = "av.e", .origin = null, .expected = .{ .value = 0 } },
        // `max` with neither stream loaded.
        .{ .expr = "max", .origin = null, .expected = .{ .value = 0 } },
    };

    for (cases) |case| try expectPts(&f, case.expr, case.origin, case.expected);
}

// ---------------------------------------------------------------------------
// test_subtitles
// ---------------------------------------------------------------------------

/// `_mock_subs_api`: three events with the given times, `selected` indexes
/// selected.
fn setupSubtitles(f: *Fixture, times: []const [2]i64, selected: []const usize) !void {
    try f.fillEvents(times);
    try f.api.subs.setSelectedIndexes(selected);
}

test "subtitles" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const times = [_][2]i64{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 } };

    const Case = struct { expr: []const u8, selected: []const usize, expected: i64 };
    const cases = [_]Case{
        .{ .expr = "fs.s", .selected = &.{1}, .expected = 1 },
        .{ .expr = "fs.e", .selected = &.{1}, .expected = 2 },
        .{ .expr = "ls.s", .selected = &.{1}, .expected = 5 },
        .{ .expr = "ls.e", .selected = &.{1}, .expected = 6 },
        .{ .expr = "cs.s", .selected = &.{1}, .expected = 3 },
        .{ .expr = "cs.e", .selected = &.{1}, .expected = 4 },
        .{ .expr = "ps.s", .selected = &.{1}, .expected = 1 },
        .{ .expr = "ps.e", .selected = &.{1}, .expected = 2 },
        .{ .expr = "ns.s", .selected = &.{1}, .expected = 5 },
        .{ .expr = "ns.e", .selected = &.{1}, .expected = 6 },
        // No previous/next line: `_Token.start_end(None, …)` yields 0.
        .{ .expr = "ps.s", .selected = &.{0}, .expected = 0 },
        .{ .expr = "ps.e", .selected = &.{0}, .expected = 0 },
        .{ .expr = "ns.s", .selected = &.{2}, .expected = 0 },
        .{ .expr = "ns.e", .selected = &.{2}, .expected = 0 },
        // Explicit indexes.
        .{ .expr = "s1.s", .selected = &.{}, .expected = 1 },
        .{ .expr = "s1.e", .selected = &.{}, .expected = 2 },
        .{ .expr = "s2.s", .selected = &.{}, .expected = 3 },
        .{ .expr = "s2.e", .selected = &.{}, .expected = 4 },
        .{ .expr = "s3.s", .selected = &.{}, .expected = 5 },
        .{ .expr = "s3.e", .selected = &.{}, .expected = 6 },
    };
    for (cases) |case| {
        try setupSubtitles(&f, &times, case.selected);
        try expectPts(&f, case.expr, null, .{ .value = case.expected });
    }

    // Empty file: every boundary is 0.
    try setupSubtitles(&f, &.{}, &.{});
    for ([_][]const u8{ "fs.s", "fs.e", "ls.s", "ls.e", "cs.s", "cs.e", "ps.s", "ps.e", "ns.s", "ns.e", "s1.s", "s1.e" }) |expr| {
        try expectPts(&f, expr, null, .{ .value = 0 });
    }

    // Indexes clamp to the available lines.
    try setupSubtitles(&f, &.{.{ 1, 2 }}, &.{});
    for ([_][]const u8{ "s3.s", "s3.e", "s0.s", "s0.e", "s4.s", "s4.e" }) |expr| {
        try expectPts(&f, expr, null, .{ .value = 1 + @as(i64, if (std.mem.endsWith(u8, expr, ".e")) 1 else 0) });
    }
    try expectPts(&f, "s1.s+1ms", null, .{ .value = 2 });
    try expectPts(&f, "s1.e-s1.s", null, .{ .value = 1 });
}

test "subtitle expressions need a boundary" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.fillEvents(&.{.{ 1, 2 }});
    try expectPts(&f, "s1", null, .{ .message = syntaxError(2, "Rule 'end' didn't match at '' (line 1, column 3).") });
    try expectPts(&f, "fs", null, .{ .message = syntaxError(2, "Rule 'end' didn't match at '' (line 1, column 3).") });
}

// ---------------------------------------------------------------------------
// test_frames
// ---------------------------------------------------------------------------

/// Installs a synthetic video stream with the given frame PTS.
fn setupFrames(f: *Fixture, frame_times: []const i64, keyframes: []const usize) !void {
    const stream = try api.VideoStream.createForTesting(testing.allocator, .{
        .io = testing.io,
        .log = undefined,
        .threading = undefined,
        .subs = undefined,
        .cache_dir = null,
    }, frame_times);
    if (stream.source) |source| {
        testing.allocator.free(source.keys);
        source.keys = try testing.allocator.dupe(usize, keyframes);
    }
    try f.setVideoStream(stream);
}

/// Replaces the current stream (the manager owns the previous one).
fn clearFrames(f: *Fixture) void {
    if (f.api.video.current) |stream| {
        f.api.video.list.clearRetainingCapacity();
        f.api.video.current = null;
        stream.release();
    }
}

test "frames" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // `("ff", [10, 20, 30], 1, [], 10)` and friends: `cur_frame_idx` selects
    // the playhead (the PTS of that frame), `null` means 0.
    const frame_times = [_]i64{ 10, 20, 30 };
    try setupFrames(&f, &frame_times, &.{});

    f.api.playback.current_pts = 20;
    try expectPts(&f, "ff", null, .{ .value = 10 });
    try expectPts(&f, "lf", null, .{ .value = 30 });
    try expectPts(&f, "cf", null, .{ .value = 20 });
    try expectPts(&f, "pf", null, .{ .value = 10 });
    try expectPts(&f, "nf", null, .{ .value = 30 });

    // Index expressions clamp.
    for ([_]struct { []const u8, i64 }{
        .{ "1f", 10 }, .{ "2f", 20 }, .{ "3f", 30 }, .{ "0f", 10 }, .{ "5f", 30 },
    }) |case| {
        try expectPts(&f, case[0], null, .{ .value = case[1] });
    }

    // Relative frames applied to an absolute PTS.
    for ([_]struct { []const u8, i64 }{
        .{ "5ms+1f", 10 },  .{ "9ms+1f", 10 },  .{ "10ms+1f", 20 }, .{ "11ms+1f", 20 },
        .{ "30ms+1f", 30 }, .{ "31ms+1f", 30 }, .{ "9ms-1f", 10 },  .{ "10ms-1f", 10 },
        .{ "11ms-1f", 10 }, .{ "19ms-1f", 10 }, .{ "20ms-1f", 10 }, .{ "21ms-1f", 20 },
        .{ "31ms-1f", 30 }, .{ "1f+1f", 20 },   .{ "1f+1ms", 11 },  .{ "1f+1ms+1f", 20 },
    }) |case| {
        try expectPts(&f, case[0], null, .{ .value = case[1] });
    }

    // Empty timecodes: `cf` is the playhead, everything else needs timecodes.
    clearFrames(&f);
    f.api.playback.current_pts = 0;
    try expectPts(&f, "cf", null, .{ .value = 0 });
    try expectPts(&f, "pf", null, .{ .message = "timecode information is not available" });
    try expectPts(&f, "nf", null, .{ .message = "timecode information is not available" });
    try expectPts(&f, "1f", null, .{ .message = "timecode information is not available" });

    // No video at all: `cf` still works, the rest cannot.
    clearFrames(&f);
    try expectPts(&f, "cf", null, .{ .value = 0 });
    try expectPts(&f, "ff", null, .{ .message = "timecode information is not available" });
    try expectPts(&f, "lf", null, .{ .message = "timecode information is not available" });
}

test "keyframes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const tc4 = [_]i64{ 10, 20, 30, 40 };
    const tc3 = [_]i64{ 10, 20, 30 };

    // `test_frames` keyframe rows, verbatim: `(expr, timecodes, keyframes,
    // expected)`; the Python test parametrizes the fixture per row.
    const Row = struct {
        expr: []const u8,
        timecodes: []const i64,
        /// `api.playback.current_pts` (`cur_frame_idx` in the Python test).
        origin: i64,
        keyframes: []const usize,
        expected: i64,
    };
    const rows = [_]Row{
        .{ .expr = "fkf", .timecodes = &tc4, .origin = 20, .keyframes = &.{ 0, 1, 3 }, .expected = 10 },
        .{ .expr = "lkf", .timecodes = &tc4, .origin = 20, .keyframes = &.{ 0, 1, 3 }, .expected = 40 },
        .{ .expr = "ckf", .timecodes = &tc4, .origin = 20, .keyframes = &.{ 0, 1, 3 }, .expected = 20 },
        .{ .expr = "ckf", .timecodes = &tc4, .origin = 30, .keyframes = &.{ 0, 1, 3 }, .expected = 20 },
        .{ .expr = "pkf", .timecodes = &tc4, .origin = 20, .keyframes = &.{ 0, 1, 3 }, .expected = 10 },
        .{ .expr = "nkf", .timecodes = &tc4, .origin = 20, .keyframes = &.{ 0, 1, 2 }, .expected = 30 },
        .{ .expr = "nkf", .timecodes = &tc4, .origin = 20, .keyframes = &.{ 0, 1, 3 }, .expected = 40 },
        .{ .expr = "1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 10 },
        .{ .expr = "2kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 30 },
        .{ .expr = "0kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 10 },
        .{ .expr = "3kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 30 },
        .{ .expr = "5ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 10 },
        .{ .expr = "9ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 10 },
        .{ .expr = "10ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1 }, .expected = 20 },
        .{ .expr = "10ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 30 },
        .{ .expr = "11ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1 }, .expected = 20 },
        .{ .expr = "11ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 30 },
        .{ .expr = "31ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1 }, .expected = 20 },
        .{ .expr = "31ms+1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 2 }, .expected = 30 },
        .{ .expr = "9ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 10 },
        .{ .expr = "10ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 10 },
        .{ .expr = "11ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 10 },
        .{ .expr = "19ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 10 },
        .{ .expr = "20ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 10 },
        .{ .expr = "21ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 20 },
        .{ .expr = "31ms-1kf", .timecodes = &tc3, .origin = 0, .keyframes = &.{ 0, 1, 2 }, .expected = 30 },
    };
    for (rows) |row| {
        clearFrames(&f);
        try setupFrames(&f, row.timecodes, row.keyframes);
        f.api.playback.current_pts = row.origin;
        try expectPts(&f, row.expr, null, .{ .value = row.expected });
    }

    // Without a video stream every keyframe expression needs the information.
    clearFrames(&f);
    try expectPts(&f, "ckf", null, .{ .message = "keyframe information is not available" });
    try expectPts(&f, "pkf", null, .{ .message = "keyframe information is not available" });
    try expectPts(&f, "nkf", null, .{ .message = "keyframe information is not available" });
    try expectPts(&f, "1kf", null, .{ .message = "keyframe information is not available" });
}

test "audio selection and view" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    f.api.audio_view.selection_start = 1;
    f.api.audio_view.selection_end = 2;
    try expectPts(&f, "a.s", null, .{ .value = 1 });
    try expectPts(&f, "a.e", null, .{ .value = 2 });

    f.api.audio_view.view_start = 1;
    f.api.audio_view.view_end = 2;
    try expectPts(&f, "av.s", null, .{ .value = 1 });
    try expectPts(&f, "av.e", null, .{ .value = 2 });

    f.api.audio_view.selection_start = 1234;
    f.api.audio_view.selection_end = 5678;
    f.api.audio_view.view_start = 11;
    f.api.audio_view.view_end = 22;
    try expectPts(&f, "a.start", null, .{ .value = 1234 });
    try expectPts(&f, "a.end", null, .{ .value = 5678 });
    try expectPts(&f, "av.start", null, .{ .value = 11 });
    try expectPts(&f, "av.end", null, .{ .value = 22 });
}

test "default subtitle duration" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectPts(&f, "dsd", null, .{ .value = 2000 });
}

test "min and max pts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // With no streams loaded `max_pts` is 0.
    try expectPts(&f, "min", null, .{ .value = 0 });
    try expectPts(&f, "max", null, .{ .value = 0 });

    const stream = try api.VideoStream.createForTesting(testing.allocator, .{
        .io = testing.io,
        .log = undefined,
        .threading = undefined,
        .subs = undefined,
        .cache_dir = null,
    }, &.{ 0, 999 });
    try f.setVideoStream(stream);
    try expectPts(&f, "max", null, .{ .value = 999 });
    try expectPts(&f, "min", null, .{ .value = 0 });
}

test "align_to_near_frame snaps to the closest frame" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const frame_times = [_]i64{ 0, 10, 20 };
    try setupFrames(&f, &frame_times, &.{});

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pts: Pts = .{ .api = &f.api, .expr = "14ms" };
    try testing.expectEqual(@as(i64, 10), try pts.get(arena_state.allocator(), null, true));

    var exact: Pts = .{ .api = &f.api, .expr = "15ms" };
    // Ties go to the earlier frame (`min(..., key=abs)` keeps the first).
    try testing.expectEqual(@as(i64, 10), try exact.get(arena_state.allocator(), null, true));

    // Without a stream the value is returned untouched.
    clearFrames(&f);
    try testing.expectEqual(@as(i64, 14), try pts.get(arena_state.allocator(), null, true));
}

test "ask opens the time dialog" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    f.api.playback.current_pts = 500;
    f.gui.ask_time = null;
    try expectPts(&f, "ask", null, .canceled);
    try testing.expectEqual(@as(usize, 1), f.gui.time_requests.items.len);
    const request = f.gui.time_requests.items[0];
    try testing.expectEqual(@as(i64, 500), request.value);
    try testing.expect(!request.relative_checked);
    try testing.expect(!request.show_radio);

    // An absolute answer.
    f.gui.ask_time = .{ .value = 750, .is_relative = false };
    try expectPts(&f, "ask", null, .{ .value = 750 });

    // A relative answer needs an origin; with one it is added.
    f.gui.ask_time = .{ .value = 250, .is_relative = true };
    try expectPts(&f, "ask", 1000, .{ .value = 1250 });
    const last = f.gui.time_requests.items[f.gui.time_requests.items.len - 1];
    try testing.expect(last.show_radio);

    // `ask` composes with operators.
    f.gui.ask_time = .{ .value = 250, .is_relative = false };
    try expectPts(&f, "ask+500ms", null, .{ .value = 750 });
}

test "expressions are stripped before parsing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try expectPts(&f, "  500ms\t\n", null, .{ .value = 500 });
    try expectPts(&f, "\u{a0}1s ", null, .{ .value = 1000 });
    // Python's `str.strip()` knows Unicode spaces; the regex `\s` too.
    try expectPts(&f, "\u{2003}5ms", null, .{ .value = 5 });
}

test "non-ASCII digits are numbers, like Python int()" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // ARABIC-INDIC ONE and FULLWIDTH FIVE.
    try expectPts(&f, "\u{0661}ms", null, .{ .value = 1 });
    try expectPts(&f, "\u{ff15}ms", null, .{ .value = 5 });
    try expectPts(&f, "\u{0661}:\u{0662}\u{0663}", null, .{ .value = 83_000 });
}
