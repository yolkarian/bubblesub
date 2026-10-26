//! ASS line items (port of `ass_tag_parser/ass_struct.py` and
//! `ass_tag_parser/draw_struct.py`).
//!
//! Every Python dataclass becomes one variant of a tagged union. Field names
//! and defaults are preserved. `AssItem`/`AssTag`/`AssDrawCmd` base classes
//! collapse into the unions themselves; the `meta` attribute lives in every
//! variant (Python's `AssItem.meta`, optional because the clip tags never get
//! one).
//!
//! `Meta` offsets are **byte** offsets into the line passed to `parse` (Python
//! used string indices); `meta.text` is a slice of that same line. Draw command
//! metas are offsets into the drawing block / clip path text, exactly like
//! Python (whose draw parser gets a fresh `MyIO` for that substring).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Source location of an item (Python's `common.Meta`).
pub const Meta = struct {
    start: usize = 0,
    end: usize = 0,
    text: []const u8 = "",
};

/// A drawing point (Python's `AssDrawPoint`).
pub const DrawPoint = struct {
    x: f64 = 0,
    y: f64 = 0,
};

/// One drawing command (Python's `AssDrawCmd` hierarchy).
pub const DrawCmd = union(enum) {
    move: struct { meta: ?Meta = null, pos: DrawPoint = .{}, close: bool = false },
    line: struct { meta: ?Meta = null, points: []const DrawPoint = &.{} },
    bezier: struct { meta: ?Meta = null, points: [3]DrawPoint = .{ .{}, .{}, .{} } },
    spline: struct { meta: ?Meta = null, points: []const DrawPoint = &.{} },
    extend_spline: struct { meta: ?Meta = null, points: []const DrawPoint = &.{} },
    close_spline: struct { meta: ?Meta = null },

    /// Python class name of this command.
    pub fn typeName(self: DrawCmd) []const u8 {
        return switch (self) {
            inline else => |_, tag| comptime "AssDrawCmd" ++ camelCase(@tagName(tag)),
        };
    }

    pub fn meta(self: DrawCmd) ?Meta {
        return switch (self) {
            inline else => |payload| payload.meta,
        };
    }

    /// Mutable pointer to the command's `meta` field.
    pub fn metaPtr(self: *DrawCmd) *?Meta {
        return switch (self.*) {
            inline else => |*payload| &payload.meta,
        };
    }
};

