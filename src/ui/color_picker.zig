//! Colour picker (port of `ColorPicker` and `ColorPickerPreview` from
//! `bubblesub/ui/util.py`).
//!
//! The Qt widget was a sunken frame painting the colour over a tiled grid
//! pixmap plus a "Change" button opening `QColorDialog`. Here the frame is a
//! `GtkDrawingArea` with the same grid texture behind the colour, and the
//! button opens `GtkColorDialog` through a nested main loop (the synchronous
//! replacement for `await` on the Qt dialog).
//!
//! Colours are ASS colours: `alpha = 0` is opaque, `alpha = 255` is fully
//! transparent — the opposite of the RGBA order the Qt `QColor` used, hence
//! the conversion in [`toRgba`] / [`fromRgba`].

const std = @import("std");
const Allocator = std.mem.Allocator;

const fmt = @import("fmt");

const gtk = @import("gtk.zig");
const c = gtk.c;

/// The tiled background of the preview (`style_preview_bk/grid.png`).
const grid_png = @embedFile("assets/style_preview_bk/grid.png");

/// ASS colour → RGBA channels (the Qt `QColor` order).
pub fn toRgba(color: fmt.ass.Color) [4]u8 {
    return .{ color.red, color.green, color.blue, 255 - color.alpha };
}

/// RGBA channels → ASS colour (`_deserialize_color`).
pub fn fromRgba(rgba: [4]u8) fmt.ass.Color {
    return .{
        .red = rgba[0],
        .green = rgba[1],
        .blue = rgba[2],
        .alpha = 255 - rgba[3],
    };
}

/// The transparent colour `QColor(0, 0, 0, 0)` the widgets start with.
pub const transparent: fmt.ass.Color = .{ .red = 0, .green = 0, .blue = 0, .alpha = 255 };

/// A colour swatch with a "Change" button.
pub const ColorPicker = struct {
    gpa: Allocator,
    /// The horizontal box holding the swatch and the button.
    widget: gtk.Widget,
    preview: gtk.Widget,
    button: gtk.Widget,
    background: ?*c.GdkPixbuf = null,
    color: fmt.ass.Color = transparent,
    /// Called after the colour changed (the Qt `changed` signal).
    on_change: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    on_change_ctx: ?*anyopaque = null,

    pub fn create(gpa: Allocator) Allocator.Error!*ColorPicker {
        const self = try gpa.create(ColorPicker);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .widget = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 6),
            .preview = c.gtk_drawing_area_new(),
            .button = gtk.button("Change"),
        };

        if (loadPng(grid_png)) |pixbuf| {
            self.background = pixbuf;
        }

        c.gtk_widget_set_hexpand(self.preview, gtk.TRUE);
        c.gtk_widget_set_valign(self.preview, c.GTK_ALIGN_FILL);
        c.gtk_widget_set_size_request(self.preview, 48, 22);
        c.gtk_drawing_area_set_content_width(@ptrCast(self.preview), 64);
        c.gtk_drawing_area_set_content_height(@ptrCast(self.preview), 22);
        c.gtk_drawing_area_set_draw_func(@ptrCast(self.preview), drawPreview, self, null);

        gtk.boxAppend(self.widget, self.preview);
        gtk.boxAppend(self.widget, self.button);
        _ = gtk.connect(self.button, "clicked", onButtonClicked, self);
        return self;
    }

    /// Drops the widget tree references and the background pixmap. The GTK
    /// widgets themselves are owned (and destroyed) by the parent window.
    pub fn destroy(self: *ColorPicker) void {
        if (self.background) |pixbuf| c.g_object_unref(@ptrCast(pixbuf));
        self.background = null;
        _ = c.g_signal_handlers_disconnect_matched(
            @ptrCast(self.button),
            c.G_SIGNAL_MATCH_DATA,
            0,
            0,
            null,
            null,
            @ptrCast(self),
        );
        self.gpa.destroy(self);
    }

    pub fn root(self: *ColorPicker) gtk.Widget {
        return self.widget;
    }

    /// `ColorPickerPreview.set_color`.
    pub fn setColorQuiet(self: *ColorPicker, color: fmt.ass.Color) void {
        self.color = color;
        c.gtk_widget_queue_draw(self.preview);
    }

    /// `ColorPicker.set_color`: updates the swatch and emits `changed` when the
    /// colour actually differs.
    pub fn setColor(self: *ColorPicker, color: fmt.ass.Color) void {
        if (fmt.ass.Color.eql(self.color, color)) return;
        self.setColorQuiet(color);
        if (self.on_change) |callback| callback(self.on_change_ctx);
    }

    /// `ColorPicker.color` (`get_color`).
    pub fn getColor(self: *const ColorPicker) fmt.ass.Color {
        return self.color;
    }

    pub fn setChangeHandler(
        self: *ColorPicker,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque) callconv(.c) void,
    ) void {
        self.on_change_ctx = ctx;
        self.on_change = callback;
    }
};

