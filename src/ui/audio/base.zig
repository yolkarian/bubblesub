//! Shared behaviour of the audio preview widgets (port of
//! `bubblesub/ui/audio/base.py`).
//!
//! The coordinate maths, the subtitle insertion-point rules and the drag mode
//! executors live here so the four widgets (`audio_preview`, `audio_timeline`,
//! `audio_slider`, `video_preview`) stay small. Everything but the palette
//! helpers is free of GTK, so it can be unit tested without a display.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const util = @import("util");
const ass = fmt.ass;

const gtk = @import("../gtk.zig");
const c = gtk.c;

/// `SLIDER_SIZE` — the height of the timeline and the slider.
pub const SLIDER_SIZE: c_int = 20;

/// Python's `int(float)`: truncation toward zero, saturating on overflow.
pub fn truncI64(value: f64) i64 {
    if (std.math.isNan(value)) return 0;
    if (value >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) return std.math.maxInt(i64);
    if (value <= @as(f64, @floatFromInt(std.math.minInt(i64)))) return std.math.minInt(i64);
    return @intFromFloat(@trunc(value));
}

// ---------------------------------------------------------------------------
// Coordinates
// ---------------------------------------------------------------------------

/// `BaseLocalAudioWidget.pts_to_x`: `(pts - view_start) * width / view_size`.
pub fn ptsToXLocal(pts: i64, width: usize, view_start: i64, view_size: i64) f64 {
    if (view_size == 0) return 0;
    const scale = @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(view_size));
    return @as(f64, @floatFromInt(pts - view_start)) * scale;
}

/// `BaseLocalAudioWidget.pts_from_x`: `int(x * view_size / width + view_start)`.
pub fn ptsFromXLocal(x: f64, width: usize, view_start: i64, view_size: i64) i64 {
    if (width == 0) return view_start;
    const scale = @as(f64, @floatFromInt(view_size)) / @as(f64, @floatFromInt(width));
    return truncI64(x * scale + @as(f64, @floatFromInt(view_start)));
}

/// `BaseGlobalAudioWidget.pts_to_x`: based on the whole timeline.
pub fn ptsToXGlobal(pts: i64, width: usize, min: i64, size: i64) f64 {
    const scale = @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(@max(1, size)));
    return @as(f64, @floatFromInt(pts - min)) * scale;
}

/// `BaseGlobalAudioWidget.pts_from_x`.
pub fn ptsFromXGlobal(x: f64, width: usize, min: i64, size: i64) i64 {
    if (width == 0) return min;
    const scale = @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(width));
    return truncI64(x * scale + @as(f64, @floatFromInt(min)));
}

// ---------------------------------------------------------------------------
// Drag modes
// ---------------------------------------------------------------------------

/// `DragMode`.
pub const DragMode = enum {
    selection_start,
    selection_end,
    video_position,
    audio_view,
    subtitle_start,
    subtitle_end,
    new_subtitle_start,
    new_subtitle_end,
    subtitle_split,
};

/// `InsertionPoint`.
pub const InsertionPoint = struct {
    idx: usize,
    start: i64,
    end: i64,
};

/// `try_align_pts_to_near_frame`: snaps to the nearest video frame, or leaves
/// the PTS alone when no video stream is loaded.
pub fn alignPtsToNearFrame(a: *api.Api, pts: i64) i64 {
    const stream = a.video.currentStream() catch return pts;
    return stream.alignPtsToNearFrame(pts) catch pts;
}

