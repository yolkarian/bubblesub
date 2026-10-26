//! ASS styles (port of `ass_style.py`, `ass_style_list.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Color = @import("color.zig").Color;
const errors = @import("errors.zig");
const list = @import("list.zig");
const tabular = @import("tabular.zig");
const util = @import("util.zig");

/// ASS style.
///
/// `name` and `font_name` are owned; the numeric fields mirror the Python
/// dataclass defaults exactly.
pub const Style = struct {
    const Self = @This();

    gpa: Allocator,
    name: []const u8 = "",
    font_name: []const u8 = "Arial",
    font_size: i32 = 20,
    primary_color: Color = .{ .red = 255, .green = 255, .blue = 255, .alpha = 0 },
    secondary_color: Color = .{ .red = 255, .green = 0, .blue = 0, .alpha = 0 },
    outline_color: Color = .{ .red = 32, .green = 32, .blue = 32, .alpha = 0 },
    back_color: Color = .{ .red = 32, .green = 32, .blue = 32, .alpha = 127 },
    bold: bool = true,
    italic: bool = false,
    underline: bool = false,
    strike_out: bool = false,
    scale_x: f64 = 100.0,
    scale_y: f64 = 100.0,
    spacing: f64 = 0.0,
    angle: f64 = 0.0,
    border_style: i32 = 1,
    outline: f64 = 3.0,
    shadow: f64 = 0.0,
    alignment: i32 = 2,
    margin_left: i32 = 20,
    margin_right: i32 = 20,
    margin_vertical: i32 = 20,
    encoding: i32 = 1,

    parent: ?*StyleList = null,
    index: usize = 0,

    update_depth: u32 = 0,
    dirty: bool = false,

    /// Field values used to construct a style. Defaults match `AssStyle`.
    pub const Fields = struct {
        name: []const u8 = "",
        font_name: []const u8 = "Arial",
        font_size: i32 = 20,
        primary_color: Color = .{ .red = 255, .green = 255, .blue = 255, .alpha = 0 },
        secondary_color: Color = .{ .red = 255, .green = 0, .blue = 0, .alpha = 0 },
        outline_color: Color = .{ .red = 32, .green = 32, .blue = 32, .alpha = 0 },
        back_color: Color = .{ .red = 32, .green = 32, .blue = 32, .alpha = 127 },
        bold: bool = true,
        italic: bool = false,
        underline: bool = false,
        strike_out: bool = false,
        scale_x: f64 = 100.0,
        scale_y: f64 = 100.0,
        spacing: f64 = 0.0,
        angle: f64 = 0.0,
        border_style: i32 = 1,
        outline: f64 = 3.0,
        shadow: f64 = 0.0,
        alignment: i32 = 2,
        margin_left: i32 = 20,
        margin_right: i32 = 20,
        margin_vertical: i32 = 20,
        encoding: i32 = 1,
    };

    /// Creates a detached style, copying its strings.
    pub fn create(gpa: Allocator, fields: Fields) Allocator.Error!*Self {
        const self = try gpa.create(Self);
        self.* = .{
            .gpa = gpa,
            .font_size = fields.font_size,
            .primary_color = fields.primary_color,
            .secondary_color = fields.secondary_color,
            .outline_color = fields.outline_color,
            .back_color = fields.back_color,
            .bold = fields.bold,
            .italic = fields.italic,
            .underline = fields.underline,
            .strike_out = fields.strike_out,
            .scale_x = fields.scale_x,
            .scale_y = fields.scale_y,
            .spacing = fields.spacing,
            .angle = fields.angle,
            .border_style = fields.border_style,
            .outline = fields.outline,
            .shadow = fields.shadow,
            .alignment = fields.alignment,
            .margin_left = fields.margin_left,
            .margin_right = fields.margin_right,
            .margin_vertical = fields.margin_vertical,
            .encoding = fields.encoding,
        };
        errdefer gpa.destroy(self);
        self.name = try gpa.dupe(u8, fields.name);
        errdefer gpa.free(self.name);
        self.font_name = try gpa.dupe(u8, fields.font_name);
        return self;
    }

    /// Frees the style and its strings.
    pub fn destroy(self: *Self) void {
        const gpa = self.gpa;
        gpa.free(self.name);
        gpa.free(self.font_name);
        self.parent = null;
        self.index = 0;
        gpa.destroy(self);
    }

    /// Creates a detached copy (Python's `copy(style)`).
    pub fn clone(self: *const Self, gpa: Allocator) Allocator.Error!*Self {
        const copy = try Self.create(gpa, .{
            .name = self.name,
            .font_name = self.font_name,
            .font_size = self.font_size,
            .primary_color = self.primary_color,
            .secondary_color = self.secondary_color,
            .outline_color = self.outline_color,
            .back_color = self.back_color,
            .bold = self.bold,
            .italic = self.italic,
            .underline = self.underline,
            .strike_out = self.strike_out,
            .scale_x = self.scale_x,
            .scale_y = self.scale_y,
            .spacing = self.spacing,
            .angle = self.angle,
            .border_style = self.border_style,
            .outline = self.outline,
            .shadow = self.shadow,
            .alignment = self.alignment,
            .margin_left = self.margin_left,
            .margin_right = self.margin_right,
            .margin_vertical = self.margin_vertical,
            .encoding = self.encoding,
        });
        return copy;
    }

    /// Field-wise equality, ignoring the parent list and the index.
    pub fn eql(a: *const Self, b: *const Self) bool {
        return std.mem.eql(u8, a.name, b.name) and
            std.mem.eql(u8, a.font_name, b.font_name) and
            a.font_size == b.font_size and
            Color.eql(a.primary_color, b.primary_color) and
            Color.eql(a.secondary_color, b.secondary_color) and
            Color.eql(a.outline_color, b.outline_color) and
            Color.eql(a.back_color, b.back_color) and
            a.bold == b.bold and
            a.italic == b.italic and
            a.underline == b.underline and
            a.strike_out == b.strike_out and
            a.scale_x == b.scale_x and
            a.scale_y == b.scale_y and
            a.spacing == b.spacing and
            a.angle == b.angle and
            a.border_style == b.border_style and
            a.outline == b.outline and
            a.shadow == b.shadow and
            a.alignment == b.alignment and
            a.margin_left == b.margin_left and
            a.margin_right == b.margin_right and
            a.margin_vertical == b.margin_vertical and
            a.encoding == b.encoding;
    }

    /// Scales the style by `factor` as a single batched update.
    pub fn scale(self: *Self, factor: f64) void {
        self.beginUpdate();
        self.setFontSize(pyIntTrunc(@as(f64, @floatFromInt(self.font_size)) * factor));
        self.setOutline(self.outline * factor);
        self.setShadow(self.shadow * factor);
        self.setMarginLeft(pyIntTrunc(@as(f64, @floatFromInt(self.margin_left)) * factor));
        self.setMarginRight(pyIntTrunc(@as(f64, @floatFromInt(self.margin_right)) * factor));
        self.setMarginVertical(pyIntTrunc(@as(f64, @floatFromInt(self.margin_vertical)) * factor));
        self.endUpdate();
    }

    // -- setters ----------------------------------------------------------

    pub fn setName(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setString(&self.name, value);
    }

    pub fn setFontName(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setString(&self.font_name, value);
    }

    pub fn setFontSize(self: *Self, value: i32) void {
        if (self.font_size == value) return;
        self.font_size = value;
        self.afterChange();
    }

    pub fn setPrimaryColor(self: *Self, value: Color) void {
        if (Color.eql(self.primary_color, value)) return;
        self.primary_color = value;
        self.afterChange();
    }

    pub fn setSecondaryColor(self: *Self, value: Color) void {
        if (Color.eql(self.secondary_color, value)) return;
        self.secondary_color = value;
        self.afterChange();
    }

    pub fn setOutlineColor(self: *Self, value: Color) void {
        if (Color.eql(self.outline_color, value)) return;
        self.outline_color = value;
        self.afterChange();
    }

    pub fn setBackColor(self: *Self, value: Color) void {
        if (Color.eql(self.back_color, value)) return;
        self.back_color = value;
        self.afterChange();
    }

    pub fn setBold(self: *Self, value: bool) void {
        if (self.bold == value) return;
        self.bold = value;
        self.afterChange();
    }

    pub fn setItalic(self: *Self, value: bool) void {
        if (self.italic == value) return;
        self.italic = value;
        self.afterChange();
    }

    pub fn setUnderline(self: *Self, value: bool) void {
        if (self.underline == value) return;
        self.underline = value;
        self.afterChange();
    }

    pub fn setStrikeOut(self: *Self, value: bool) void {
        if (self.strike_out == value) return;
        self.strike_out = value;
        self.afterChange();
    }

    pub fn setScaleX(self: *Self, value: f64) void {
        if (self.scale_x == value) return;
        self.scale_x = value;
        self.afterChange();
    }

    pub fn setScaleY(self: *Self, value: f64) void {
        if (self.scale_y == value) return;
        self.scale_y = value;
        self.afterChange();
    }

    pub fn setSpacing(self: *Self, value: f64) void {
        if (self.spacing == value) return;
        self.spacing = value;
        self.afterChange();
    }

    pub fn setAngle(self: *Self, value: f64) void {
        if (self.angle == value) return;
        self.angle = value;
        self.afterChange();
    }

    pub fn setBorderStyle(self: *Self, value: i32) void {
        if (self.border_style == value) return;
        self.border_style = value;
        self.afterChange();
    }

    pub fn setOutline(self: *Self, value: f64) void {
        if (self.outline == value) return;
        self.outline = value;
        self.afterChange();
    }

    pub fn setShadow(self: *Self, value: f64) void {
        if (self.shadow == value) return;
        self.shadow = value;
        self.afterChange();
    }

    pub fn setAlignment(self: *Self, value: i32) void {
        if (self.alignment == value) return;
        self.alignment = value;
        self.afterChange();
    }

    pub fn setMarginLeft(self: *Self, value: i32) void {
        if (self.margin_left == value) return;
        self.margin_left = value;
        self.afterChange();
    }

    pub fn setMarginRight(self: *Self, value: i32) void {
        if (self.margin_right == value) return;
        self.margin_right = value;
        self.afterChange();
    }

    pub fn setMarginVertical(self: *Self, value: i32) void {
        if (self.margin_vertical == value) return;
        self.margin_vertical = value;
        self.afterChange();
    }

    pub fn setEncoding(self: *Self, value: i32) void {
        if (self.encoding == value) return;
        self.encoding = value;
        self.afterChange();
    }

    fn setString(self: *Self, field: *[]const u8, value: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, field.*, value)) return;
        const owned = try self.gpa.dupe(u8, value);
        self.gpa.free(field.*);
        field.* = owned;
        self.afterChange();
    }

    // -- change batching --------------------------------------------------

    pub fn beginUpdate(self: *Self) void {
        self.update_depth += 1;
    }

    pub fn endUpdate(self: *Self) void {
        if (self.update_depth == 0) return;
        self.update_depth -= 1;
        if (self.update_depth != 0) return;
        if (self.dirty) {
            self.dirty = false;
            self.emitChanged();
        }
    }

    fn afterChange(self: *Self) void {
        if (self.update_depth != 0) {
            self.dirty = true;
            return;
        }
        self.emitChanged();
    }

    fn emitChanged(self: *Self) void {
        if (self.parent) |parent| parent.notifyModified(self);
    }
};

