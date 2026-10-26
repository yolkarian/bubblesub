//! ASS line composer (port of `ass_tag_parser/ass_composer.py`).
//!
//! Turns a list of [`Item`]s back into an ASS line. With `autoinsert` (the
//! Python default) braces are inserted around runs of tags, so a parsed line
//! round-trips; `AssTagListOpening`/`AssTagListEnding` items are ignored in
//! that mode. Without it the caller supplies the delimiters.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ass_struct = @import("ass_struct.zig");
const common = @import("common.zig");
const draw_composer = @import("draw_composer.zig");
const errors = @import("errors.zig");

const DrawCmd = ass_struct.DrawCmd;
const Error = errors.Error;
const Item = ass_struct.Item;

const Context = struct {
    gpa: Allocator,
    writer: *std.Io.Writer.Allocating,
    autoinsert: bool,
    opened: bool = false,
};

/// `Writer.Allocating` only fails when the allocator does, so its
/// `error.WriteFailed` is mapped back to `error.OutOfMemory`.
fn write(ctx: *Context, text: []const u8) Error!void {
    ctx.writer.writer.writeAll(text) catch return error.OutOfMemory;
}

fn writeFmt(ctx: *Context, comptime fmt: []const u8, args: anytype) Error!void {
    ctx.writer.writer.print(fmt, args) catch return error.OutOfMemory;
}

fn writeSmartFloat(ctx: *Context, value: ?f64) Error!void {
    common.formatSmartFloat(&ctx.writer.writer, value) catch return error.OutOfMemory;
}

fn writeSmartInt(ctx: *Context, value: ?i64) Error!void {
    common.formatSmartInt(&ctx.writer.writer, value) catch return error.OutOfMemory;
}

fn writeSmartStr(ctx: *Context, value: ?[]const u8) Error!void {
    common.formatSmartStr(&ctx.writer.writer, value) catch return error.OutOfMemory;
}

fn writeSmartBool(ctx: *Context, value: ?bool) Error!void {
    common.formatSmartBool(&ctx.writer.writer, value) catch return error.OutOfMemory;
}

