//! Cairo helpers shared by the audio widgets.
//!
//! The Qt widgets of the original program painted with `QPainter`; the GTK
//! port draws with cairo. This module holds the few operations the four
//! widgets need (fonts and text metrics, framed rectangles, word wrapped
//! text) so the widget files stay about layout and behaviour. Text goes
//! through Pango, which falls back to other fonts for characters the chosen
//! family lacks; cairo's own text API (`cairo_show_text`) renders a single
//! face and leaves boxes for them (CJK subtitles with the macOS fonts).

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("../gtk.zig").c;
const themes = @import("../themes.zig");
const base = @import("base.zig");

/// Points → device pixels at the 96 dpi GTK assumes for point sized fonts.
pub const pixels_per_point: f64 = 96.0 / 72.0;

/// A font request (`QFont(family, point_size)`).
pub const FontSpec = struct {
    family: []const u8,
    /// Point size, like the 10 in `QFont(familiy, 10)`.
    points: f64,

    pub fn pixelSize(self: FontSpec) f64 {
        return self.points * pixels_per_point;
    }
};

/// Turns `text` into a NUL terminated string for the cairo font API.
fn z(allocator: Allocator, text: []const u8) [:0]u8 {
    return allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory selecting a font");
}

/// The family of the audio widgets' labels. The original painted them in the
/// widget's family (`QFont(self.font().family(), …)`); the port uses the
/// generic "Sans", except on macOS, where that is a thin Helvetica next to
/// the interface's programming font: there it is the window font's family
/// list (themes.zig, replaceSystemUiFont), which Pango resolves.
pub fn labelFamily() []const u8 {
    if (builtin.os.tag != .macos) return "Sans";
    if (label_family == null) {
        label_family = if (themes.uiFont(&label_family_buffer)) |font| font.family else "Sans";
    }
    return label_family.?;
}

var label_family: ?[]const u8 = null;
var label_family_buffer: [256]u8 = undefined;

/// `painter.setFont(...)`: makes `spec` the font of `cr`, which the metrics
/// and the Pango layouts below read back. It is a Pango font description
/// kept as user data of the context (freed with it), not cairo's toy font
/// API: on macOS, cairo's Quartz backend leaks a CoreText font every time
/// it builds a scaled font for a toy face, and every draw did.
pub fn setFont(allocator: Allocator, cr: *c.cairo_t, spec: FontSpec) void {
    const family = z(allocator, spec.family);
    defer allocator.free(family);
    const description = c.pango_font_description_new() orelse @panic("out of memory selecting a font");
    c.pango_font_description_set_family(description, family.ptr);
    c.pango_font_description_set_absolute_size(description, spec.pixelSize() * c.PANGO_SCALE);
    if (c.cairo_set_user_data(cr, &font_key, description, freeDescription) != c.CAIRO_STATUS_SUCCESS) {
        c.pango_font_description_free(description);
        @panic("out of memory selecting a font");
    }
    c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_DEFAULT);
}

var font_key: c.cairo_user_data_key_t = .{ .unused = 0 };

fn freeDescription(data: ?*anyopaque) callconv(.c) void {
    c.pango_font_description_free(@ptrCast(data));
}

/// The font [`setFont`] selected on `cr`.
fn fontOf(cr: *c.cairo_t) *const c.PangoFontDescription {
    const data = c.cairo_get_user_data(cr, &font_key) orelse @panic("no font selected on the cairo context");
    return @ptrCast(data);
}

/// A Pango layout of `text` in the font [`setFont`] selected on `cr`; the
/// caller unrefs it.
fn createLayout(cr: *c.cairo_t, text: []const u8) *c.PangoLayout {
    const layout = c.pango_cairo_create_layout(cr) orelse @panic("out of memory laying out text");
    c.pango_layout_set_font_description(layout, fontOf(cr));
    c.pango_layout_set_text(layout, text.ptr, @intCast(text.len));
    return layout;
}