/// Python's `int(float)`: truncation towards zero, saturating out-of-range.
pub fn pyIntTrunc(value: f64) i32 {
    if (std.math.isNan(value)) return 0;
    const truncated = @trunc(value);
    if (truncated >= @as(f64, @floatFromInt(std.math.maxInt(i32)))) return std.math.maxInt(i32);
    if (truncated <= @as(f64, @floatFromInt(std.math.minInt(i32)))) return std.math.minInt(i32);
    return @intFromFloat(truncated);
}

/// `Format:` line of the styles section.
pub const header_line = "Format: Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV,Encoding";

/// ASS styles container.
pub const StyleList = list.ItemList(Style, StyleHooks);

/// Table hooks for `StyleList`.
pub const StyleHooks = struct {
    pub const default_name = "V4+ Styles";

    /// `AssStyleList.get_by_name` uses this to look styles up.
    pub fn nameOf(item: *const Style) []const u8 {
        return item.name;
    }

    pub fn isLinked(item: *const Style) bool {
        return item.parent != null;
    }

    pub fn link(item: *Style, parent: *StyleList) void {
        item.parent = parent;
    }

    pub fn unlink(item: *Style) void {
        item.parent = null;
        item.index = 0;
    }

    pub fn setIndex(item: *Style, index: usize) void {
        item.index = index;
    }

    pub fn destroy(item: *Style) void {
        item.destroy();
    }

    pub fn eql(a: *const Style, b: *const Style) bool {
        return Style.eql(a, b);
    }

    pub fn produceHeader(w: *std.Io.Writer, style_list: *StyleList) std.Io.Writer.Error!void {
        _ = style_list;
        try w.writeAll(header_line);
    }

    pub fn produceRow(w: *std.Io.Writer, item: *const Style) std.Io.Writer.Error!void {
        var color_buffer: [16]u8 = undefined;
        try w.writeAll("Style: ");
        try tabular.writeCommaEscaped(w, item.name);
        try w.writeByte(',');
        try tabular.writeCommaEscaped(w, item.font_name);
        try w.print(",{d},", .{item.font_size});
        try w.writeAll(item.primary_color.toAssString(&color_buffer));
        try w.writeByte(',');
        try w.writeAll(item.secondary_color.toAssString(&color_buffer));
        try w.writeByte(',');
        try w.writeAll(item.outline_color.toAssString(&color_buffer));
        try w.writeByte(',');
        try w.writeAll(item.back_color.toAssString(&color_buffer));
        try w.writeAll(if (item.bold) ",-1" else ",0");
        try w.writeAll(if (item.italic) ",-1" else ",0");
        try w.writeAll(if (item.underline) ",-1" else ",0");
        try w.writeAll(if (item.strike_out) ",-1" else ",0");

        var float_buffer: [util.smart_float_capacity]u8 = undefined;
        try w.print(",{s}", .{util.smartFloat(&float_buffer, item.scale_x)});
        try w.print(",{s}", .{util.smartFloat(&float_buffer, item.scale_y)});
        try w.print(",{s}", .{util.smartFloat(&float_buffer, item.spacing)});
        try w.print(",{s}", .{util.smartFloat(&float_buffer, item.angle)});
        try w.print(",{d}", .{item.border_style});
        try w.print(",{s}", .{util.smartFloat(&float_buffer, item.outline)});
        try w.print(",{s}", .{util.smartFloat(&float_buffer, item.shadow)});
        try w.print(",{d},{d},{d},{d}", .{
            item.alignment,
            item.margin_left,
            item.margin_right,
            item.margin_vertical,
        });
        // The last column is never comma escaped; it holds no commas anyway.
        try w.print(",{d}", .{item.encoding});
    }

    pub fn consumeRow(styles: *StyleList, row: tabular.Row, msg: *errors.Message) !void {
        if (!std.mem.eql(u8, row.item_type, "Style")) {
            msg.set("unknown style type: \"{s}\"", .{row.item_type});
            return error.BadData;
        }
        const gpa = styles.gpa;
        const style = try Style.create(gpa, .{
            .name = try row.require(msg, "Name"),
            .font_name = try row.require(msg, "Fontname"),
            .font_size = try parseFloatAsInt(msg, try row.require(msg, "Fontsize")),
            .primary_color = try parseColor(msg, try row.require(msg, "PrimaryColour")),
            .secondary_color = try parseColor(msg, try row.require(msg, "SecondaryColour")),
            .outline_color = try parseColor(msg, try row.require(msg, "OutlineColour")),
            .back_color = try parseColor(msg, try row.require(msg, "BackColour")),
            .bold = std.mem.eql(u8, try row.require(msg, "Bold"), "-1"),
            .italic = std.mem.eql(u8, try row.require(msg, "Italic"), "-1"),
            .underline = std.mem.eql(u8, try row.require(msg, "Underline"), "-1"),
            .strike_out = std.mem.eql(u8, try row.require(msg, "StrikeOut"), "-1"),
            .scale_x = try parseFloat(msg, try row.require(msg, "ScaleX")),
            .scale_y = try parseFloat(msg, try row.require(msg, "ScaleY")),
            .spacing = try parseFloat(msg, try row.require(msg, "Spacing")),
            .angle = try parseFloat(msg, try row.require(msg, "Angle")),
            .border_style = try parseInt(msg, i32, try row.require(msg, "BorderStyle")),
            .outline = try parseFloat(msg, try row.require(msg, "Outline")),
            .shadow = try parseFloat(msg, try row.require(msg, "Shadow")),
            .alignment = try parseInt(msg, i32, try row.require(msg, "Alignment")),
            .margin_left = try parseFloatAsInt(msg, try row.require(msg, "MarginL")),
            .margin_right = try parseFloatAsInt(msg, try row.require(msg, "MarginR")),
            .margin_vertical = try parseFloatAsInt(msg, try row.require(msg, "MarginV")),
            .encoding = try parseInt(msg, i32, try row.require(msg, "Encoding")),
        });
        errdefer style.destroy();
        try styles.append(style);
    }
};

