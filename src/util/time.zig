//! Time formatting and parsing (port of the time helpers in `bubblesub/util.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// PTS broken down into hours, minutes, seconds and milliseconds.
pub const Times = struct {
    hours: i64,
    minutes: i64,
    seconds: i64,
    milliseconds: i64,
};

/// Convert PTS to a tuple symbolizing time.
///
/// Mirrors Python's `int(round(max(milliseconds, 0)))`, i.e. negative values
/// clamp to zero before the division.
pub fn msToTimes(milliseconds: i64) Times {
    var rest = @max(milliseconds, 0);
    const hours = @divTrunc(rest, 3_600_000);
    rest -= hours * 3_600_000;
    const minutes = @divTrunc(rest, 60_000);
    rest -= minutes * 60_000;
    const seconds = @divTrunc(rest, 1000);
    rest -= seconds * 1000;
    return .{
        .hours = hours,
        .minutes = minutes,
        .seconds = seconds,
        .milliseconds = rest,
    };
}

/// Convert PTS to a human readable form `[-]HH:MM:SS.mmm`.
///
/// `HH` is not truncated to two digits (same as Python).
pub fn msToStr(w: *Io.Writer, milliseconds: i64) Io.Writer.Error!void {
    const sign: []const u8 = if (milliseconds < 0) "-" else "";
    const t = msToTimes(if (milliseconds < 0) -milliseconds else milliseconds);
    // Unsigned casts: Zig prints a `+` sign for positive *signed* integers
    // when a width is given.
    try w.print("{s}{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{
        sign,
        @as(u64, @intCast(t.hours)),
        @as(u64, @intCast(t.minutes)),
        @as(u64, @intCast(t.seconds)),
        @as(u64, @intCast(t.milliseconds)),
    });
}

/// `msToStr` into freshly allocated memory.
pub fn msToStrAlloc(gpa: Allocator, milliseconds: i64) Allocator.Error![]u8 {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    msToStr(&w, milliseconds) catch unreachable; // a fixed buffer cannot fail
    return gpa.dupe(u8, w.buffered());
}

pub const StrToMsError = error{InvalidTimeFormat};

const TimeFormatError = error{InvalidTimeFormat};

/// Convert a human readable text in the form `[[+-]HH:]MM:SS.mmm` to PTS.
///
/// The text is trimmed, the sign is optional, hours are optional and of
/// arbitrary length, minutes and seconds must have exactly two digits and
/// milliseconds at least three (extra digits are ignored).
///
/// Python's implementation calls `int(None)` when the hours group is absent
/// (raising `TypeError`); this port treats the missing hours as zero. Only
/// ASCII digits and ASCII whitespace are recognized, unlike Python's
/// Unicode-aware `\d` and `str.strip()`.
pub fn strToMs(text: []const u8) StrToMsError!i64 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
    var start: usize = 0;

    var negative = false;
    if (start < trimmed.len and (trimmed[start] == '+' or trimmed[start] == '-')) {
        negative = trimmed[start] == '-';
        start += 1;
    }

    // The optional `HH:` prefix is greedy in Python's regex and backtracks
    // when the rest fails to parse: `"02:03.456"` is minutes:seconds while
    // `"1:02:03.456"` is hours:minutes:seconds. Try both readings.
    var i = start;
    while (i < trimmed.len and std.ascii.isDigit(trimmed[i])) : (i += 1) {}
    if (i > start and i + 1 < trimmed.len and trimmed[i] == ':') {
        const after_hours = trimmed[i + 1 ..];
        var rest_i: usize = 0;
        if (parseHmsRest(after_hours, &rest_i)) |parts| {
            const hours = std.fmt.parseInt(i64, trimmed[start..i], 10) catch
                return error.InvalidTimeFormat;
            return finish(hours, parts, negative);
        }
    }

    var rest_i: usize = 0;
    const parts = parseHmsRest(trimmed[start..], &rest_i) orelse return error.InvalidTimeFormat;
    return finish(0, parts, negative);
}

const Parts = struct { minute: i64, second: i64, millisecond: i64 };

fn finish(hours: i64, parts: Parts, negative: bool) i64 {
    var ret = ((((hours * 60) + parts.minute) * 60) + parts.second) * 1000 + parts.millisecond;
    if (negative) ret = -ret;
    return ret;
}

/// Parses `MM:SS.mmm<digits>*` out of the whole of `text`.
fn parseHmsRest(text: []const u8, i: *usize) ?Parts {
    const minute = parseFixed(text, i, 2) orelse return null;
    if (i.* >= text.len or text[i.*] != ':') return null;
    i.* += 1;
    const second = parseFixed(text, i, 2) orelse return null;
    if (i.* >= text.len or text[i.*] != '.') return null;
    i.* += 1;
    const millisecond = parseFixed(text, i, 3) orelse return null;
    while (i.* < text.len and std.ascii.isDigit(text[i.*])) i.* += 1;
    if (i.* != text.len) return null;
    return Parts{ .minute = minute, .second = second, .millisecond = millisecond };
}

