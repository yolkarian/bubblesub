//! Audio timeline (port of `bubblesub/ui/audio/audio_timeline.py`).
//!
//! A 20 px strip above the spectrogram: the time scale (a tick every second,
//! a label every ten seconds and every minute), the keyframe lines and the
//! playback marker. Clicking seeks; the wheel zooms and scrolls like the other
//! widgets.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const base = @import("base.zig");
const painter = @import("paint.zig");
const preview = @import("audio_preview.zig");

pub const AudioTimeline = struct {
    app: *App,
    area: gtk.Widget,
    drag: base.Drag,
    last_key: u64 = 0,

    const Self = @This();

    /// The font of the scale numbers (`QFont(self.font().family(), 8)`).
    pub const font_points: f64 = 8;

    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const area = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(area, -1, base.SLIDER_SIZE);
        c.gtk_widget_set_hexpand(area, gtk.TRUE);
        gtk.setName(area, "audio-timeline");

        self.* = .{
            .app = app,
            .area = area,
            .drag = base.Drag.init(gpa, app.api),
        };

        c.gtk_drawing_area_set_draw_func(@ptrCast(area), onDraw, self, null);
        self.installControllers();

        const a = app.api;
        try a.audio.stream_loaded.connect(gpa, self, onStreamStateChange);
        try a.audio.stream_unloaded.connect(gpa, self, onStreamStateChange);
        try a.audio.current_stream_switched.connect(gpa, self, onCurrentStreamSwitched);
        try a.audio_view.view_changed.connect(gpa, self, repaintIfNeeded);
        try a.playback.current_pts_changed.connect(gpa, self, repaint);
        return self;
    }

    pub fn destroy(self: *Self) void {
        const a = self.app.api;
        a.audio.stream_loaded.disconnectAll(self);
        a.audio.stream_unloaded.disconnectAll(self);
        a.audio.current_stream_switched.disconnectAll(self);
        a.audio_view.view_changed.disconnectAll(self);
        a.playback.current_pts_changed.disconnectAll(self);

        self.drag.deinit();
        if (c.gtk_widget_get_parent(self.area) != null) c.gtk_widget_unparent(self.area);
        self.app.gpa.destroy(self);
    }

    pub fn widget(self: *Self) gtk.Widget {
        return self.area;
    }

    fn onStreamStateChange(self: *Self, _: *api.AudioStream) void {
        self.repaintIfNeeded();
    }

    fn onCurrentStreamSwitched(self: *Self, _: ?*api.AudioStream) void {
        self.repaintIfNeeded();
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
        if (a.video.currentStream()) |stream| {
            hasher.update(std.mem.asBytes(&stream.uid));
        } else |_| {
            hasher.update(&[_]u8{0});
        }
        return hasher.final();
    }

    fn onDraw(area: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        _ = area;
        const self: *Self = @ptrCast(@alignCast(data.?));
        const context = cr orelse return;
        if (width <= 0 or height <= 0) return;
        self.last_key = self.paintCacheKey();
        painter.setFont(self.app.gpa, context, .{ .family = "Sans", .points = font_points });
        self.drawScale(context, @intCast(width), @intCast(height));
        self.drawFrame(context, @intCast(width), @intCast(height));
        self.drawKeyframes(context, @intCast(width), @intCast(height));
        self.drawVideoPos(context, @intCast(width), @intCast(height));
    }

    /// `_draw_scale`: one tick per second, labels on the tens and minutes.
    fn drawScale(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const gpa = self.app.gpa;
        const view = &self.app.api.audio_view;
        const h: f64 = @floatFromInt(height);
        const one_second: i64 = 1000;
        const one_minute: i64 = 60 * one_second;

        const start_pts = @divFloor(view.view_start, one_minute) * one_minute;
        const end_pts = @divFloor(view.view_end + one_minute, one_minute) * one_minute;

        const color = base.textColor(self.area);
        const text_height = painter.capHeight(cr);
        const baseline = text_height + @floor((h - text_height) / 2.0);

        var pts = start_pts;
        while (pts < end_pts) : (pts += one_second) {
            const x = @round(base.ptsToXLocal(pts, width, view.view_start, view.viewSize()));
            if (x < 0 or x >= @as(f64, @floatFromInt(width))) continue;

            const is_minute = @mod(pts, one_minute) == 0;
            painter.drawLine(cr, color, x, 0, x, if (is_minute) h - 1 else 4);

            // The long `MM:SS` label only fits when the next ten second tick
            // is further away than the text is wide.
            var long_fits = false;
            if (!is_minute and @mod(pts, 10 * one_second) == 0) {
                var probe: [16]u8 = undefined;
                const long_text = formatMinuteSecond(&probe, pts);
                const next_x = @round(base.ptsToXLocal(pts + 10 * one_second, width, view.view_start, view.viewSize()));
                long_fits = painter.textWidth(gpa, cr, long_text) < next_x - x;
            }

            var buf: [16]u8 = undefined;
            const label = scaleLabel(pts, long_fits, &buf) orelse continue;
            painter.drawText(gpa, cr, x + 2, baseline, label);
        }
    }

    fn drawFrame(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        painter.drawRect(cr, 0, 0, @floatFromInt(width), @floatFromInt(height), null, base.textColor(self.area));
    }

    /// `_draw_keyframes`.
    fn drawKeyframes(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const a = self.app.api;
        const stream = a.video.currentStream() catch return;
        const keyframes = stream.keyframes() catch return;
        const timecodes = stream.timecodes() catch return;
        const color = if (self.app.theme.color("spectrogram/keyframe")) |value| base.Rgba.fromColor(value) else base.textColor(self.area);
        const view = &a.audio_view;

        for (keyframes) |keyframe| {
            if (keyframe >= timecodes.len) continue;
            const x = @round(base.ptsToXLocal(timecodes[keyframe], width, view.view_start, view.viewSize()));
            painter.drawLine(cr, color, x, 0, x, @floatFromInt(height));
        }
    }

    /// `_draw_video_pos`: the playback marker as a broad bar.
    fn drawVideoPos(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const a = self.app.api;
        if (a.playback.currentPts() == 0) return;
        const view = &a.audio_view;
        const x = @round(base.ptsToXLocal(a.playback.currentPts(), width, view.view_start, view.viewSize()));
        const color = if (self.app.theme.color("spectrogram/video-marker")) |value| base.Rgba.fromColor(value) else base.textColor(self.area);

        const marker_width: f64 = 7;
        const half = @floor(marker_width / 2);
        const h: f64 = @floatFromInt(height);
        base.setSource(cr, color);
        c.cairo_new_path(cr);
        c.cairo_move_to(cr, x - half, 0);
        c.cairo_line_to(cr, x + half, 0);
        c.cairo_line_to(cr, x + half, h);
        c.cairo_line_to(cr, x - half, h);
        c.cairo_close_path(cr);
        c.cairo_fill(cr);
    }

    // -- input -------------------------------------------------------------

    fn installControllers(self: *Self) void {
        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(click), 0);
        _ = gtk.connect(click, "pressed", onPressed, self);
        _ = gtk.connect(click, "released", onReleased, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(click));

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        _ = gtk.connect(scroll, "scroll", onScroll, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(scroll));
    }

    fn widthOf(self: *Self) usize {
        return @intCast(@max(1, c.gtk_widget_get_width(self.area)));
    }

    fn ptsFromX(self: *Self, x: f64) i64 {
        const view = &self.app.api.audio_view;
        return base.ptsFromXLocal(x, self.widthOf(), view.view_start, view.viewSize());
    }

    /// `mousePressEvent`: left and middle seek, then the drag ends at once.
    fn pressed(self: *Self, button: c.guint, x: f64) void {
        if (button != 1 and button != 2) return;
        const pts = self.ptsFromX(x);
        self.drag.begin(.video_position, pts);
        self.drag.apply(pts);
        self.drag.end();
        self.repaint();
    }
};

