//! ASS color (port of `ass_parser/ass_color.py`).
//!
//! Colors are stored in the natural RGB order and serialized in the ASS
//! `&HAABBGGRR` order.

const std = @import("std");
const errors = @import("errors.zig");
const util = @import("util.zig");

pub const Color = struct {
    red: u8 = 0,
    green: u8 = 0,
    blue: u8 = 0,
    alpha: u8 = 0,

    pub const ParseError = error{InvalidColor};

    /// Deserialize an ASS text representation (`&HAABBGGRR`, with an optional
    /// trailing `&`).
    pub fn parse(text: []const u8) ParseError!Color {
        return parseDetailed(text, null);
    }

    /// Same as `parse`, but records Python's error message in `msg`.
    pub fn parseDetailed(text: []const u8, msg: ?*errors.Message) ParseError!Color {
        var body = text;
        if (body.len != 0 and body[body.len - 1] == '&') body = body[0 .. body.len - 1];
        if (!std.mem.startsWith(u8, body, "&H")) {
            if (msg) |m| m.set("ASS colors should start with \"&H\"", .{});
            return error.InvalidColor;
        }
        const digits = body[2..];
        const value = util.pyInt(digits, 16) catch {
            if (msg) |m| util.setPyIntError(m, digits, 16);
            return error.InvalidColor;
        };
        const bits: u64 = @bitCast(value);
        return .{
            .red = @truncate(bits),
            .green = @truncate(bits >> 8),
            .blue = @truncate(bits >> 16),
            .alpha = @truncate(bits >> 24),
        };
    }

    /// Serialize to `&HAABBGGRR`.
    pub fn format(self: Color, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("&H{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ self.alpha, self.blue, self.green, self.red });
    }

    /// Returns the `&HAABBGGRR` text in a caller provided buffer.
    pub fn toAssString(self: Color, buffer: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buffer);
        self.format(&w) catch {};
        return w.buffered();
    }

    pub fn eql(a: Color, b: Color) bool {
        return a.red == b.red and a.green == b.green and a.blue == b.blue and a.alpha == b.alpha;
    }
};

const testing = std.testing;

test "parse ass color strings" {
    const cases = [_]struct { text: []const u8, color: Color }{
        .{ .text = "&H01020304", .color = .{ .red = 4, .green = 3, .blue = 2, .alpha = 1 } },
        .{ .text = "&H10203040", .color = .{ .red = 0x40, .green = 0x30, .blue = 0x20, .alpha = 0x10 } },
        .{ .text = "&H102030", .color = .{ .red = 0x30, .green = 0x20, .blue = 0x10, .alpha = 0 } },
        .{ .text = "&H01020304&", .color = .{ .red = 4, .green = 3, .blue = 2, .alpha = 1 } },
        .{ .text = "&H10203040&", .color = .{ .red = 0x40, .green = 0x30, .blue = 0x20, .alpha = 0x10 } },
        .{ .text = "&H102030&", .color = .{ .red = 0x30, .green = 0x20, .blue = 0x10, .alpha = 0 } },
        .{ .text = "&H1&", .color = .{ .red = 1, .green = 0, .blue = 0, .alpha = 0 } },
        .{ .text = "&H-1", .color = .{ .red = 255, .green = 255, .blue = 255, .alpha = 255 } },
        .{ .text = "&H0x10", .color = .{ .red = 16, .green = 0, .blue = 0, .alpha = 0 } },
        .{ .text = "&HFFFFFFFFFFFFFFFFFFFFFFFF", .color = .{ .red = 255, .green = 255, .blue = 255, .alpha = 255 } },
    };
    for (cases) |case| {
        try testing.expect(Color.eql(case.color, try Color.parse(case.text)));
    }
    try testing.expectError(error.InvalidColor, Color.parse("&H&"));
    try testing.expectError(error.InvalidColor, Color.parse("&HX&"));
    try testing.expectError(error.InvalidColor, Color.parse("XX102030&"));
    try testing.expectError(error.InvalidColor, Color.parse("&"));
}

test "color error messages match python" {
    var msg: errors.Message = .{};
    try testing.expectError(error.InvalidColor, Color.parseDetailed("XX102030&", &msg));
    try testing.expectEqualStrings("ASS colors should start with \"&H\"", msg.text);
    try testing.expectError(error.InvalidColor, Color.parseDetailed("&HX&", &msg));
    try testing.expectEqualStrings("invalid literal for int() with base 16: 'X'", msg.text);
    try testing.expectError(error.InvalidColor, Color.parseDetailed("&H&", &msg));
    try testing.expectEqualStrings("invalid literal for int() with base 16: ''", msg.text);
}

test "format ass color" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings(
        "&H00FFFFFF",
        (Color{ .red = 255, .green = 255, .blue = 255 }).toAssString(&buf),
    );
    try testing.expectEqualStrings(
        "&H7F202020",
        (Color{ .red = 0x20, .green = 0x20, .blue = 0x20, .alpha = 0x7F }).toAssString(&buf),
    );
    try testing.expectEqualStrings(
        "&HFF010203",
        (Color{ .red = 3, .green = 2, .blue = 1, .alpha = 255 }).toAssString(&buf),
    );
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try aw.writer.print("{f}", .{(Color{ .red = 1, .green = 2, .blue = 3, .alpha = 4 })});
    try testing.expectEqualStrings("&H04030201", aw.written());
}

test "color round trip" {
    var buf: [16]u8 = undefined;
    const color: Color = .{ .red = 1, .green = 2, .blue = 3, .alpha = 4 };
    const text = color.toAssString(&buf);
    try testing.expect(Color.eql(color, try Color.parse(text)));
}
