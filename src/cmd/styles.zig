//! Style commands for scripts: what the styles manager dialog does, one
//! operation per command (`style-list` is in `query.zig`). Each change is
//! one undo step; renaming a style renames it in the lines that use it, as
//! in the dialog.

const std = @import("std");

const api = @import("api");
const fmt = @import("fmt");

const manager = @import("styles_manager.zig");
const sub_util = @import("sub_util.zig");

const Style = fmt.ass.Style;
const Color = fmt.ass.Color;

const yes_no = [_][]const u8{ "yes", "no" };

/// The style properties `style-add` and `style-set` accept; the names match
/// the fields `style-list` reports.
const property_args = [_]api.ArgSpec{
    .{ .dest = "font", .flags = &.{"--font"}, .help = "font name" },
    .{ .dest = "size", .value_type = .int, .flags = &.{"--size"}, .help = "font size" },
    .{ .dest = "bold", .flags = &.{"--bold"}, .choices = &yes_no, .help = "bold text" },
    .{ .dest = "italic", .flags = &.{"--italic"}, .choices = &yes_no, .help = "italic text" },
    .{ .dest = "underline", .flags = &.{"--underline"}, .choices = &yes_no, .help = "underlined text" },
    .{ .dest = "strike_out", .flags = &.{"--strike-out"}, .choices = &yes_no, .help = "struck out text" },
    .{ .dest = "primary_color", .value_type = .color, .flags = &.{"--primary-color"}, .help = "fill color: &HAABBGGRR (alpha 00 is opaque) or #RRGGBB" },
    .{ .dest = "secondary_color", .value_type = .color, .flags = &.{"--secondary-color"}, .help = "karaoke color before the highlight" },
    .{ .dest = "outline_color", .value_type = .color, .flags = &.{"--outline-color"}, .help = "outline (border) color" },
    .{ .dest = "back_color", .value_type = .color, .flags = &.{"--back-color"}, .help = "shadow or box color" },
    .{ .dest = "scale_x", .value_type = .float, .flags = &.{"--scale-x"}, .help = "horizontal scale in percent" },
    .{ .dest = "scale_y", .value_type = .float, .flags = &.{"--scale-y"}, .help = "vertical scale in percent" },
    .{ .dest = "spacing", .value_type = .float, .flags = &.{"--spacing"}, .help = "extra space between letters in pixels" },
    .{ .dest = "angle", .value_type = .float, .flags = &.{"--angle"}, .help = "rotation in degrees" },
    .{ .dest = "border_style", .flags = &.{"--border-style"}, .choices = &.{ "1", "3" }, .help = "1: outline and shadow, 3: opaque box" },
    .{ .dest = "outline", .value_type = .float, .flags = &.{"--outline"}, .help = "outline width in pixels" },
    .{ .dest = "shadow", .value_type = .float, .flags = &.{"--shadow"}, .help = "shadow distance in pixels" },
    .{ .dest = "alignment", .value_type = .int, .flags = &.{"--alignment"}, .help = "position like a numpad: 1-3 bottom, 4-6 middle, 7-9 top" },
    .{ .dest = "margin_left", .value_type = .int, .flags = &.{"--margin-left"}, .help = "left margin in pixels" },
    .{ .dest = "margin_right", .value_type = .int, .flags = &.{"--margin-right"}, .help = "right margin in pixels" },
    .{ .dest = "margin_vertical", .value_type = .int, .flags = &.{"--margin-vertical"}, .help = "vertical margin in pixels" },
    .{ .dest = "encoding", .value_type = .int, .flags = &.{"--encoding"}, .help = "font encoding (1: default)" },
};

fn nameArg(comptime help: []const u8) api.ArgSpec {
    return .{ .dest = "name", .metavar = "name", .help = help };
}

/// The style called `name`, or a command error naming the styles there are.
fn styleNamed(ctx: *api.Context, name: []const u8) anyerror!*Style {
    if (ctx.api.subs.styles().getByName(name)) |style| return style;
    var names: std.Io.Writer.Allocating = .init(ctx.arena);
    for (ctx.api.subs.styles().slice(), 0..) |style, i| {
        if (i > 0) try names.writer.writeAll(", ");
        try names.writer.writeAll(style.name);
    }
    return ctx.fail("no style named \"{s}\"; the styles are: {s}", .{ name, names.written() });
}

fn requireFreeName(ctx: *api.Context, name: []const u8) anyerror!void {
    if (std.mem.trim(u8, name, " \t").len == 0 or std.mem.findAny(u8, name, ",\n\r") != null) {
        return ctx.fail("\"{s}\" cannot be a style name (empty, or with a comma or a line break)", .{name});
    }
    if (manager.uniqueNameExists(ctx.api, name)) return ctx.fail("a style named \"{s}\" already exists", .{name});
}