/// Advance width of `text` (`QFontMetrics::width`).
pub fn textWidth(cr: *c.cairo_t, text: []const u8) f64 {
    const layout = createLayout(cr, text);
    defer c.g_object_unref(layout);
    var logical: c.PangoRectangle = undefined;
    c.pango_layout_get_extents(layout, null, &logical);
    return @as(f64, @floatFromInt(logical.width)) / c.PANGO_SCALE;
}

/// Vertical metrics of the font [`setFont`] selected on `cr`, in device
/// pixels.
pub const FontExtents = struct {
    ascent: f64,
    descent: f64,
    /// Distance between the baselines of two lines.
    height: f64,
};

pub fn fontExtents(cr: *c.cairo_t) FontExtents {
    const context = c.pango_cairo_create_context(cr) orelse @panic("out of memory measuring a font");
    defer c.g_object_unref(context);
    const metrics = c.pango_context_get_metrics(context, fontOf(cr), null) orelse @panic("out of memory measuring a font");
    defer c.pango_font_metrics_unref(metrics);
    const scale: f64 = c.PANGO_SCALE;
    const ascent = @as(f64, @floatFromInt(c.pango_font_metrics_get_ascent(metrics))) / scale;
    const descent = @as(f64, @floatFromInt(c.pango_font_metrics_get_descent(metrics))) / scale;
    const height = @as(f64, @floatFromInt(c.pango_font_metrics_get_height(metrics))) / scale;
    return .{ .ascent = ascent, .descent = descent, .height = if (height > 0) height else ascent + descent };
}

/// `QFontMetrics::capHeight`: the height of a capital letter. Cap heights
/// of sans fonts sit at roughly 72% of the ascent.
pub fn capHeight(cr: *c.cairo_t) f64 {
    return @round(fontExtents(cr).ascent * 0.72);
}

/// Line height for wrapped text.
pub fn lineHeight(cr: *c.cairo_t) f64 {
    return @round(fontExtents(cr).height);
}

/// `painter.drawText(x, baseline, text)`.
pub fn drawText(cr: *c.cairo_t, x: f64, baseline: f64, text: []const u8) void {
    const layout = createLayout(cr, text);
    defer c.g_object_unref(layout);
    const layout_baseline = @as(f64, @floatFromInt(c.pango_layout_get_baseline(layout))) / c.PANGO_SCALE;
    c.cairo_move_to(cr, x, baseline - layout_baseline);
    c.pango_cairo_show_layout(cr, layout);
}

/// `painter.drawRect(x, y, w, h)` with an optional brush (fill) and pen
/// (outline). The 1 px pen of Qt sits inside the rectangle, so the path is
/// inset by half a pixel before stroking.
pub fn drawRect(cr: *c.cairo_t, x: f64, y: f64, width: f64, height: f64, fill: ?base.Rgba, stroke: ?base.Rgba) void {
    if (width <= 0 or height <= 0) return;
    c.cairo_new_path(cr);
    c.cairo_rectangle(cr, x + 0.5, y + 0.5, width - 1.0, height - 1.0);
    if (fill) |color| {
        base.setSource(cr, color);
        if (stroke == null) {
            c.cairo_fill(cr);
            return;
        }
        c.cairo_fill_preserve(cr);
    }
    if (stroke) |color| {
        base.setSource(cr, color);
        c.cairo_set_line_width(cr, 1.0);
        c.cairo_stroke(cr);
    } else {
        c.cairo_new_path(cr);
    }
}

/// `painter.drawLine(x1, y1, x2, y2)` with a 1 px pen.
pub fn drawLine(cr: *c.cairo_t, color: base.Rgba, x1: f64, y1: f64, x2: f64, y2: f64) void {
    base.setSource(cr, color);
    c.cairo_set_line_width(cr, 1.0);
    c.cairo_new_path(cr);
    // Half pixel offsets keep the 1 px line crisp, like Qt's aliased pen.
    c.cairo_move_to(cr, x1 + 0.5, y1 + 0.5);
    c.cairo_line_to(cr, x2 + 0.5, y2 + 0.5);
    c.cairo_stroke(cr);
}

