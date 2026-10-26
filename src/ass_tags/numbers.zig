//! Python compatible number parsing.
//!
//! The ASS tag parser converts its arguments with Python's `int()` and
//! `float()`, whose accepted syntax differs from Zig's `std.fmt.parseInt` /
//! `std.fmt.parseFloat` in ways that are observable (error positions and
//! messages, accepted underscore grouping, non-ASCII decimal digits, `inf` /
//! `nan` spellings, huge integers). This file reproduces CPython 3.13's
//! behaviour:
//!
//! * `int(text)` (base 10) — optional surrounding whitespace (the set Python
//!   `int()` strips: everything `str.isspace()` except the ASCII separators
//!   `0x1C`-`0x1F`), an optional `+`/`-` sign, then one or more decimal digits
//!   of any Unicode `Nd` category. Single underscores are allowed between two
//!   digits. Arbitrary magnitude is accepted.
//! * `int(text, 16)` — the same, but the digits are ASCII `0`-`9`, `a`-`f`,
//!   `A`-`F` and Unicode `Nd` digits (valued 0-9) with an optional `0x`/`0X`
//!   prefix (which may be followed by a single underscore).
//! * `float(text)` — optional surrounding whitespace, sign, then either
//!   `inf`/`infinity`/`nan` (case insensitive) or `digits [. digits] [e sign
//!   digits]` where a digit sequence is any `Nd` sequence with single
//!   underscores between digits. At least one digit in the mantissa is
//!   required.
//!
//! Zig errors carry no payload: [`parseInt`], [`parseHex`] and [`parseFloat`]
//! report the conditions Python raises `ValueError` for as
//! [`Error.InvalidNumber`].

const std = @import("std");
const unicode_tables = @import("unicode_tables.zig");

pub const Error = error{InvalidNumber};

/// Result of parsing an integer argument.
///
/// Python integers have unlimited precision; the ASS tags only use the value
/// for comparisons, so magnitudes outside of `i64` saturate. `saturated` tells
/// whether the Python value would have been representable.
pub const Int = struct {
    value: i64,
    saturated: bool = false,
};

fn isNumberSpace(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.number_space, cp);
}

/// Decimal value of `cp` if it is a Unicode `Nd` digit.
pub fn decimalValue(cp: u21) ?u8 {
    var low: usize = 0;
    var high: usize = unicode_tables.decimal_digits.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const range = unicode_tables.decimal_digits[mid];
        if (cp < range.first) {
            high = mid;
        } else if (cp > range.last) {
            low = mid + 1;
        } else {
            return @intCast(range.value + (cp - range.first));
        }
    }
    return null;
}

/// One decoded code point. Invalid UTF-8 decodes as a single byte so that the
/// parser always makes progress (Python strings cannot hold invalid UTF-8 in
/// the first place).
pub const CodePoint = struct { cp: u21, len: usize };

pub fn decode(text: []const u8, pos: usize) CodePoint {
    if (pos >= text.len) return .{ .cp = 0, .len = 0 };
    const len = std.unicode.utf8ByteSequenceLength(text[pos]) catch return .{ .cp = text[pos], .len = 1 };
    if (pos + len > text.len) return .{ .cp = text[pos], .len = 1 };
    const cp = std.unicode.utf8Decode(text[pos..][0..len]) catch return .{ .cp = text[pos], .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// Length in bytes of the code point that ends at `end` (>= 1 unless `end` is
/// 0).
fn lastCodePointStart(text: []const u8, start: usize, end: usize) usize {
    var pos = end - 1;
    while (pos > start and (text[pos] & 0xC0) == 0x80) pos -= 1;
    return pos;
}

/// Trims Python's number whitespace from both ends.
fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const c = decode(text, start);
        if (!isNumberSpace(c.cp)) break;
        start += c.len;
    }
    var end = text.len;
    while (end > start) {
        const pos = lastCodePointStart(text, start, end);
        const c = decode(text, pos);
        if (!isNumberSpace(c.cp)) break;
        end = pos;
    }
    return text[start..end];
}

/// Port of Python's `int(text)`.
pub fn parseInt(text: []const u8) Error!Int {
    return parseSignedDigits(trim(text), 10);
}

/// Port of Python's `int(text, 16)`.
pub fn parseHex(text: []const u8) Error!Int {
    return parseSignedDigits(trim(text), 16);
}

