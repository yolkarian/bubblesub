//! Drawing command parser (port of `ass_tag_parser/draw_parser.py`).
//!
//! The parser walks the drawing text (`m 0 0 l 100 0 …`), collecting commands
//! with `meta` offsets relative to the drawing text (Python re-parses the
//! drawing block with a fresh `MyIO`, so `meta.start` is 0-based there and the
//! `AssTagDraw`/`AssTagClipVector` item itself has no meta).

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const numbers = @import("numbers.zig");
const io = @import("io.zig");
const ass_struct = @import("ass_struct.zig");
const unicode_tables = @import("unicode_tables.zig");

const Error = errors.Error;
const DrawCmd = ass_struct.DrawCmd;
const DrawPoint = ass_struct.DrawPoint;
const Meta = ass_struct.Meta;
const Reader = io.Reader;

/// `io.peek(1).isspace()` — note Python's `""` (EOF) is not whitespace, but
/// this helper is only used where a character exists.
fn peekIsSpace(reader: *const Reader) bool {
    const cp = reader.peekCp() orelse return false;
    if (cp < 0x80) return switch (cp) {
        ' ', '\t', '\n', 0x0B, 0x0C, '\r' => true,
        else => false,
    };
    return unicode_tables.contains(&unicode_tables.whitespace, cp);
}

/// `ch in ".-0123456789"`. Python's `"" in "…"` is true, and the call sites
/// rely on it: at end of input `peek(1)` is `""`, which *is* "a number char",
/// so `_read_number` is entered and immediately reports `expected number`.
fn isNumberChar(ch: []const u8) bool {
    if (ch.len == 0) return true;
    const c = ch[0];
    return c == '.' or c == '-' or (c >= '0' and c <= '9');
}

/// `_read_number`.
///
/// Returns a float: Python returns an `int` when the literal has no dot, and
/// the only consumer is `AssDrawPoint`, which stores floats (`int` and `float`
/// compare equal in Python's `==`, so tests stay faithful).
fn readNumber(reader: *Reader) Error!f64 {
    while (peekIsSpace(reader)) reader.skip(1);

    const num_start = reader.pos;
    while (true) {
        const ch = reader.peek(1);
        // Python: `if not char or char not in ".-0123456789":` — EOF is not a
        // number character for `_read_number` even though `"" in "…"` is true.
        if (ch.len == 0 or !isNumberChar(ch)) {
            if (reader.pos == num_start) {
                return reader.fail(.parse_error, "expected number", .{});
            }
            break;
        }
        if (ch[0] == '-' and reader.pos != num_start) {
            return reader.fail(.parse_error, "unexpected dash", .{});
        }
        if (ch[0] == '.' and std.mem.findScalar(u8, reader.text[num_start..reader.pos], '.') != null) {
            return reader.fail(.parse_error, "unexpected dot", .{});
        }
        reader.skip(1);
    }

    const literal = reader.text[num_start..reader.pos];
    if (std.mem.findScalar(u8, literal, '.') != null) {
        return numbers.parseFloat(literal) catch errors.failNumber();
    }
    const value = numbers.parseInt(literal) catch return errors.failNumber();
    return @floatFromInt(value.value);
}

fn readPoint(reader: *Reader) Error!DrawPoint {
    const x = try readNumber(reader);
    const y = try readNumber(reader);
    return .{ .x = x, .y = y };
}

/// `_read_points(io, min_count, max_count=None)`.
fn readPoints(
    gpa: Allocator,
    reader: *Reader,
    min_count: usize,
    max_count: ?usize,
) Error![]DrawPoint {
    var points: std.ArrayList(DrawPoint) = .empty;
    errdefer points.deinit(gpa);

    var num: usize = 0;
    while (num < min_count) : (num += 1) {
        try points.append(gpa, try readPoint(reader));
    }
    if (max_count) |max| {
        while (num < max) : (num += 1) {
            try points.append(gpa, try readPoint(reader));
        }
    } else {
        while (!reader.eof()) {
            while (peekIsSpace(reader)) reader.skip(1);
            if (isNumberChar(reader.peek(1))) {
                try points.append(gpa, try readPoint(reader));
            } else break;
        }
    }
    return points.toOwnedSlice(gpa);
}