/// `get_subtitle_insertion_point`.
pub fn getSubtitleInsertionPoint(a: *api.Api, pts: i64, by_end: bool) InsertionPoint {
    const default_duration = a.cfg.opt.getInt("subs.default_duration");
    const events = a.subs.events();
    const selection = a.subs.selectedIndexes();

    var usable = selection.len > 0;
    for (selection) |index| {
        if (index >= events.len()) usable = false;
    }

    if (!usable) {
        if (by_end) {
            return .{ .idx = 0, .start = @max(0, pts - default_duration), .end = pts };
        }
        return .{ .idx = 0, .start = pts, .end = pts + default_duration };
    }

    const first_index = selection[0];
    const last_index = selection[selection.len - 1];
    const sel_start = events.get(first_index).start;
    const sel_end = events.get(last_index).end;

    if (by_end) {
        // right click
        if (pts >= sel_end) {
            // before: |----|  *   after:  |----|--|
            return .{ .idx = last_index + 1, .start = sel_end, .end = pts };
        }
        if (pts <= sel_start) {
            // before: *  |----|   after:  |----|  |----|
            return .{ .idx = first_index, .start = pts - default_duration, .end = pts };
        }
    } else {
        // left click
        if (pts >= sel_end) {
            return .{ .idx = last_index + 1, .start = pts, .end = pts + default_duration };
        }
        if (pts <= sel_start) {
            return .{ .idx = first_index, .start = pts, .end = pts + default_duration };
        }
    }

    // Inside the selection: split it (`|--|==|-|`).
    return .{ .idx = first_index, .start = pts, .end = pts + default_duration };
}

/// `create_new_subtitle`: inserts a subtitle around `pts` and selects it.
pub fn createNewSubtitle(a: *api.Api, pts_in: i64, by_end: bool) void {
    const pts = alignPtsToNearFrame(a, pts_in);
    var point = getSubtitleInsertionPoint(a, pts, by_end);
    point.start = alignPtsToNearFrame(a, point.start);
    point.end = alignPtsToNearFrame(a, point.end);

    const event = ass.Event.create(a.gpa, .{
        .start = point.start,
        .end = point.end,
        .style_name = a.subs.defaultStyleName(),
    }) catch {
        a.log.err("cannot create a subtitle: out of memory", .{});
        return;
    };
    a.subs.events().insert(point.idx, &.{event}) catch |err| {
        a.log.err("cannot create a subtitle: {s}", .{@errorName(err)});
        event.destroy();
        return;
    };
    _ = point.idx;
    a.subs.setSelectedIndexes(&.{point.idx}) catch {
        a.log.err("cannot select the new subtitle: out of memory", .{});
    };
}

