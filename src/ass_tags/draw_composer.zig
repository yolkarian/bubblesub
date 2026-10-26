//! Drawing command composer (port of `ass_tag_parser/draw_composer.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const ass_struct = @import("ass_struct.zig");
const errors = @import("errors.zig");

const DrawCmd = ass_struct.DrawCmd;
const Meta = ass_struct.Meta;

/// `Writer` only fails when the sink does (allocation for `Allocating`), so
/// the write errors are mapped to `error.OutOfMemory`.
fn writeAll(w: *std.Io.Writer, text: []const u8) errors.Error!void {
    w.writeAll(text) catch return error.OutOfMemory;
}

fn writeFmt(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) errors.Error!void {
    w.print(fmt, args) catch return error.OutOfMemory;
}

fn writeSmartFloat(w: *std.Io.Writer, value: ?f64) errors.Error!void {
    common.formatSmartFloat(w, value) catch return error.OutOfMemory;
}

fn writePoints(w: *std.Io.Writer, points: []const ass_struct.DrawPoint) errors.Error!void {
    for (points, 0..) |point, i| {
        if (i != 0) try writeAll(w, " ");
        try writeSmartFloat(w, point.x);
        try writeAll(w, " ");
        try writeSmartFloat(w, point.y);
    }
}

fn writeCommand(w: *std.Io.Writer, cmd: DrawCmd) errors.Error!void {
    switch (cmd) {
        .move => |c| {
            try writeAll(w, if (c.close) "m" else "n");
            try writeAll(w, " ");
            try writeSmartFloat(w, c.pos.x);
            try writeAll(w, " ");
            try writeSmartFloat(w, c.pos.y);
        },
        .line => |c| {
            try writeAll(w, "l");
            if (c.points.len != 0) {
                try writeAll(w, " ");
                try writePoints(w, c.points);
            }
        },
        // Python asserts `len(cmd.points) == 3`; the port has a fixed array.
        .bezier => |c| {
            try writeAll(w, "b ");
            try writePoints(w, &c.points);
        },
        .spline => |c| {
            // Python asserts `len(cmd.points) >= 3`.
            try writeAll(w, "s");
            if (c.points.len != 0) {
                try writeAll(w, " ");
                try writePoints(w, c.points);
            }
        },
        .extend_spline => |c| {
            try writeAll(w, "p");
            if (c.points.len != 0) {
                try writeAll(w, " ");
                try writePoints(w, c.points);
            }
        },
        .close_spline => {
            try writeAll(w, "c");
        },
    }
}

/// `compose_draw_commands(commands)`.
///
/// Python builds one tuple of items per command and joins it with spaces, then
/// joins the commands with spaces too — so a command whose items are all empty
/// strings still contributes a separator. The port writes directly, which is
/// byte identical for every command shape the parser can produce (each command
/// always has a letter and, for every shape except `c`, at least one number).
pub fn compose(gpa: Allocator, commands: []const DrawCmd) errors.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    for (commands, 0..) |cmd, i| {
        if (i != 0) aw.writer.writeAll(" ") catch return error.OutOfMemory;
        try writeCommand(&aw.writer, cmd);
    }
    return aw.toOwnedSlice();
}

const testing = std.testing;

fn expectCompose(commands: []const DrawCmd, expected: []const u8) !void {
    const actual = try compose(testing.allocator, commands);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "compose draw commands" {
    try expectCompose(&.{.{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } }}, "m 0 0");
    try expectCompose(&.{.{ .move = .{ .pos = .{ .x = 1, .y = 2 }, .close = false } }}, "n 1 2");
    try expectCompose(&.{.{ .move = .{ .pos = .{ .x = -1, .y = 2 }, .close = true } }}, "m -1 2");
    try expectCompose(&.{.{ .move = .{ .pos = .{ .x = 1.0, .y = 2.0 }, .close = true } }}, "m 1 2");
    try expectCompose(&.{.{ .move = .{ .pos = .{ .x = 1.1, .y = 2.2 }, .close = true } }}, "m 1.1 2.2");
    try expectCompose(&.{.{ .line = .{ .points = &.{.{ .x = 1, .y = 2 }} } }}, "l 1 2");
    try expectCompose(&.{.{ .line = .{ .points = &.{ .{ .x = 1.1, .y = 2.2 }, .{ .x = 3.3, .y = 4.4 } } } }}, "l 1.1 2.2 3.3 4.4");
    try expectCompose(&.{.{ .bezier = .{ .points = .{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } } } }}, "b 1 2 3 4 5 6");
    try expectCompose(&.{.{ .spline = .{ .points = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } } } }}, "s 1 2 3 4 5 6");
    try expectCompose(&.{.{ .spline = .{ .points = &.{
        .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 }, .{ .x = 7, .y = 8 }, .{ .x = 9, .y = 10 },
    } } }}, "s 1 2 3 4 5 6 7 8 9 10");
    try expectCompose(&.{.{ .extend_spline = .{ .points = &.{.{ .x = 1, .y = 2 }} } }}, "p 1 2");
    try expectCompose(&.{.{ .extend_spline = .{ .points = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } } } }}, "p 1 2 3 4");
    try expectCompose(&.{.{ .close_spline = .{} }}, "c");
    try expectCompose(&.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .line = .{ .points = &.{ .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } } } },
    }, "m 0 0 l 100 0 100 100 0 100");
    try expectCompose(&.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .spline = .{ .points = &.{ .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } } } },
        .{ .close_spline = .{} },
    }, "m 0 0 s 100 0 100 100 0 100 c");
    try expectCompose(&.{
        .{ .move = .{ .pos = .{ .x = 0, .y = 0 }, .close = true } },
        .{ .spline = .{ .points = &.{ .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 }, .{ .x = 0, .y = 100 } } } },
        .{ .extend_spline = .{ .points = &.{ .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 } } } },
    }, "m 0 0 s 100 0 100 100 0 100 p 0 0 100 0 100 100");
    try expectCompose(&.{}, "");
}

test "compose empty path of a draw tag" {
    // Python: `compose_ass([AssTagDraw(scale=1, path=[])]) == "{\\p1}{\\p0}"`.
    const actual = try compose(testing.allocator, &.{});
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("", actual);
}