fn onPressed(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    _ = y;
    const self: *AudioTimeline = @ptrCast(@alignCast(data.?));
    const button = c.gtk_gesture_single_get_current_button(@ptrCast(gesture));
    self.pressed(button, x);
}

fn onReleased(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = gesture;
    _ = n_press;
    _ = x;
    _ = y;
    _ = data;
}

fn onScroll(controller: ?*c.GtkEventControllerScroll, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    _ = dx;
    const self: *AudioTimeline = @ptrCast(@alignCast(data.?));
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

/// `_draw_scale`'s label rule: minutes get `MM:00`, every ten seconds a label
/// (`MM:SS` when it fits, `SS` otherwise), everything else no text.
pub fn scaleLabel(pts: i64, long_fits: bool, buf: *[16]u8) ?[]const u8 {
    const one_second: i64 = 1000;
    const one_minute: i64 = 60 * one_second;
    var scratch: [24]u8 = undefined;
    if (@mod(pts, one_minute) == 0) {
        const minutes = padInt(&scratch, @divFloor(pts, one_minute), 2);
        return std.fmt.bufPrint(buf, "{s}:00", .{minutes}) catch null;
    }
    if (@mod(pts, 10 * one_second) != 0) return null;
    if (long_fits) return formatMinuteSecond(buf, pts);
    return std.fmt.bufPrint(buf, "{s}", .{padInt(&scratch, @divFloor(@mod(pts, one_minute), one_second), 2)}) catch null;
}

/// `f"{value:02}"` of Python: zero padded to `width` characters, the sign of a
/// negative number counting towards the width (`-1`, `-12`). Writes into the
/// caller's buffer (`buf` must hold 24 bytes).
pub fn padInt(buf: *[24]u8, value: i64, width: usize) []const u8 {
    var digits: [20]u8 = undefined;
    const magnitude: u64 = if (value < 0)
        @as(u64, @intCast(-(value + 1))) + 1
    else
        @intCast(value);
    const text = std.fmt.bufPrint(&digits, "{d}", .{magnitude}) catch return "";
    const sign_len: usize = if (value < 0) 1 else 0;
    const pad_len = if (width > sign_len + text.len) width - sign_len - text.len else 0;
    var out: usize = 0;
    if (value < 0) {
        buf[out] = '-';
        out += 1;
    }
    for (0..pad_len) |_| {
        buf[out] = '0';
        out += 1;
    }
    @memcpy(buf[out..][0..text.len], text);
    out += text.len;
    return buf[0..out];
}

/// `f"{pts // one_minute:02}:{(pts % one_minute) // one_second:02}"`.
pub fn formatMinuteSecond(buf: *[16]u8, pts: i64) []const u8 {
    const one_second: i64 = 1000;
    const one_minute: i64 = 60 * one_second;
    var minutes_buf: [24]u8 = undefined;
    var seconds_buf: [24]u8 = undefined;
    const minutes = padInt(&minutes_buf, @divFloor(pts, one_minute), 2);
    const seconds = padInt(&seconds_buf, @divFloor(@mod(pts, one_minute), one_second), 2);
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ minutes, seconds }) catch "";
}

