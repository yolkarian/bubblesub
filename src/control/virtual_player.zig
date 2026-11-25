//! The headless session's player: a silent clock standing in for mpv.
//!
//! In the GUI, mpv owns the playback state: it reports when the media is
//! ready and where the playhead is. Without it `seek`, `pause` and
//! `play-region` would stay disabled forever and every time expression based
//! on the playhead (`cf`, `nf`, `one-above`, …) would be stuck at 0. This
//! player answers the same requests without decoding anything:
//!
//! * ready as soon as the current video or audio stream is,
//! * a seek lands on the start of the frame that contains the time, like
//!   mpv's exact seek,
//! * playing advances the playhead at the playback speed on a timer and
//!   pauses at the end of the region.

const std = @import("std");
const Io = std.Io;

const c = @import("c_glib");
const api = @import("api");
const util = @import("util");
const main_loop = util.main_loop;

/// Playhead update interval while playing (25 updates a second).
const tick_ms: c_uint = 40;

pub const VirtualPlayer = struct {
    api: *api.Api,
    io: Io,
    timer: c.guint = 0,
    /// End of the region being played; `null` plays to the end.
    end_pts: ?i64 = null,
    /// Playhead in fractional milliseconds while playing.
    position: f64 = 0,
    last_tick: Io.Timestamp = .zero,

    pub fn init(self: *VirtualPlayer, a: *api.Api, io: Io) !void {
        self.* = .{ .api = a, .io = io };
        const gpa = a.gpa;
        const playback = &a.playback;
        try playback.request_seek.connect(gpa, self, onSeek);
        try playback.request_playback.connect(gpa, self, onPlay);
        try playback.pause_changed.connect(gpa, self, onPauseChanged);
        try a.video.current_stream_switched.connect(gpa, self, onVideoSwitched);
        try a.video.stream_loaded.connect(gpa, self, onVideoStream);
        try a.video.stream_errored.connect(gpa, self, onVideoStream);
        try a.video.stream_unloaded.connect(gpa, self, onVideoStream);
        try a.audio.current_stream_switched.connect(gpa, self, onAudioSwitched);
        try a.audio.stream_loaded.connect(gpa, self, onAudioStream);
        try a.audio.stream_errored.connect(gpa, self, onAudioStream);
        try a.audio.stream_unloaded.connect(gpa, self, onAudioStream);
        self.updateState();
    }

    pub fn deinit(self: *VirtualPlayer) void {
        self.stopTimer();
        const a = self.api;
        a.playback.request_seek.disconnectAll(self);
        a.playback.request_playback.disconnectAll(self);
        a.playback.pause_changed.disconnectAll(self);
        a.video.current_stream_switched.disconnectAll(self);
        a.video.stream_loaded.disconnectAll(self);
        a.video.stream_errored.disconnectAll(self);
        a.video.stream_unloaded.disconnectAll(self);
        a.audio.current_stream_switched.disconnectAll(self);
        a.audio.stream_loaded.disconnectAll(self);
        a.audio.stream_errored.disconnectAll(self);
        a.audio.stream_unloaded.disconnectAll(self);
        self.* = undefined;
    }

    // -- requests -----------------------------------------------------------

    fn onSeek(self: *VirtualPlayer, request: api.SeekRequest) void {
        const pts = self.frameStart(request.pts);
        self.position = @floatFromInt(pts);
        self.api.playback.receiveCurrentPtsChange(pts);
    }

    fn onPlay(self: *VirtualPlayer, request: api.PlayRequest) void {
        self.onSeek(.{ .pts = @max(0, request.start), .precise = true });
        self.end_pts = request.end;
        if (self.api.playback.isPaused()) {
            self.api.playback.setPaused(false);
        } else {
            self.startTimer();
        }
    }

    fn onPauseChanged(self: *VirtualPlayer, paused: bool) void {
        if (paused) {
            self.stopTimer();
            self.end_pts = null;
        } else {
            self.position = @floatFromInt(self.api.playback.currentPts());
            self.startTimer();
        }
    }

    fn startTimer(self: *VirtualPlayer) void {
        self.last_tick = Io.Timestamp.now(self.io, .awake);
        if (self.timer != 0) return;
        self.timer = main_loop.addTimeout(tick_ms, onTick, self);
    }

    fn stopTimer(self: *VirtualPlayer) void {
        if (self.timer == 0) return;
        main_loop.removeSource(self.timer);
        self.timer = 0;
    }

    fn onTick(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *VirtualPlayer = @ptrCast(@alignCast(data.?));
        const now = Io.Timestamp.now(self.io, .awake);
        const elapsed_ns: f64 = @floatFromInt(self.last_tick.durationTo(now).nanoseconds);
        self.last_tick = now;

        const playback = &self.api.playback;
        self.position += elapsed_ns / std.time.ns_per_ms * playback.playbackSpeed();
        const limit = self.end_pts orelse playback.maxPts();
        if (self.position >= @as(f64, @floatFromInt(limit))) {
            playback.receiveCurrentPtsChange(self.frameStart(limit));
            self.timer = 0;
            self.end_pts = null;
            playback.setPaused(true);
            return main_loop.SOURCE_REMOVE;
        }
        playback.receiveCurrentPtsChange(self.frameStart(@intFromFloat(self.position)));
        return main_loop.SOURCE_CONTINUE;
    }

    /// The start of the video frame that contains `pts`, or `pts` itself
    /// without a ready video stream.
    fn frameStart(self: *VirtualPlayer, pts: i64) i64 {
        const stream = self.api.video.currentStream() catch return pts;
        if (!stream.isReady()) return pts;
        return stream.alignPtsToPrevFrame(pts) catch pts;
    }

    // -- readiness ----------------------------------------------------------

    fn onVideoSwitched(self: *VirtualPlayer, _: ?*api.VideoStream) void {
        self.updateState();
    }

    fn onVideoStream(self: *VirtualPlayer, _: *api.VideoStream) void {
        self.updateState();
    }

    fn onAudioSwitched(self: *VirtualPlayer, _: ?*api.AudioStream) void {
        self.updateState();
    }

    fn onAudioStream(self: *VirtualPlayer, _: *api.AudioStream) void {
        self.updateState();
    }

    /// `ready` when the current video or audio stream is loaded, `loading`
    /// while one is still being indexed, `not_ready` without (working) media.
    fn updateState(self: *VirtualPlayer) void {
        const a = self.api;
        var any_stream = false;
        var any_ready = false;
        if (a.video.currentStream()) |stream| {
            if (!stream.hasFailed()) any_stream = true;
            if (stream.isReady()) any_ready = true;
        } else |_| {}
        if (a.audio.currentStream()) |stream| {
            if (!stream.hasFailed()) any_stream = true;
            if (stream.isReady()) any_ready = true;
        } else |_| {}
        a.playback.setState(if (any_ready) .ready else if (any_stream) .loading else .not_ready);
        if (!any_ready) {
            self.stopTimer();
            a.playback.setPaused(true);
        }
    }
};
