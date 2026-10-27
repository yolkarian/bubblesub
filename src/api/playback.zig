//! Playback API (port of `bubblesub/api/playback.py`).
//!
//! Exposes the media player state (frontend readiness, playback speed, volume,
//! mute, pause, current position) and the hooks the GUI player connects to:
//! `request_seek` / `request_playback` go to the player, while
//! `receiveCurrentPtsChange` comes back from it.

const std = @import("std");

const util = @import("util");
const LogApi = @import("log.zig").LogApi;
const SubtitlesApi = @import("subs.zig").SubtitlesApi;
const audio = @import("audio.zig");
const video = @import("video.zig");

/// State of the media player (`PlaybackFrontendState`).
pub const State = enum {
    not_ready,
    loading,
    ready,

    /// `str(value)` of the Python enum: `PlaybackFrontendState.READY`.
    pub fn name(self: State) []const u8 {
        return switch (self) {
            .not_ready => "not_ready",
            .loading => "loading",
            .ready => "ready",
        };
    }
};

/// Bounds and defaults of the player properties.
pub const MIN_PLAYBACK_SPEED: f64 = 0.1;
pub const MAX_PLAYBACK_SPEED: f64 = 10.0;
pub const MIN_VOLUME: f64 = 0.0;
pub const MAX_VOLUME: f64 = 200.0;
pub const DEFAULT_PLAYBACK_SPEED: f64 = 1.0;
pub const DEFAULT_VOLUME: f64 = 100.0;

/// Request emitted through `request_seek`.
pub const SeekRequest = struct { pts: i64, precise: bool };

/// Request emitted through `request_playback`; `end` is `null` when the whole
/// stream should play (Python's `Optional[int]`).
pub const PlayRequest = struct { start: i64, end: ?i64 };

/// The playback API.
pub const PlaybackApi = struct {
    log: *LogApi,
    subs: *SubtitlesApi,
    video: *video.VideoApi,
    audio: *audio.AudioApi,

    state: State = .not_ready,
    playback_speed: f64 = DEFAULT_PLAYBACK_SPEED,
    volume: f64 = DEFAULT_VOLUME,
    is_muted: bool = false,
    is_paused: bool = true,
    current_pts: i64 = 0,

    state_changed: util.Signal(State) = .{},
    current_pts_changed: util.Signal(void) = .{},
    volume_changed: util.Signal(void) = .{},
    pause_changed: util.Signal(bool) = .{},
    mute_changed: util.Signal(void) = .{},
    playback_speed_changed: util.Signal(void) = .{},

    // Hooks for the UI renderer.
    request_seek: util.Signal(SeekRequest) = .{},
    request_playback: util.Signal(PlayRequest) = .{},

    pub fn init(
        self: *PlaybackApi,
        log: *LogApi,
        subs: *SubtitlesApi,
        video_api: *video.VideoApi,
        audio_api: *audio.AudioApi,
    ) void {
        self.* = .{ .log = log, .subs = subs, .video = video_api, .audio = audio_api };
    }

    pub fn deinit(self: *PlaybackApi) void {
        self.state_changed.deinit(self.log.gpa);
        self.current_pts_changed.deinit(self.log.gpa);
        self.volume_changed.deinit(self.log.gpa);
        self.pause_changed.deinit(self.log.gpa);
        self.mute_changed.deinit(self.log.gpa);
        self.playback_speed_changed.deinit(self.log.gpa);
        self.request_seek.deinit(self.log.gpa);
        self.request_playback.deinit(self.log.gpa);
        self.* = undefined;
    }

    // -- commands -----------------------------------------------------------

    /// Seeks to `pts` (clamped to zero) unless the player is already there.
    pub fn seek(self: *PlaybackApi, pts: i64, precise: bool) void {
        const target = @max(0, pts);
        if (target != self.current_pts) {
            self.request_seek.emit(.{ .pts = target, .precise = precise });
        }
    }

    /// Asks the player to play `start`..`end` (`end == null` = to the end).
    pub fn play(self: *PlaybackApi, start: i64, end: ?i64) void {
        self.request_playback.emit(.{ .start = start, .end = end });
    }

    // -- properties ---------------------------------------------------------

    /// Changes the frontend state, logging and emitting on actual changes.
    pub fn setState(self: *PlaybackApi, value: State) void {
        if (value == self.state) return;
        self.state = value;
        self.log.debug("playback: changed state to {s}", .{value.name()});
        self.state_changed.emit(self.state);
    }

    pub fn setPlaybackSpeed(self: *PlaybackApi, value: f64) void {
        const clamped = clamp(value, MIN_PLAYBACK_SPEED, MAX_PLAYBACK_SPEED);
        if (clamped == self.playback_speed) return;
        self.playback_speed = clamped;
        self.playback_speed_changed.emit({});
    }

    pub fn setVolume(self: *PlaybackApi, value: f64) void {
        const clamped = clamp(value, MIN_VOLUME, MAX_VOLUME);
        if (clamped == self.volume) return;
        self.volume = clamped;
        self.volume_changed.emit({});
    }

    pub fn setMuted(self: *PlaybackApi, value: bool) void {
        if (value == self.is_muted) return;
        self.is_muted = value;
        self.mute_changed.emit({});
    }

    pub fn setPaused(self: *PlaybackApi, value: bool) void {
        if (value == self.is_paused) return;
        self.is_paused = value;
        self.pause_changed.emit(value);
    }

    pub fn isPaused(self: *const PlaybackApi) bool {
        return self.is_paused;
    }

    pub fn isMuted(self: *const PlaybackApi) bool {
        return self.is_muted;
    }

    pub fn isReady(self: *const PlaybackApi) bool {
        return self.state == .ready;
    }

    pub fn getState(self: *const PlaybackApi) State {
        return self.state;
    }

    pub fn currentPts(self: *const PlaybackApi) i64 {
        return self.current_pts;
    }

    pub fn getVolume(self: *const PlaybackApi) f64 {
        return self.volume;
    }

    pub fn playbackSpeed(self: *const PlaybackApi) f64 {
        return self.playback_speed;
    }

    /// The larger of the video and the audio duration (`max_pts`), 0 when
    /// neither is available.
    pub fn maxPts(self: *PlaybackApi) i64 {
        var result: i64 = 0;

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

        return result;
    }

    // -- player feedback ----------------------------------------------------

    /// Called by the player when the position changed (`DirectConnection` in
    /// Python: the update is applied immediately).
    pub fn receiveCurrentPtsChange(self: *PlaybackApi, new_pts: i64) void {
        if (new_pts == self.current_pts) return;
        self.current_pts = new_pts;
        self.current_pts_changed.emit({});
    }
};