/// Reads exactly `count` digits (or `null`; `error` is signalled by the
/// caller through a `null` return).
///
/// The slice must be digits only: [`std.fmt.parseUnsigned`] alone would also
/// accept a `+` sign or `_` separators, which Python's `\d{2}` does not.
fn parseFixed(text: []const u8, i: *usize, count: usize) ?i64 {
    if (i.* + count > text.len) return null;
    const digits = text[i.* .. i.* + count];
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    i.* += count;
    return std.fmt.parseUnsigned(i64, digits, 10) catch null;
}

const testing = std.testing;

test "msToTimes divides and clamps" {
    try testing.expectEqual(Times{ .hours = 0, .minutes = 0, .seconds = 0, .milliseconds = 0 }, msToTimes(0));
    try testing.expectEqual(Times{ .hours = 0, .minutes = 0, .seconds = 0, .milliseconds = 1 }, msToTimes(1));
    // Python clamps negatives instead of reporting negative components.
    try testing.expectEqual(Times{ .hours = 0, .minutes = 0, .seconds = 0, .milliseconds = 0 }, msToTimes(-1));
    try testing.expectEqual(Times{ .hours = 0, .minutes = 0, .seconds = 0, .milliseconds = 0 }, msToTimes(-1500));
    try testing.expectEqual(Times{ .hours = 34, .minutes = 17, .seconds = 36, .milliseconds = 789 }, msToTimes(123_456_789));
    try testing.expectEqual(Times{ .hours = 1, .minutes = 0, .seconds = 0, .milliseconds = 0 }, msToTimes(3_600_000));
    try testing.expectEqual(Times{ .hours = 0, .minutes = 1, .seconds = 1, .milliseconds = 0 }, msToTimes(61_000));
}

test "msToStr formats like Python" {
    const cases = [_]struct { ms: i64, expected: []const u8 }{
        .{ .ms = 0, .expected = "00:00:00.000" },
        .{ .ms = 1, .expected = "00:00:00.001" },
        .{ .ms = 999, .expected = "00:00:00.999" },
        .{ .ms = 1000, .expected = "00:00:01.000" },
        .{ .ms = 61_000, .expected = "00:01:01.000" },
        .{ .ms = 3_600_000, .expected = "01:00:00.000" },
        .{ .ms = -1500, .expected = "-00:00:01.500" },
        .{ .ms = -1, .expected = "-00:00:00.001" },
        .{ .ms = 123_456_789, .expected = "34:17:36.789" },
    };
    for (cases) |case| {
        const actual = try msToStrAlloc(testing.allocator, case.ms);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case.expected, actual);
    }
}

test "strToMs accepts the documented formats" {
    const cases = [_]struct { text: []const u8, expected: i64 }{
        .{ .text = "01:02:03.456", .expected = 3_723_456 },
        .{ .text = "-01:02:03.456", .expected = -3_723_456 },
        .{ .text = "+00:00:01.500", .expected = 1500 },
        .{ .text = "00:00:00.4567", .expected = 456 },
        .{ .text = "100:00:00.000", .expected = 360_000_000 },
        .{ .text = "  01:02:03.456\t", .expected = 3_723_456 },
        .{ .text = "00:00:00.000", .expected = 0 },
    };
    for (cases) |case| {
        try testing.expectEqual(case.expected, try strToMs(case.text));
    }
}

test "strToMs handles missing hours as zero" {
    // Python raises TypeError here (`int(None)`) - see the doc comment.
    try testing.expectEqual(@as(i64, 123_456), try strToMs("02:03.456"));
    try testing.expectEqual(@as(i64, -123_456), try strToMs("-02:03.456"));
    try testing.expectEqual(@as(i64, 123_456), try strToMs("+02:03.456"));
}

test "strToMs rejects malformed input" {
    const bad = [_][]const u8{
        "abc",
        "",
        "1:02.345",
        "05.5",
        "02:03",
        "02:03.",
        "02:03.45",
        "0:00.1",
        "02:3.456",
        "02:03.456x",
        "1:2:03.456",
        "-",
        "+",
    };
    for (bad) |text| {
        try testing.expectError(error.InvalidTimeFormat, strToMs(text));
    }
}

test "strToMs and msToStr round trip" {
    for ([_]i64{ 0, 1, 999, 1500, 3_723_456, 360_000_000, -3_723_456 }) |ms| {
        const text = try msToStrAlloc(testing.allocator, ms);
        defer testing.allocator.free(text);
        try testing.expectEqual(ms, try strToMs(text));
    }
}