/// Digits parser shared by `int()` and `int(_, 16)`; `text` is already trimmed
/// and its first byte may be a sign.
fn parseSignedDigits(text: []const u8, base: u8) Error!Int {
    var pos: usize = 0;
    var negative = false;
    if (text.len != 0 and (text[0] == '+' or text[0] == '-')) {
        negative = text[0] == '-';
        pos = 1;
    }

    if (base == 16 and pos + 1 < text.len and text[pos] == '0' and (text[pos + 1] == 'x' or text[pos + 1] == 'X')) {
        pos += 2;
        if (pos < text.len and text[pos] == '_') pos += 1;
    }

    const base64: u64 = base;
    var magnitude: u64 = 0;
    var saturated = false;
    var digits: usize = 0;
    var prev_underscore = false;
    while (pos < text.len) {
        const c = decode(text, pos);
        if (isNumberSpace(c.cp)) return error.InvalidNumber; // no internal whitespace
        if (c.cp == '_') {
            // An underscore must sit between two digits.
            if (digits == 0 or prev_underscore) return error.InvalidNumber;
            prev_underscore = true;
            pos += c.len;
            continue;
        }
        const value: u8 = if (c.cp < 0x80)
            asciiDigitValue(@intCast(c.cp), base) orelse return error.InvalidNumber
        else
            // Python accepts any Unicode decimal digit, valued 0-9.
            decimalValue(c.cp) orelse return error.InvalidNumber;
        if (value >= base) return error.InvalidNumber;
        prev_underscore = false;
        digits += 1;
        const multiplied = @mulWithOverflow(magnitude, base64);
        const added = @addWithOverflow(multiplied[0], @as(u64, value));
        if (multiplied[1] != 0 or added[1] != 0 or added[0] > std.math.maxInt(i64)) {
            saturated = true;
        } else {
            magnitude = added[0];
        }
        pos += c.len;
    }

    if (digits == 0 or prev_underscore) return error.InvalidNumber;
    if (saturated) {
        return .{
            .value = if (negative) std.math.minInt(i64) else std.math.maxInt(i64),
            .saturated = true,
        };
    }
    const signed: i64 = @intCast(magnitude);
    return .{ .value = if (negative) -signed else signed };
}

fn asciiDigitValue(c: u8, base: u8) ?u8 {
    const value: u8 = switch (c) {
        '0'...'9' => c - '0',
        'a'...'z' => c - 'a' + 10,
        'A'...'Z' => c - 'A' + 10,
        else => return null,
    };
    if (value >= base) return null;
    return value;
}

const Special = enum { inf, nan };

fn matchSpecial(text: []const u8) ?Special {
    if (std.ascii.eqlIgnoreCase(text, "inf") or std.ascii.eqlIgnoreCase(text, "infinity")) return .inf;
    if (std.ascii.eqlIgnoreCase(text, "nan")) return .nan;
    return null;
}

/// Port of Python's `float(text)`.
pub fn parseFloat(text: []const u8) Error!f64 {
    const trimmed = trim(text);

    var pos: usize = 0;
    var negative = false;
    if (pos < trimmed.len and (trimmed[pos] == '+' or trimmed[pos] == '-')) {
        negative = trimmed[pos] == '-';
        pos += 1;
    }
    if (pos == trimmed.len) return error.InvalidNumber;

    if (matchSpecial(trimmed[pos..])) |special| {
        // Python parses `nan` without a sign: `-nan` is plain NaN.
        return switch (special) {
            .inf => if (negative) -std.math.inf(f64) else std.math.inf(f64),
            .nan => std.math.nan(f64),
        };
    }

    // Mantissa: digits ('.' digits)? | '.' digits, single underscores between
    // digits.
    var mantissa_digits: usize = 0;
    var seen_dot = false;
    var prev_digit = false;
    var prev_underscore = false;
    var last = pos;
    while (pos < trimmed.len) {
        const c = decode(trimmed, pos);
        if (isNumberSpace(c.cp)) return error.InvalidNumber;
        if (c.cp == '_') {
            // An underscore must sit between two digits.
            if (!prev_digit) return error.InvalidNumber;
            prev_digit = false;
            prev_underscore = true;
            pos += c.len;
            last = pos;
            continue;
        }
        if (c.cp == '.' and !seen_dot and !prev_underscore) {
            seen_dot = true;
            prev_digit = false;
            pos += c.len;
            last = pos;
            continue;
        }
        if (decimalValue(c.cp) == null) break;
        prev_digit = true;
        prev_underscore = false;
        mantissa_digits += 1;
        pos += c.len;
        last = pos;
    }
    if (mantissa_digits == 0 or prev_underscore) return error.InvalidNumber;

    // Exponent.
    if (pos < trimmed.len and (trimmed[pos] == 'e' or trimmed[pos] == 'E')) {
        var scan = pos + 1;
        if (scan < trimmed.len and (trimmed[scan] == '+' or trimmed[scan] == '-')) scan += 1;
        var exp_digits: usize = 0;
        var exp_prev_digit = false;
        var exp_prev_underscore = false;
        while (scan < trimmed.len) {
            const c = decode(trimmed, scan);
            if (c.cp == '_') {
                if (!exp_prev_digit) return error.InvalidNumber;
                exp_prev_digit = false;
                exp_prev_underscore = true;
                scan += c.len;
                continue;
            }
            if (decimalValue(c.cp) == null) break;
            exp_prev_digit = true;
            exp_prev_underscore = false;
            exp_digits += 1;
            scan += c.len;
        }
        if (exp_digits == 0 or exp_prev_underscore) return error.InvalidNumber;
        last = scan;
    }

    // Nothing may follow the number.
    if (last != trimmed.len) return error.InvalidNumber;

    // Convert the validated text to ASCII (dropping underscores, mapping
    // non-ASCII decimal digits to their value) and let Zig's correctly rounded
    // parser produce the double.
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    var scan: usize = 0;
    while (scan < trimmed.len) {
        const c = decode(trimmed, scan);
        scan += c.len;
        if (c.cp == '_') continue;
        if (len == buf.len) return error.InvalidNumber;
        if (c.cp < 0x80) {
            buf[len] = @intCast(c.cp);
        } else {
            const digit = decimalValue(c.cp) orelse return error.InvalidNumber;
            buf[len] = '0' + digit;
        }
        len += 1;
    }
    return std.fmt.parseFloat(f64, buf[0..len]) catch error.InvalidNumber;
}