/// Port of the `DragModeExecutor` classes: one instance per widget, holding
/// the state of the drag in progress.
///
/// The Python original kept one executor per mode; only the active one ever
/// carried state, so a single object with per-mode fields is equivalent.
///
/// The executors snapshot the dragged events as raw pointers, but the program
/// keeps running (and the hotkeys stay active) while the mouse button is held:
/// an `undo`/`redo` in the middle of a drag swaps the whole event list and
/// frees the snapshotted events. The drag therefore listens to
/// `items_removed`/`subs.loaded` and drops its state — and the mode — as soon
/// as the list it pointed into changed under it; the next `apply` is then a
/// no-op and `end` no longer captures an undo state (the user's explicit
/// undo/redo already did).
pub const Drag = struct {
    gpa: Allocator,
    api: *api.Api,
    mode: ?DragMode = null,
    /// `DragModeExecutor.selected_events`.
    selected_events: std.ArrayList(*ass.Event) = .empty,
    /// `SubtitleSplitDragModeExecutor.source_events`.
    source_events: std.ArrayList(*ass.Event) = .empty,
    /// `SubtitleSplitDragModeExecutor.copied_events`.
    copied_events: std.ArrayList(*ass.Event) = .empty,
    /// Whether `invalidate` is connected to the event list.
    watching: bool = false,

    pub fn init(gpa: Allocator, api_: *api.Api) Drag {
        return .{ .gpa = gpa, .api = api_ };
    }

    pub fn deinit(self: *Drag) void {
        self.unwatch();
        self.clearState();
        self.selected_events.deinit(self.gpa);
        self.source_events.deinit(self.gpa);
        self.copied_events.deinit(self.gpa);
        self.* = undefined;
    }

    fn clearState(self: *Drag) void {
        self.selected_events.clearRetainingCapacity();
        self.source_events.clearRetainingCapacity();
        self.copied_events.clearRetainingCapacity();
    }

    /// Connects the invalidation handlers on first use: `init` may return a
    /// temporary that is then copied into the owning widget, so the address
    /// is only stable once the widget holds the executor.
    fn watch(self: *Drag) void {
        if (self.watching) return;
        const events = self.api.subs.events();
        events.items_removed.connect(self.gpa, self, Drag.onItemsRemoved) catch return;
        self.api.subs.loaded.connect(self.gpa, self, Drag.onSubsLoaded) catch {
            events.items_removed.disconnect(self, Drag.onItemsRemoved);
            return;
        };
        self.watching = true;
    }

    fn unwatch(self: *Drag) void {
        if (!self.watching) return;
        self.watching = false;
        self.api.subs.events().items_removed.disconnect(self, Drag.onItemsRemoved);
        self.api.subs.loaded.disconnect(self, Drag.onSubsLoaded);
    }

    fn onItemsRemoved(self: *Drag, _: ass.Range) void {
        self.invalidate();
    }

    fn onSubsLoaded(self: *Drag) void {
        self.invalidate();
    }

    /// Drops the state of the drag without capturing an undo state. The event
    /// pointers in `selected_events`/`source_events`/`copied_events` may
    /// already be dangling here, so they are only discarded, never read.
    pub fn invalidate(self: *Drag) void {
        self.mode = null;
        self.clearState();
    }

    /// Whether a drag is in progress (`mouseMoveEvent` reads it per motion).
    pub fn isActive(self: *const Drag) bool {
        return self.mode != null;
    }

    /// `begin_drag_mode`: ends a drag that is still in progress, snapshots the
    /// selection and runs the mode-specific setup.
    pub fn begin(self: *Drag, mode: DragMode, pts: i64) void {
        self.watch();
        if (self.mode != null) self.end();
        self.clearState();
        self.mode = mode;

        const selection = self.api.subs.selectedEvents(self.gpa) catch &.{};
        defer self.gpa.free(selection);
        self.selected_events.appendSlice(self.gpa, selection) catch {
            self.api.log.err("cannot start dragging: out of memory", .{});
            return;
        };

        switch (mode) {
            .new_subtitle_start => createNewSubtitle(self.api, pts, false),
            .new_subtitle_end => createNewSubtitle(self.api, pts, true),
            .subtitle_split => self.beginSplit(pts),
            else => {},
        }
    }

    fn beginSplit(self: *Drag, pts: i64) void {
        const events = self.api.subs.events();
        for (events.slice()) |event| {
            if (event.start <= pts and pts <= event.end) {
                self.source_events.append(self.gpa, event) catch return;
            }
        }
        if (self.source_events.items.len == 0) return;

        var idx: usize = 0;
        var i = self.source_events.items.len;
        while (i > 0) {
            i -= 1;
            const source = self.source_events.items[i];
            idx = source.index;
            const copy = source.clone(self.gpa) catch {
                self.api.log.err("cannot split the subtitle: out of memory", .{});
                return;
            };
            events.insert(idx + 1, &.{copy}) catch |err| {
                self.api.log.err("cannot split the subtitle: {s}", .{@errorName(err)});
                copy.destroy();
                return;
            };
            self.copied_events.append(self.gpa, copy) catch return;
        }
        self.api.subs.setSelectedIndexes(&.{ idx, idx + 1 }) catch {};
    }

    /// `_apply_drag`.
    pub fn apply(self: *Drag, pts_in: i64) void {
        const mode = self.mode orelse return;
        const view = &self.api.audio_view;
        switch (mode) {
            .selection_start => view.select(@min(view.selection_end, pts_in), view.selection_end),
            .selection_end => view.select(view.selection_start, @max(view.selection_start, pts_in)),
            .video_position => self.api.playback.seek(pts_in, true),
            .audio_view => {
                const old_center = @as(f64, @floatFromInt(view.view_start)) +
                    @as(f64, @floatFromInt(view.viewSize())) / 2.0;
                const distance = @as(f64, @floatFromInt(pts_in)) - old_center;
                view.moveView(truncI64(distance));
            },
            .subtitle_start => {
                const pts = alignPtsToNearFrame(self.api, pts_in);
                for (self.selected_events.items) |event| {
                    event.setStart(pts);
                    if (event.start > event.end) {
                        const old_end = event.end;
                        event.setEnd(pts);
                        event.setStart(old_end);
                    }
                }
                view.select(pts, view.selection_end);
            },
            .subtitle_end => {
                const pts = alignPtsToNearFrame(self.api, pts_in);
                for (self.selected_events.items) |event| {
                    event.setEnd(pts);
                    if (event.start > event.end) {
                        const new_start = event.start;
                        event.setStart(pts);
                        event.setEnd(new_start);
                    }
                }
                view.select(view.selection_start, pts);
            },
            .new_subtitle_start, .new_subtitle_end => {},
            .subtitle_split => {
                const pts = alignPtsToNearFrame(self.api, pts_in);
                for (self.source_events.items) |event| event.setEnd(pts);
                for (self.copied_events.items) |event| event.setStart(pts);
            },
        }
    }

    /// `end_drag_mode` / `DragModeExecutor.end_drag`: captures an undo state.
    pub fn end(self: *Drag) void {
        if (self.mode == null) return;
        self.mode = null;
        // Drop the event pointers before the undo snapshot: an undo replaces
        // the events, so they must not be touched afterwards.
        self.clearState();
        _ = self.api.undo.push();
    }
};