/// Parses `&HAABBGGRR`/`&HBBGGRR` (ASS) or `#RRGGBB` (opaque).
pub fn parseColor(text: []const u8) ?Color {
    if (std.mem.startsWith(u8, text, "#")) {
        const digits = text[1..];
        if (digits.len != 6) return null;
        const value = std.fmt.parseInt(u32, digits, 16) catch return null;
        return .{ .red = @truncate(value >> 16), .green = @truncate(value >> 8), .blue = @truncate(value), .alpha = 0 };
    }
    return Color.parse(text) catch null;
}

fn floatArg(ctx: *api.Context, dest: []const u8, flag: []const u8) anyerror!?f64 {
    const text = ctx.str(dest) orelse return null;
    const value = fmt.ass.util.pyFloat(text) catch return ctx.fail("argument {s}: invalid number: '{s}'", .{ flag, text });
    if (!std.math.isFinite(value)) return ctx.fail("argument {s}: invalid number: '{s}'", .{ flag, text });
    return value;
}

fn yesNoArg(ctx: *api.Context, dest: []const u8) ?bool {
    const text = ctx.str(dest) orelse return null;
    return std.mem.eql(u8, text, "yes");
}

fn colorArg(ctx: *api.Context, dest: []const u8, flag: []const u8) anyerror!?Color {
    const text = ctx.str(dest) orelse return null;
    return parseColor(text) orelse ctx.fail("argument {s}: expected &HAABBGGRR or #RRGGBB, got '{s}'", .{ flag, text });
}

fn i32Arg(ctx: *api.Context, dest: []const u8, flag: []const u8) anyerror!?i32 {
    const value = try sub_util.intArg(ctx, dest, flag) orelse return null;
    return std.math.cast(i32, value) orelse ctx.fail("argument {s}: {d} is out of range", .{ flag, value });
}

/// Applies the property options given to `style`; returns how many there
/// were. Everything is validated before the style changes.
fn applyProperties(ctx: *api.Context, style: *Style) anyerror!usize {
    const font = ctx.str("font");
    if (font) |name| {
        if (std.mem.trim(u8, name, " ").len == 0 or std.mem.findAny(u8, name, ",\n\r") != null) {
            return ctx.fail("argument --font: invalid font name '{s}'", .{name});
        }
    }
    const size = try i32Arg(ctx, "size", "--size");
    if (size) |value| if (value <= 0) return ctx.fail("argument --size: must be positive", .{});
    const alignment = try i32Arg(ctx, "alignment", "--alignment");
    if (alignment) |value| if (value < 1 or value > 9) return ctx.fail("argument --alignment: expected 1 to 9", .{});
    const colors = [4]?Color{
        try colorArg(ctx, "primary_color", "--primary-color"),
        try colorArg(ctx, "secondary_color", "--secondary-color"),
        try colorArg(ctx, "outline_color", "--outline-color"),
        try colorArg(ctx, "back_color", "--back-color"),
    };
    const scale_x = try floatArg(ctx, "scale_x", "--scale-x");
    const scale_y = try floatArg(ctx, "scale_y", "--scale-y");
    const spacing = try floatArg(ctx, "spacing", "--spacing");
    const angle = try floatArg(ctx, "angle", "--angle");
    const outline = try floatArg(ctx, "outline", "--outline");
    const shadow = try floatArg(ctx, "shadow", "--shadow");
    const margin_left = try i32Arg(ctx, "margin_left", "--margin-left");
    const margin_right = try i32Arg(ctx, "margin_right", "--margin-right");
    const margin_vertical = try i32Arg(ctx, "margin_vertical", "--margin-vertical");
    const encoding = try i32Arg(ctx, "encoding", "--encoding");
    const border_style: ?i32 = if (ctx.str("border_style")) |text| (if (std.mem.eql(u8, text, "3")) 3 else 1) else null;

    var count: usize = 0;
    style.beginUpdate();
    defer style.endUpdate();
    if (font) |value| {
        try style.setFontName(value);
        count += 1;
    }
    if (size) |value| {
        style.setFontSize(value);
        count += 1;
    }
    inline for (.{
        .{ "bold", Style.setBold },
        .{ "italic", Style.setItalic },
        .{ "underline", Style.setUnderline },
        .{ "strike_out", Style.setStrikeOut },
    }) |entry| {
        if (yesNoArg(ctx, entry[0])) |value| {
            entry[1](style, value);
            count += 1;
        }
    }
    const color_setters = [4]*const fn (*Style, Color) void{ Style.setPrimaryColor, Style.setSecondaryColor, Style.setOutlineColor, Style.setBackColor };
    for (colors, color_setters) |color, setter| {
        if (color) |value| {
            setter(style, value);
            count += 1;
        }
    }
    const float_values = [6]?f64{ scale_x, scale_y, spacing, angle, outline, shadow };
    const float_setters = [6]*const fn (*Style, f64) void{ Style.setScaleX, Style.setScaleY, Style.setSpacing, Style.setAngle, Style.setOutline, Style.setShadow };
    for (float_values, float_setters) |value, setter| {
        if (value) |v| {
            setter(style, v);
            count += 1;
        }
    }
    const int_values = [6]?i32{ border_style, alignment, margin_left, margin_right, margin_vertical, encoding };
    const int_setters = [6]*const fn (*Style, i32) void{ Style.setBorderStyle, Style.setAlignment, Style.setMarginLeft, Style.setMarginRight, Style.setMarginVertical, Style.setEncoding };
    for (int_values, int_setters) |value, setter| {
        if (value) |v| {
            setter(style, v);
            count += 1;
        }
    }
    return count;
}