const testing = std.testing;

test "parseInt matches python" {
    try testing.expectEqual(@as(i64, 5), (try parseInt("5")).value);
    try testing.expectEqual(@as(i64, 5), (try parseInt(" 5 ")).value);
    try testing.expectEqual(@as(i64, 5), (try parseInt("+5")).value);
    try testing.expectEqual(@as(i64, -5), (try parseInt("-5")).value);
    try testing.expectEqual(@as(i64, 10), (try parseInt("1_0")).value);
    try testing.expectEqual(@as(i64, 12), (try parseInt("١٢")).value);
    try testing.expectEqual(@as(i64, 5), (try parseInt("\u{2000}5\u{3000}")).value);
    try testing.expectEqual(@as(i64, 5), (try parseInt("\r\n5\t")).value);
    try testing.expectEqual(@as(i64, 0), (try parseInt("-0")).value);

    try testing.expectError(error.InvalidNumber, parseInt("1__0"));
    try testing.expectError(error.InvalidNumber, parseInt("_1"));
    try testing.expectError(error.InvalidNumber, parseInt("1_"));
    try testing.expectError(error.InvalidNumber, parseInt("²"));
    try testing.expectError(error.InvalidNumber, parseInt("Ⅻ"));
    try testing.expectError(error.InvalidNumber, parseInt("1.5"));
    try testing.expectError(error.InvalidNumber, parseInt("0x10"));
    try testing.expectError(error.InvalidNumber, parseInt(""));
    try testing.expectError(error.InvalidNumber, parseInt(" "));
    try testing.expectError(error.InvalidNumber, parseInt("+-5"));
    try testing.expectError(error.InvalidNumber, parseInt("٥ ٥"));
    try testing.expectError(error.InvalidNumber, parseInt("\x1c5"));

    // Python keeps arbitrary precision; the port saturates instead.
    const big = try parseInt("99999999999999999999");
    try testing.expect(big.saturated);
    try testing.expectEqual(std.math.maxInt(i64), big.value);
}

test "parseHex matches python" {
    try testing.expectEqual(@as(i64, 31), (try parseHex("1F")).value);
    try testing.expectEqual(@as(i64, 31), (try parseHex("0x1F")).value);
    try testing.expectEqual(@as(i64, 31), (try parseHex("0X1f")).value);
    try testing.expectEqual(@as(i64, 31), (try parseHex("0x_1F")).value);
    try testing.expectEqual(@as(i64, 31), (try parseHex("+1F")).value);
    try testing.expectEqual(@as(i64, -31), (try parseHex("-1F")).value);
    try testing.expectEqual(@as(i64, 31), (try parseHex("1_F")).value);
    try testing.expectEqual(@as(i64, 18), (try parseHex("١٢")).value);
    try testing.expectEqual(@as(i64, 95), (try parseHex("٥F")).value);
    try testing.expectEqual(@as(i64, 177), (try parseHex("0b1")).value);
    try testing.expectEqual(@as(i64, 209), (try parseHex("0d1")).value);
    try testing.expectEqual(@as(i64, 482), (try parseHex("1e2")).value);

    try testing.expectError(error.InvalidNumber, parseHex("0_x1F"));
    try testing.expectError(error.InvalidNumber, parseHex("F_"));
    try testing.expectError(error.InvalidNumber, parseHex("0o7"));
    try testing.expectError(error.InvalidNumber, parseHex("1.0"));
    try testing.expectError(error.InvalidNumber, parseHex("1 F"));
    try testing.expectError(error.InvalidNumber, parseHex("0x"));
    try testing.expectError(error.InvalidNumber, parseHex("0x0x1"));
}