// ---------------------------------------------------------------------------
// Wheel handling
// ---------------------------------------------------------------------------

/// `BaseAudioWidget._zoomed`: `mouse_x` is the fraction of the widget width
/// under the pointer, `delta` the wheel angle (negative = wheel up).
pub fn zoomByWheel(a: *api.Api, delta: f64, mouse_x: f64) void {
    const view = &a.audio_view;
    if (view.size() == 0) return;
    const cur_factor = @as(f64, @floatFromInt(view.viewSize())) /
        @as(f64, @floatFromInt(view.size()));
    const multiplier: f64 = if (delta < 0) 1.1 else 0.9;
    const new_factor = cur_factor * multiplier;
    view.zoomView(new_factor, mouse_x);
}

/// `BaseAudioWidget._scrolled`: scrolls by 5% of the visible window.
pub fn scrollByWheel(a: *api.Api, delta: f64) void {
    const view = &a.audio_view;
    if (view.size() == 0) return;
    var distance = @as(f64, @floatFromInt(view.viewSize())) * 0.05;
    distance *= if (delta < 0) 1.0 else -1.0;
    view.moveView(truncI64(distance));
}

// ---------------------------------------------------------------------------
// Palette helpers
// ---------------------------------------------------------------------------

/// A colour as cairo wants it: straight (non-premultiplied) 0…1 components.
pub const Rgba = struct {
    r: f64 = 0,
    g: f64 = 0,
    b: f64 = 0,
    a: f64 = 1,

    /// Alpha applied multiplicatively (`QColor.setAlpha`-like helper).
    pub fn withAlpha(self: Rgba, alpha: u8) Rgba {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = @as(f64, @floatFromInt(alpha)) / 255.0 };
    }

    pub fn toColor(self: Rgba) @import("../themes.zig").Color {
        return .{
            .red = channel(self.r),
            .green = channel(self.g),
            .blue = channel(self.b),
            .alpha = channel(self.a),
        };
    }

    pub fn fromColor(color: @import("../themes.zig").Color) Rgba {
        return .{
            .r = @as(f64, @floatFromInt(color.red)) / 255.0,
            .g = @as(f64, @floatFromInt(color.green)) / 255.0,
            .b = @as(f64, @floatFromInt(color.blue)) / 255.0,
            .a = @as(f64, @floatFromInt(color.alpha)) / 255.0,
        };
    }

    fn channel(value: f64) u8 {
        const clamped = std.math.clamp(value, 0.0, 1.0);
        return @intFromFloat(@round(clamped * 255.0));
    }
};

fn rgbaFromGdk(color: *const c.GdkRGBA) Rgba {
    return .{
        .r = @floatCast(color.red),
        .g = @floatCast(color.green),
        .b = @floatCast(color.blue),
        .a = @floatCast(color.alpha),
    };
}

/// `palette().text()` — the widget's CSS `color`, which GTK inherits down the
/// tree (the themes set it on the window).
pub fn textColor(widget: gtk.Widget) Rgba {
    var color: c.GdkRGBA = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 };
    const context = c.gtk_widget_get_style_context(widget);
    c.gtk_style_context_get_color(context, &color);
    return rgbaFromGdk(&color);
}