/// Python's `float(text)` with Python's error message.
fn parseFloat(msg: *errors.Message, text: []const u8) error{BadData}!f64 {
    return util.pyFloat(text) catch {
        util.setPyFloatError(msg, text);
        return error.BadData;
    };
}

/// Python's `int(float(text))`.
fn parseFloatAsInt(msg: *errors.Message, text: []const u8) error{BadData}!i32 {
    return pyIntTrunc(try parseFloat(msg, text));
}

/// Python's `int(text)` clamped to `i32`.
fn parseInt(msg: *errors.Message, comptime T: type, text: []const u8) error{BadData}!T {
    const value = util.pyInt(text, 10) catch {
        util.setPyIntError(msg, text, 10);
        return error.BadData;
    };
    return std.math.cast(T, value) orelse
        if (value < 0) std.math.minInt(T) else std.math.maxInt(T);
}

fn parseColor(msg: *errors.Message, text: []const u8) error{BadData}!Color {
    return Color.parseDetailed(text, msg) catch error.BadData;
}

const testing = std.testing;

test "style defaults" {
    const style = try Style.create(testing.allocator, .{ .name = "test style" });
    defer style.destroy();
    try testing.expectEqualStrings("Arial", style.font_name);
    try testing.expectEqual(@as(i32, 20), style.font_size);
    try testing.expect(Color.eql(.{ .red = 255, .green = 255, .blue = 255 }, style.primary_color));
    try testing.expect(Color.eql(.{ .red = 255 }, style.secondary_color));
    try testing.expect(Color.eql(.{ .red = 32, .green = 32, .blue = 32 }, style.outline_color));
    try testing.expect(Color.eql(.{ .red = 32, .green = 32, .blue = 32, .alpha = 127 }, style.back_color));
    try testing.expect(style.bold);
    try testing.expect(!style.italic);
    try testing.expect(!style.underline);
    try testing.expect(!style.strike_out);
    try testing.expectEqual(@as(f64, 100.0), style.scale_x);
    try testing.expectEqual(@as(f64, 100.0), style.scale_y);
    try testing.expectEqual(@as(f64, 0.0), style.spacing);
    try testing.expectEqual(@as(f64, 0.0), style.angle);
    try testing.expectEqual(@as(i32, 1), style.border_style);
    try testing.expectEqual(@as(f64, 3.0), style.outline);
    try testing.expectEqual(@as(f64, 0.0), style.shadow);
    try testing.expectEqual(@as(i32, 2), style.alignment);
    try testing.expectEqual(@as(i32, 20), style.margin_left);
    try testing.expectEqual(@as(i32, 20), style.margin_right);
    try testing.expectEqual(@as(i32, 20), style.margin_vertical);
    try testing.expectEqual(@as(i32, 1), style.encoding);
}