test "parseFloat matches python" {
    try testing.expectEqual(@as(f64, 1.5), try parseFloat("1.5"));
    try testing.expectEqual(@as(f64, 0.5), try parseFloat(".5"));
    try testing.expectEqual(@as(f64, 5.0), try parseFloat("5."));
    try testing.expectEqual(@as(f64, 1000.0), try parseFloat("1.e3"));
    try testing.expectEqual(@as(f64, 1000.0), try parseFloat("1e3"));
    try testing.expectEqual(@as(f64, 1000.0), try parseFloat("1E3"));
    try testing.expectEqual(std.math.inf(f64), try parseFloat("inf"));
    try testing.expectEqual(std.math.inf(f64), try parseFloat("Infinity"));
    try testing.expectEqual(-std.math.inf(f64), try parseFloat("-inf"));
    try testing.expect(std.math.isNan(try parseFloat("nan")));
    try testing.expect(std.math.isNan(try parseFloat("NaN")));
    try testing.expect(std.math.isNan(try parseFloat("-nan")));
    try testing.expect(std.math.isNan(try parseFloat("+nan")));
    try testing.expectEqual(@as(f64, 10.5), try parseFloat("1_0.5"));
    try testing.expectEqual(@as(f64, 1e30), try parseFloat("1e3_0"));
    try testing.expectEqual(@as(f64, 10.01), try parseFloat("1_0.0_1"));
    try testing.expectEqual(@as(f64, 1.5), try parseFloat(" 1.5 "));
    try testing.expectEqual(std.math.inf(f64), try parseFloat("1e400"));
    try testing.expectEqual(@as(f64, 0.0), try parseFloat("1e-400"));
    try testing.expectEqual(@as(f64, -0.0), try parseFloat("-0.0"));
    try testing.expectEqual(@as(f64, 12.5), try parseFloat("١٢.٥"));
    try testing.expectEqual(@as(f64, 10.0), try parseFloat("1_0"));
    try testing.expectEqual(@as(f64, 100.0), try parseFloat("1_0_0"));
    try testing.expectEqual(@as(f64, 12.0), try parseFloat(" ١٢"));
    try testing.expectEqual(@as(f64, 15.0), try parseFloat("١.٥e١"));
    try testing.expectEqual(@as(f64, 100000000000.0), try parseFloat("1_0e1_0"));

    try testing.expectError(error.InvalidNumber, parseFloat("1_.5"));
    try testing.expectError(error.InvalidNumber, parseFloat("1._5"));
    try testing.expectError(error.InvalidNumber, parseFloat("_1.5"));
    try testing.expectError(error.InvalidNumber, parseFloat("1e_3"));
    try testing.expectError(error.InvalidNumber, parseFloat("1 .5"));
    try testing.expectError(error.InvalidNumber, parseFloat("0x10"));
    try testing.expectError(error.InvalidNumber, parseFloat("."));
    try testing.expectError(error.InvalidNumber, parseFloat("e5"));
    try testing.expectError(error.InvalidNumber, parseFloat("1e"));
    try testing.expectError(error.InvalidNumber, parseFloat("1e+"));
    try testing.expectError(error.InvalidNumber, parseFloat("1__0.5"));
    try testing.expectError(error.InvalidNumber, parseFloat("0b1"));
    try testing.expectError(error.InvalidNumber, parseFloat("1d"));
    try testing.expectError(error.InvalidNumber, parseFloat("1.5f"));
    try testing.expectError(error.InvalidNumber, parseFloat("1_0_e3"));
    try testing.expectError(error.InvalidNumber, parseFloat("-.5_"));
    try testing.expectError(error.InvalidNumber, parseFloat(""));
    try testing.expectError(error.InvalidNumber, parseFloat("- 1.5"));
    try testing.expectError(error.InvalidNumber, parseFloat("nan_"));
    try testing.expectError(error.InvalidNumber, parseFloat("in_f"));
}
