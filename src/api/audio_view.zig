//! API for the spectrogram preview (port of `bubblesub/api/audio_view.py`).
//!
//! Holds the visible window of the audio timeline and the audio selection.
//! The window is clamped to `[min, max]`, where `max` is the largest of the
//! loaded video/audio duration and the end of the last subtitle.

const std = @import("std");

const util = @import("util");
const SubtitlesApi = @import("subs.zig").SubtitlesApi;
const audio = @import("audio.zig");
const video = @import("video.zig");

/// API for the spectrogram preview.
pub const AudioViewApi = struct {
    subs: *SubtitlesApi,
    audio: *audio.AudioApi,
    video: *video.VideoApi,

    /// Minimum PTS (always 0).
    min: i64 = 0,
    /// Maximum PTS: the end of the timeline.
    max: i64 = 0,
    view_start: i64 = 0,
    view_end: i64 = 0,
    selection_start: i64 = 0,
    selection_end: i64 = 0,

    view_changed: util.Signal(void) = .{},
    selection_changed: util.Signal(void) = .{},

    /// Whether the `events.changed` listener is connected.
    watching_events: bool = false,

    pub fn init(
        self: *AudioViewApi,
        subs_api: *SubtitlesApi,
        audio_api: *audio.AudioApi,
        video_api: *video.VideoApi,
    ) !void {
        self.* = .{ .subs = subs_api, .audio = audio_api, .video = video_api };

        try audio_api.stream_loaded.connect(
            audio_api.gpa,
            self,
            AudioViewApi.onAudioStateChange,
        );
        try video_api.stream_loaded.connect(
            video_api.gpa,
            self,
            AudioViewApi.onVideoStateChange,
        );
        try subs_api.loaded.connect(subs_api.gpa, self, AudioViewApi.onSubsLoad);

        self.resetView();
    }

    pub fn deinit(self: *AudioViewApi) void {
        self.subs.loaded.disconnect(self, AudioViewApi.onSubsLoad);
        self.video.stream_loaded.disconnect(self, AudioViewApi.onVideoStateChange);
        self.audio.stream_loaded.disconnect(self, AudioViewApi.onAudioStateChange);
        self.detachEvents();
        self.view_changed.deinit(self.subs.gpa);
        self.selection_changed.deinit(self.subs.gpa);
        self.* = undefined;
    }

    // -- derived sizes ------------------------------------------------------

    /// How many PTS frames the audio has (`size`).
    pub fn size(self: *const AudioViewApi) i64 {
        return self.max - self.min;
    }

    /// Size of the visible window (`view_size`).
    pub fn viewSize(self: *const AudioViewApi) i64 {
        return self.view_end - self.view_start;
    }

    /// Size of the audio selection (`selection_size`).
    pub fn selectionSize(self: *const AudioViewApi) i64 {
        return self.selection_end - self.selection_start;
    }

    /// Clears the audio selection (`unselect`).
    pub fn unselect(self: *AudioViewApi) void {
        self.selection_start = 0;
        self.selection_end = 0;
        self.selection_changed.emit({});
    }

    /// Sets the audio selection, ordering and clipping the ends (`select`).
    pub fn select(self: *AudioViewApi, start_pts: i64, end_pts: i64) void {
        const ordered = if (start_pts > end_pts) .{ end_pts, start_pts } else .{ start_pts, end_pts };
        self.selection_start = self.clip(ordered[0]);
        self.selection_end = self.clip(ordered[1]);
        self.selection_changed.emit({});
    }

    /// Sets the visible window, ordering and clipping the ends (`view`).
    pub fn view(self: *AudioViewApi, start_pts: i64, end_pts: i64) void {
        const ordered = if (start_pts > end_pts) .{ end_pts, start_pts } else .{ start_pts, end_pts };
        self.view_start = self.clip(ordered[0]);
        self.view_end = self.clip(ordered[1]);
        self.view_changed.emit({});
    }

    /// Zooms the visible window.
    ///
    /// `factor` is the fraction of the timeline to keep visible
    /// (clamped to 0.001…1, where 1 shows everything and 0.5 shows half) and
    /// `origin` is the position of the zoom within the window, 0…1
    /// (`zoom_view`).
    pub fn zoomView(self: *AudioViewApi, factor: f64, origin: f64) void {
        const clamped_factor = @max(0.001, @min(1.0, factor));

        // The origin and the old window size are measured before the window
        // changes; the new one after (`zoom_view` in Python).
        const old_origin: f64 = @floatFromInt(self.view_start - self.min);
        const old_view_size: f64 = @as(f64, @floatFromInt(self.viewSize())) * origin;

        self.view_start = self.min;
        self.view_end = self.clip(floatToInt(@as(f64, @floatFromInt(self.min)) + @as(f64, @floatFromInt(self.size())) * clamped_factor));

        const new_view_size: f64 = @as(f64, @floatFromInt(self.viewSize())) * origin;
        const distance: i64 = floatToInt(old_origin - new_view_size + old_view_size);
        self.moveView(distance); // emits view_changed
    }

    /// Moves the visible window by `distance` PTS, clamping it into the
    /// timeline (`move_view`).
    pub fn moveView(self: *AudioViewApi, distance: i64) void {
        const view_size = self.viewSize();
        if (self.view_start + distance < self.min) {
            self.view(self.min, self.min + view_size);
        } else if (self.view_end + distance > self.max) {
            self.view(self.max - view_size, self.max);
        } else {
            self.view(self.view_start + distance, self.view_end + distance);
        }
    }

    /// Shows the whole spectrogram (`reset_view`).
    pub fn resetView(self: *AudioViewApi) void {
        self.min = 0;
        self.max = 0;
        self.extendView();
        self.zoomView(1, 0.5); // emits view_changed
    }

    /// Recomputes `max` from the timeline sources (`_extend_view`).
    fn extendView(self: *AudioViewApi) void {
        var result: i64 = self.max;

        for (self.subs.events().slice()) |event| {
            result = @max(result, event.start);
            result = @max(result, event.end);
        }

        if (self.video.currentStream()) |stream| {
            if (stream.maxPts()) |pts| {
                result = @max(result, pts);
            } else |_| {}
        } else |_| {}

        if (self.audio.currentStream()) |stream| {
            if (stream.maxTime()) |time| {
                result = @max(result, time);
            } else |_| {}
        } else |_| {}

        self.min = 0;
        self.max = result;
    }

    fn onAudioStateChange(self: *AudioViewApi, stream: *audio.AudioStream) void {
        const current = self.audio.currentStream() catch return;
        if (stream == current) {
            self.extendView();
            self.resetView();
        }
    }

    fn onVideoStateChange(self: *AudioViewApi, stream: *video.VideoStream) void {
        // `_on_video_state_change` in the Python original compares the video
        // stream it was handed with `self._audio_api.current_stream` — a type
        // error that makes the branch unreachable (and a video stream can never
        // equal an audio stream). The lookup is kept so the ResourceUnavailable
        // guard behaves the same, but nothing else happens: the video signal
        // does not touch the view, exactly like the original.
        _ = self.audio.currentStream() catch return;
        _ = stream;
    }

    fn onSubsLoad(self: *AudioViewApi) void {
        self.resetView();
        if (!self.watching_events) {
            self.subs.events().changed.connect(self.subs.gpa, self, AudioViewApi.onEventsChanged) catch return;
            self.watching_events = true;
        }
    }

    fn detachEvents(self: *AudioViewApi) void {
        if (!self.watching_events) return;
        self.watching_events = false;
        self.subs.events().changed.disconnect(self, AudioViewApi.onEventsChanged);
    }

    fn onEventsChanged(self: *AudioViewApi) void {
        self.extendView();
    }

    fn clip(self: *const AudioViewApi, value: i64) i64 {
        return @max(@min(self.max, value), self.min);
    }
};

