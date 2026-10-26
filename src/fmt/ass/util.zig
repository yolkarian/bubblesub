//! Various ASS utilities (port of `ass_parser/util.py`).
//!
//! Besides the timestamps and escaping helpers, this module also contains
//! faithful emulations of the Python builtins the reference implementation
//! relies on (`int()` / `float()` parsing with Python's exact error messages,
//! and `str()`-style shortest round-trip float formatting via
//! `smart_float`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");

/// The characters Python's `str.strip()` (and `int()` / `float()` trimming)
/// removes, which is `str.isspace()` minus the file/group separators
/// `\x1c`-`\x1f` (those are *not* stripped by `str.strip()`).
///
/// The set is Unicode aware, like Python's; ASS files in the wild contain
/// non-breaking spaces, so plain ASCII trimming is not enough.
pub const whitespace = " \t\n\r\x0b\x0c\x85\u{00a0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}";

fn isWhitespace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c => true,
        else => false,
    };
}

/// UTF-8 encoded, possibly multi-byte whitespace characters, as used by
/// `str.strip()`.
const wide_whitespace = [_][]const u8{
    "\xc2\x85",
    "\xc2\xa0",
    "\xe1\x9a\x80",
    "\xe2\x80\x80",
    "\xe2\x80\x81",
    "\xe2\x80\x82",
    "\xe2\x80\x83",
    "\xe2\x80\x84",
    "\xe2\x80\x85",
    "\xe2\x80\x86",
    "\xe2\x80\x87",
    "\xe2\x80\x88",
    "\xe2\x80\x89",
    "\xe2\x80\x8a",
    "\xe2\x80\xa8",
    "\xe2\x80\xa9",
    "\xe2\x80\xaf",
    "\xe2\x81\x9f",
    "\xe3\x80\x80",
};

fn startsWithWideWhitespace(text: []const u8) ?usize {
    for (wide_whitespace) |seq| {
        if (std.mem.startsWith(u8, text, seq)) return seq.len;
    }
    return null;
}

fn endsWithWideWhitespace(text: []const u8) ?usize {
    for (wide_whitespace) |seq| {
        if (std.mem.endsWith(u8, text, seq)) return seq.len;
    }
    return null;
}

/// Python's `str.strip()`: removes both ASCII and Unicode whitespace.
pub fn strip(text: []const u8) []const u8 {
    return stripEnd(stripStart(text));
}

/// Python's `str.lstrip()`.
pub fn stripStart(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        if (isWhitespace(text[start])) {
            start += 1;
        } else if (startsWithWideWhitespace(text[start..])) |len| {
            start += len;
        } else break;
    }
    return text[start..];
}

/// Python's `str.rstrip()`.
pub fn stripEnd(text: []const u8) []const u8 {
    var end: usize = text.len;
    while (end > 0) {
        if (isWhitespace(text[end - 1])) {
            end -= 1;
        } else if (endsWithWideWhitespace(text[0..end])) |len| {
            end -= len;
        } else break;
    }
    return text[0..end];
}

/// `TIMESTAMP_RE` from the Python module, matched at the start of the text:
/// `(\d{1,2}):(\d{2}):(\d{2})[.,](\d{2,3})`.
const TimestampError = error{InvalidTimestamp};

fn digitsAt(text: []const u8, index: *usize, min: usize, max: usize) ?i64 {
    var count: usize = 0;
    var value: i64 = 0;
    while (count < max and index.* < text.len and std.ascii.isDigit(text[index.*])) {
        value = value * 10 + @as(i64, text[index.*] - '0');
        index.* += 1;
        count += 1;
    }
    if (count < min) return null;
    return value;
}

/// Convert an ASS text representation of time to milliseconds.
///
/// Mirrors `ass_timestamp_to_ms`, which only matches the timestamp at the
/// beginning of the text (and tolerates trailing garbage).
pub fn assTimestampToMs(text: []const u8) TimestampError!i64 {
    var i: usize = 0;
    const hours = digitsAt(text, &i, 1, 2) orelse return error.InvalidTimestamp;
    if (i >= text.len or text[i] != ':') return error.InvalidTimestamp;
    i += 1;
    const minutes = digitsAt(text, &i, 2, 2) orelse return error.InvalidTimestamp;
    if (i >= text.len or text[i] != ':') return error.InvalidTimestamp;
    i += 1;
    const seconds = digitsAt(text, &i, 2, 2) orelse return error.InvalidTimestamp;
    if (i >= text.len or (text[i] != '.' and text[i] != ',')) return error.InvalidTimestamp;
    i += 1;
    const frac_start = i;
    const frac = digitsAt(text, &i, 2, 3) orelse return error.InvalidTimestamp;
    const frac_len = i - frac_start;
    return frac * std.math.pow(i64, 10, 3 - @as(u32, @intCast(frac_len))) +
        seconds * 1000 + minutes * 60_000 + hours * 3_600_000;
}