/// `visitor` — the big `isinstance` chain of the Python composer, in the same
/// order.
fn visit(ctx: *Context, item: Item) Error!void {
    // Python: only `AssTag`s open a brace and only `AssText` closes one — the
    // list delimiters derive from `AssItem` directly and do neither.
    const active = std.meta.activeTag(item);
    const is_tag = active != .text and active != .list_opening and active != .list_ending;
    if (is_tag and ctx.autoinsert and !ctx.opened) {
        try write(ctx, "{");
        ctx.opened = true;
    } else if (active == .text and ctx.autoinsert and ctx.opened) {
        try write(ctx, "}");
        ctx.opened = false;
    }

    switch (item) {
        .list_opening => {
            if (!ctx.autoinsert) try write(ctx, "{");
        },
        .list_ending => {
            if (!ctx.autoinsert) try write(ctx, "}");
        },
        .animation => |animation| {
            try write(ctx, "\\t(");
            if (animation.time1 != null and animation.time2 != null) {
                try writeSmartFloat(ctx, animation.time1);
                try write(ctx, ",");
                try writeSmartFloat(ctx, animation.time2);
                try write(ctx, ",");
            }
            if (animation.acceleration != null) {
                try writeSmartFloat(ctx, animation.acceleration);
                try write(ctx, ",");
            }
            for (animation.tags) |sub| try visit(ctx, sub);
            try write(ctx, ")");
        },
        .text => |run| try write(ctx, run.text),
        .comment => |comment| try write(ctx, comment.text),
        .baseline_offset => |tag| {
            try write(ctx, "\\pbo");
            try writeSmartFloat(ctx, tag.y);
        },
        .draw => |tag| {
            try write(ctx, "\\p");
            try writeSmartInt(ctx, tag.scale);
            try write(ctx, "}");
            const path = try draw_composer.compose(ctx.gpa, tag.path);
            defer ctx.gpa.free(path);
            try write(ctx, path);
            try write(ctx, "{\\p0");
        },
        .alignment => |tag| {
            if (tag.legacy) {
                var value = tag.alignment;
                if (value) |v| {
                    if (v == 4 or v == 5 or v == 6) {
                        value = v + 1;
                    } else if (v == 7 or v == 8 or v == 9) {
                        value = v + 2;
                    }
                }
                try write(ctx, "\\a");
                try writeSmartInt(ctx, value);
            } else {
                try write(ctx, "\\an");
                try writeSmartInt(ctx, tag.alignment);
            }
        },
        .fade => |tag| {
            try write(ctx, "\\fad(");
            try writeSmartFloat(ctx, tag.time1);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.time2);
            try write(ctx, ")");
        },
        .fade_complex => |tag| {
            try write(ctx, "\\fade(");
            try writeFmt(ctx, "{d},{d},{d},", .{ tag.alpha1, tag.alpha2, tag.alpha3 });
            try writeSmartFloat(ctx, tag.time1);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.time2);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.time3);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.time4);
            try write(ctx, ")");
        },
        .move => |tag| {
            try write(ctx, "\\move(");
            try writeSmartFloat(ctx, tag.x1);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.y1);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.x2);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.y2);
            if (tag.time1 != null and tag.time2 != null) {
                try write(ctx, ",");
                try writeSmartFloat(ctx, tag.time1);
                try write(ctx, ",");
                try writeSmartFloat(ctx, tag.time2);
            }
            try write(ctx, ")");
        },
        .color => |tag| {
            if (tag.short) {
                try write(ctx, "\\c");
            } else {
                try writeFmt(ctx, "\\{d}c", .{tag.target});
            }
            if (tag.red != null and tag.green != null and tag.blue != null) {
                try write(ctx, "&H");
                try writeFmt(ctx, "{X:0>2}", .{@as(u8, @truncate(@as(u64, @bitCast(tag.blue.?))))});
                try writeFmt(ctx, "{X:0>2}", .{@as(u8, @truncate(@as(u64, @bitCast(tag.green.?))))});
                try writeFmt(ctx, "{X:0>2}", .{@as(u8, @truncate(@as(u64, @bitCast(tag.red.?))))});
                try write(ctx, "&");
            }
        },
        .alpha => |tag| {
            if (tag.target == 0) {
                try write(ctx, "\\alpha");
            } else {
                try writeFmt(ctx, "\\{d}a", .{tag.target});
            }
            if (tag.value) |value| {
                try write(ctx, "&H");
                try writeFmt(ctx, "{X:0>2}", .{@as(u8, @truncate(@as(u64, @bitCast(value))))});
                try write(ctx, "&");
            }
        },
        .reset_style => |tag| {
            try write(ctx, "\\r");
            try writeSmartStr(ctx, tag.style);
        },
        .border => |tag| {
            try write(ctx, "\\bord");
            try writeSmartFloat(ctx, tag.size);
        },
        .x_border => |tag| {
            try write(ctx, "\\xbord");
            try writeSmartFloat(ctx, tag.size);
        },
        .y_border => |tag| {
            try write(ctx, "\\ybord");
            try writeSmartFloat(ctx, tag.size);
        },
        .shadow => |tag| {
            try write(ctx, "\\shad");
            try writeSmartFloat(ctx, tag.size);
        },
        .x_shadow => |tag| {
            try write(ctx, "\\xshad");
            try writeSmartFloat(ctx, tag.size);
        },
        .y_shadow => |tag| {
            try write(ctx, "\\yshad");
            try writeSmartFloat(ctx, tag.size);
        },
        .x_rotation => |tag| {
            try write(ctx, "\\frx");
            try writeSmartFloat(ctx, tag.angle);
        },
        .y_rotation => |tag| {
            try write(ctx, "\\fry");
            try writeSmartFloat(ctx, tag.angle);
        },
        .z_rotation => |tag| {
            try write(ctx, if (tag.short) "\\fr" else "\\frz");
            try writeSmartFloat(ctx, tag.angle);
        },
        .rotation_origin => |tag| {
            try write(ctx, "\\org(");
            try writeSmartFloat(ctx, tag.x);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.y);
            try write(ctx, ")");
        },
        .position => |tag| {
            try write(ctx, "\\pos(");
            try writeSmartFloat(ctx, tag.x);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.y);
            try write(ctx, ")");
        },
        .x_shear => |tag| {
            try write(ctx, "\\fax");
            try writeSmartFloat(ctx, tag.value);
        },
        .y_shear => |tag| {
            try write(ctx, "\\fay");
            try writeSmartFloat(ctx, tag.value);
        },
        .font_name => |tag| {
            try write(ctx, "\\fn");
            try writeSmartStr(ctx, tag.name);
        },
        .font_size => |tag| {
            try write(ctx, "\\fs");
            try writeSmartFloat(ctx, tag.size);
        },
        .font_encoding => |tag| {
            try write(ctx, "\\fe");
            try writeSmartInt(ctx, tag.encoding);
        },
        .letter_spacing => |tag| {
            try write(ctx, "\\fsp");
            try writeSmartFloat(ctx, tag.spacing);
        },
        .font_x_scale => |tag| {
            try write(ctx, "\\fscx");
            try writeSmartFloat(ctx, tag.scale);
        },
        .font_y_scale => |tag| {
            try write(ctx, "\\fscy");
            try writeSmartFloat(ctx, tag.scale);
        },
        .blur_edges => |tag| {
            try write(ctx, "\\be");
            try writeSmartFloat(ctx, tag.times);
        },
        .blur_edges_gauss => |tag| {
            try write(ctx, "\\blur");
            try writeSmartFloat(ctx, tag.weight);
        },
        .karaoke => |tag| {
            const prefix = switch (tag.karaoke_type) {
                1 => "\\k",
                2 => "\\K",
                3 => "\\kf",
                4 => "\\ko",
                else => return error.InvalidNumber,
            };
            try write(ctx, prefix);
            try writeSmartFloat(ctx, tag.duration / 10);
        },
        .italic => |tag| {
            try write(ctx, "\\i");
            try writeSmartBool(ctx, tag.enabled);
        },
        .underline => |tag| {
            try write(ctx, "\\u");
            try writeSmartBool(ctx, tag.enabled);
        },
        .strikeout => |tag| {
            try write(ctx, "\\s");
            try writeSmartBool(ctx, tag.enabled);
        },
        .wrap_style => |tag| {
            try write(ctx, "\\q");
            try writeSmartInt(ctx, tag.style);
        },
        .bold => |tag| {
            try write(ctx, "\\b");
            if (tag.weight) |weight| {
                try writeFmt(ctx, "{d}", .{weight});
            } else {
                try writeSmartBool(ctx, tag.enabled);
            }
        },
        .clip_rectangle => |tag| {
            try write(ctx, if (tag.inverse) "\\iclip" else "\\clip");
            try write(ctx, "(");
            try writeSmartFloat(ctx, tag.x1);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.y1);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.x2);
            try write(ctx, ",");
            try writeSmartFloat(ctx, tag.y2);
            try write(ctx, ")");
        },
        .clip_vector => |tag| {
            try write(ctx, if (tag.inverse) "\\iclip" else "\\clip");
            try write(ctx, "(");
            if (tag.scale) |scale| {
                try writeFmt(ctx, "{d},", .{scale});
            }
            const path = try draw_composer.compose(ctx.gpa, tag.path);
            defer ctx.gpa.free(path);
            try write(ctx, path);
            try write(ctx, ")");
        },
    }
}

