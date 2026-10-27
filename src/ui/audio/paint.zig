//! Cairo helpers shared by the audio widgets.
//!
//! The Qt widgets of the original program painted with `QPainter`; the GTK
//! port draws with cairo. This module holds the few operations the four
//! widgets need (fonts and text metrics, framed rectangles, word wrapped
//! text) so the widget files stay about layout and behaviour.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("../gtk.zig").c;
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

/// Turns `text` into a NUL terminated string for the cairo text API.
fn z(allocator: Allocator, text: []const u8) [:0]u8 {
    return allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory measuring text");
}

/// `painter.setFont(...)`.
pub fn setFont(allocator: Allocator, cr: *c.cairo_t, spec: FontSpec) void {
    const family = z(allocator, spec.family);
    defer allocator.free(family);
    c.cairo_select_font_face(cr, family.ptr, c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
    c.cairo_set_font_size(cr, spec.pixelSize());
    c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_DEFAULT);
}

/// Advance width of `text` (`QFontMetrics::width`).
pub fn textWidth(allocator: Allocator, cr: *c.cairo_t, text: []const u8) f64 {
    const text_z = z(allocator, text);
    defer allocator.free(text_z);
    var extents: c.cairo_text_extents_t = undefined;
    c.cairo_text_extents(cr, text_z.ptr, &extents);
    return extents.x_advance;
}

pub fn fontExtents(cr: *c.cairo_t) c.cairo_font_extents_t {
    var extents: c.cairo_font_extents_t = undefined;
    c.cairo_font_extents(cr, &extents);
    return extents;
}

/// `QFontMetrics::capHeight`: the height of a capital letter. Cairo exposes
/// the ascent only, and cap heights of sans fonts sit at roughly 72% of it.
pub fn capHeight(cr: *c.cairo_t) f64 {
    return @round(fontExtents(cr).ascent * 0.72);
}

/// Line height for wrapped text.
pub fn lineHeight(cr: *c.cairo_t) f64 {
    return @round(fontExtents(cr).height);
}

/// `painter.drawText(x, baseline, text)`.
pub fn drawText(allocator: Allocator, cr: *c.cairo_t, x: f64, baseline: f64, text: []const u8) void {
    const text_z = z(allocator, text);
    defer allocator.free(text_z);
    c.cairo_move_to(cr, x, baseline);
    c.cairo_show_text(cr, text_z.ptr);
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
    allocator: Allocator,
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
        const line_len = fittingPrefix(allocator, cr, remaining, max_width);
        if (line_len == 0) break;
        drawText(allocator, cr, x, baseline, remaining[0..line_len]);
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
fn fittingPrefix(allocator: Allocator, cr: *c.cairo_t, text: []const u8, max_width: f64) usize {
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
        const word_width = textWidth(allocator, cr, word);
        const needed = word_width + (if (index > line_start) textWidth(allocator, cr, " ") else 0.0);
        if (width + needed <= max_width or best == 0 and index == line_start) {
            if (width + needed > max_width) {
                // Even the first word does not fit: break it between
                // characters.
                return charPrefix(allocator, cr, text[line_start..], max_width) + line_start;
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
fn charPrefix(allocator: Allocator, cr: *c.cairo_t, text: []const u8, max_width: f64) usize {
    var index: usize = 0;
    var last_fit: usize = 0;
    while (index < text.len) {
        // Advance one UTF-8 code point.
        const advance = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        var next = index + advance;
        if (next > text.len) next = text.len;
        if (textWidth(allocator, cr, text[0..next]) > max_width and last_fit > 0) break;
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
    const width = textWidth(testing.allocator, cr, word);
    try testing.expect(width > 0);

    // One word fits exactly; a wider box takes the word too.
    try testing.expectEqual(@as(usize, 5), fittingPrefix(testing.allocator, cr, "hello world", width));
    // A narrow box breaks the word between characters but makes progress.
    const narrow = fittingPrefix(testing.allocator, cr, "hello world", width / 3);
    try testing.expect(narrow > 0);
    try testing.expect(narrow < 5);
    // A newline always ends the line.
    try testing.expectEqual(@as(usize, 5), fittingPrefix(testing.allocator, cr, "hello\nworld", 10_000));
}