/// One ASS line item: a text run, an override tag or a tag-list delimiter
/// (Python's `AssItem` hierarchy).
pub const Item = union(enum) {
    comment: struct { meta: ?Meta = null, text: []const u8 = "" },
    bold: struct { meta: ?Meta = null, enabled: ?bool = null, weight: ?i64 = null },
    italic: struct { meta: ?Meta = null, enabled: ?bool = null },
    underline: struct { meta: ?Meta = null, enabled: ?bool = null },
    strikeout: struct { meta: ?Meta = null, enabled: ?bool = null },
    border: struct { meta: ?Meta = null, size: ?f64 = null },
    x_border: struct { meta: ?Meta = null, size: ?f64 = null },
    y_border: struct { meta: ?Meta = null, size: ?f64 = null },
    shadow: struct { meta: ?Meta = null, size: ?f64 = null },
    x_shadow: struct { meta: ?Meta = null, size: ?f64 = null },
    y_shadow: struct { meta: ?Meta = null, size: ?f64 = null },
    blur_edges: struct { meta: ?Meta = null, times: ?f64 = null },
    blur_edges_gauss: struct { meta: ?Meta = null, weight: ?f64 = null },
    font_name: struct { meta: ?Meta = null, name: ?[]const u8 = null },
    font_encoding: struct { meta: ?Meta = null, encoding: ?i64 = null },
    font_size: struct { meta: ?Meta = null, size: ?f64 = null },
    font_x_scale: struct { meta: ?Meta = null, scale: ?f64 = null },
    font_y_scale: struct { meta: ?Meta = null, scale: ?f64 = null },
    letter_spacing: struct { meta: ?Meta = null, spacing: ?f64 = null },
    move: struct {
        meta: ?Meta = null,
        x1: f64 = 0,
        y1: f64 = 0,
        x2: f64 = 0,
        y2: f64 = 0,
        time1: ?f64 = null,
        time2: ?f64 = null,
    },
    position: struct { meta: ?Meta = null, x: ?f64 = null, y: ?f64 = null },
    rotation_origin: struct { meta: ?Meta = null, x: ?f64 = null, y: ?f64 = null },
    x_rotation: struct { meta: ?Meta = null, angle: ?f64 = null },
    y_rotation: struct { meta: ?Meta = null, angle: ?f64 = null },
    z_rotation: struct { meta: ?Meta = null, angle: ?f64 = null, short: bool = false },
    alignment: struct { meta: ?Meta = null, alignment: ?i64 = null, legacy: bool = false },
    reset_style: struct { meta: ?Meta = null, style: ?[]const u8 = null },
    karaoke: struct { meta: ?Meta = null, duration: f64 = 0, karaoke_type: i64 = 0 },
    color: struct {
        meta: ?Meta = null,
        red: ?i64 = null,
        green: ?i64 = null,
        blue: ?i64 = null,
        target: i64 = 0,
        short: bool = false,
    },
    alpha: struct { meta: ?Meta = null, value: ?i64 = null, target: i64 = 0 },
    wrap_style: struct { meta: ?Meta = null, style: i64 = 0 },
    fade: struct { meta: ?Meta = null, time1: f64 = 0, time2: f64 = 0 },
    fade_complex: struct {
        meta: ?Meta = null,
        alpha1: i64 = 0,
        alpha2: i64 = 0,
        alpha3: i64 = 0,
        time1: f64 = 0,
        time2: f64 = 0,
        time3: f64 = 0,
        time4: f64 = 0,
    },
    x_shear: struct { meta: ?Meta = null, value: ?f64 = null },
    y_shear: struct { meta: ?Meta = null, value: ?f64 = null },
    animation: struct {
        meta: ?Meta = null,
        tags: []const Item = &.{},
        time1: ?f64 = null,
        time2: ?f64 = null,
        acceleration: ?f64 = null,
    },
    baseline_offset: struct { meta: ?Meta = null, y: ?f64 = null },
    draw: struct { meta: ?Meta = null, scale: ?i64 = null, path: []const DrawCmd = &.{} },
    clip_rectangle: struct {
        meta: ?Meta = null,
        x1: f64 = 0,
        y1: f64 = 0,
        x2: f64 = 0,
        y2: f64 = 0,
        inverse: bool = false,
    },
    clip_vector: struct {
        meta: ?Meta = null,
        scale: ?i64 = null,
        path: []const DrawCmd = &.{},
        inverse: bool = false,
    },
    list_opening: struct { meta: ?Meta = null },
    list_ending: struct { meta: ?Meta = null },
    text: struct { meta: ?Meta = null, text: []const u8 = "" },

    /// The item's source location (`null` for the clip tags, like Python).
    pub fn meta(self: Item) ?Meta {
        return switch (self) {
            inline else => |payload| payload.meta,
        };
    }

    /// Mutable pointer to the item's `meta` field.
    pub fn metaPtr(self: *Item) *?Meta {
        return switch (self.*) {
            inline else => |*payload| &payload.meta,
        };
    }

    /// Python class name of this item, e.g. `"AssTagBold"` or `"AssText"`.
    pub fn typeName(self: Item) []const u8 {
        const names = comptime blk: {
            const fields = @typeInfo(Item).@"union".field_names;
            var result: [fields.len][]const u8 = undefined;
            for (fields, 0..) |field, i| {
                result[i] = if (std.mem.eql(u8, field, "text"))
                    "AssText"
                else if (std.mem.eql(u8, field, "list_opening") or std.mem.eql(u8, field, "list_ending"))
                    "AssTag" ++ camelCase(field)
                else
                    "AssTag" ++ camelCase(field);
            }
            break :blk result;
        };
        return names[@backingInt(std.meta.activeTag(self))];
    }

    /// The payload text for text runs, `null` for everything else.
    pub fn textOf(self: Item) ?[]const u8 {
        return switch (self) {
            .text => |payload| payload.text,
            else => null,
        };
    }
};