/// `_parse_draw_commands`.
fn parseDrawCommands(
    gpa: Allocator,
    reader: *Reader,
    out: *std.ArrayList(DrawCmd),
) Error!void {
    while (!reader.eof()) {
        const start_pos = reader.globalPos();
        const cmd = reader.read(1);

        var ret: DrawCmd = undefined;
        if (std.mem.eql(u8, cmd, "m")) {
            ret = .{ .move = .{ .pos = try readPoint(reader), .close = true } };
        } else if (std.mem.eql(u8, cmd, "n")) {
            ret = .{ .move = .{ .pos = try readPoint(reader), .close = false } };
        } else if (std.mem.eql(u8, cmd, "l")) {
            ret = .{ .line = .{ .points = try readPoints(gpa, reader, 1, null) } };
        } else if (std.mem.eql(u8, cmd, "b")) {
            ret = .{ .bezier = .{ .points = try readBezierPoints(gpa, reader) } };
        } else if (std.mem.eql(u8, cmd, "s")) {
            ret = .{ .spline = .{ .points = try readPoints(gpa, reader, 3, null) } };
        } else if (std.mem.eql(u8, cmd, "p")) {
            ret = .{ .extend_spline = .{ .points = try readPoints(gpa, reader, 1, null) } };
        } else if (std.mem.eql(u8, cmd, "c")) {
            ret = .{ .close_spline = .{} };
        } else if (cmd.len == 1 and std.ascii.isWhitespace(cmd[0])) {
            continue;
        } else {
            var msg: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&msg, "unknown draw command {s}", .{cmd}) catch "unknown draw command";
            return errors.failText(reader.diag, .parse_error, start_pos, text);
        }

        ret.metaPtr().* = .{
            .start = start_pos,
            .end = reader.globalPos(),
            .text = reader.global_text[start_pos..reader.globalPos()],
        };
        try out.append(gpa, ret);
    }
}

/// `tuple(_read_points(io, min_count=3, max_count=3))` for `b`.
fn readBezierPoints(gpa: Allocator, reader: *Reader) Error![3]DrawPoint {
    const points = try readPoints(gpa, reader, 3, 3);
    defer gpa.free(points);
    return .{ points[0], points[1], points[2] };
}

/// `MyIO.read(1)` on a non-ASCII character is a whole code point, and Python
/// compares it against `"m"` etc. (`str.isspace()` is false for it) — the port
/// keeps that by checking the raw slice.
/// `parse_draw_commands(text)`.
pub fn parse(gpa: Allocator, text: []const u8, diag: ?*errors.Diagnostic) Error![]DrawCmd {
    var reader = Reader.init(text);
    reader.diag = diag;
    var out: std.ArrayList(DrawCmd) = .empty;
    errdefer {
        for (out.items) |cmd| switch (cmd) {
            .line => |c| gpa.free(c.points),
            .spline => |c| gpa.free(c.points),
            .extend_spline => |c| gpa.free(c.points),
            else => {},
        };
        out.deinit(gpa);
    }
    try parseDrawCommands(gpa, &reader, &out);
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn expectParse(text: []const u8, expected: []const DrawCmd) !void {
    const actual = try parse(testing.allocator, text, null);
    defer ass_struct.freeDrawPath(testing.allocator, actual);
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try testing.expectEqualStrings(want.typeName(), got.typeName());
        switch (want) {
            .move => |w| {
                try testing.expectEqual(w.close, got.move.close);
                try testing.expectEqual(w.pos.x, got.move.pos.x);
                try testing.expectEqual(w.pos.y, got.move.pos.y);
            },
            .line, .spline, .extend_spline => {
                const w_points = switch (want) {
                    .line => |w| w.points,
                    .spline => |w| w.points,
                    .extend_spline => |w| w.points,
                    else => unreachable,
                };
                const got_points = switch (got) {
                    .line => |g| g.points,
                    .spline => |g| g.points,
                    .extend_spline => |g| g.points,
                    else => unreachable,
                };
                try testing.expectEqual(w_points.len, got_points.len);
                for (w_points, got_points) |wp, gp| {
                    try testing.expectEqual(wp.x, gp.x);
                    try testing.expectEqual(wp.y, gp.y);
                }
            },
            .bezier => |w| {
                for (w.points, got.bezier.points) |wp, gp| {
                    try testing.expectEqual(wp.x, gp.x);
                    try testing.expectEqual(wp.y, gp.y);
                }
            },
            .close_spline => {},
        }
    }
}

fn expectError(text: []const u8, expected_message: []const u8) !void {
    var diag: errors.Diagnostic = .{};
    const result = parse(testing.allocator, text, &diag);
    try testing.expectError(error.ParseError, result);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(expected_message, diag.fullMessage(&buf));
}