/// Human readable time chunks in milliseconds.
pub const Times = struct { hours: i64, minutes: i64, seconds: i64, milliseconds: i64 };

/// Convert PTS to human-readable time chunks (negative values clamp to zero).
pub fn msToTimes(milliseconds: i64) Times {
    const clamped = if (milliseconds < 0) 0 else milliseconds;
    return .{
        .hours = @divTrunc(clamped, 3_600_000),
        .minutes = @rem(@divTrunc(clamped, 60_000), 60),
        .seconds = @rem(@divTrunc(clamped, 1000), 60),
        .milliseconds = @rem(clamped, 1000),
    };
}

/// Write milliseconds as `H:MM:SS.cc` (centisecond precision, like ASS files).
pub fn msToAssTimestamp(w: *std.Io.Writer, milliseconds: i64) std.Io.Writer.Error!void {
    const t = msToTimes(milliseconds);
    // Cast to unsigned: `{d:0>2}` would otherwise pad negative-signed values
    // with an explicit `+` sign.
    try w.print("{d}:{d:0>2}:{d:0>2}.{d:0>2}", .{
        @as(u64, @intCast(t.hours)),
        @as(u64, @intCast(t.minutes)),
        @as(u64, @intCast(t.seconds)),
        @as(u64, @intCast(@divTrunc(t.milliseconds, 10))),
    });
}

/// Size of the buffer `smartFloat` may fill.
pub const smart_float_capacity = 400;

/// Convert a float to text, discarding a trailing `.0`.
///
/// Replicates `smart_float`: the value is treated as the decimal number
/// spelled by Python's `str(float)` (shortest round-trip representation), and
/// rendered either as an integer or in normalized form (`Decimal.normalize()`).
///
/// The buffer must be at least `smart_float_capacity` bytes long.
pub fn smartFloat(buffer: []u8, value: f64) []const u8 {
    std.debug.assert(buffer.len >= smart_float_capacity);
    if (std.math.isNan(value)) return copyOut(buffer, "NaN");
    if (std.math.isInf(value)) return copyOut(buffer, if (value < 0) "-Infinity" else "Infinity");

    var sci_buffer: [64]u8 = undefined;
    const sci = std.fmt.float.render(&sci_buffer, value, .{ .mode = .scientific }) catch
        return copyOut(buffer, "0");

    var negative = false;
    var idx: usize = 0;
    if (sci.len != 0 and sci[0] == '-') {
        negative = true;
        idx += 1;
    }

    var digits: [32]u8 = undefined;
    var nd: usize = 0;
    var exp: i32 = 0;
    var frac_len: i32 = 0;
    var seen_point = false;
    while (idx < sci.len and sci[idx] != 'e' and sci[idx] != 'E') : (idx += 1) {
        const c = sci[idx];
        if (c == '.') {
            seen_point = true;
            continue;
        }
        if (seen_point) frac_len += 1;
        if (nd < digits.len) {
            digits[nd] = c;
            nd += 1;
        }
    }
    if (idx >= sci.len) return copyOut(buffer, if (negative) "-0" else "0");
    idx += 1;
    var exp_negative = false;
    if (idx < sci.len and (sci[idx] == '-' or sci[idx] == '+')) {
        exp_negative = sci[idx] == '-';
        idx += 1;
    }
    var e: i32 = 0;
    while (idx < sci.len and std.ascii.isDigit(sci[idx])) : (idx += 1) {
        e = e * 10 + @as(i32, sci[idx] - '0');
    }
    exp = (if (exp_negative) -e else e) - frac_len;

    // `normalize()` drops trailing zeros of the fractional part.
    while (nd > 1 and digits[nd - 1] == '0') {
        nd -= 1;
        exp += 1;
    }

    var out: usize = 0;
    const put = struct {
        fn byte(buf: []u8, at: *usize, c: u8) void {
            if (at.* < buf.len) {
                buf[at.*] = c;
                at.* += 1;
            }
        }
    }.byte;

    if (negative) put(buffer, &out, '-');

    if (exp >= 0) {
        // Integral value: all digits followed by `exp` zeros.
        for (digits[0..nd]) |c| put(buffer, &out, c);
        var i: i32 = 0;
        while (i < exp) : (i += 1) put(buffer, &out, '0');
        return buffer[0..out];
    }

    const adjusted: i32 = exp + @as(i32, @intCast(nd)) - 1;
    if (adjusted >= -6) {
        // Plain notation.
        const point: i32 = @as(i32, @intCast(nd)) + exp;
        if (point > 0) {
            const p: usize = @intCast(point);
            for (digits[0..p]) |c| put(buffer, &out, c);
            put(buffer, &out, '.');
            for (digits[p..nd]) |c| put(buffer, &out, c);
        } else {
            put(buffer, &out, '0');
            put(buffer, &out, '.');
            var i: i32 = 0;
            while (i < -point) : (i += 1) put(buffer, &out, '0');
            for (digits[0..nd]) |c| put(buffer, &out, c);
        }
        return buffer[0..out];
    }

    // Scientific notation, as spelled by `Decimal.__str__`.
    put(buffer, &out, digits[0]);
    if (nd > 1) {
        put(buffer, &out, '.');
        for (digits[1..nd]) |c| put(buffer, &out, c);
    }
    put(buffer, &out, 'E');
    if (adjusted < 0) {
        put(buffer, &out, '-');
    } else {
        put(buffer, &out, '+');
    }
    var mag: i32 = if (adjusted < 0) -adjusted else adjusted;
    var exp_digits: [12]u8 = undefined;
    var n: usize = 0;
    while (mag != 0) {
        exp_digits[n] = '0' + @as(u8, @intCast(@mod(mag, 10)));
        mag = @divTrunc(mag, 10);
        n += 1;
    }
    if (n == 0) {
        put(buffer, &out, '0');
    } else {
        while (n != 0) {
            n -= 1;
            put(buffer, &out, exp_digits[n]);
        }
    }
    return buffer[0..out];
}