/// `snake_case` -> `CamelCase` at comptime.
fn camelCase(comptime name: []const u8) []const u8 {
    comptime {
        var result: []const u8 = "";
        var capitalize = true;
        for (name) |c| {
            if (c == '_') {
                capitalize = true;
            } else if (capitalize) {
                result = result ++ &[_]u8{std.ascii.toUpper(c)};
                capitalize = false;
            } else {
                result = result ++ &[_]u8{c};
            }
        }
        return result;
    }
}

/// Frees everything an item owns below itself (`animation` tags and draw
/// paths); the item slices themselves are freed by the caller.
fn deinitItem(gpa: Allocator, item: Item) void {
    switch (item) {
        .comment => |comment| gpa.free(comment.text),
        .animation => |animation| {
            freeItems(gpa, animation.tags);
        },
        .draw => |draw| freeDrawPath(gpa, draw.path),
        .clip_vector => |clip| freeDrawPath(gpa, clip.path),
        else => {},
    }
}

/// Frees the slice returned by `parse` and everything it owns (nested
/// animation tags, draw command arrays). Text slices point into the parsed
/// input and are not freed.
pub fn freeItems(gpa: Allocator, items: []const Item) void {
    for (items) |item| deinitItem(gpa, item);
    gpa.free(items);
}

/// Frees the commands of one drawing path (used when the path is replaced).
pub fn freeDrawPath(gpa: Allocator, path: []const DrawCmd) void {
    for (path) |cmd| switch (cmd) {
        .line => |c| gpa.free(c.points),
        .spline => |c| gpa.free(c.points),
        .extend_spline => |c| gpa.free(c.points),
        else => {},
    };
    gpa.free(path);
}

const testing = std.testing;

test "type names match python classes" {
    const cases = [_]struct { item: Item, name: []const u8 }{
        .{ .item = .{ .text = .{} }, .name = "AssText" },
        .{ .item = .{ .bold = .{} }, .name = "AssTagBold" },
        .{ .item = .{ .x_border = .{} }, .name = "AssTagXBorder" },
        .{ .item = .{ .blur_edges_gauss = .{} }, .name = "AssTagBlurEdgesGauss" },
        .{ .item = .{ .list_opening = .{} }, .name = "AssTagListOpening" },
        .{ .item = .{ .list_ending = .{} }, .name = "AssTagListEnding" },
        .{ .item = .{ .clip_vector = .{} }, .name = "AssTagClipVector" },
        .{ .item = .{ .font_x_scale = .{} }, .name = "AssTagFontXScale" },
        .{ .item = .{ .z_rotation = .{} }, .name = "AssTagZRotation" },
    };
    for (cases) |case| try testing.expectEqualStrings(case.name, case.item.typeName());
}

test "draw command type names" {
    try testing.expectEqualStrings("AssDrawCmdMove", (DrawCmd{ .move = .{} }).typeName());
    try testing.expectEqualStrings("AssDrawCmdCloseSpline", (DrawCmd{ .close_spline = .{} }).typeName());
    try testing.expectEqualStrings("AssDrawCmdExtendSpline", (DrawCmd{ .extend_spline = .{} }).typeName());
}

test "meta accessors" {
    var item = Item{ .bold = .{ .enabled = true } };
    try testing.expect(item.meta() == null);
    item.metaPtr().* = .{ .start = 1, .end = 4, .text = "\\b1" };
    try testing.expectEqual(@as(usize, 1), item.meta().?.start);
    try testing.expect(item.textOf() == null);
}
