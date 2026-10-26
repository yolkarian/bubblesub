//! Formatting helpers shared by the composers (port of
//! `ass_tag_parser/common.py`).
//!
//! `smart_float` is Python's `str(float)` — the *shortest* representation that
//! round-trips — with trailing zeros and a trailing dot removed. Zig's
//! `std.fmt.float.render(…, .scientific)` produces the same shortest digits,
//! but always in scientific notation (`1e0`, `1.2345e3`), so the digits are
//! re-laid out in Python's rules: fixed notation for decimal exponents in
//! `-4 ..= 15`, scientific (`1e+16`, `5e-05`) outside of that range.

const std = @import("std");

/// Digits plus exponent of a shortest round-trip float representation.
const Decomposed = struct {
    /// `d.ddd…` digits without the dot, at least one digit.
    digits: []const u8,
    /// Value = 0.<digits> * 10^point_pos (the decimal point sits before
    /// `digits[point_pos]`).
    point_pos: i32,
    negative: bool,
};

fn decompose(buf: []u8, value: f64) Decomposed {
    const text = std.fmt.float.render(buf, value, .{ .mode = .scientific }) catch unreachable;
    var pos: usize = 0;
    const negative = text.len != 0 and text[0] == '-';
    if (negative) pos += 1;
    const exp_at = std.mem.findScalar(u8, text[pos..], 'e') orelse unreachable;
    const mantissa = text[pos..][0..exp_at];
    const exponent = std.fmt.parseInt(i32, text[pos + exp_at + 1 ..], 10) catch unreachable;
    // Mantissa is `d` or `d.ddd…`.
    const dot_at = std.mem.findScalar(u8, mantissa, '.');
    const int_len: i32 = if (dot_at) |at| @intCast(at) else @intCast(mantissa.len);
    var digits_len: usize = mantissa.len;
    if (dot_at != null) digits_len -= 1;
    return .{
        .digits = mantissa,
        .point_pos = int_len + exponent,
        .negative = negative,
    };
}

/// `str(float)` for finite, non-NaN values.
fn formatFinitePython(w: *std.Io.Writer, value: f64) std.Io.Writer.Error!void {
    if (value == 0) {
        try w.writeAll(if (std.math.signbit(value)) "-0.0" else "0.0");
        return;
    }
    var buf: [64]u8 = undefined;
    const d = decompose(&buf, value);
    // Collect the digits without the dot.
    var digits: [32]u8 = undefined;
    var len: usize = 0;
    for (d.digits) |c| {
        if (c == '.') continue;
        digits[len] = c;
        len += 1;
    }
    // Strip trailing zeros (Python's repr never has them, but keep it robust).
    var digit_count = len;
    while (digit_count > 1 and digits[digit_count - 1] == '0') digit_count -= 1;

    if (d.negative) try w.writeAll("-");

    // Python switches to scientific notation when the decimal exponent is
    // < -4 or >= 16.
    const sci_exponent = d.point_pos - 1;
    if (sci_exponent < -4 or sci_exponent >= 16) {
        try w.writeAll(digits[0..1]);
        if (digit_count > 1) {
            try w.writeAll(".");
            try w.writeAll(digits[1..digit_count]);
        }
        try w.writeAll("e");
        // Python always prints the sign and at least two exponent digits.
        if (sci_exponent >= 0) {
            try w.print("+{d:0>2}", .{@as(u32, @intCast(sci_exponent))});
        } else {
            try w.print("-{d:0>2}", .{@as(u32, @intCast(-sci_exponent))});
        }
        return;
    }

    if (d.point_pos <= 0) {
        try w.writeAll("0.");
        var zeros: i32 = d.point_pos;
        while (zeros < 0) : (zeros += 1) try w.writeAll("0");
        try w.writeAll(digits[0..digit_count]);
    } else if (d.point_pos >= digit_count) {
        try w.writeAll(digits[0..digit_count]);
        var zeros: usize = @as(usize, @intCast(d.point_pos)) - digit_count;
        while (zeros > 0) : (zeros -= 1) try w.writeAll("0");
        try w.writeAll(".0");
    } else {
        const split: usize = @intCast(d.point_pos);
        try w.writeAll(digits[0..split]);
        try w.writeAll(".");
        try w.writeAll(digits[split..digit_count]);
    }
}

/// Writes `float(value)` exactly like CPython's `str(float)`.
pub fn formatFloatPython(w: *std.Io.Writer, value: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(value)) {
        try w.writeAll("nan");
    } else if (std.math.isInf(value)) {
        try w.writeAll(if (value > 0) "inf" else "-inf");
    } else {
        try formatFinitePython(w, value);
    }
}

/// `smart_float`: `f"{float(value)}".rstrip("0").rstrip(".")`, `""` for null.
pub fn formatSmartFloat(w: *std.Io.Writer, value: ?f64) std.Io.Writer.Error!void {
    const v = value orelse return;
    var buf: [64]u8 = undefined;
    var inner = std.Io.Writer.fixed(&buf);
    try formatFloatPython(&inner, v);
    var text = inner.buffered();
    // `.rstrip("0")` then `.rstrip(".")`. Python strips every trailing zero,
    // which for integral values like `1e+16` leaves `1e+1`; replicate it
    // verbatim.
    while (text.len > 0 and text[text.len - 1] == '0') text = text[0 .. text.len - 1];
    while (text.len > 0 and text[text.len - 1] == '.') text = text[0 .. text.len - 1];
    try w.writeAll(text);
}