/// Python's `int(float)`: truncation toward zero.
fn floatToInt(value: f64) i64 {
    if (std.math.isNan(value)) return 0;
    if (value >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) return std.math.maxInt(i64);
    if (value <= @as(f64, @floatFromInt(std.math.minInt(i64)))) return std.math.minInt(i64);
    return @intFromFloat(@trunc(value));
}

const testing = std.testing;
const cfg_mod = @import("cfg");
const ThreadingApi = @import("threading.zig").ThreadingApi;
const LogApi = @import("log.zig").LogApi;
const ass = @import("fmt").ass;

const Fixture = struct {
    config: cfg_mod.Config,
    queue: util.QueueDispatcher,
    log: LogApi,
    threading: ThreadingApi,
    subs: SubtitlesApi,
    video: video.VideoApi,
    audio: audio.AudioApi,
    view: AudioViewApi,

    fn init(self: *Fixture) !void {
        self.config = try cfg_mod.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        self.log.init(testing.allocator, testing.io, &self.config, self.queue.dispatcher());
        errdefer self.log.deinit();
        self.threading.init(testing.allocator, testing.io, &self.log, self.queue.dispatcher());
        errdefer self.threading.deinit();
        try self.subs.init(testing.allocator, testing.io, &self.config);
        errdefer self.subs.deinit();
        self.video.init(testing.allocator, .{
            .io = testing.io,
            .log = &self.log,
            .threading = &self.threading,
            .subs = &self.subs,
            .cache_dir = null,
        });
        errdefer self.video.deinit();
        self.audio.init(testing.allocator, .{
            .io = testing.io,
            .log = &self.log,
            .threading = &self.threading,
            .cache_dir = null,
        });
        errdefer self.audio.deinit();
        try self.view.init(&self.subs, &self.audio, &self.video);
    }

    fn deinit(self: *Fixture) void {
        self.view.deinit();
        self.audio.deinit();
        self.video.deinit();
        self.subs.deinit();
        self.threading.deinit();
        self.log.deinit();
        self.queue.deinit();
        self.config.deinit();
    }
};