test "style scaling" {
    const style = try Style.create(testing.allocator, .{
        .name = "test style",
        .font_size = 1,
        .outline = 2,
        .shadow = 3,
        .margin_left = 4,
        .margin_right = 5,
        .margin_vertical = 6,
    });
    defer style.destroy();
    style.scale(2.5);
    try testing.expectEqual(@as(i32, 2), style.font_size);
    try testing.expectEqual(@as(f64, 5.0), style.outline);
    try testing.expectEqual(@as(f64, 7.5), style.shadow);
    try testing.expectEqual(@as(i32, 10), style.margin_left);
    try testing.expectEqual(@as(i32, 12), style.margin_right);
    try testing.expectEqual(@as(i32, 15), style.margin_vertical);
}

test "style list basics" {
    var styles = StyleList.init(testing.allocator);
    defer styles.deinit();

    const style1 = try Style.create(testing.allocator, .{ .name = "dummy style 1" });
    const style2 = try Style.create(testing.allocator, .{ .name = "dummy style 2" });
    try styles.extend(&.{ style1, style2 });
    try testing.expectEqualStrings("dummy style 1", styles.getByName("dummy style 1").?.name);
    try testing.expect(styles.getByName("non-existing") == null);
    try testing.expectEqual(@as(?usize, 0), styles.getIndexByName("dummy style 1"));
    try testing.expectEqual(@as(?usize, 1), styles.getIndexByName("dummy style 2"));
    try testing.expectEqual(@as(?usize, null), styles.getIndexByName("nope"));
    try testing.expect(style1.parent == &styles);
    try testing.expectEqual(@as(usize, 1), style2.index);
}