fn onButtonClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const picker: *ColorPicker = @ptrCast(@alignCast(data.?));
    const parent = gtkWindowOf(picker.widget);
    if (chooseColor(picker.gpa, parent, picker.color)) |color| picker.setColor(color);
}

/// Walks up to the window the widget lives in (`QWidget.window()`).
fn gtkWindowOf(widget: gtk.Widget) gtk.OptionalWidget {
    var current: ?*c.GtkWidget = widget;
    while (current) |node| {
        if (c.gtk_widget_get_root(node)) |root| {
            if (c.g_type_check_instance_is_a(
                @ptrCast(@alignCast(root)),
                c.gtk_window_get_type(),
            ) != 0) return @ptrCast(@alignCast(root));
        }
        current = c.gtk_widget_get_parent(node);
    }
    return null;
}

fn drawPreview(
    _: [*c]c.GtkDrawingArea,
    cr: ?*c.cairo_t,
    width: c_int,
    height: c_int,
    data: ?*anyopaque,
) callconv(.c) void {
    const picker: *ColorPicker = @ptrCast(@alignCast(data.?));
    if (cr == null) return;

    if (picker.background) |pixbuf| {
        c.gdk_cairo_set_source_pixbuf(cr, pixbuf, 0, 0);
        const pattern = c.cairo_get_source(cr);
        if (pattern != null) c.cairo_pattern_set_extend(pattern, c.CAIRO_EXTEND_REPEAT);
        c.cairo_paint(cr);
    } else {
        c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
        c.cairo_paint(cr);
    }

    const rgba = toRgba(picker.color);
    c.cairo_set_source_rgba(
        cr,
        @as(f64, @floatFromInt(rgba[0])) / 255.0,
        @as(f64, @floatFromInt(rgba[1])) / 255.0,
        @as(f64, @floatFromInt(rgba[2])) / 255.0,
        @as(f64, @floatFromInt(rgba[3])) / 255.0,
    );
    c.cairo_rectangle(
        cr,
        0,
        0,
        @floatFromInt(width),
        @floatFromInt(height),
    );
    c.cairo_fill(cr);
}

/// Decodes an in-memory PNG through GdkPixbuf; `null` when the data is not a
/// valid image.
pub fn loadPng(data: []const u8) ?*c.GdkPixbuf {
    const bytes = c.g_bytes_new(data.ptr, data.len) orelse return null;
    defer c.g_bytes_unref(bytes);
    const stream = c.g_memory_input_stream_new_from_bytes(bytes);
    if (stream == null) return null;
    defer c.g_object_unref(@ptrCast(stream));
    var err: [*c]c.GError = null;
    const pixbuf = c.gdk_pixbuf_new_from_stream(stream, null, &err);
    if (err != null) c.g_error_free(err);
    return pixbuf;
}

/// State of the asynchronous colour dialog while [`chooseColor`] waits.
const ColorDialogState = struct {
    loop: *c.GMainLoop,
    color: ?fmt.ass.Color = null,
};