test "reset view shows the whole timeline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const view = &f.view;

    try testing.expectEqual(@as(i64, 0), view.min);
    try testing.expectEqual(@as(i64, 0), view.max);
    try testing.expectEqual(@as(i64, 0), view.size());
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 0), view.view_end);
    try testing.expectEqual(@as(i64, 0), view.viewSize());
}

test "the view extends to the last subtitle and clips changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const view = &f.view;
    const subs = &f.subs;

    // `reset_view` is only re-run on load / stream switches, and its
    // `_extend_view` listener is attached by the same signal.
    try subs.unload();
    try subs.events().append(try ass.Event.create(testing.allocator, .{ .start = 1000, .end = 5000 }));
    try subs.events().append(try ass.Event.create(testing.allocator, .{ .start = 2000, .end = 8000 }));

    // `events.changed` extended the timeline to the last event end.
    try testing.expectEqual(@as(i64, 8000), view.max);
    // The shown window is a zoomed window inside the timeline, not the whole
    // timeline, but clipping refers to `[min, max]`.
    view.view(2000, 4000);
    try testing.expectEqual(@as(i64, 2000), view.view_start);
    try testing.expectEqual(@as(i64, 4000), view.view_end);
    try testing.expectEqual(@as(i64, 2000), view.viewSize());

    // Out-of-range values are clipped.
    view.view(-500, 100000);
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 8000), view.view_end);

    // Reversed ends are swapped.
    view.view(6000, 2000);
    try testing.expectEqual(@as(i64, 2000), view.view_start);
    try testing.expectEqual(@as(i64, 6000), view.view_end);

    // Selection follows the same rules.
    view.select(7000, 3000);
    try testing.expectEqual(@as(i64, 3000), view.selection_start);
    try testing.expectEqual(@as(i64, 7000), view.selection_end);
    try testing.expectEqual(@as(i64, 4000), view.selectionSize());
    view.select(-10, 999999);
    try testing.expectEqual(@as(i64, 0), view.selection_start);
    try testing.expectEqual(@as(i64, 8000), view.selection_end);

    view.unselect();
    try testing.expectEqual(@as(i64, 0), view.selectionSize());
}

test "zoom and move keep the window inside the timeline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const view = &f.view;
    const subs = &f.subs;

    try subs.unload();
    try subs.events().append(try ass.Event.create(testing.allocator, .{ .start = 0, .end = 10000 }));
    try testing.expectEqual(@as(i64, 10000), view.max);

    var view_changes: usize = 0;
    const Counter = struct {
        fn onChange(counter: *usize) void {
            counter.* += 1;
        }
    };
    try view.view_changed.connect(testing.allocator, &view_changes, Counter.onChange);

    // Zooming to half the timeline with the origin in the middle.
    view.zoomView(0.5, 0.5);
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 5000), view.view_end);
    try testing.expect(view_changes >= 1);

    // A factor above 1 is clamped to the whole timeline.
    view.zoomView(4, 0.5);
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 10000), view.view_end);

    // A factor below 0.001 is clamped.
    view.zoomView(0, 0.5);
    try testing.expect(view.viewSize() >= 1);

    // Moving past the start clamps to the start...
    view.view(2000, 4000);
    view.moveView(-5000);
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 2000), view.view_end);

    // ...and past the end clamps to the end.
    view.moveView(50000);
    try testing.expectEqual(@as(i64, 8000), view.view_start);
    try testing.expectEqual(@as(i64, 10000), view.view_end);

    // A move that fits is applied verbatim.
    view.view(2000, 4000);
    view.moveView(1000);
    try testing.expectEqual(@as(i64, 3000), view.view_start);
    try testing.expectEqual(@as(i64, 5000), view.view_end);
}

test "loading subtitles resets the view and starts watching the events" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const view = &f.view;
    const subs = &f.subs;

    // `_on_subs_load` is what subscribes to `events.changed`, so nothing
    // extends the timeline before the first load.
    try subs.events().append(try ass.Event.create(testing.allocator, .{ .start = 0, .end = 1000 }));
    try testing.expectEqual(@as(i64, 0), view.max);

    try subs.unload();
    try testing.expectEqual(@as(i64, 0), view.max);
    try testing.expectEqual(@as(i64, 0), view.viewSize());
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 0), view.view_end);

    // From now on the view follows the events.
    try subs.events().append(try ass.Event.create(testing.allocator, .{ .start = 100, .end = 1000 }));
    try testing.expectEqual(@as(i64, 1000), view.max);

    // Loading again resets the window to an empty timeline.
    try subs.unload();
    try testing.expectEqual(@as(i64, 0), view.max);
    try testing.expectEqual(@as(i64, 0), view.viewSize());
}