test "scale labels only appear on minutes and tens of seconds" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("00:00", scaleLabel(0, false, &buf).?);
    try testing.expectEqualStrings("01:00", scaleLabel(60_000, false, &buf).?);
    try testing.expectEqualStrings("12:00", scaleLabel(720_000, false, &buf).?);
    try testing.expect(scaleLabel(1000, true, &buf) == null);
    try testing.expect(scaleLabel(5000, true, &buf) == null);

    try testing.expectEqualStrings("00:10", scaleLabel(10_000, true, &buf).?);
    try testing.expectEqualStrings("10", scaleLabel(10_000, false, &buf).?);
    try testing.expectEqualStrings("01:30", scaleLabel(90_000, true, &buf).?);
    try testing.expectEqualStrings("30", scaleLabel(90_000, false, &buf).?);
    // Negative PTS (a view scrolled before zero) formats like Python, where
    // the sign counts towards the two characters of `%02d`.
    try testing.expectEqualStrings("-1:00", scaleLabel(-60_000, false, &buf).?);
    try testing.expectEqualStrings("-2:50", scaleLabel(-70_000, true, &buf).?);
    try testing.expectEqualStrings("50", scaleLabel(-70_000, false, &buf).?);
    // Python's `%` never goes negative, so -125 s has no ten second label.
    try testing.expect(scaleLabel(-125_000, true, &buf) == null);
}