/// A named colour of the GTK theme (`theme_bg_color`, `theme_selected_bg_color`
/// and friends). Returns `fallback` when the name is unknown.
pub fn themeColor(widget: gtk.Widget, name: []const u8, fallback: Rgba) Rgba {
    const z = std.heap.c_allocator.dupeSentinel(u8, name, 0) catch return fallback;
    defer std.heap.c_allocator.free(z);
    var color: c.GdkRGBA = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 };
    const context = c.gtk_widget_get_style_context(widget);
    if (c.gtk_style_context_lookup_color(context, z.ptr, &color) == 0) return fallback;
    return rgbaFromGdk(&color);
}

/// `palette().window()` — the background the spectrogram blends its low
/// intensities into. GTK exposes no "background of this widget" getter, so the
/// theme's `theme_bg_color` is used (the fixed themes ask GTK for a dark/light
/// colour scheme that matches their palette).
pub fn windowColor(widget: gtk.Widget) Rgba {
    return themeColor(widget, "theme_bg_color", .{ .r = 0.2, .g = 0.2, .b = 0.2 });
}

/// `palette().highlight()`.
pub fn highlightColor(widget: gtk.Widget) Rgba {
    return themeColor(widget, "theme_selected_bg_color", .{ .r = 0.08, .g = 0.39, .b = 0.63 });
}

pub fn setSource(cr: *c.cairo_t, color: Rgba) void {
    c.cairo_set_source_rgba(cr, color.r, color.g, color.b, color.a);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    config: cfg.Config,
    queue: util.QueueDispatcher,
    api: api.Api,

    fn init(self: *Fixture) !void {
        self.config = try cfg.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        try self.api.init(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .args = .{},
            .cfg = &self.config,
            .dispatcher = self.queue.dispatcher(),
            .cache_dir = null,
        });
    }

    fn deinit(self: *Fixture) void {
        self.api.deinit();
        self.queue.deinit();
        self.config.deinit();
    }

    fn insertEvent(self: *Fixture, start: i64, end: i64, text: []const u8) !*ass.Event {
        const event = try ass.Event.create(testing.allocator, .{ .start = start, .end = end, .text = text });
        try self.api.subs.events().append(event);
        return event;
    }
};

test "local coordinates round trip" {
    // 100 px for a 1000 ms window starting at 500 ms.
    try testing.expectEqual(@as(f64, 0), ptsToXLocal(500, 100, 500, 1000));
    try testing.expectEqual(@as(f64, 50), ptsToXLocal(1000, 100, 500, 1000));
    try testing.expectEqual(@as(i64, 1000), ptsFromXLocal(50, 100, 500, 1000));
    // Empty window: the python code returns 0 for pts_to_x.
    try testing.expectEqual(@as(f64, 0), ptsToXLocal(1000, 100, 500, 0));
    // Zero width must not divide by zero.
    try testing.expectEqual(@as(i64, 500), ptsFromXLocal(10, 0, 500, 1000));
}

test "global coordinates use the whole timeline" {
    try testing.expectEqual(@as(f64, 0), ptsToXGlobal(0, 100, 0, 1000));
    try testing.expectEqual(@as(f64, 100), ptsToXGlobal(1000, 100, 0, 1000));
    try testing.expectEqual(@as(f64, 50), ptsToXGlobal(500, 100, 0, 1000));
    // `max(1, size)` avoids a division by zero: python then computes
    // `(pts - min) * width / 1`.
    try testing.expectEqual(@as(f64, 500), ptsToXGlobal(5, 100, 0, 0));
    try testing.expectEqual(@as(i64, 500), ptsFromXGlobal(50, 100, 0, 1000));
}

test "truncation matches python int()" {
    try testing.expectEqual(@as(i64, 1), truncI64(1.9));
    try testing.expectEqual(@as(i64, -1), truncI64(-1.9));
    try testing.expectEqual(@as(i64, 0), truncI64(std.math.nan(f64)));
}

test "subtitle insertion points without a selection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    // `subs.default_duration` is 2000 ms.
    const left = getSubtitleInsertionPoint(a, 5000, false);
    try testing.expectEqual(@as(usize, 0), left.idx);
    try testing.expectEqual(@as(i64, 5000), left.start);
    try testing.expectEqual(@as(i64, 7000), left.end);

    const right = getSubtitleInsertionPoint(a, 5000, true);
    try testing.expectEqual(@as(usize, 0), right.idx);
    try testing.expectEqual(@as(i64, 3000), right.start);
    try testing.expectEqual(@as(i64, 5000), right.end);

    // The start never turns negative.
    const clamped = getSubtitleInsertionPoint(a, 100, true);
    try testing.expectEqual(@as(i64, 0), clamped.start);
    try testing.expectEqual(@as(i64, 100), clamped.end);
}

