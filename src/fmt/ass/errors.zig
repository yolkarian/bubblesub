//! Error reporting for corrupted ASS files (port of `ass_parser/errors.py`).
//!
//! Python raises `CorruptAssError` / `CorruptAssLineError`, both carrying a
//! human readable message. Zig errors carry no payload, so the error itself is
//! the plain [`Error`] and the message, line number and offending line are
//! recorded in a [`Diagnostic`] supplied by the caller.

const std = @import("std");

/// The only failure mode of parsing besides running out of memory.
pub const Error = error{CorruptAss};

/// Room for the longest message the parser can produce. Messages embed at most
/// one field value, so a fixed buffer keeps `Diagnostic` allocation free and
/// copyable.
pub const message_capacity = 1024;

/// A formatted message stored inline.
///
/// `text` points into `buffer` (or at a static string), which is why a filled
/// `Message` must not be copied: copying keeps the pointer to the original
/// buffer. Use [`Diagnostic.fullMessage`] to obtain a copy of the text.
pub const Message = struct {
    buffer: [message_capacity]u8 = undefined,
    text: []const u8 = "",

    pub fn set(self: *Message, comptime fmt: []const u8, args: anytype) void {
        var w = std.Io.Writer.fixed(&self.buffer);
        w.print(fmt, args) catch {};
        self.text = w.buffered();
    }
};

/// Explanation of the last parse error.
///
/// `line` points into the text that was being parsed (the caller keeps it
/// alive); `message` contains no `corrupt ASS file: …` prefix and is either
/// static or points into `storage`.
pub const Diagnostic = struct {
    /// 1-based line number, or 0 for errors not tied to a line (Python's
    /// plain `CorruptAssError`).
    line_num: usize = 0,
    /// Stripped contents of the offending line.
    line: []const u8 = "",
    /// Message without the `corrupt ASS file: …` prefix.
    message: []const u8 = "",
    /// Backing storage for `message`.
    storage: Message = .{},

    /// Whether this is the counterpart of Python's `CorruptAssLineError`.
    pub fn hasLine(self: *const Diagnostic) bool {
        return self.line_num != 0;
    }

    /// Fills in the message (used by the parsing code).
    pub fn setMessage(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        self.storage.set(fmt, args);
        self.message = self.storage.text;
    }

    /// Fills in the message from a [`Message`] built elsewhere.
    pub fn setMessageFrom(self: *Diagnostic, msg: *const Message) void {
        self.setMessage("{s}", .{msg.text});
    }

    /// Writes the message exactly as Python's `str(exception)` would.
    pub fn formatFull(self: *const Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("corrupt ASS file");
        if (!self.hasLine() and self.message.len == 0) return;
        try w.writeAll(": ");
        if (self.hasLine()) {
            try w.print("error while parsing line #{d} (\"{s}\")", .{ self.line_num, self.line });
            if (self.message.len != 0) try w.writeAll(": ");
        }
        try w.writeAll(self.message);
    }

    /// Returns the Python-style message in a caller provided buffer.
    pub fn fullMessage(self: *const Diagnostic, buffer: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buffer);
        self.formatFull(&w) catch {};
        return w.buffered();
    }
};

/// Records a `CorruptAssLineError` and returns the parse error.
pub fn failLine(
    diag: ?*Diagnostic,
    line_num: usize,
    line: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) Error {
    if (diag) |d| {
        d.line_num = line_num;
        d.line = line;
        d.setMessage(fmt, args);
    }
    return error.CorruptAss;
}

/// Records a `CorruptAssError` (an error without line context).
pub fn failNoLine(diag: ?*Diagnostic, comptime fmt: []const u8, args: anytype) Error {
    if (diag) |d| {
        d.line_num = 0;
        d.line = "";
        d.setMessage(fmt, args);
    }
    return error.CorruptAss;
}

const testing = std.testing;

test "line error formats like python" {
    var d: Diagnostic = .{};
    try testing.expectEqual(Error.CorruptAss, failLine(&d, 3, "no value", "expected a colon", .{}));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "corrupt ASS file: error while parsing line #3 (\"no value\"): expected a colon",
        d.fullMessage(&buf),
    );
    try testing.expect(d.hasLine());
    try testing.expectEqualStrings("expected a colon", d.message);
}

test "headerless error formats like python" {
    var d: Diagnostic = .{};
    try testing.expectEqual(Error.CorruptAss, failNoLine(&d, "expected a header", .{}));
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("corrupt ASS file: expected a header", d.fullMessage(&buf));
    try testing.expect(!d.hasLine());

    var empty: Diagnostic = .{};
    var buf2: [64]u8 = undefined;
    try testing.expectEqualStrings("corrupt ASS file", empty.fullMessage(&buf2));
}

test "line error without message" {
    var d: Diagnostic = .{};
    try testing.expectEqual(Error.CorruptAss, failLine(&d, 1, "xxx", "", .{}));
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("corrupt ASS file: error while parsing line #1 (\"xxx\")", d.fullMessage(&buf));
}
