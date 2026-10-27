//! Audio slider (port of `bubblesub/ui/audio/audio_slider.py`).
//!
//! A 20 px strip below the video band: the whole timeline with faint bars for
//! every subtitle, the visible window drawn as two bands at the top and the
//! bottom (the handle), and the playback marker. Dragging moves the window.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const base = @import("base.zig");
const painter = @import("paint.zig");

pub const AudioSlider = struct {
    app: *App,
    area: gtk.Widget,
    drag: base.Drag,
    last_key: u64 = 0,
    watching_events: bool = false,

    const Self = @This();

    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const area = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(area, -1, base.SLIDER_SIZE);
        c.gtk_widget_set_hexpand(area, gtk.TRUE);
        gtk.setName(area, "audio-slider");

        self.* = .{
            .app = app,
            .area = area,
            .drag = base.Drag.init(gpa, app.api),
        };

        c.gtk_drawing_area_set_draw_func(@ptrCast(area), onDraw, self, null);
        self.installControllers();

        const a = app.api;
        try a.audio_view.selection_changed.connect(gpa, self, repaintIfNeeded);
        try a.audio_view.view_changed.connect(gpa, self, repaintIfNeeded);
        try a.playback.current_pts_changed.connect(gpa, self, repaint);
        try a.subs.loaded.connect(gpa, self, onSubsLoad);
        return self;
    }

    pub fn destroy(self: *Self) void {
        const a = self.app.api;
        a.audio_view.selection_changed.disconnectAll(self);
        a.audio_view.view_changed.disconnectAll(self);
        a.playback.current_pts_changed.disconnectAll(self);
        a.subs.loaded.disconnectAll(self);
        self.detachEvents();

        self.drag.deinit();
        if (c.gtk_widget_get_parent(self.area) != null) c.gtk_widget_unparent(self.area);
        self.app.gpa.destroy(self);
    }

    pub fn widget(self: *Self) gtk.Widget {
        return self.area;
    }

    pub fn repaint(self: *Self) void {
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn repaintIfNeeded(self: *Self) void {
        const key = self.paintCacheKey();
        if (key != self.last_key) {
            self.last_key = key;
            self.repaint();
        }
    }

    fn paintCacheKey(self: *Self) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const a = self.app.api;
        hasher.update(std.mem.asBytes(&a.audio_view.view_start));
        hasher.update(std.mem.asBytes(&a.audio_view.view_end));
        hasher.update(std.mem.asBytes(&a.playback.current_pts));
        for (a.subs.events().slice()) |event| {
            hasher.update(std.mem.asBytes(&event.start));
            hasher.update(std.mem.asBytes(&event.end));
        }
        return hasher.final();
    }

    fn onDraw(area: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        _ = area;
        const self: *Self = @ptrCast(@alignCast(data.?));
        const context = cr orelse return;
        if (width <= 0 or height <= 0) return;
        self.last_key = self.paintCacheKey();
        self.drawSubtitleRects(context, @intCast(width), @intCast(height));
        self.drawSlider(context, @intCast(width), @intCast(height));
        self.drawVideoPos(context, @intCast(width), @intCast(height));
        self.drawFrame(context, @intCast(width), @intCast(height));
    }

    fn globalX(self: *Self, pts: i64) f64 {
        const view = &self.app.api.audio_view;
        return base.ptsToXGlobal(pts, self.widthOf(), view.min, view.size());
    }

    fn widthOf(self: *Self) usize {
        return @intCast(@max(1, c.gtk_widget_get_width(self.area)));
    }

    /// `_draw_subtitle_rects`: every subtitle as a faint background bar.
    fn drawSubtitleRects(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        _ = width;
        var color = base.highlightColor(self.area);
        // `color.setAlpha(40)`
        color = .{ .r = color.r, .g = color.g, .b = color.b, .a = 40.0 / 255.0 };
        const h: f64 = @floatFromInt(height);

        for (self.app.api.subs.events().slice()) |event| {
            const x1 = @round(self.globalX(event.start));
            const x2 = @round(self.globalX(event.end));
            painter.drawRect(cr, x1, 0, x2 - x1, h - 1, color, null);
        }
    }

    /// `_draw_slider`: the visible window as a band at the top and bottom.
    fn drawSlider(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        _ = width;
        const h: f64 = @floatFromInt(height);
        const band_size = @floor(h / 4.0);
        const color = base.highlightColor(self.area);
        const view = &self.app.api.audio_view;
        const x1 = @round(self.globalX(view.view_start));
        const x2 = @round(self.globalX(view.view_end));
        painter.drawRect(cr, x1, 0, x2 - x1, band_size, color, null);
        painter.drawRect(cr, x1, h - band_size, x2 - x1, band_size, color, null);
    }

    /// `_draw_video_pos`: a 1 px playback line.
    fn drawVideoPos(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        _ = width;
        const a = self.app.api;
        if (a.playback.currentPts() == 0) return;
        const x = @round(self.globalX(a.playback.currentPts()));
        const color = if (self.app.theme.color("spectrogram/video-marker")) |value| base.Rgba.fromColor(value) else base.textColor(self.area);
        painter.drawLine(cr, color, x, 0, x, @floatFromInt(height));
    }

    /// `_draw_frame(painter, bottom_line=True)`.
    fn drawFrame(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        painter.drawRect(
            cr,
            0,
            0,
            @floatFromInt(width),
            @as(f64, @floatFromInt(height)) - 1.0,
            null,
            base.textColor(self.area),
        );
    }

    // -- signals -----------------------------------------------------------

    fn onSubsLoad(self: *Self) void {
        if (self.watching_events) return;
        self.watching_events = true;
        self.app.api.subs.events().changed.connect(self.app.gpa, self, onEventsChanged) catch {
            self.watching_events = false;
        };
    }

    fn detachEvents(self: *Self) void {
        if (!self.watching_events) return;
        self.watching_events = false;
        self.app.api.subs.events().changed.disconnect(self, onEventsChanged);
    }

    fn onEventsChanged(self: *Self) void {
        self.repaintIfNeeded();
    }

    // -- input -------------------------------------------------------------

    fn installControllers(self: *Self) void {
        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(click), 0);
        _ = gtk.connect(click, "pressed", onPressed, self);
        _ = gtk.connect(click, "released", onReleased, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(click));

        const motion = c.gtk_event_controller_motion_new();
        _ = gtk.connect(motion, "motion", onMotion, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(motion));

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        _ = gtk.connect(scroll, "scroll", onScroll, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(scroll));
    }

    fn ptsFromX(self: *Self, x: f64) i64 {
        const view = &self.app.api.audio_view;
        return base.ptsFromXGlobal(x, self.widthOf(), view.min, view.size());
    }

    /// `mousePressEvent`: left starts a window drag, middle centres at once.
    fn pressed(self: *Self, button: c.guint, x: f64) void {
        if (button != 1 and button != 2) return;
        const pts = self.ptsFromX(x);
        self.drag.begin(.audio_view, pts);
        self.drag.apply(pts);
        if (button == 2) self.drag.end();
        self.repaint();
    }

    /// `mouseMoveEvent` (only while dragging).
    fn moved(self: *Self, x: f64) void {
        if (self.drag.mode == null) return;
        self.drag.apply(self.ptsFromX(x));
        self.repaint();
    }

    fn released(self: *Self) void {
        self.drag.end();
        self.repaint();
    }
};