/// `style-add NAME [--from STYLE] [properties]`.
pub const style_add: api.Command = .{
    .names = &.{"style-add"},
    .category = .style,
    .kind = .edit,
    .help_text = "Adds a new style.",
    .help_text_extra = "The style starts with the default properties, or those of --from, then the options given.",
    .args = &([_]api.ArgSpec{
        nameArg("name of the new style"),
        .{ .dest = "from", .flags = &.{"--from"}, .help = "copy the properties of this style" },
    } ++ property_args),
    .examples = &.{
        .{ .cmdline = "style-add Sign --from Default --alignment 8 --bold yes", .help = "a bold top-centre variant of Default" },
    },
    .run = runAdd,
};

fn runAdd(ctx: *api.Context) anyerror!void {
    const name = ctx.str("name") orelse return ctx.fail("missing style name", .{});
    try requireFreeName(ctx, name);
    const gpa = ctx.api.gpa;
    const style = if (ctx.str("from")) |source_name| blk: {
        const copy = try (try styleNamed(ctx, source_name)).clone(gpa);
        errdefer copy.destroy();
        try copy.setName(name);
        break :blk copy;
    } else try Style.create(gpa, .{ .name = name });
    errdefer style.destroy();
    _ = try applyProperties(ctx, style);

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    try ctx.api.subs.styles().append(style);
}

/// `style-set NAME [properties]`.
pub const style_set: api.Command = .{
    .names = &.{"style-set"},
    .category = .style,
    .kind = .edit,
    .help_text = "Changes properties of a style.",
    .args = &([_]api.ArgSpec{nameArg("style to change")} ++ property_args),
    .examples = &.{
        .{ .cmdline = "style-set Default --font 'Noto Sans' --size 52", .help = "bigger text in another font" },
        .{ .cmdline = "style-set Default --primary-color '#FFFF00' --outline 3", .help = "yellow text with a thicker outline" },
    },
    .run = runSet,
};

fn runSet(ctx: *api.Context) anyerror!void {
    const style = try styleNamed(ctx, ctx.str("name") orelse "");
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    if (try applyProperties(ctx, style) == 0) return ctx.unavailable("nothing to change: give the properties to set", .{});
}

/// `style-rename OLD NEW`.
pub const style_rename: api.Command = .{
    .names = &.{"style-rename"},
    .category = .style,
    .kind = .edit,
    .help_text = "Renames a style and the lines that use it.",
    .args = &.{
        nameArg("style to rename"),
        .{ .dest = "new_name", .metavar = "new_name", .help = "its new name" },
    },
    .run = runRename,
};

fn runRename(ctx: *api.Context) anyerror!void {
    const style = try styleNamed(ctx, ctx.str("name") orelse "");
    const new_name = ctx.str("new_name") orelse return ctx.fail("missing new name", .{});
    try requireFreeName(ctx, new_name);
    try manager.renameStyle(ctx.api, style.index, new_name);
}

/// `style-clone NAME NEW`.
pub const style_clone: api.Command = .{
    .names = &.{"style-clone"},
    .category = .style,
    .kind = .edit,
    .help_text = "Copies a style under a new name.",
    .args = &.{
        nameArg("style to copy"),
        .{ .dest = "new_name", .metavar = "new_name", .help = "name of the copy, which is placed right after the original" },
    },
    .run = runClone,
};

