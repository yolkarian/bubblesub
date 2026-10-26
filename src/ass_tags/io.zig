//! Reader over an ASS line (port of `ass_tag_parser/io.py`).
//!
//! Python's `MyIO` wraps a `StringIO` over a `str` and remembers where that
//! string sits inside the string of the enclosing parse (`parent_pos`), which
//! is what `global_pos` and `global_text` are used for. The port keeps the
//! same structure over UTF-8 bytes; "characters" (`read(1)`, `peek(2)`) are
//! code points, so `\p{…}`-free ASCII behaviour is unchanged and multi-byte
//! characters are never split. All positions are byte offsets.

const std = @import("std");
const errors = @import("errors.zig");

pub const Reader = struct {
    /// Text this reader iterates over.
    text: []const u8,
    /// Offset of `text[0]` inside `global_text`.
    parent_pos: usize = 0,
    /// The full text being parsed; `meta` slices and error offsets refer to it.
    global_text: []const u8,
    /// Cursor, a byte offset into `text`.
    pos: usize = 0,
    /// Where parse errors are recorded (Python raises instead).
    diag: ?*errors.Diagnostic = null,

    /// `MyIO("text")` with `global_text` defaulting to `text`.
    pub fn init(text: []const u8) Reader {
        return .{ .text = text, .global_text = text };
    }

    /// Records an error at the cursor (`raise SomeParseError(self.global_pos…)`).
    pub fn fail(
        self: *const Reader,
        kind: errors.Kind,
        comptime fmt: []const u8,
        args: anytype,
    ) errors.Error {
        return errors.fail(self.diag, kind, self.globalPos(), fmt, args);
    }

    pub fn eof(self: *const Reader) bool {
        return self.pos == self.text.len;
    }

    /// Offset of the cursor inside `global_text`.
    pub fn globalPos(self: *const Reader) usize {
        return self.parent_pos + self.pos;
    }

    /// `MyIO.divide(start, end)`: a sub reader over `text[start..end]`.
    pub fn divide(self: *const Reader, start: usize, end: usize) Reader {
        const s = @min(start, self.text.len);
        const e = @min(@max(end, s), self.text.len);
        return .{
            .text = self.text[s..e],
            .parent_pos = self.parent_pos + start,
            .global_text = self.global_text,
            .diag = self.diag,
        };
    }

    /// Byte length of the code point at `pos` (1 for invalid UTF-8, 0 at EOF).
    pub fn cpLen(self: *const Reader, pos: usize) usize {
        if (pos >= self.text.len) return 0;
        const len = std.unicode.utf8ByteSequenceLength(self.text[pos]) catch return 1;
        if (pos + len > self.text.len) return 1;
        _ = std.unicode.utf8Decode(self.text[pos..][0..len]) catch return 1;
        return len;
    }

    /// `read(num)` — consumes `num` code points (fewer at EOF, none past it).
    pub fn read(self: *Reader, num: usize) []const u8 {
        const start = self.pos;
        var remaining = num;
        while (remaining > 0 and self.pos < self.text.len) : (remaining -= 1) {
            self.pos += self.cpLen(self.pos);
        }
        return self.text[start..self.pos];
    }

    /// `peek(num)` — the next `num` code points without consuming them.
    pub fn peek(self: *const Reader, num: usize) []const u8 {
        var end = self.pos;
        var remaining = num;
        while (remaining > 0 and end < self.text.len) : (remaining -= 1) {
            end += self.cpLen(end);
        }
        return self.text[self.pos..end];
    }

    /// `skip(num)` — consumes `num` code points. Python's `StringIO.seek`
    /// clamps past the end; the port stops at EOF (the two only differ after a
    /// `read` already returned "" and every such call site has hit `eof`).
    pub fn skip(self: *Reader, num: usize) void {
        _ = self.read(num);
    }

    /// True if the next code point is `byte` (ASCII).
    pub fn peekIs(self: *const Reader, byte: u8) bool {
        return self.pos < self.text.len and self.text[self.pos] == byte;
    }

    /// The next code point, or `null` at EOF (invalid UTF-8 yields the byte).
    pub fn peekCp(self: *const Reader) ?u21 {
        if (self.pos >= self.text.len) return null;
        const len = self.cpLen(self.pos);
        if (len == 1) return self.text[self.pos];
        return std.unicode.utf8Decode(self.text[self.pos..][0..len]) catch self.text[self.pos];
    }
};

const testing = std.testing;

test "reader basics" {
    var r = Reader.init("ab\\Nc");
    try testing.expectEqualStrings("a", r.read(1));
    try testing.expectEqual(@as(usize, 1), r.pos);
    try testing.expectEqualStrings("b\\", r.peek(2));
    try testing.expectEqualStrings("b\\", r.read(2));
    try testing.expectEqualStrings("N", r.read(1));
    try testing.expectEqualStrings("c", r.read(1));
    try testing.expect(r.eof());
    try testing.expectEqualStrings("", r.read(1));
    try testing.expectEqual(@as(usize, 1), r.cpLen(4));
    try testing.expectEqual(@as(usize, 0), r.cpLen(5));
}

test "reader divide keeps global offsets" {
    const text = "{\\t(\\b1)}";
    var outer = Reader.init(text);
    try testing.expectEqualStrings("{", outer.read(1));
    var inner = outer.divide(1, 8);
    try testing.expectEqualStrings("\\t(\\b1)", inner.text);
    try testing.expectEqual(@as(usize, 1), inner.parent_pos);
    try testing.expectEqual(@as(usize, 1), inner.globalPos());
    try testing.expectEqualStrings("\\t(", inner.read(3));
    try testing.expectEqual(@as(usize, 4), inner.globalPos());
    try testing.expectEqualStrings(text, inner.global_text);
}

test "reader multi byte" {
    var r = Reader.init("é\\b");
    try testing.expectEqualStrings("é", r.read(1));
    try testing.expectEqual(@as(usize, 2), r.pos);
    try testing.expectEqualStrings("\\b", r.read(9));
}