/// Python's `min(max(value, lower), upper)`, including its treatment of NaN
/// (which is returned unchanged).
fn clamp(value: f64, lower: f64, upper: f64) f64 {
    var result = if (lower > value) lower else value;
    if (upper < result) result = upper;
    return result;
}

const testing = std.testing;
const cfg_mod = @import("cfg");
const ThreadingApi = @import("threading.zig").ThreadingApi;

/// A `PlaybackApi` together with the sub-APIs it needs.
const Fixture = struct {
    config: cfg_mod.Config,
    queue: util.QueueDispatcher,
    log: LogApi,
    threading: ThreadingApi,
    subs: SubtitlesApi,
    video: video.VideoApi,
    audio: audio.AudioApi,
    playback: PlaybackApi,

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

        self.playback.init(&self.log, &self.subs, &self.video, &self.audio);
    }

    fn deinit(self: *Fixture) void {
        self.playback.deinit();
        self.audio.deinit();
        self.video.deinit();
        self.subs.deinit();
        self.threading.deinit();
        self.log.deinit();
        self.queue.deinit();
        self.config.deinit();
    }
};

test "properties clamp and emit only on change" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const playback = &f.playback;

    try testing.expectEqual(State.not_ready, playback.getState());
    try testing.expect(playback.isPaused());
    try testing.expect(!playback.isMuted());
    try testing.expectEqual(DEFAULT_VOLUME, playback.getVolume());
    try testing.expectEqual(DEFAULT_PLAYBACK_SPEED, playback.playbackSpeed());
    try testing.expectEqual(@as(i64, 0), playback.maxPts());

    var volume_changes: usize = 0;
    var speed_changes: usize = 0;
    var pause_changes: usize = 0;
    var mute_changes: usize = 0;
    var state_changes: usize = 0;
    const Counter = struct {
        fn onVoid(counter: *usize) void {
            counter.* += 1;
        }
        fn onBool(counter: *usize, value: bool) void {
            _ = value;
            counter.* += 1;
        }
        fn onState(counter: *usize, value: State) void {
            _ = value;
            counter.* += 1;
        }
    };
    try playback.volume_changed.connect(testing.allocator, &volume_changes, Counter.onVoid);
    try playback.playback_speed_changed.connect(testing.allocator, &speed_changes, Counter.onVoid);
    try playback.pause_changed.connect(testing.allocator, &pause_changes, Counter.onBool);
    try playback.mute_changed.connect(testing.allocator, &mute_changes, Counter.onVoid);
    try playback.state_changed.connect(testing.allocator, &state_changes, Counter.onState);

    playback.setVolume(150);
    playback.setVolume(150);
    playback.setVolume(1000); // clamped to 200
    playback.setVolume(-5); // clamped to 0
    try testing.expectEqual(@as(f64, 0), playback.getVolume());
    try testing.expectEqual(@as(usize, 3), volume_changes);

    playback.setPlaybackSpeed(2.5);
    playback.setPlaybackSpeed(0.0); // clamped to 0.1
    playback.setPlaybackSpeed(100.0); // clamped to 10
    try testing.expectEqual(@as(f64, 10), playback.playbackSpeed());
    try testing.expectEqual(@as(usize, 3), speed_changes);

    playback.setPaused(false);
    playback.setPaused(false);
    try testing.expect(!playback.isPaused());
    try testing.expectEqual(@as(usize, 1), pause_changes);

    playback.setMuted(true);
    playback.setMuted(true);
    try testing.expect(playback.isMuted());
    try testing.expectEqual(@as(usize, 1), mute_changes);

    playback.setState(.loading);
    playback.setState(.loading);
    playback.setState(.ready);
    try testing.expect(playback.isReady());
    try testing.expectEqual(@as(usize, 2), state_changes);
}

