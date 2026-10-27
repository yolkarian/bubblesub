//! API for the video viewport (port of `bubblesub/api/video_view.py`).
//!
//! Holds the preview zoom (`0` = the whole frame scaled to fit) and the pan
//! offsets (fractions of the frame size). Both reset when subtitles are loaded.

const std = @import("std");

const util = @import("util");
const SubtitlesApi = @import("subs.zig").SubtitlesApi;

/// Horizontal and vertical pan.
pub const Pan = struct {
    x: f64 = 0,
    y: f64 = 0,

    pub fn eql(a: Pan, b: Pan) bool {
        return a.x == b.x and a.y == b.y;
    }
};

/// API for the video preview.
pub const VideoViewApi = struct {
    subs: *SubtitlesApi,

    zoom: f64 = 0,
    pan: Pan = .{},

    zoom_changed: util.Signal(void) = .{},
    pan_changed: util.Signal(void) = .{},

    pub fn init(self: *VideoViewApi, subs_api: *SubtitlesApi) !void {
        self.* = .{ .subs = subs_api };
        try subs_api.loaded.connect(subs_api.gpa, self, VideoViewApi.resetViewSignal);
        self.resetView();
    }

    pub fn deinit(self: *VideoViewApi) void {
        self.subs.loaded.disconnect(self, VideoViewApi.resetViewSignal);
        self.zoom_changed.deinit(self.subs.gpa);
        self.pan_changed.deinit(self.subs.gpa);
        self.* = undefined;
    }

    /// Sets the zoom factor (`Fraction` in Python, `f64` here).
    pub fn setZoom(self: *VideoViewApi, value: f64) void {
        if (value == self.zoom) return;
        self.zoom = value;
        self.zoom_changed.emit({});
    }

    /// Sets both pan offsets.
    pub fn setPan(self: *VideoViewApi, value: Pan) void {
        if (value.eql(self.pan)) return;
        self.pan = value;
        self.pan_changed.emit({});
    }

    pub fn panX(self: *const VideoViewApi) f64 {
        return self.pan.x;
    }

    pub fn panY(self: *const VideoViewApi) f64 {
        return self.pan.y;
    }

    pub fn setPanX(self: *VideoViewApi, value: f64) void {
        self.setPan(.{ .x = value, .y = self.pan.y });
    }

    pub fn setPanY(self: *VideoViewApi, value: f64) void {
        self.setPan(.{ .x = self.pan.x, .y = value });
    }

    /// Restores the defaults: zoom 0, no pan (`reset_view`).
    pub fn resetView(self: *VideoViewApi) void {
        self.setZoom(0);
        self.setPan(.{});
    }

    /// `Signal(void)` adapter for `reset_view`.
    fn resetViewSignal(self: *VideoViewApi) void {
        self.resetView();
    }
};

const testing = std.testing;
const cfg_mod = @import("cfg");

test "zoom and pan emit on change and reset on load" {
    var config = try cfg_mod.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    var view: VideoViewApi = undefined;
    try view.init(&subs);
    defer view.deinit();

    var zoom_changes: usize = 0;
    var pan_changes: usize = 0;
    const Counter = struct {
        fn onChange(counter: *usize) void {
            counter.* += 1;
        }
    };
    try view.zoom_changed.connect(testing.allocator, &zoom_changes, Counter.onChange);
    try view.pan_changed.connect(testing.allocator, &pan_changes, Counter.onChange);

    try testing.expectEqual(@as(f64, 0), view.zoom);
    try testing.expectEqual(@as(f64, 0), view.panX());
    try testing.expectEqual(@as(f64, 0), view.panY());

    view.setZoom(2.5);
    view.setZoom(2.5);
    try testing.expectEqual(@as(f64, 2.5), view.zoom);
    try testing.expectEqual(@as(usize, 1), zoom_changes);

    view.setPan(.{ .x = 0.5, .y = -0.25 });
    view.setPan(.{ .x = 0.5, .y = -0.25 });
    try testing.expectEqual(@as(usize, 1), pan_changes);
    try testing.expectEqual(@as(f64, 0.5), view.panX());
    try testing.expectEqual(@as(f64, -0.25), view.panY());

    view.setPanX(0.75);
    try testing.expectEqual(@as(usize, 2), pan_changes);
    try testing.expectEqual(@as(f64, 0.75), view.panX());
    try testing.expectEqual(@as(f64, -0.25), view.panY());

    view.setPanY(0.1);
    try testing.expectEqual(@as(usize, 3), pan_changes);

    // Loading a file resets both.
    try subs.unload();
    try testing.expectEqual(@as(f64, 0), view.zoom);
    try testing.expectEqual(@as(f64, 0), view.panX());
    try testing.expectEqual(@as(f64, 0), view.panY());
    try testing.expectEqual(@as(usize, 2), zoom_changes);
    try testing.expectEqual(@as(usize, 4), pan_changes);
}