/// `Qt::AlignLeft | Qt::AlignTop | Qt::TextWordWrap` inside `[x, y, w, h]`.
///
/// Greedy word wrapping: a line takes as many words as fit; a word longer
/// than the box is broken between characters, like Qt does.
pub fn drawWrappedText(
    cr: *c.cairo_t,
    text: []const u8,
    x: f64,
    y: f64,
    max_width: f64,
    max_height: f64,
) void {
    if (max_width <= 0 or max_height <= 0) return;
    const extents = fontExtents(cr);
    const line_height = @max(1.0, @round(extents.height));

    var remaining = text;
    var baseline = y + extents.ascent;
    while (remaining.len > 0 and baseline <= y + max_height) {
        const line_len = fittingPrefix(cr, remaining, max_width);
        if (line_len == 0) break;
        drawText(cr, x, baseline, remaining[0..line_len]);
        baseline += line_height;
        var rest = remaining[line_len..];
        // Skip the spaces the wrap consumed and an explicit line break.
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
        remaining = rest;
    }
}

/// Byte length of the longest prefix of `text` that fits into `max_width`
/// and ends on a word boundary when possible.
fn fittingPrefix(cr: *c.cairo_t, text: []const u8, max_width: f64) usize {
    var best: usize = 0;
    var width: f64 = 0;
    var index: usize = 0;
    const line_start: usize = 0;

    while (index < text.len) {
        if (text[index] == '\n') {
            return if (best == 0) index else best;
        }
        // One word: up to the next space or newline.
        var word_end = index;
        while (word_end < text.len and text[word_end] != ' ' and text[word_end] != '\n') word_end += 1;
        const word = text[index..word_end];
        const word_width = textWidth(cr, word);
        const needed = word_width + (if (index > line_start) textWidth(cr, " ") else 0.0);
        if (width + needed <= max_width or best == 0 and index == line_start) {
            if (width + needed > max_width) {
                // Even the first word does not fit: break it between
                // characters.
                return charPrefix(cr, text[line_start..], max_width) + line_start;
            }
            width += needed;
            best = word_end;
            index = word_end;
            while (index < text.len and text[index] == ' ') index += 1;
            continue;
        }
        return if (best == 0) 0 else best;
    }
    return if (best == 0) text.len else best;
}

/// Length of the longest character prefix fitting `max_width` (at least one
/// character, so the caller always makes progress).
fn charPrefix(cr: *c.cairo_t, text: []const u8, max_width: f64) usize {
    var index: usize = 0;
    var last_fit: usize = 0;
    while (index < text.len) {
        // Advance one UTF-8 code point.
        const advance = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        var next = index + advance;
        if (next > text.len) next = text.len;
        if (textWidth(cr, text[0..next]) > max_width and last_fit > 0) break;
        last_fit = next;
        index = next;
    }
    return if (last_fit == 0) @min(text.len, 1) else last_fit;
}

const testing = std.testing;

test "a fitted line never exceeds the width" {
    // `textWidth` needs a cairo context; create one on a scratch surface.
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 10, 10);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.TestUnexpectedResult;
    defer c.cairo_destroy(cr);

    setFont(testing.allocator, cr, .{ .family = "Sans", .points = 10 });
    try testing.expect(capHeight(cr) > 0);
    try testing.expect(lineHeight(cr) >= capHeight(cr));

    const word = "hello";
    const width = textWidth(cr, word);
    try testing.expect(width > 0);

    // One word fits exactly; a wider box takes the word too.
    try testing.expectEqual(@as(usize, 5), fittingPrefix(cr, "hello world", width));
    // A narrow box breaks the word between characters but makes progress.
    const narrow = fittingPrefix(cr, "hello world", width / 3);
    try testing.expect(narrow > 0);
    try testing.expect(narrow < 5);
    // A newline always ends the line.
    try testing.expectEqual(@as(usize, 5), fittingPrefix(cr, "hello\nworld", 10_000));
}