test "style list from ass string" {
    const styles = try StyleList.fromAssString(testing.allocator,
        \\[Test Section]
        \\Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        \\Style: Default,Rubik,24,&H0AE9F4F4,&H000000FF,&H00101010,&H7F202020,-1,0,0,0,100,125,0,0,1,2.5,0,2,15,15,15,1
        \\
    , null);
    defer styles.destroy();

    try testing.expectEqualStrings("Test Section", styles.name);
    try testing.expectEqual(@as(usize, 1), styles.len());
    const style = styles.get(0);
    try testing.expect(style.parent == styles);
    try testing.expectEqualStrings("Default", style.name);
    try testing.expectEqualStrings("Rubik", style.font_name);
    try testing.expectEqual(@as(i32, 24), style.font_size);
    try testing.expect(Color.eql(.{ .red = 0xF4, .green = 0xF4, .blue = 0xE9, .alpha = 0x0A }, style.primary_color));
    try testing.expect(Color.eql(.{ .red = 0xFF }, style.secondary_color));
    try testing.expect(Color.eql(.{ .red = 0x10, .green = 0x10, .blue = 0x10 }, style.outline_color));
    try testing.expect(Color.eql(.{ .red = 0x20, .green = 0x20, .blue = 0x20, .alpha = 0x7F }, style.back_color));
    try testing.expect(style.bold);
    try testing.expect(!style.italic);
    try testing.expect(!style.underline);
    try testing.expect(!style.strike_out);
    try testing.expectEqual(@as(f64, 100.0), style.scale_x);
    try testing.expectEqual(@as(f64, 125.0), style.scale_y);
    try testing.expectEqual(@as(f64, 0.0), style.spacing);
    try testing.expectEqual(@as(f64, 0.0), style.angle);
    try testing.expectEqual(@as(i32, 1), style.border_style);
    try testing.expectEqual(@as(f64, 2.5), style.outline);
    try testing.expectEqual(@as(f64, 0.0), style.shadow);
    try testing.expectEqual(@as(i32, 2), style.alignment);
    try testing.expectEqual(@as(i32, 15), style.margin_left);
    try testing.expectEqual(@as(i32, 15), style.margin_right);
    try testing.expectEqual(@as(i32, 15), style.margin_vertical);
    try testing.expectEqual(@as(i32, 1), style.encoding);
}