/// `QColorDialog.getColor`: modal colour selection; `null` when cancelled.
pub fn chooseColor(gpa: Allocator, parent: gtk.OptionalWidget, initial: fmt.ass.Color) ?fmt.ass.Color {
    if (gtk.isTerminating()) return null;
    const dialog = c.gtk_color_dialog_new() orelse return null;
    defer c.g_object_unref(@ptrCast(dialog));
    c.gtk_color_dialog_set_title(dialog, "Select color");
    c.gtk_color_dialog_set_with_alpha(dialog, gtk.TRUE);
    c.gtk_color_dialog_set_modal(dialog, gtk.TRUE);

    const state = gpa.create(ColorDialogState) catch return null;
    defer gpa.destroy(state);
    const loop = c.g_main_loop_new(null, gtk.FALSE);
    defer c.g_main_loop_unref(loop);
    state.* = .{ .loop = loop.? };

    const rgba = toRgba(initial);
    const initial_rgba = c.GdkRGBA{
        .red = @as(f32, @floatFromInt(rgba[0])) / 255.0,
        .green = @as(f32, @floatFromInt(rgba[1])) / 255.0,
        .blue = @as(f32, @floatFromInt(rgba[2])) / 255.0,
        .alpha = @as(f32, @floatFromInt(rgba[3])) / 255.0,
    };

    const cancellable = c.g_cancellable_new().?;
    defer c.g_object_unref(@ptrCast(cancellable));
    var pending: gtk.PendingAnswer = .{ .dismiss = gtk.cancelPending, .ctx = cancellable };
    c.gtk_color_dialog_choose_rgba(
        dialog,
        if (parent) |window| gtk.asWindow(window) else null,
        &initial_rgba,
        cancellable,
        onColorChosen,
        state,
    );
    gtk.beginWait(&pending);
    c.g_main_loop_run(loop);
    gtk.endWait(&pending);
    return state.color;
}

fn onColorChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const state: *ColorDialogState = @ptrCast(@alignCast(data.?));
    const dialog: *c.GtkColorDialog = @ptrCast(@alignCast(source.?));
    var err: [*c]c.GError = null;
    const rgba = c.gtk_color_dialog_choose_rgba_finish(dialog, result, &err);
    if (err != null) {
        c.g_error_free(err);
    } else if (rgba != null) {
        state.color = fromRgba(.{
            channel(rgba.*.red),
            channel(rgba.*.green),
            channel(rgba.*.blue),
            channel(rgba.*.alpha),
        });
        c.gdk_rgba_free(rgba);
    }
    c.g_main_loop_quit(state.loop);
}

fn channel(value: f32) u8 {
    const scaled = @round(value * 255.0);
    return @intFromFloat(std.math.clamp(scaled, 0.0, 255.0));
}

const testing = std.testing;

test "ass colours convert to and from rgba" {
    const ass: fmt.ass.Color = .{ .red = 0x12, .green = 0x34, .blue = 0x56, .alpha = 0x78 };
    const rgba = toRgba(ass);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x87 }, &rgba);
    try testing.expectEqual(ass, fromRgba(rgba));
}

test "the transparent default matches QColor(0, 0, 0, 0)" {
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &toRgba(transparent));
    try testing.expectEqual(transparent, fromRgba(.{ 0, 0, 0, 0 }));
}

test "colour channels round to the nearest 8 bit value" {
    try testing.expectEqual(@as(u8, 0), channel(0));
    try testing.expectEqual(@as(u8, 255), channel(1));
    try testing.expectEqual(@as(u8, 128), channel(0.5));
    try testing.expectEqual(@as(u8, 255), channel(2));
    try testing.expectEqual(@as(u8, 0), channel(-1));
}

test "entry points are analysed" {
    _ = &ColorPicker.create;
    _ = &ColorPicker.setColor;
    _ = &ColorPicker.getColor;
    _ = &chooseColor;
    _ = &loadPng;
}
