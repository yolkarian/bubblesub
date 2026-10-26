//! Error reporting for ASS tag parsing (port of `ass_tag_parser/errors.py`).
//!
//! Python raises `ParseError` subclasses carrying `f"syntax error at pos {pos}"`
//! plus an optional detail. Zig errors carry no payload, so the error itself is
//! [`Error.ParseError`] ([`Error.InvalidNumber`] stands in for the `ValueError`
//! that the draw parser can leak) and the position, kind and message are
//! recorded in a caller supplied [`Diagnostic`].
//!
//! Positions are **byte** offsets into the parsed line. Python used string
//! (code point) indices; the port works on UTF-8 bytes because every consumer
//! (event text slicing, spell checking) needs byte offsets. For pure ASCII
//! lines — which is what ASS tags are — the two are identical.

const std = @import("std");

/// Every failure mode of this module.
pub const Error = error{
    /// A `ParseError` (see [`Diagnostic`]); mirrors Python's `ParseError`.
    ParseError,
    /// Python's `ValueError` escaping the draw parser (`int()`/`float()` on a
    /// malformed number, e.g. `{\p1}m - 2`). It has no position.
    InvalidNumber,
    OutOfMemory,
};

/// Which Python exception class the error corresponds to.
pub const Kind = enum {
    /// Plain `ParseError` (draw parser messages).
    parse_error,
    unexpected_curly_brace,
    unknown_tag,
    unterminated_curly_brace,
    bad_ass_tag_argument,
};

/// Room for the longest message the parser can produce.
pub const message_capacity = 256;

/// Explanation of the last parse error.
///
/// `pos` and `message` reproduce `str(exception)` of the Python original.
pub const Diagnostic = struct {
    /// Byte offset reported by the Python exception.
    pos: usize = 0,
    kind: Kind = .parse_error,
    buffer: [message_capacity]u8 = undefined,
    /// Detail without the `syntax error at pos N` prefix ("" when the Python
    /// exception carried no message).
    text: []const u8 = "",

    /// Stores the detail message, truncating pathologically long ones.
    pub fn setMessage(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        var w = std.Io.Writer.fixed(&self.buffer);
        w.print(fmt, args) catch {};
        self.text = w.buffered();
    }

    /// Writes the message exactly as Python's `str(exception)` would.
    pub fn formatFull(self: *const Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("syntax error at pos {d}", .{self.pos});
        if (self.text.len != 0) {
            try w.writeAll(": ");
            try w.writeAll(self.text);
        }
    }

    /// Returns the Python-style message in a caller provided buffer.
    pub fn fullMessage(self: *const Diagnostic, buffer: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buffer);
        self.formatFull(&w) catch {};
        return w.buffered();
    }
};

/// Records an error of `kind` at `pos` and returns it.
pub fn fail(
    diag: ?*Diagnostic,
    kind: Kind,
    pos: usize,
    comptime fmt: []const u8,
    args: anytype,
) Error {
    if (diag) |d| {
        d.pos = pos;
        d.kind = kind;
        d.setMessage(fmt, args);
    }
    return error.ParseError;
}

/// [`fail`] with a preformatted message slice.
pub fn failText(diag: ?*Diagnostic, kind: Kind, pos: usize, text: []const u8) Error {
    if (diag) |d| {
        d.pos = pos;
        d.kind = kind;
        const len = @min(text.len, d.buffer.len);
        @memcpy(d.buffer[0..len], text[0..len]);
        d.text = d.buffer[0..len];
    }
    return error.ParseError;
}

/// Returns `error.InvalidNumber` (Python's `ValueError`).
pub fn failNumber() Error {
    return error.InvalidNumber;
}

const testing = std.testing;

test "diagnostic formats like python" {
    var d: Diagnostic = .{};
    fail(&d, .unexpected_curly_brace, 4, "unexpected curly brace", .{}) catch {};
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("syntax error at pos 4: unexpected curly brace", d.fullMessage(&buf));
    try testing.expectEqual(Kind.unexpected_curly_brace, d.kind);

    var d2: Diagnostic = .{};
    fail(&d2, .bad_ass_tag_argument, 13, "\\move takes 4 or 6 arguments (got 3)", .{}) catch {};
    var buf2: [128]u8 = undefined;
    try testing.expectEqualStrings("syntax error at pos 13: \\move takes 4 or 6 arguments (got 3)", d2.fullMessage(&buf2));

    var d3: Diagnostic = .{};
    fail(&d3, .parse_error, 0, "", .{}) catch {};
    try testing.expectEqual(Kind.parse_error, d3.kind);
    var buf3: [64]u8 = undefined;
    try testing.expectEqualStrings("syntax error at pos 0", d3.fullMessage(&buf3));
}