test "unknown style type is corrupt" {
    var diag: errors.Diagnostic = .{};
    try testing.expectError(error.CorruptAss, StyleList.fromAssString(testing.allocator,
        \\[Test Section]
        \\Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        \\Unknown: Default,Rubik,24,&H0AE9F4F4,&H000000FF,&H00101010,&H7F202020,-1,0,0,0,100,125,0,0,1,2.5,0,2,15,15,15,1
        \\
    , &diag));
    try testing.expectEqual(@as(usize, 3), diag.line_num);
    try testing.expectEqualStrings("unknown style type: \"Unknown\"", diag.message);
}

test "style float formatting" {
    var styles = StyleList.init(testing.allocator);
    defer styles.deinit();
    try styles.append(try Style.create(testing.allocator, .{
        .name = "A",
        .font_size = 20,
        .scale_x = 33.333333333333336,
        .scale_y = 100.0,
        .spacing = 0.1,
        .angle = -0.5,
        .outline = 0.000001,
        .shadow = 1e-7,
        .margin_left = 9,
        .margin_right = 9,
        .margin_vertical = 9,
        .encoding = 1,
    }));

    const text = try styles.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    const expected =
        "[V4+ Styles]\n" ++ header_line ++ "\n" ++
        "Style: A,Arial,20,&H00FFFFFF,&H000000FF,&H00202020,&H7F202020,-1,0,0,0," ++
        "33.333333333333336,100,0.1,-0.5,1,0.000001,1E-7,2,9,9,9,1\n";
    try testing.expectEqualStrings(expected, text);
}

test "style modification notifies the list" {
    var styles = StyleList.init(testing.allocator);
    defer styles.deinit();
    const style = try Style.create(testing.allocator, .{ .name = "dummy style" });
    try styles.append(style);

    const Rec = struct {
        n: usize = 0,
        fn onModified(self: *@This(), index: usize) void {
            _ = index;
            self.n += 1;
        }
    };
    var rec: Rec = .{};
    try styles.item_modified.connect(testing.allocator, &rec, Rec.onModified);
    style.scale(3);
    try testing.expectEqual(@as(usize, 1), rec.n);
}

test "style list equality" {
    var a = StyleList.init(testing.allocator);
    defer a.deinit();
    var b = StyleList.init(testing.allocator);
    defer b.deinit();
    try testing.expect(StyleList.eql(&a, &b));
    try a.append(try Style.create(testing.allocator, .{ .name = "dummy style" }));
    try testing.expect(!StyleList.eql(&a, &b));
    try b.append(try Style.create(testing.allocator, .{ .name = "dummy style" }));
    try testing.expect(StyleList.eql(&a, &b));

    var renamed = StyleList.init(testing.allocator);
    defer renamed.deinit();
    try renamed.setName("changed");
    try testing.expect(!StyleList.eql(&a, &renamed));
}
