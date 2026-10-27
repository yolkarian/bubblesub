//! Per-code point character properties, answered by GLib (`g_unichar_*`).
//!
//! The Python original classified characters with CPython's own Unicode
//! database (`str.isspace()`, `int()`/`float()` digit values) and with the
//! `regex` module's property tables. The port asks GLib instead; the
//! differences that matter are documented on each function.

const std = @import("std");

const c = @import("c_glib");

/// Python's `str.isspace()`, which is also what Python's `re`/`regex` `\s`
/// matches and what `int()`/`float()` accept around the number.
///
/// CPython's definition is "general category `Zs`, `Zl` or `Zp`, or bidi class
/// `WS`, `B` or `S`": the separators plus the control code points
/// `U+0009..U+000D`, `U+001C..U+001F` and `U+0085`. GLib's `g_unichar_isspace`
/// differs from Python — it omits `U+000B`, `U+001C..U+001F` and `U+0085` — so
/// the separators come from `g_unichar_type` and the control code points are
/// listed explicitly.
pub fn isSpace(cp: u21) bool {
    if (cp < 0x20) {
        return (cp >= 0x09 and cp <= 0x0D) or (cp >= 0x1C and cp <= 0x1F);
    }
    if (cp == 0x85) return true;
    return switch (c.g_unichar_type(cp)) {
        c.G_UNICODE_SPACE_SEPARATOR,
        c.G_UNICODE_LINE_SEPARATOR,
        c.G_UNICODE_PARAGRAPH_SEPARATOR,
        => true,
        else => false,
    };
}

/// The characters Python's `int(text)` and `float(text)` skip around a
/// number.
///
/// CPython copies the ASCII code points of the argument verbatim and only maps
/// the non-ASCII ones through `Py_UNICODE_ISSPACE` to a space
/// (`_PyUnicode_TransformDecimalAndSpaceToASCII`); the number parser then
/// strips ASCII whitespace. So `U+001C..U+001F` are *not* stripped even though
/// `str.isspace()` accepts them, while the non-ASCII separators are.
pub fn isNumberSpace(cp: u21) bool {
    if (cp < 0x7F) return cp == ' ' or (cp >= 0x09 and cp <= 0x0D);
    return isSpace(cp);
}

/// Decimal value of `cp` when it is a Unicode `Nd` digit (Python's `\d`,
/// `int()` and `float()` digit set); `null` otherwise.
///
/// `g_unichar_digit_value` answers for exactly the `Nd` characters (it returns
/// -1 for e.g. `U+00B2 SUPERSCRIPT TWO`), which is CPython's
/// `Py_UNICODE_TODECIMAL`.
pub fn digitValue(cp: u21) ?u8 {
    const value = c.g_unichar_digit_value(cp);
    if (value < 0) return null;
    return @intCast(value);
}

/// True when `cp` is a Unicode decimal digit.
pub fn isDecimal(cp: u21) bool {
    return digitValue(cp) != null;
}

const testing = std.testing;

test "python whitespace set" {
    // The control code points g_unichar_isspace does not report.
    try testing.expect(isSpace(0x0B));
    try testing.expect(isSpace(0x1C));
    try testing.expect(isSpace(0x1F));
    try testing.expect(isSpace(0x85));
    // Separators.
    try testing.expect(isSpace(0x20));
    try testing.expect(isSpace(0xA0));
    try testing.expect(isSpace(0x1680));
    try testing.expect(isSpace(0x2028));
    try testing.expect(isSpace(0x2029));
    try testing.expect(isSpace(0x3000));
    // Not whitespace for Python (`U+180E` became a format character in
    // Unicode 6.3, `U+200B` is a format character too).
    try testing.expect(!isSpace(0x180E));
    try testing.expect(!isSpace(0x200B));
    try testing.expect(!isSpace('a'));
    try testing.expect(!isSpace(0x1B));
}

test "number whitespace skips fewer code points than str.isspace" {
    for ([_]u21{ 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 }) |cp| {
        try testing.expect(isNumberSpace(cp));
    }
    try testing.expect(!isNumberSpace(0x1C));
    try testing.expect(!isNumberSpace(0x1F));
    try testing.expect(!isNumberSpace('5'));
}

test "decimal digits" {
    try testing.expectEqual(@as(?u8, 0), digitValue('0'));
    try testing.expectEqual(@as(?u8, 9), digitValue('9'));
    try testing.expectEqual(@as(?u8, 1), digitValue(0x0661));
    try testing.expectEqual(@as(?u8, 5), digitValue(0xFF15));
    // Non-`Nd` numbers have no digit value.
    try testing.expectEqual(@as(?u8, null), digitValue(0x00B2));
    try testing.expectEqual(@as(?u8, null), digitValue(0x2160));
    try testing.expectEqual(@as(?u8, null), digitValue('a'));
    try testing.expect(isDecimal(0x0661));
    try testing.expect(!isDecimal(0x2160));
}