fn runClone(ctx: *api.Context) anyerror!void {
    const style = try styleNamed(ctx, ctx.str("name") orelse "");
    const new_name = ctx.str("new_name") orelse return ctx.fail("missing new name", .{});
    try requireFreeName(ctx, new_name);
    const copy = try style.clone(ctx.api.gpa);
    errdefer copy.destroy();
    try copy.setName(new_name);
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    try ctx.api.subs.styles().insertDetached(style.index + 1, &.{copy});
}

/// `style-delete NAME [--replace-with STYLE | --force]`.
pub const style_delete: api.Command = .{
    .names = &.{"style-delete"},
    .category = .style,
    .kind = .edit,
    .help_text = "Deletes a style.",
    .help_text_extra = "A style that lines use is only deleted with --replace-with or --force.",
    .args = &.{
        nameArg("style to delete"),
        .{ .dest = "replace_with", .flags = &.{"--replace-with"}, .group = 0, .help = "give the lines that use the style this one instead" },
        .{ .dest = "force", .flags = &.{"--force"}, .action = .store_true, .group = 0, .help = "delete it even though lines use it" },
    },
    .groups = &.{.{}},
    .run = runDelete,
};

fn runDelete(ctx: *api.Context) anyerror!void {
    const style = try styleNamed(ctx, ctx.str("name") orelse "");
    const replacement: ?*Style = if (ctx.str("replace_with")) |other| try styleNamed(ctx, other) else null;
    if (replacement == style) return ctx.fail("a style cannot replace itself", .{});

    var users: usize = 0;
    for (ctx.api.subs.events().slice()) |event| {
        if (std.mem.eql(u8, event.style_name, style.name)) users += 1;
    }
    if (users > 0 and replacement == null and !ctx.flag("force")) {
        return ctx.fail("{d} lines use style \"{s}\": pass --replace-with STYLE or --force", .{ users, style.name });
    }

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    if (replacement) |other| {
        for (ctx.api.subs.events().slice()) |event| {
            if (std.mem.eql(u8, event.style_name, style.name)) try event.setStyleName(other.name);
        }
    }
    ctx.api.subs.styles().remove(style.index, 1);
}

/// `style-move NAME (--up | --down | --to N)`.
pub const style_move: api.Command = .{
    .names = &.{"style-move"},
    .category = .style,
    .kind = .edit,
    .help_text = "Moves a style up or down the style list.",
    .args = &.{
        nameArg("style to move"),
        .{ .dest = "direction", .flags = &.{"--up"}, .action = .store_const, .const_value = "up", .group = 0, .help = "one place up" },
        .{ .dest = "direction", .flags = &.{"--down"}, .action = .store_const, .const_value = "down", .group = 0, .help = "one place down" },
        .{ .dest = "to", .value_type = .int, .flags = &.{"--to"}, .group = 0, .help = "to this position, counted from 1" },
    },
    .groups = &.{.{ .required = true }},
    .run = runMove,
};

fn runMove(ctx: *api.Context) anyerror!void {
    const style = try styleNamed(ctx, ctx.str("name") orelse "");
    const styles = ctx.api.subs.styles();
    if (try sub_util.intArg(ctx, "to", "--to")) |position| {
        if (position < 1 or position > styles.len()) return ctx.fail("argument --to: expected 1 to {d}", .{styles.len()});
        const target: usize = @intCast(position - 1);
        if (target == style.index) return ctx.unavailable("the style is already there", .{});
        var capture = ctx.api.undo.capture();
        defer _ = capture.end();
        var taken: [1]*Style = undefined;
        styles.take(style.index, 1, &taken);
        try styles.insertDetached(target, &taken);
        return;
    }
    const moved = if (std.mem.eql(u8, ctx.str("direction") orelse "", "up"))
        try manager.moveStyleUp(ctx.api, style.index)
    else
        try manager.moveStyleDown(ctx.api, style.index);
    if (!moved) return ctx.unavailable("the style cannot move further", .{});
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &style_add, &style_set, &style_rename, &style_clone, &style_delete, &style_move };

test parseColor {
    const yellow = parseColor("#FFFF00").?;
    try std.testing.expectEqual(@as(u8, 255), yellow.red);
    try std.testing.expectEqual(@as(u8, 255), yellow.green);
    try std.testing.expectEqual(@as(u8, 0), yellow.blue);
    const ass = parseColor("&H8000FF00").?;
    try std.testing.expectEqual(@as(u8, 0x80), ass.alpha);
    try std.testing.expectEqual(@as(u8, 0xFF), ass.green);
    try std.testing.expect(parseColor("#FFF") == null);
    try std.testing.expect(parseColor("yellow") == null);
}