fn copyOut(buffer: []u8, text: []const u8) []const u8 {
    const len = @min(buffer.len, text.len);
    @memcpy(buffer[0..len], text[0..len]);
    return buffer[0..len];
}

/// Length of `escapeAssTag(text)`.
pub fn escapedAssTagLen(text: []const u8) usize {
    var len: usize = 0;
    for (text) |c| len += if (c == '\\' or c == '{' or c == '}') 2 else 1;
    return len;
}

/// Escape text so that it doesn't get treated as ASS tags.
///
/// Writes into `buffer`, which must hold `escapedAssTagLen(text)` bytes.
pub fn escapeAssTagInto(buffer: []u8, text: []const u8) []u8 {
    var out: usize = 0;
    for (text) |c| {
        switch (c) {
            '\\' => {
                buffer[out] = '\\';
                buffer[out + 1] = '\\';
                out += 2;
            },
            '{' => {
                buffer[out] = '\\';
                buffer[out + 1] = '[';
                out += 2;
            },
            '}' => {
                buffer[out] = '\\';
                buffer[out + 1] = ']';
                out += 2;
            },
            else => {
                buffer[out] = c;
                out += 1;
            },
        }
    }
    return buffer[0..out];
}

/// Allocating wrapper around `escapeAssTagInto`.
pub fn escapeAssTag(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, escapedAssTagLen(text));
    const len = escapeAssTagInto(out, text).len;
    return out[0..len];
}

/// Write `escapeAssTag(text)` to a writer without allocating.
pub fn writeEscapedAssTag(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '{' => try w.writeAll("\\["),
            '}' => try w.writeAll("\\]"),
            else => try w.writeByte(c),
        }
    }
}

/// Replace `pair` with `single` in place, returning the new length.
///
/// Matches Python's `str.replace` for non-overlapping left-to-right matches.
fn replacePairInPlace(buffer: []u8, len: usize, pair: [2]u8, single: u8) usize {
    var read: usize = 0;
    var write: usize = 0;
    while (read < len) {
        if (read + 1 < len and buffer[read] == pair[0] and buffer[read + 1] == pair[1]) {
            buffer[write] = single;
            write += 1;
            read += 2;
        } else {
            buffer[write] = buffer[read];
            write += 1;
            read += 1;
        }
    }
    return write;
}