test "subtitle insertion points around a selection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(1000, 2000, "a");
    _ = try f.insertEvent(3000, 4000, "b");
    try a.subs.setSelectedIndexes(&.{ 0, 1 });

    // After the selection, both buttons append.
    const after_left = getSubtitleInsertionPoint(a, 5000, false);
    try testing.expectEqual(@as(usize, 2), after_left.idx);
    try testing.expectEqual(@as(i64, 5000), after_left.start);
    try testing.expectEqual(@as(i64, 7000), after_left.end);

    const after_right = getSubtitleInsertionPoint(a, 5000, true);
    try testing.expectEqual(@as(usize, 2), after_right.idx);
    try testing.expectEqual(@as(i64, 4000), after_right.start);
    try testing.expectEqual(@as(i64, 5000), after_right.end);

    // Before the selection.
    const before_left = getSubtitleInsertionPoint(a, 500, false);
    try testing.expectEqual(@as(usize, 0), before_left.idx);
    try testing.expectEqual(@as(i64, 500), before_left.start);
    try testing.expectEqual(@as(i64, 2500), before_left.end);

    const before_right = getSubtitleInsertionPoint(a, 500, true);
    try testing.expectEqual(@as(usize, 0), before_right.idx);
    try testing.expectEqual(@as(i64, -1500), before_right.start);
    try testing.expectEqual(@as(i64, 500), before_right.end);

    // Inside the selection both variants split at the click position.
    const inside_left = getSubtitleInsertionPoint(a, 2500, false);
    try testing.expectEqual(@as(usize, 0), inside_left.idx);
    try testing.expectEqual(@as(i64, 2500), inside_left.start);
    try testing.expectEqual(@as(i64, 4500), inside_left.end);

    const inside_right = getSubtitleInsertionPoint(a, 2500, true);
    try testing.expectEqual(@as(usize, 0), inside_right.idx);
    try testing.expectEqual(@as(i64, 2500), inside_right.start);
}

test "creating a subtitle inserts and selects it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    createNewSubtitle(a, 5000, false);
    try testing.expectEqual(@as(usize, 1), a.subs.events().len());
    const event = a.subs.events().get(0);
    try testing.expectEqual(@as(i64, 5000), event.start);
    try testing.expectEqual(@as(i64, 7000), event.end);
    try testing.expectEqualStrings("Default", event.style_name);
    try testing.expectEqualSlices(usize, &.{0}, a.subs.selectedIndexes());

    // Right click before the selection inserts at the front.
    // Right clicking before the selection inserts a default-duration subtitle
    // that ends at the click position (its start may be negative: Python does
    // not clamp it).
    createNewSubtitle(a, 1000, true);
    try testing.expectEqual(@as(usize, 2), a.subs.events().len());
    try testing.expectEqual(@as(i64, -1000), a.subs.events().get(0).start);
    try testing.expectEqual(@as(i64, 1000), a.subs.events().get(0).end);
    try testing.expectEqualSlices(usize, &.{0}, a.subs.selectedIndexes());
}

test "selection drags move the selection edges" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    // Give the timeline a length so the selection is not clipped to zero.
    _ = try f.insertEvent(0, 3000, "a");
    a.audio_view.resetView();

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();

    a.audio_view.select(1000, 2000);
    try testing.expectEqual(@as(i64, 1000), a.audio_view.selection_start);
    drag.begin(.selection_start, 500);
    drag.apply(500);
    try testing.expectEqual(@as(i64, 500), a.audio_view.selection_start);
    try testing.expectEqual(@as(i64, 2000), a.audio_view.selection_end);

    // Dragging the start past the end clamps against it.
    drag.apply(9000);
    try testing.expectEqual(@as(i64, 2000), a.audio_view.selection_start);
    drag.end();
    try testing.expectEqual(@as(?DragMode, null), drag.mode);

    drag.begin(.selection_end, 3000);
    drag.apply(3000);
    try testing.expectEqual(@as(i64, 3000), a.audio_view.selection_end);
    // The end can never move before the start.
    drag.apply(0);
    try testing.expectEqual(@as(i64, 2000), a.audio_view.selection_end);
    drag.end();
}