/// `compose_ass(ass_line, autoinsert)`.
pub fn composeOpts(gpa: Allocator, items: []const Item, autoinsert: bool) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var ctx: Context = .{ .gpa = gpa, .writer = &aw, .autoinsert = autoinsert };
    for (items) |item| try visit(&ctx, item);
    if (ctx.opened) try write(&ctx, "}");
    return aw.toOwnedSlice();
}

/// `compose_ass(ass_line)` with Python's default `autoinsert=True`.
pub fn compose(gpa: Allocator, items: []const Item) Error![]u8 {
    return composeOpts(gpa, items, true);
}

const testing = std.testing;

fn expectCompose(items: []const Item, expected: []const u8) !void {
    const actual = try compose(testing.allocator, items);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "compose lines" {
    try expectCompose(&.{}, "");
    try expectCompose(&.{.{ .text = .{ .text = "test" } }}, "test");
    // autoinsert overrides explicit delimiters
    try expectCompose(&.{ .{ .list_opening = .{} }, .{ .list_ending = .{} } }, "");
    try expectCompose(&.{.{ .comment = .{ .text = "asdasd" } }}, "{asdasd}");
    try expectCompose(&.{.{ .draw = .{ .scale = 2, .path = &.{.{ .move = .{ .pos = .{ .x = 3, .y = 4 }, .close = true } }} } }}, "{\\p2}m 3 4{\\p0}");
    try expectCompose(&.{
        .{ .alignment = .{ .alignment = 5, .legacy = false } },
        .{ .alignment = .{ .alignment = 5, .legacy = true } },
    }, "{\\an5\\a6}");
    try expectCompose(&.{
        .{ .text = .{ .text = "abc def" } },
        .{ .alignment = .{ .alignment = 5 } },
        .{ .text = .{ .text = "ghi jkl" } },
        .{ .alignment = .{ .alignment = 5 } },
        .{ .text = .{ .text = "123 456" } },
    }, "abc def{\\an5}ghi jkl{\\an5}123 456");
    try expectCompose(&.{
        .{ .text = .{ .text = "I am " } },
        .{ .bold = .{ .enabled = true } },
        .{ .text = .{ .text = "not" } },
        .{ .bold = .{ .enabled = false } },
        .{ .text = .{ .text = " amused." } },
    }, "I am {\\b1}not{\\b0} amused.");
    try expectCompose(&.{
        .{ .bold = .{ .weight = 100 } },
        .{ .text = .{ .text = "How " } },
        .{ .bold = .{ .weight = 300 } },
        .{ .text = .{ .text = "bold " } },
        .{ .bold = .{ .weight = 500 } },
        .{ .text = .{ .text = "can " } },
        .{ .bold = .{ .weight = 700 } },
        .{ .text = .{ .text = "you " } },
        .{ .bold = .{ .weight = 900 } },
        .{ .text = .{ .text = "get?" } },
    }, "{\\b100}How {\\b300}bold {\\b500}can {\\b700}you {\\b900}get?");
    try expectCompose(&.{
        .{ .text = .{ .text = "-Hey\\N" } },
        .{ .reset_style = .{ .style = "Alternate" } },
        .{ .text = .{ .text = "-Huh?\\N" } },
        .{ .reset_style = .{} },
        .{ .text = .{ .text = "-Who are you?" } },
    }, "-Hey\\N{\\rAlternate}-Huh?\\N{\\r}-Who are you?");
    try expectCompose(&.{
        .{ .color = .{ .red = 0, .green = 0, .blue = 255, .target = 1 } },
        .{ .animation = .{ .tags = &.{.{ .color = .{ .red = 255, .green = 0, .blue = 0, .target = 1 } }} } },
        .{ .text = .{ .text = "Hello!" } },
    }, "{\\1c&HFF0000&\\t(\\1c&H0000FF&)}Hello!");
    try expectCompose(&.{
        .{ .alignment = .{ .alignment = 5 } },
        .{ .animation = .{ .tags = &.{.{ .z_rotation = .{ .angle = 3600 } }}, .time1 = 0, .time2 = 5000 } },
        .{ .text = .{ .text = "Wheee" } },
    }, "{\\an5\\t(0,5000,\\frz3600)}Wheee");
    try expectCompose(&.{
        .{ .alignment = .{ .alignment = 5 } },
        .{ .animation = .{ .tags = &.{.{ .z_rotation = .{ .angle = 3600 } }}, .time1 = 0, .time2 = 5000, .acceleration = 0.5 } },
        .{ .text = .{ .text = "Wheee" } },
    }, "{\\an5\\t(0,5000,0.5,\\frz3600)}Wheee");
    try expectCompose(&.{
        .{ .alignment = .{ .alignment = 5 } },
        .{ .font_x_scale = .{ .scale = 0 } },
        .{ .font_y_scale = .{ .scale = 0 } },
        .{ .animation = .{ .tags = &.{ .{ .font_x_scale = .{ .scale = 100 } }, .{ .font_y_scale = .{ .scale = 100 } } }, .time1 = 0, .time2 = 500 } },
        .{ .text = .{ .text = "Boo!" } },
    }, "{\\an5\\fscx0\\fscy0\\t(0,500,\\fscx100\\fscy100)}Boo!");
    try expectCompose(&.{ .{ .comment = .{ .text = "comment" } }, .{ .bold = .{ .enabled = true } } }, "{comment\\b1}");
    try expectCompose(&.{ .{ .bold = .{ .enabled = true } }, .{ .comment = .{ .text = "comment" } } }, "{\\b1comment}");
    try expectCompose(&.{ .{ .alpha = .{ .value = 0xFF, .target = 2 } }, .{ .comment = .{ .text = "comment" } } }, "{\\2a&HFF&comment}");
    try expectCompose(&.{ .{ .blur_edges = .{ .times = 2 } }, .{ .comment = .{ .text = ".2" } } }, "{\\be2.2}");
    try expectCompose(&.{ .{ .font_size = .{ .size = 5 } }, .{ .comment = .{ .text = ".4" } } }, "{\\fs5.4}");
    try expectCompose(&.{.{ .karaoke = .{ .duration = 505, .karaoke_type = 1 } }}, "{\\k50.5}");
    try expectCompose(&.{ .{ .karaoke = .{ .duration = 500, .karaoke_type = 4 } }, .{ .comment = .{ .text = ".5" } } }, "{\\ko50.5}");
}

test "compose single tags" {
    try expectCompose(&.{.{ .italic = .{ .enabled = true } }}, "{\\i1}");
    try expectCompose(&.{.{ .italic = .{ .enabled = false } }}, "{\\i0}");
    try expectCompose(&.{.{ .italic = .{} }}, "{\\i}");
    try expectCompose(&.{.{ .bold = .{ .weight = 300 } }}, "{\\b300}");
    try expectCompose(&.{.{ .bold = .{ .enabled = true } }}, "{\\b1}");
    try expectCompose(&.{.{ .bold = .{} }}, "{\\b}");
    try expectCompose(&.{.{ .border = .{ .size = 4.4 } }}, "{\\bord4.4}");
    try expectCompose(&.{.{ .border = .{} }}, "{\\bord}");
    try expectCompose(&.{.{ .x_border = .{ .size = 1.0 } }}, "{\\xbord1}");
    try expectCompose(&.{.{ .y_shadow = .{ .size = 4.4 } }}, "{\\yshad4.4}");
    try expectCompose(&.{.{ .blur_edges = .{ .times = 2 } }}, "{\\be2}");
    try expectCompose(&.{.{ .blur_edges_gauss = .{ .weight = 4.4 } }}, "{\\blur4.4}");
    try expectCompose(&.{.{ .font_name = .{ .name = "Comic Sans" } }}, "{\\fnComic Sans}");
    try expectCompose(&.{.{ .font_encoding = .{ .encoding = 5 } }}, "{\\fe5}");
    try expectCompose(&.{.{ .font_size = .{ .size = 15 } }}, "{\\fs15}");
    try expectCompose(&.{.{ .font_x_scale = .{ .scale = 5.5 } }}, "{\\fscx5.5}");
    try expectCompose(&.{.{ .letter_spacing = .{ .spacing = -5.5 } }}, "{\\fsp-5.5}");
    try expectCompose(&.{.{ .x_rotation = .{ .angle = -5.5 } }}, "{\\frx-5.5}");
    try expectCompose(&.{.{ .z_rotation = .{ .angle = 1.0 } }}, "{\\frz1}");
    try expectCompose(&.{.{ .z_rotation = .{ .angle = 1.0, .short = true } }}, "{\\fr1}");
    try expectCompose(&.{.{ .rotation_origin = .{ .x = 1, .y = 2 } }}, "{\\org(1,2)}");
    try expectCompose(&.{.{ .x_shear = .{ .value = -1.5 } }}, "{\\fax-1.5}");
    try expectCompose(&.{.{ .color = .{ .red = 0x56, .green = 0x34, .blue = 0x12, .target = 1, .short = true } }}, "{\\c&H123456&}");
    try expectCompose(&.{.{ .color = .{ .target = 4 } }}, "{\\4c}");
    try expectCompose(&.{.{ .alpha = .{ .value = 0x12, .target = 0 } }}, "{\\alpha&H12&}");
    try expectCompose(&.{.{ .alpha = .{ .target = 3 } }}, "{\\3a}");
    try expectCompose(&.{.{ .karaoke = .{ .duration = 500, .karaoke_type = 2 } }}, "{\\K50}");
    try expectCompose(&.{.{ .alignment = .{ .alignment = 5 } }}, "{\\an5}");
    try expectCompose(&.{.{ .alignment = .{} }}, "{\\an}");
    try expectCompose(&.{.{ .alignment = .{ .legacy = true } }}, "{\\a}");
    try expectCompose(&.{.{ .alignment = .{ .alignment = 9, .legacy = true } }}, "{\\a11}");
    try expectCompose(&.{.{ .wrap_style = .{ .style = 3 } }}, "{\\q3}");
    try expectCompose(&.{.{ .reset_style = .{ .style = "Some style" } }}, "{\\rSome style}");
    try expectCompose(&.{.{ .draw = .{ .scale = 1 } }}, "{\\p1}{\\p0}");
    try expectCompose(&.{.{ .baseline_offset = .{ .y = -50 } }}, "{\\pbo-50}");
    try expectCompose(&.{.{ .position = .{ .x = 1.1, .y = 2.2 } }}, "{\\pos(1.1,2.2)}");
    try expectCompose(&.{.{ .move = .{ .x1 = 1, .y1 = 2, .x2 = 3, .y2 = 4 } }}, "{\\move(1,2,3,4)}");
    try expectCompose(&.{.{ .move = .{ .x1 = 1, .y1 = 2, .x2 = 3, .y2 = 4, .time1 = 100, .time2 = 300 } }}, "{\\move(1,2,3,4,100,300)}");
    try expectCompose(&.{.{ .fade = .{ .time1 = 1.1, .time2 = 2.2 } }}, "{\\fad(1.1,2.2)}");
    try expectCompose(&.{.{ .fade_complex = .{ .alpha1 = 1, .alpha2 = 2, .alpha3 = 3, .time1 = 4.4, .time2 = 5.5, .time3 = 6.6, .time4 = 7.7 } }}, "{\\fade(1,2,3,4.4,5.5,6.6,7.7)}");
    try expectCompose(&.{.{ .animation = .{ .time1 = 1, .time2 = 2, .acceleration = 3 } }}, "{\\t(1,2,3,)}");
    try expectCompose(&.{.{ .animation = .{ .acceleration = 1 } }}, "{\\t(1,)}");
    try expectCompose(&.{.{ .animation = .{ .time1 = 50, .time2 = 100, .tags = &.{ .{ .blur_edges = .{ .times = 5 } }, .{ .font_size = .{ .size = 40 } } } } }}, "{\\t(50,100,\\be5\\fs40)}");
    try expectCompose(&.{.{ .clip_rectangle = .{ .x1 = 1.1, .y1 = 2.2, .x2 = 3.3, .y2 = 4.4, .inverse = true } }}, "{\\iclip(1.1,2.2,3.3,4.4)}");
    try expectCompose(&.{.{ .clip_vector = .{ .scale = 1, .path = &.{.{ .move = .{ .pos = .{ .x = 50, .y = 0 }, .close = true } }}, .inverse = false } }}, "{\\clip(1,m 50 0)}");
    try expectCompose(&.{.{ .clip_vector = .{ .path = &.{.{ .move = .{ .pos = .{ .x = 50, .y = 0 }, .close = true } }}, .inverse = true } }}, "{\\iclip(m 50 0)}");
}

test "compose without autoinsert" {
    const items = [_]Item{
        .{ .list_opening = .{} },
        .{ .bold = .{ .enabled = true } },
        .{ .list_ending = .{} },
        .{ .text = .{ .text = "x" } },
    };
    const actual = try composeOpts(testing.allocator, &items, false);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("{\\b1}x", actual);
}