/// Do the reverse operation to `escapeAssTagInto`.
///
/// The three replacements are applied sequentially, exactly like the Python
/// implementation (which makes this not a true inverse of the escaping).
/// Writes into `buffer`, which must hold `text.len` bytes.
pub fn unescapeAssTagInto(buffer: []u8, text: []const u8) []u8 {
    @memcpy(buffer[0..text.len], text);
    var len = text.len;
    len = replacePairInPlace(buffer, len, .{ '\\', '\\' }, '\\');
    len = replacePairInPlace(buffer, len, .{ '\\', '[' }, '{');
    len = replacePairInPlace(buffer, len, .{ '\\', ']' }, '}');
    return buffer[0..len];
}

/// Allocating wrapper around `unescapeAssTagInto`.
pub fn unescapeAssTag(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    if (text.len == 0) return gpa.alloc(u8, 0);
    var out = try gpa.alloc(u8, text.len);
    const len = unescapeAssTagInto(out, text).len;
    if (len != out.len) out = try gpa.realloc(out, len);
    return out;
}

/// Python `int(text, base)` compatible parsing.
///
/// Accepts surrounding whitespace, an optional sign, `_` separators between
/// digits (and right after the `0x` prefix), and the `0x` prefix for base 16.
/// Values that do not fit in an `i64` wrap around (Python uses bignums; only
/// the low bits are ever observed by this module).
pub const PyNumberError = error{Invalid};

pub fn pyInt(text: []const u8, base: u8) PyNumberError!i64 {
    var s = strip(text);
    var negative = false;
    if (s.len != 0 and (s[0] == '+' or s[0] == '-')) {
        negative = s[0] == '-';
        s = s[1..];
    }
    var allow_leading_underscore = false;
    if (base == 16 and s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        s = s[2..];
        allow_leading_underscore = true;
    }
    if (s.len == 0) return error.Invalid;
    var value: i64 = 0;
    var previous_was_digit = allow_leading_underscore;
    for (s, 0..) |c, i| {
        if (c == '_') {
            if (!previous_was_digit) return error.Invalid;
            if (i + 1 >= s.len) return error.Invalid;
            if (std.fmt.charToDigit(s[i + 1], base)) |_| {
                previous_was_digit = false;
                continue;
            } else |_| return error.Invalid;
        }
        const digit = std.fmt.charToDigit(c, base) catch return error.Invalid;
        value = value *% @as(i64, base) +% @as(i64, digit);
        previous_was_digit = true;
    }
    if (!previous_was_digit) return error.Invalid;
    return if (negative) -%value else value;
}

/// Python `float(text)` compatible parsing.
///
/// Accepts surrounding whitespace, signs, `_` separators, `inf`/`infinity` and
/// `nan` (any case). Hexadecimal floats, which Zig accepts but Python rejects,
/// are refused.
pub fn pyFloat(text: []const u8) PyNumberError!f64 {
    const s = strip(text);
    if (s.len == 0) return error.Invalid;
    var body = s;
    if (body[0] == '+' or body[0] == '-') body = body[1..];
    if (body.len >= 2 and body[0] == '0' and (body[1] == 'x' or body[1] == 'X')) return error.Invalid;
    return std.fmt.parseFloat(f64, s) catch error.Invalid;
}

/// Format the `int()` failure message Python produces.
pub fn setPyIntError(msg: *errors.Message, text: []const u8, base: u8) void {
    msg.set("invalid literal for int() with base {d}: '{s}'", .{ base, text });
}

/// Format the `float()` failure message Python produces.
pub fn setPyFloatError(msg: *errors.Message, text: []const u8) void {
    msg.set("could not convert string to float: '{s}'", .{text});
}

const testing = std.testing;