test "seek emits only for a new position and clamps to zero" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const playback = &f.playback;

    var requests: std.ArrayList(SeekRequest) = .empty;
    defer requests.deinit(testing.allocator);
    const Recorder = struct {
        fn onSeek(list: *std.ArrayList(SeekRequest), request: SeekRequest) void {
            list.append(testing.allocator, request) catch {};
        }
    };
    try playback.request_seek.connect(testing.allocator, &requests, Recorder.onSeek);

    // Seeking to where we already are is a no-op.
    playback.seek(0, true);
    try testing.expectEqual(@as(usize, 0), requests.items.len);

    playback.seek(-100, false);
    try testing.expectEqual(@as(usize, 0), requests.items.len);

    playback.seek(500, false);
    try testing.expectEqual(@as(usize, 1), requests.items.len);
    try testing.expectEqual(@as(i64, 500), requests.items[0].pts);
    try testing.expect(!requests.items[0].precise);

    playback.seek(700, true);
    try testing.expectEqual(@as(usize, 2), requests.items.len);
    try testing.expect(requests.items[1].precise);
}

test "play emits the requested range" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const playback = &f.playback;

    var requests: std.ArrayList(PlayRequest) = .empty;
    defer requests.deinit(testing.allocator);
    const Recorder = struct {
        fn onPlay(list: *std.ArrayList(PlayRequest), request: PlayRequest) void {
            list.append(testing.allocator, request) catch {};
        }
    };
    try playback.request_playback.connect(testing.allocator, &requests, Recorder.onPlay);

    playback.play(100, 200);
    playback.play(300, null);
    try testing.expectEqual(@as(usize, 2), requests.items.len);
    try testing.expectEqual(@as(i64, 100), requests.items[0].start);
    try testing.expectEqual(@as(?i64, 200), requests.items[0].end);
    try testing.expectEqual(@as(i64, 300), requests.items[1].start);
    try testing.expectEqual(@as(?i64, null), requests.items[1].end);
}

test "position updates come from the player and emit on change" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const playback = &f.playback;

    var changes: usize = 0;
    const Counter = struct {
        fn onChange(counter: *usize) void {
            counter.* += 1;
        }
    };
    try playback.current_pts_changed.connect(testing.allocator, &changes, Counter.onChange);

    playback.receiveCurrentPtsChange(0);
    try testing.expectEqual(@as(usize, 0), changes);

    playback.receiveCurrentPtsChange(1200);
    playback.receiveCurrentPtsChange(1200);
    try testing.expectEqual(@as(usize, 1), changes);
    try testing.expectEqual(@as(i64, 1200), playback.currentPts());

    // Seeking away from the current position is requested.
    var seeks: usize = 0;
    const SeekCounter = struct {
        fn onSeek(counter: *usize, request: SeekRequest) void {
            _ = request;
            counter.* += 1;
        }
    };
    try playback.request_seek.connect(testing.allocator, &seeks, SeekCounter.onSeek);
    playback.seek(1200, true);
    try testing.expectEqual(@as(usize, 0), seeks);
    playback.seek(50, true);
    try testing.expectEqual(@as(usize, 1), seeks);
}