/// `smart_int`: `str(value)`, `""` for null.
pub fn formatSmartInt(w: *std.Io.Writer, value: ?i64) std.Io.Writer.Error!void {
    const v = value orelse return;
    try w.print("{d}", .{v});
}

/// `smart_str`: the string, `""` for null.
pub fn formatSmartStr(w: *std.Io.Writer, value: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll(value orelse "");
}

/// `smart_bool`: `"1"`/`"0"`, `""` for null. Python treats the value as a
/// number here (`1 if value >= 1 else "0"`), but every caller passes a bool.
pub fn formatSmartBool(w: *std.Io.Writer, value: ?bool) std.Io.Writer.Error!void {
    if (value) |v| try w.writeAll(if (v) "1" else "0");
}

const testing = std.testing;

fn fmt(buf: []u8, value: ?f64) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    formatSmartFloat(&w, value) catch {};
    return w.buffered();
}

fn fmtFull(buf: []u8, value: f64) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    formatFloatPython(&w, value) catch {};
    return w.buffered();
}

test "python float formatting" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("1.0", fmtFull(&buf, 1.0));
    try testing.expectEqualStrings("4.4", fmtFull(&buf, 4.4));
    try testing.expectEqualStrings("1e+16", fmtFull(&buf, 1e16));
    try testing.expectEqualStrings("1000000000000000.0", fmtFull(&buf, 1e15));
    try testing.expectEqualStrings("1e-05", fmtFull(&buf, 1e-5));
    try testing.expectEqualStrings("0.0001", fmtFull(&buf, 1e-4));
    try testing.expectEqualStrings("1234.5", fmtFull(&buf, 1234.5));
    try testing.expectEqualStrings("100.0", fmtFull(&buf, 100.0));
    try testing.expectEqualStrings("0.0", fmtFull(&buf, 0.0));
    try testing.expectEqualStrings("-0.0", fmtFull(&buf, -0.0));
    try testing.expectEqualStrings("1.1", fmtFull(&buf, 1.1));
    try testing.expectEqualStrings("1e+300", fmtFull(&buf, 1e300));
    try testing.expectEqualStrings("1.2345678901234567", fmtFull(&buf, 1.2345678901234567));
    try testing.expectEqualStrings("9999999999999998.0", fmtFull(&buf, 9999999999999998.0));
    try testing.expectEqualStrings("inf", fmtFull(&buf, std.math.inf(f64)));
    try testing.expectEqualStrings("-inf", fmtFull(&buf, -std.math.inf(f64)));
    try testing.expectEqualStrings("nan", fmtFull(&buf, std.math.nan(f64)));
    try testing.expectEqualStrings("3600.0", fmtFull(&buf, 3600.0));
    try testing.expectEqualStrings("1e+21", fmtFull(&buf, 1e21));
    try testing.expectEqualStrings("1.5e-07", fmtFull(&buf, 1.5e-7));
    try testing.expectEqualStrings("0.1", fmtFull(&buf, 0.1));
    try testing.expectEqualStrings("0.3333333333333333", fmtFull(&buf, 1.0 / 3.0));
    try testing.expectEqualStrings("1e+17", fmtFull(&buf, 1e17));
    try testing.expectEqualStrings("9007199254740992.0", fmtFull(&buf, 9007199254740992.0));
    try testing.expectEqualStrings("0.001", fmtFull(&buf, 1e-3));
    try testing.expectEqualStrings("5e-324", fmtFull(&buf, 5e-324));
    try testing.expectEqualStrings("1.7976931348623157e+308", fmtFull(&buf, 1.7976931348623157e308));
    try testing.expectEqualStrings("0.5", fmtFull(&buf, 0.5));
    try testing.expectEqualStrings("1.2345678901234568e+17", fmtFull(&buf, 123456789012345678.0));
}

test "smart float strips zeros" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("1", fmt(&buf, 1.0));
    try testing.expectEqualStrings("4.4", fmt(&buf, 4.4));
    try testing.expectEqualStrings("1e+3", fmt(&buf, 1e300));
    try testing.expectEqualStrings("1000000000000000", fmt(&buf, 1e15));
    try testing.expectEqualStrings("1e-05", fmt(&buf, 1e-5));
    try testing.expectEqualStrings("0.0001", fmt(&buf, 1e-4));
    try testing.expectEqualStrings("1234.5", fmt(&buf, 1234.5));
    try testing.expectEqualStrings("100", fmt(&buf, 100.0));
    try testing.expectEqualStrings("0", fmt(&buf, 0.0));
    try testing.expectEqualStrings("-0", fmt(&buf, -0.0));
    try testing.expectEqualStrings("inf", fmt(&buf, std.math.inf(f64)));
    try testing.expectEqualStrings("-inf", fmt(&buf, -std.math.inf(f64)));
    try testing.expectEqualStrings("nan", fmt(&buf, std.math.nan(f64)));
    try testing.expectEqualStrings("3600", fmt(&buf, 3600.0));
    try testing.expectEqualStrings("1e+21", fmt(&buf, 1e21));
    try testing.expectEqualStrings("1.5e-07", fmt(&buf, 1.5e-7));
    try testing.expectEqualStrings("", fmt(&buf, null));
}

test "smart int/str/bool" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    formatSmartInt(&w, 5) catch {};
    formatSmartInt(&w, null) catch {};
    formatSmartStr(&w, "abc") catch {};
    formatSmartStr(&w, null) catch {};
    formatSmartBool(&w, true) catch {};
    formatSmartBool(&w, false) catch {};
    formatSmartBool(&w, null) catch {};
    try testing.expectEqualStrings("5abc10", w.buffered());
}