test "ass timestamps" {
    try testing.expectEqual(@as(i64, 6210), try assTimestampToMs("0:00:06.21"));
    try testing.expectEqual(@as(i64, 10_950), try assTimestampToMs("0:00:10.95"));
    try testing.expectEqual(@as(i64, 5_025_678), try assTimestampToMs("1:23:45.678"));
    try testing.expectEqual(@as(i64, 45_296_780), try assTimestampToMs("12:34:56,78"));
    try testing.expectEqual(@as(i64, 123), try assTimestampToMs("0:00:00.1234"));
    try testing.expectEqual(@as(i64, 0), try assTimestampToMs("00:00:00.00"));
    try testing.expectError(error.InvalidTimestamp, assTimestampToMs("bad"));
    try testing.expectError(error.InvalidTimestamp, assTimestampToMs("123:00:00.00"));
    try testing.expectError(error.InvalidTimestamp, assTimestampToMs("0:0:00.00"));
    try testing.expectError(error.InvalidTimestamp, assTimestampToMs("0:00:00"));
}

test "ms to ass timestamp" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { ms: i64, text: []const u8 }{
        .{ .ms = 0, .text = "0:00:00.00" },
        .{ .ms = 6210, .text = "0:00:06.21" },
        .{ .ms = 10_950, .text = "0:00:10.95" },
        .{ .ms = 3_599_999, .text = "0:59:59.99" },
        .{ .ms = 3_600_000, .text = "1:00:00.00" },
        .{ .ms = -1, .text = "0:00:00.00" },
        .{ .ms = -5, .text = "0:00:00.00" },
        .{ .ms = 90_061, .text = "0:01:30.06" },
        .{ .ms = 123_456_789, .text = "34:17:36.78" },
    };
    for (cases) |case| {
        var w = std.Io.Writer.fixed(&buf);
        try msToAssTimestamp(&w, case.ms);
        try testing.expectEqualStrings(case.text, w.buffered());
    }
}

test "smart float matches python" {
    var buf: [smart_float_capacity]u8 = undefined;
    const cases = [_]struct { value: f64, text: []const u8 }{
        .{ .value = 100, .text = "100" },
        .{ .value = 100.0, .text = "100" },
        .{ .value = 0.0, .text = "0" },
        .{ .value = -0.0, .text = "-0" },
        .{ .value = 2.5, .text = "2.5" },
        .{ .value = 1.777778, .text = "1.777778" },
        .{ .value = 0.375, .text = "0.375" },
        .{ .value = 1e20, .text = "100000000000000000000" },
        .{ .value = 1e-7, .text = "1E-7" },
        .{ .value = 123456789.12345679, .text = "123456789.12345679" },
        .{ .value = 3.0, .text = "3" },
        .{ .value = 100.5, .text = "100.5" },
        .{ .value = @as(f64, 0.1) + @as(f64, 0.2), .text = "0.30000000000000004" },
        .{ .value = 1.0 / 3.0, .text = "0.3333333333333333" },
        .{ .value = 1e-6, .text = "0.000001" },
        .{ .value = 1.5e-7, .text = "1.5E-7" },
        .{ .value = 1e-5, .text = "0.00001" },
        .{ .value = 33.333333333333336, .text = "33.333333333333336" },
        .{ .value = 5e-324, .text = "5E-324" },
        .{ .value = 1e27, .text = "1000000000000000000000000000" },
        .{ .value = 1.2345678901234568e18, .text = "1234567890123456800" },
        .{ .value = -2.5, .text = "-2.5" },
        .{ .value = -15, .text = "-15" },
        .{ .value = 110.5, .text = "110.5" },
        .{ .value = 1.000001e-6, .text = "0.000001000001" },
        .{ .value = 9.999999e-7, .text = "9.999999E-7" },
        .{ .value = 1.5e-30, .text = "1.5E-30" },
        .{ .value = 0.000123, .text = "0.000123" },
        .{ .value = 1e15, .text = "1000000000000000" },
        .{ .value = 1.23456e22, .text = "12345600000000000000000" },
        .{ .value = 1e-320, .text = "1E-320" },
        .{ .value = -1e-320, .text = "-1E-320" },
        .{ .value = std.math.nan(f64), .text = "NaN" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.text, smartFloat(&buf, case.value));
    }
}