test "subtitle start and end drags align and swap" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    const event = try f.insertEvent(1000, 2000, "a");
    try a.subs.setSelectedIndexes(&.{0});

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();

    drag.begin(.subtitle_start, 1000);
    drag.apply(1500);
    try testing.expectEqual(@as(i64, 1500), event.start);
    try testing.expectEqual(@as(i64, 2000), event.end);
    // Past the end, the two ends swap.
    drag.apply(3000);
    try testing.expectEqual(@as(i64, 2000), event.start);
    try testing.expectEqual(@as(i64, 3000), event.end);
    drag.end();

    drag.begin(.subtitle_end, 1000);
    drag.apply(500);
    try testing.expectEqual(@as(i64, 500), event.start);
    try testing.expectEqual(@as(i64, 2000), event.end);
    drag.end();
}

test "view drag modes scroll and seek" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(0, 10_000, "a");
    a.audio_view.resetView();
    try testing.expectEqual(@as(i64, 0), a.audio_view.view_start);
    try testing.expectEqual(@as(i64, 10000), a.audio_view.view_end);

    var seeks: usize = 0;
    const Counter = struct {
        fn onSeek(counter: *usize, _: api.SeekRequest) void {
            counter.* += 1;
        }
    };
    try a.playback.request_seek.connect(testing.allocator, &seeks, Counter.onSeek);
    defer a.playback.request_seek.disconnect(&seeks, Counter.onSeek);

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();

    drag.begin(.video_position, 4000);
    drag.apply(4000);
    try testing.expectEqual(@as(usize, 1), seeks);
    drag.end();

    // The audio view drag centres the visible window on the cursor. A window
    // that would run past the end of the timeline is clamped instead.
    a.audio_view.view(1000, 5000);
    drag.begin(.audio_view, 6000);
    drag.apply(6000);
    try testing.expectEqual(@as(i64, 4000), a.audio_view.view_start);
    try testing.expectEqual(@as(i64, 8000), a.audio_view.view_end);
    drag.end();

    // Dragging beyond the end clamps the window against `max`.
    drag.begin(.audio_view, 10_000);
    drag.apply(10_000);
    try testing.expectEqual(@as(i64, 10000), a.audio_view.view_end);
    drag.end();
}

test "splitting a subtitle copies it at the click position" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    const event = try f.insertEvent(1000, 5000, "text");
    try a.subs.setSelectedIndexes(&.{0});

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();

    drag.begin(.subtitle_split, 3000);
    try testing.expectEqual(@as(usize, 2), a.subs.events().len());
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, a.subs.selectedIndexes());
    const copy = a.subs.events().get(1);
    try testing.expectEqualStrings("text", copy.text);

    drag.apply(2000);
    try testing.expectEqual(@as(i64, 2000), event.end);
    try testing.expectEqual(@as(i64, 2000), copy.start);
    try testing.expectEqual(@as(i64, 5000), copy.end);
    drag.end();

    // Clicking outside every subtitle splits nothing.
    drag.begin(.subtitle_split, 9000);
    try testing.expectEqual(@as(usize, 2), a.subs.events().len());
    drag.end();
}

test "drag end pushes an undo state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    const event = try f.insertEvent(1000, 2000, "a");
    // Establish the baseline state the undo stack starts from.
    a.subs.loaded.emit({});
    try a.subs.setSelectedIndexes(&.{0});

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();
    drag.begin(.subtitle_start, 1000);
    drag.apply(1500);
    drag.end();
    try testing.expect(a.undo.hasUndo());

    try a.undo.undo();
    try testing.expectEqual(@as(usize, 1), a.subs.events().len());
    try testing.expectEqual(@as(i64, 1000), a.subs.events().get(0).start);
    _ = event;
}