fn onPressed(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    _ = y;
    const self: *AudioSlider = @ptrCast(@alignCast(data.?));
    self.pressed(c.gtk_gesture_single_get_current_button(@ptrCast(gesture)), x);
}

fn onReleased(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = gesture;
    _ = n_press;
    _ = x;
    _ = y;
    const self: *AudioSlider = @ptrCast(@alignCast(data.?));
    self.released();
}

fn onMotion(controller: ?*c.GtkEventControllerMotion, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = controller;
    _ = y;
    const self: *AudioSlider = @ptrCast(@alignCast(data.?));
    self.moved(x);
}

fn onScroll(controller: ?*c.GtkEventControllerScroll, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    _ = dx;
    const self: *AudioSlider = @ptrCast(@alignCast(data.?));
    if (dy == 0) return gtk.FALSE;
    const event = c.gtk_event_controller_get_current_event(@ptrCast(controller));
    var x: f64 = 0;
    var y: f64 = 0;
    _ = c.gdk_event_get_position(event, &x, &y);
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(controller));
    if (state & c.GDK_CONTROL_MASK != 0) {
        base.zoomByWheel(self.app.api, dy, x / @as(f64, @floatFromInt(self.widthOf())));
    } else {
        base.scrollByWheel(self.app.api, dy);
    }
    return gtk.TRUE;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the slider band takes a quarter of the height" {
    // `band_size = h // 4`: 20 px tall slider -> 5 px bands.
    try testing.expectEqual(@as(f64, 5), @floor(@as(f64, 20) / 4.0));
    try testing.expectEqual(@as(f64, 0), @floor(@as(f64, 3) / 4.0));
}