test "escape and unescape ass tags" {
    const pairs = [_]struct { plain: []const u8, escaped: []const u8 }{
        .{ .plain = "", .escaped = "" },
        .{ .plain = "\\", .escaped = "\\\\" },
        .{ .plain = "{", .escaped = "\\[" },
        .{ .plain = "}", .escaped = "\\]" },
        .{ .plain = "{a}", .escaped = "\\[a\\]" },
        .{ .plain = "a\\Nb", .escaped = "a\\\\Nb" },
        .{ .plain = "%d %s", .escaped = "%d %s" },
        .{ .plain = "{NOTE:x}", .escaped = "\\[NOTE:x\\]" },
        .{ .plain = "日本語\\N", .escaped = "日本語\\\\N" },
        .{ .plain = "a\\{b", .escaped = "a\\\\\\[b" },
    };
    for (pairs) |pair| {
        const escaped = try escapeAssTag(testing.allocator, pair.plain);
        defer testing.allocator.free(escaped);
        try testing.expectEqualStrings(pair.escaped, escaped);
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try writeEscapedAssTag(&w, pair.plain);
        try testing.expectEqualStrings(pair.escaped, w.buffered());
    }
}

test "unescape is sequential like python" {
    var buf: [256]u8 = undefined;
    const cases = [_]struct { escaped: []const u8, plain: []const u8 }{
        .{ .escaped = "\\\\", .plain = "\\" },
        .{ .escaped = "\\[", .plain = "{" },
        .{ .escaped = "\\]", .plain = "}" },
        .{ .escaped = "\\[x\\]", .plain = "{x}" },
        .{ .escaped = "\\\\[x\\\\]", .plain = "{x}" },
        .{ .escaped = "a\\\\[b", .plain = "a{b" },
        .{ .escaped = "ab\\\\\\[cd", .plain = "ab\\{cd" },
        .{ .escaped = "a\\Nb", .plain = "a\\Nb" },
        .{ .escaped = "\\\\\\", .plain = "\\\\" },
        .{ .escaped = "", .plain = "" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.plain, unescapeAssTagInto(&buf, case.escaped));
        const allocated = try unescapeAssTag(testing.allocator, case.escaped);
        defer testing.allocator.free(allocated);
        try testing.expectEqualStrings(case.plain, allocated);
    }
}

test "python int parsing" {
    try testing.expectEqual(@as(i64, 1), try pyInt(" 1 ", 10));
    try testing.expectEqual(@as(i64, 10), try pyInt("1_0", 10));
    try testing.expectEqual(@as(i64, 16), try pyInt("0x10", 16));
    try testing.expectEqual(@as(i64, -1), try pyInt("-1", 10));
    try testing.expectEqual(@as(i64, 1), try pyInt("+1", 16));
    try testing.expectEqual(@as(i64, 1), try pyInt("0x_1", 16));
    try testing.expectEqual(@as(i64, 0), try pyInt("-0", 10));
    try testing.expectError(error.Invalid, pyInt("0x10", 10));
    try testing.expectError(error.Invalid, pyInt("", 10));
    try testing.expectError(error.Invalid, pyInt("1.0", 10));
    try testing.expectError(error.Invalid, pyInt("1__0", 10));
    try testing.expectError(error.Invalid, pyInt("_1", 10));
    try testing.expectError(error.Invalid, pyInt("1_", 10));
    try testing.expectError(error.Invalid, pyInt("1_", 16));
}

test "python float parsing" {
    try testing.expectEqual(@as(f64, 1.5), try pyFloat(" 1.5"));
    try testing.expectEqual(@as(f64, 10), try pyFloat("1_0"));
    try testing.expectEqual(@as(f64, 0.5), try pyFloat(".5"));
    try testing.expectEqual(@as(f64, 5), try pyFloat("5."));
    try testing.expectEqual(@as(f64, 100_000), try pyFloat("1e5"));
    try testing.expect(std.math.isNan(try pyFloat("nan")));
    try testing.expect(std.math.isInf(try pyFloat("inf")));
    try testing.expect(std.math.isInf(try pyFloat("infinity")));
    try testing.expectEqual(@as(f64, -0.5), try pyFloat("-.5"));
    try testing.expectEqual(@as(f64, 1.5), try pyFloat("1.5 "));
    try testing.expect(std.math.isInf(try pyFloat("1e999")));
    try testing.expectError(error.Invalid, pyFloat("1__0"));
    try testing.expectError(error.Invalid, pyFloat("0x10"));
    try testing.expectError(error.Invalid, pyFloat("1,5"));
    try testing.expectError(error.Invalid, pyFloat(""));
    try testing.expectError(error.Invalid, pyFloat("1d5"));
    try testing.expectError(error.Invalid, pyFloat("1e"));
}