test "an undo in the middle of a drag does not touch the replaced events" {
    // Hotkeys stay active while the mouse button is held: `undo` between
    // `begin` and `apply` swaps the whole event list (replaceContents destroys
    // the old events), so the snapshotted pointers must never be dereferenced.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(1000, 2000, "a");
    a.subs.loaded.emit({});
    try a.subs.setSelectedIndexes(&.{0});

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();

    drag.begin(.subtitle_start, 1000);
    drag.apply(1200);
    try testing.expectEqual(@as(i64, 1200), a.subs.events().get(0).start);

    // The drag captured the old event; the undo replaces it with the snapshot.
    _ = a.undo.push();
    try a.undo.undo();
    try testing.expect(drag.mode == null);

    // The motion and the release that follow are harmless no-ops.
    drag.apply(5000);
    try testing.expectEqual(@as(i64, 1000), a.subs.events().get(0).start);
    const depth = a.undo.depth();
    drag.end();
    try testing.expectEqual(depth, a.undo.depth());
}

test "a split drag stops when the event list is replaced" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(1000, 5000, "text");
    a.subs.loaded.emit({});
    try a.subs.setSelectedIndexes(&.{0});

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();

    drag.begin(.subtitle_split, 3000);
    try testing.expectEqual(@as(usize, 2), a.subs.events().len());
    try testing.expect(drag.mode != null);

    // A `subs.loaded` (open/reload) invalidates the drag as well.
    a.subs.loaded.emit({});
    try testing.expect(drag.mode == null);
    drag.apply(4000);
    try testing.expectEqual(@as(i64, 5000), a.subs.events().get(0).end);
    drag.end();
}

test "removing events cancels an active drag" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(1000, 2000, "a");
    _ = try f.insertEvent(3000, 4000, "b");
    a.subs.loaded.emit({});
    try a.subs.setSelectedIndexes(&.{ 0, 1 });

    var drag = Drag.init(testing.allocator, a);
    defer drag.deinit();
    drag.begin(.subtitle_end, 4000);
    try testing.expect(drag.isActive());

    // Deleting the dragged events frees them; the drag must not keep writing
    // into them.
    a.subs.events().remove(0, 1);
    try testing.expect(!drag.isActive());
    drag.apply(1000);
    try testing.expectEqual(@as(i64, 4000), a.subs.events().get(0).end);
    drag.end();
}

test "wheel zoom keeps the pointer position stable" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(0, 10_000, "a");
    a.audio_view.resetView();
    try testing.expectEqual(@as(i64, 0), a.audio_view.view_start);
    try testing.expectEqual(@as(i64, 10000), a.audio_view.view_end);

    // Wheel down zooms out: 90% of the timeline stays visible.
    zoomByWheel(a, 1, 0.5);
    try testing.expectEqual(@as(i64, 9000), a.audio_view.viewSize());
    try testing.expectEqual(@as(i64, 500), a.audio_view.view_start);

    // Wheel up zooms back in.
    zoomByWheel(a, -1, 0.5);
    try testing.expectEqual(@as(i64, 9900), a.audio_view.viewSize());

    // A collapsed window zooms back out to the minimum factor of 0.001.
    a.audio_view.view(0, 0);
    zoomByWheel(a, -1, 0.5);
    try testing.expectEqual(@as(i64, 10), a.audio_view.viewSize());
}

test "wheel zoom does nothing without a timeline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    try testing.expectEqual(@as(i64, 0), a.audio_view.size());
    a.audio_view.view(0, 0);
    zoomByWheel(a, -1, 0.5);
    try testing.expectEqual(@as(i64, 0), a.audio_view.viewSize());

    scrollByWheel(a, -1);
    try testing.expectEqual(@as(i64, 0), a.audio_view.view_start);
    try testing.expectEqual(@as(i64, 0), a.audio_view.view_end);
}

test "wheel scroll moves by 5% of the window" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.api;

    _ = try f.insertEvent(0, 10_000, "a");
    a.audio_view.resetView();
    a.audio_view.view(1000, 5000);

    // Wheel up scrolls forward.
    scrollByWheel(a, -1);
    try testing.expectEqual(@as(i64, 1200), a.audio_view.view_start);
    try testing.expectEqual(@as(i64, 5200), a.audio_view.view_end);

    // Wheel down scrolls back.
    scrollByWheel(a, 1);
    try testing.expectEqual(@as(i64, 1000), a.audio_view.view_start);
}