test "parse draw commands" {
    try expectParse("m 0 0", &.{.{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } }});
    try expectParse("m0 0", &.{.{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } }});
    try expectParse("m0 0c", &.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .close_spline = .{} },
    });
    try expectParse("m0 0m0 0", &.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
    });
    try expectParse("m 1.1 2.2", &.{.{ .move = .{ .pos = .{ .x = 1.1, .y = 2.2 }, .close = true } }});
    try expectParse("m -1 2", &.{.{ .move = .{ .pos = .{ .x = -1, .y = 2 }, .close = true } }});
    try expectParse("n 1 2", &.{.{ .move = .{ .pos = .{ .x = 1, .y = 2 }, .close = false } }});
    try expectParse("l 1 2", &.{.{ .line = .{ .points = &.{.{ .x = 1, .y = 2 }} } }});
    try expectParse("l 1 2 3 4", &.{.{ .line = .{ .points = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } } } }});
    try expectParse("b 1 2 3 4 5 6", &.{.{ .bezier = .{ .points = .{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } } } }});
    try expectParse("s 1 2 3 4 5 6", &.{.{ .spline = .{ .points = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } } } }});
    try expectParse("s 1 2 3 4 5 6 7 8 9 10", &.{.{ .spline = .{ .points = &.{
        .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 }, .{ .x = 7, .y = 8 }, .{ .x = 9, .y = 10 },
    } } }});
    try expectParse("p 1 2", &.{.{ .extend_spline = .{ .points = &.{.{ .x = 1, .y = 2 }} } }});
    try expectParse("p 1 2 3 4", &.{.{ .extend_spline = .{ .points = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } } } }});
    try expectParse("c", &.{.{ .close_spline = .{} }});
    try expectParse("m 0 0 l 100 0 100 100 0 100", &.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .line = .{ .points = &.{ .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } } } },
    });
    try expectParse("m 0 0 s 100 0 100 100 0 100 c", &.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .spline = .{ .points = &.{ .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } } } },
        .{ .close_spline = .{} },
    });
    try expectParse("m 0 0 s 100 0 100 100 0 100 p 0 0 100 0 100 100", &.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .spline = .{ .points = &.{ .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } } } },
        .{ .extend_spline = .{ .points = &.{ .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 } } } },
    });
}

test "parse draw command errors" {
    try expectError("m 1", "syntax error at pos 3: expected number");
    try expectError("m 1 2 3", "syntax error at pos 6: unknown draw command 3");
    try expectError("l", "syntax error at pos 1: expected number");
    try expectError("l 1", "syntax error at pos 3: expected number");
    try expectError("l 1 2 3", "syntax error at pos 7: expected number");
    try expectError("l 1 2 3 4 5", "syntax error at pos 11: expected number");
    try expectError("b", "syntax error at pos 1: expected number");
    try expectError("b 1 2 3 4 5", "syntax error at pos 11: expected number");
    try expectError("b 1 2 3 4 5 6 7", "syntax error at pos 14: unknown draw command 7");
    try expectError("s 1 2 3 4 5", "syntax error at pos 11: expected number");
    try expectError("p 1 2 3 4 5 6 7", "syntax error at pos 15: expected number");
    try expectError("l 1 2 ", "syntax error at pos 6: expected number");
    try expectError("l 1 2  ", "syntax error at pos 7: expected number");
    try expectError("p 1 2 ", "syntax error at pos 6: expected number");
    try expectError("s 1 2 3 ", "syntax error at pos 8: expected number");
    try expectError("m -1-2 3", "syntax error at pos 4: unexpected dash");
    try expectError("m 1.2.3 4", "syntax error at pos 5: unexpected dot");
}

test "draw parser ValueError escapes like python" {
    // Python: `int('-')` raises ValueError which is not a ParseError.
    var diag: errors.Diagnostic = .{};
    try testing.expectError(error.InvalidNumber, parse(testing.allocator, "m - 2", &diag));
}

test "draw command metas are relative to the drawing text" {
    const cmds = try parse(testing.allocator, "m 0 0 l 1 2", null);
    defer ass_struct.freeDrawPath(testing.allocator, cmds);
    try testing.expectEqual(@as(usize, 0), cmds[0].meta().?.start);
    try testing.expectEqual(@as(usize, 5), cmds[0].meta().?.end);
    try testing.expectEqualStrings("m 0 0", cmds[0].meta().?.text);
    try testing.expectEqual(@as(usize, 6), cmds[1].meta().?.start);
    try testing.expectEqual(@as(usize, 11), cmds[1].meta().?.end);
    try testing.expectEqualStrings("l 1 2", cmds[1].meta().?.text);
}
