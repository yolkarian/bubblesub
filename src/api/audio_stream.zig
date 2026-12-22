//! Audio stream (port of `bubblesub/api/audio_stream.py`).
//!
//! An `AudioStream` indexes its file in the background (all tracks, so the
//! index also serves a `VideoStream` of the same file), opens an
//! `ffms2.AudioSource` on the first indexed audio track and only then exposes
//! its properties. Until that happens every property raises
//! `error.AudioStreamUnavailable` (Python's `AudioStreamUnavailable`), which is
//! a `ResourceUnavailable` — callers treat it as "not ready yet".
//!
//! The source is created on a worker thread (`ThreadingApi.schedule`); the
//! result is applied and announced on the main thread. Streams are reference
//! counted so an in-flight load can never outlive the object: the manager
//! holds one reference and the scheduled callback holds another until it ran.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const fmt = @import("fmt");
const media = @import("media");
const util = @import("util");

const base_streams = @import("base_streams.zig");
const LogApi = @import("log.zig").LogApi;
const ThreadingApi = @import("threading.zig").ThreadingApi;

/// Python's `AudioStreamUnavailable` (`StreamUnavailable`).
pub const AudioStreamUnavailable = error{AudioStreamUnavailable};

/// Message Python's exception carries.
pub const unavailable_message = "audio stream is not available right now";

/// `ValueError("negative number of frames")` from `save_wav`.
pub const NegativeFrameCount = error{NegativeFrameCount};

/// Errors of the decoding entry points.
pub const DecodeError = AudioStreamUnavailable || media.ffms.Error || Allocator.Error;

/// Errors of `saveWav`/`writeWav`.
pub const SaveError = DecodeError || NegativeFrameCount || fmt.wav.WriteError || Io.Writer.Error;

/// Sample metadata of a loaded source (`AudioStream._got_source`).
pub const Properties = struct {
    min_time: i64,
    max_time: i64,
    channel_count: u32,
    /// FFmpeg's channel mask (`AV_CH_*` bits); 0 when unknown.
    channel_layout: u64,
    bits_per_sample: u32,
    sample_count: i64,
    sample_rate: u32,
    sample_format: media.SampleFormat,
};

/// `AV_CH_FRONT_CENTER` and `AV_CH_LOW_FREQUENCY`.
const front_center: u64 = 0x4;
const low_frequency: u64 = 0x8;

/// The stream's audio source plus the properties read from it.
pub const Source = struct {
    source: media.AudioSource,
    properties: Properties,
};

pub const AudioStream = struct {
    /// Dependencies handed to every stream by `AudioApi`.
    pub const Context = struct {
        io: Io,
        log: *LogApi,
        threading: *ThreadingApi,
        cache_dir: ?[]const u8,
    };

    const Self = @This();

    gpa: Allocator,
    ctx: Context,

    /// Process-unique id (`uuid.uuid4()` in Python).
    uid: u64,
    /// Source path, owned by the stream and stable for its whole lifetime.
    path: []u8,

    /// References: one for the manager, one for every in-flight load.
    refs: std.atomic.Value(u32),

    /// Guards `source`, `properties`, `delay_ms` and `message`.
    mutex: Io.Mutex = .init,
    /// Python's `_SAMPLER_LOCK`: one decode at a time across all streams.
    sampler_mutex: Io.Mutex = .init,

    source: ?*Source = null,
    /// Set once the load finished without a source (`errored` was emitted).
    failed: bool = false,
    delay_ms: i64 = 0,
    message: ?[]u8 = null,

    loaded: util.Signal(*Self) = .{},
    changed: util.Signal(*Self) = .{},
    errored: util.Signal(*Self) = .{},

    // -- lifetime ----------------------------------------------------------

    /// Allocates the stream and starts loading `path` in the background
    /// (`AudioStream.__init__`).
    pub fn create(gpa: Allocator, ctx: Context, path: []const u8) Allocator.Error!*Self {
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .ctx = ctx,
            .uid = base_streams.nextUid(),
            .path = try gpa.dupe(u8, path),
            .refs = .init(1),
        };

        self.ctx.log.info("audio: loading {s}", .{self.path});

        // The callback runs on the main thread and owns this reference.
        self.retain();
        if (!self.ctx.threading.schedule(loadWorker, .{self}, applySource, self)) {
            // The thread could not be started (`schedule` already logged it).
            // The listeners are not connected yet, so the failure is delivered
            // like a load result: through the dispatcher, after `create`
            // returned.
            self.announceLoadFailure();
        }
        return self;
    }

    pub fn retain(self: *Self) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Drops one reference; destroys the stream at zero.
    pub fn release(self: *Self) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.source) |source| {
            source.source.deinit();
            self.gpa.destroy(source);
        }
        if (self.message) |message| self.gpa.free(message);
        self.loaded.deinit(self.gpa);
        self.changed.deinit(self.gpa);
        self.errored.deinit(self.gpa);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    // -- properties --------------------------------------------------------

    pub fn isReady(self: *Self) bool {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        return self.source != null;
    }

    /// Whether the background load finished without a source (the `errored`
    /// signal fired; `isReady()` stays false forever).
    pub fn hasFailed(self: *Self) bool {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        return self.failed;
    }

    fn properties(self: *Self) AudioStreamUnavailable!Properties {
        self.mutex.lockUncancelable(self.ctx.io);
        if (self.source) |source| {
            const props = source.properties;
            self.mutex.unlock(self.ctx.io);
            return props;
        }
        self.mutex.unlock(self.ctx.io);
        self.setMessage("{s}", .{unavailable_message});
        return error.AudioStreamUnavailable;
    }

    pub fn channelCount(self: *Self) AudioStreamUnavailable!u32 {
        return (try self.properties()).channel_count;
    }

    /// The channel that carries the dialogue of a surround mix: the front
    /// centre of a layout with at least three channels (5.1, 7.1, …), `null`
    /// for mono, stereo and unknown layouts. Its index is the number of
    /// layout bits below it, FFmpeg's channel order.
    pub fn centerChannel(self: *Self) AudioStreamUnavailable!?u32 {
        const props = try self.properties();
        if (props.channel_count < 3 or props.channel_layout & front_center == 0) return null;
        const index: u32 = @intCast(@popCount(props.channel_layout & (front_center - 1)));
        return if (index < props.channel_count) index else null;
    }

    /// The LFE (subwoofer) channel index of a surround layout, if present.
    pub fn lfeChannel(self: *Self) AudioStreamUnavailable!?u32 {
        const props = try self.properties();
        if (props.channel_count < 3 or props.channel_layout & low_frequency == 0) return null;
        const index: u32 = @intCast(@popCount(props.channel_layout & (low_frequency - 1)));
        return if (index < props.channel_count) index else null;
    }

    pub fn bitsPerSample(self: *Self) AudioStreamUnavailable!u32 {
        return (try self.properties()).bits_per_sample;
    }

    pub fn sampleRate(self: *Self) AudioStreamUnavailable!u32 {
        return (try self.properties()).sample_rate;
    }

    pub fn sampleFormat(self: *Self) AudioStreamUnavailable!media.SampleFormat {
        return (try self.properties()).sample_format;
    }

    pub fn sampleCount(self: *Self) AudioStreamUnavailable!i64 {
        return (try self.properties()).sample_count;
    }

    pub fn minTime(self: *Self) AudioStreamUnavailable!i64 {
        return (try self.properties()).min_time;
    }

    /// `max_time`: end of the audio in milliseconds.
    pub fn maxTime(self: *Self) AudioStreamUnavailable!i64 {
        return (try self.properties()).max_time;
    }

    /// User-configured stream delay in milliseconds.
    pub fn delay(self: *Self) i64 {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        return self.delay_ms;
    }

    /// Sets the delay and emits `changed` (Python's `delay` setter emits
    /// unconditionally, even for an unchanged value).
    pub fn setDelay(self: *Self, value: i64) void {
        self.mutex.lockUncancelable(self.ctx.io);
        self.delay_ms = value;
        self.mutex.unlock(self.ctx.io);
        self.changed.emit(self);
    }

    /// Message of the last error this stream reported (`""` when none).
    pub fn lastMessage(self: *Self) []const u8 {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        return if (self.message) |message| message else "";
    }

    // -- decoding ----------------------------------------------------------

    /// `get_samples`: normalized samples (`[-1, 1]`, interleaved per frame)
    /// starting at raw frame `start`, without taking the delay into account.
    /// Returns the number of frames written into `out`.
    ///
    /// Like Python, the request is clamped to the end of the stream.
    pub fn getSamples(self: *Self, start: i64, count: usize, out: []f32) DecodeError!usize {
        const wanted = try self.clampRequest(start, count);
        if (wanted == 0) return 0;

        self.sampler_mutex.lockUncancelable(self.ctx.io);
        defer self.sampler_mutex.unlock(self.ctx.io);

        self.mutex.lockUncancelable(self.ctx.io);
        const source = self.source orelse {
            self.mutex.unlock(self.ctx.io);
            self.setMessage("{s}", .{unavailable_message});
            return error.AudioStreamUnavailable;
        };
        const channels = @max(1, source.properties.channel_count);
        self.mutex.unlock(self.ctx.io);

        const needed = wanted * channels;
        if (out.len < needed) {
            self.setMessage("sample buffer too small: {d} < {d}", .{ out.len, needed });
            return error.InvalidArgument;
        }
        try source.source.getSamples(start, wanted, out[0..needed]);
        return wanted;
    }

    /// Native-format samples for `count` frames from `start`, exactly as
    /// `ffms2.AudioSource.get_audio` returns them (the bytes of a numpy array
    /// of the source's dtype). Returns the number of frames written.
    pub fn getSamplesRaw(self: *Self, start: i64, count: usize, out: []u8) DecodeError!usize {
        const wanted = try self.clampRequest(start, count);
        if (wanted == 0) return 0;

        self.sampler_mutex.lockUncancelable(self.ctx.io);
        defer self.sampler_mutex.unlock(self.ctx.io);

        self.mutex.lockUncancelable(self.ctx.io);
        const source = self.source orelse {
            self.mutex.unlock(self.ctx.io);
            self.setMessage("{s}", .{unavailable_message});
            return error.AudioStreamUnavailable;
        };
        self.mutex.unlock(self.ctx.io);

        const needed = source.source.bufferSize(wanted);
        if (out.len < needed) {
            self.setMessage("sample buffer too small: {d} < {d}", .{ out.len, needed });
            return error.InvalidArgument;
        }
        try source.source.getSamplesRaw(start, wanted, out[0..needed]);
        return wanted;
    }

    /// Frames of audio between `start_pts` and `end_pts`, delay-aware.
    fn frameRange(self: *Self, start_pts: i64, end_pts: i64) SaveError!struct { start: i64, count: usize } {
        const props = try self.properties();
        const delay_ms = self.delay();
        const rate: f64 = @floatFromInt(props.sample_rate);
        const start_frame = truncToI64(@as(f64, @floatFromInt(start_pts - delay_ms)) * rate / 1000.0);
        const end_frame = truncToI64(@as(f64, @floatFromInt(end_pts - delay_ms)) * rate / 1000.0);
        const frames = end_frame - start_frame;
        if (frames < 0) {
            self.setMessage("negative number of frames", .{});
            return error.NegativeFrameCount;
        }
        const count: usize = if (frames > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(frames);
        return .{ .start = start_frame, .count = count };
    }

    /// `save_wav`: writes the samples between `start_pts` and `end_pts` (in
    /// milliseconds, user delay taken into account) to `path`.
    ///
    /// Like Python, float sources are scaled by 2^31 and truncated to `int32`
    /// "to increase compatibility with external programs"; integer sources are
    /// written in their native format.
    pub fn saveWav(self: *Self, path: []const u8, start_pts: i64, end_pts: i64) !void {
        var file = try Io.Dir.cwd().createFile(self.ctx.io, path, .{});
        defer file.close(self.ctx.io);
        var buffer: [64 * 1024]u8 = undefined;
        var writer = file.writer(self.ctx.io, &buffer);
        try self.writeWav(&writer.interface, start_pts, end_pts);
        try writer.interface.flush();
    }

    /// The WAV encoder behind `saveWav`, writing to an arbitrary sink.
    pub fn writeWav(self: *Self, w: *Io.Writer, start_pts: i64, end_pts: i64) SaveError!void {
        const range = try self.frameRange(start_pts, end_pts);
        const props = try self.properties();
        const channels: u16 = @intCast(@max(1, props.channel_count));

        if (props.sample_format.isFloat()) {
            // `samples = (samples * (1 << 31)).astype(np.int32)`
            const frames = range.count;
            const values = try self.gpa.alloc(f32, frames * channels);
            defer self.gpa.free(values);
            const written = try self.getSamples(range.start, frames, values);
            const scaled = try self.gpa.alloc(i32, written * channels);
            defer self.gpa.free(scaled);
            for (scaled, values[0 .. written * channels]) |*dst, value| {
                const scaled_value = @as(f64, value) * 2147483648.0;
                dst.* = if (scaled_value >= 2147483647.0)
                    2147483647
                else if (scaled_value <= -2147483648.0)
                    -2147483648
                else
                    @intFromFloat(@trunc(scaled_value));
            }
            try fmt.wav.write(self.gpa, w, props.sample_rate, channels, scaled);
            return;
        }

        const bytes_per_sample = props.sample_format.byteSize();
        const raw = try self.gpa.alloc(u8, range.count * channels * bytes_per_sample);
        defer self.gpa.free(raw);
        const written = try self.getSamplesRaw(range.start, range.count, raw);
        try fmt.wav.writeRaw(
            self.gpa,
            w,
            props.sample_rate,
            channels,
            nativeWavFormat(props.sample_format),
            written,
            raw,
        );
    }

    // -- internals ---------------------------------------------------------

    /// `if start_frame + count > sample_count: count = max(0, sample_count -
    /// start_frame)`.
    fn clampRequest(self: *Self, start: i64, count: usize) AudioStreamUnavailable!usize {
        const props = try self.properties();
        // Python indexed numpy arrays with the frame number, so a negative
        // start can never produce samples; ffms2 rejects it as well.
        if (start < 0) return 0;
        const wanted: i64 = if (count > std.math.maxInt(i64) - 1) std.math.maxInt(i64) else @intCast(count);
        if (@as(i128, start) + wanted > props.sample_count) {
            const available = props.sample_count - start;
            if (available <= 0) return 0;
            return if (available > @as(i64, @intCast(count))) count else @intCast(available);
        }
        return count;
    }

    fn setMessage(self: *Self, comptime format: []const u8, args: anytype) void {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        if (self.message) |message| self.gpa.free(message);
        self.message = self.gpa.print(format, args) catch null;
    }

    /// Worker thread: create the source (`_load_audio_source`). Never fails:
    /// problems are logged, exactly like the Python helper that returns
    /// `None`.
    fn loadWorker(self: *Self) ?*Source {
        const log = self.ctx.log;
        const io = self.ctx.io;
        const gpa = self.gpa;
        log.info("audio {d} started loading ({s})", .{ self.uid, self.path });

        if (!fileExists(io, self.path)) {
            log.err("error loading audio {d} (file {s} not found)", .{ self.uid, self.path });
            return null;
        }

        base_streams.lockIndexing(io);
        defer base_streams.unlockIndexing(io);

        var diag: media.ffms.Diagnostic = .{};
        var index = media.Index.loadOrCreate(gpa, io, self.path, self.ctx.cache_dir) catch |err| {
            log.err("error loading audio {d} ({s})", .{ self.uid, describe(err, &diag, "audio") });
            return null;
        };
        defer index.deinit();

        var audio_source = media.AudioSource.open(gpa, io, self.path, &index, .{ .diag = &diag }) catch |err| {
            log.err("error loading audio {d} ({s})", .{ self.uid, describe(err, &diag, "audio") });
            return null;
        };
        errdefer audio_source.deinit();

        const source = gpa.create(Source) catch {
            log.err("error loading audio {d} (out of memory)", .{self.uid});
            return null;
        };
        source.* = .{
            .source = audio_source,
            .properties = .{
                .min_time = audio_source.minTime(),
                .max_time = audio_source.maxTime(),
                .channel_count = audio_source.channel_count,
                .channel_layout = audio_source.channel_layout,
                .bits_per_sample = audio_source.bits_per_sample,
                .sample_count = audio_source.sample_count,
                .sample_rate = audio_source.sample_rate,
                .sample_format = audio_source.sample_format,
            },
        };

        log.info("audio {d} finished loading", .{self.uid});
        return source;
    }

    /// Posts `applySource(null)` to the main thread, for the rare case where
    /// the background thread could not even be started.
    fn announceLoadFailure(self: *Self) void {
        const Job = struct {
            stream: *AudioStream,

            fn run(raw: *anyopaque) void {
                const job: *@This() = @ptrCast(@alignCast(raw));
                const stream = job.stream;
                stream.gpa.destroy(job);
                AudioStream.applySource(stream, null);
            }
        };
        const job = self.gpa.create(Job) catch {
            self.release();
            return;
        };
        job.* = .{ .stream = self };
        self.ctx.threading.dispatcher.post(.{ .ctx = job, .run = Job.run });
    }

    /// Main thread: `_got_source`. Announces the failure or publishes the
    /// properties, then drops the reference taken for the load.
    fn applySource(self: *Self, source: ?*Source) void {
        defer self.release();
        self.mutex.lockUncancelable(self.ctx.io);
        self.source = source;
        self.failed = source == null;
        self.mutex.unlock(self.ctx.io);

        if (source == null) {
            self.errored.emit(self);
            return;
        }
        self.loaded.emit(self);
    }
};

/// Truncate toward zero like Python's `int(float)`.
fn truncToI64(value: f64) i64 {
    if (!(value > -9.2e18)) return -9_223_372_036_854_775_808;
    if (!(value < 9.2e18)) return 9_223_372_036_854_775_807;
    return @intFromFloat(@trunc(value));
}

/// The `fmt.wav` format matching a native ffms2 sample type.
fn nativeWavFormat(format: media.SampleFormat) fmt.wav.SampleFormat {
    return switch (format) {
        .u8 => .u8,
        .s16 => .s16,
        .s32 => .s32,
        .flt => .f32,
        .dbl => .f64,
    };
}

/// ffms2's error message when it produced one, otherwise the Zig error name.
fn describe(err: anyerror, diag: *const media.ffms.Diagnostic, comptime kind: []const u8) []const u8 {
    if (diag.message().len > 0) return diag.message();
    return switch (err) {
        error.NoSuitableTrack => comptime kind ++ " track not found",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

fn fileExists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const cfg_mod = @import("cfg");

/// The committed media sample (`src/media/testdata/sample.mkv`): 64×48 FFV1
/// video at 24000/1001 fps plus a 2 s 44.1 kHz stereo s16 sine. The tests run
/// with the package root as the working directory, so it is read from there
/// and copied into a temp dir (ffms2 needs a real path, and the index cache
/// must not land next to the repository file).
const sample_path = "src/media/testdata/sample.mkv";

/// Copies the sample into `dir` and returns its absolute path (owned by the
/// caller).
fn writeSample(dir: Io.Dir, gpa: Allocator) ![]u8 {
    const data = try Io.Dir.cwd().readFileAlloc(testing.io, sample_path, gpa, .limited(1 << 22));
    defer gpa.free(data);
    try dir.writeFile(testing.io, .{ .sub_path = "sample.mkv", .data = data });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try dir.realPath(testing.io, &buffer);
    const relative = try std.fmt.bufPrint(buffer[base_len..], "/sample.mkv", .{});
    return gpa.dupe(u8, buffer[0 .. base_len + relative.len]);
}

/// Absolute path of a directory, owned by the caller.
fn dirPath(dir: Io.Dir, gpa: Allocator) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &buffer);
    return gpa.dupe(u8, buffer[0..len]);
}

/// Everything an `AudioStream` needs, wiring the same dependencies `Api` does.
const Fixture = struct {
    config: cfg_mod.Config,
    queue: util.QueueDispatcher,
    log: LogApi,
    threading: ThreadingApi,

    fn init(self: *Fixture) !void {
        self.config = try cfg_mod.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        self.log.init(testing.allocator, testing.io, &self.config, self.queue.dispatcher());
        errdefer self.log.deinit();
        self.threading.init(testing.allocator, testing.io, &self.log, self.queue.dispatcher());
    }

    fn deinit(self: *Fixture) void {
        self.threading.deinit();
        self.log.deinit();
        self.queue.deinit();
        self.config.deinit();
    }

    fn context(self: *Fixture, cache_dir: ?[]const u8) AudioStream.Context {
        return .{
            .io = testing.io,
            .log = &self.log,
            .threading = &self.threading,
            .cache_dir = cache_dir,
        };
    }

    /// Creates a stream and drains the dispatcher until the load finished
    /// (the audio equivalent of the Python `schedule_task` + Qt event loop).
    fn load(self: *Fixture, path: []const u8, cache_dir: ?[]const u8, events: *LoadEvents) !*AudioStream {
        const stream = try AudioStream.create(testing.allocator, self.context(cache_dir), path);
        errdefer stream.release();
        try events.connect(stream);
        // The load may finish before the recorder is connected, so the
        // stream's own state decides when to stop.
        var tries: usize = 0;
        while (tries < 5_000) : (tries += 1) {
            _ = self.queue.drain();
            if (stream.isReady() or stream.hasFailed()) return stream;
            Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return error.LoadTimeout;
    }
};

/// Counts the stream's signals.
const LoadEvents = struct {
    loaded: usize = 0,
    errored: usize = 0,
    changed: usize = 0,

    fn connect(self: *LoadEvents, stream: *AudioStream) !void {
        try stream.loaded.connect(testing.allocator, self, LoadEvents.onLoaded);
        try stream.errored.connect(testing.allocator, self, LoadEvents.onErrored);
        try stream.changed.connect(testing.allocator, self, LoadEvents.onChanged);
    }

    fn onLoaded(self: *LoadEvents, stream: *AudioStream) void {
        _ = stream;
        self.loaded += 1;
    }

    fn onErrored(self: *LoadEvents, stream: *AudioStream) void {
        _ = stream;
        self.errored += 1;
    }

    fn onChanged(self: *LoadEvents, stream: *AudioStream) void {
        _ = stream;
        self.changed += 1;
    }
};

test "an unloaded audio stream reports the Python message" {
    const stream = try testing.allocator.create(AudioStream);
    defer testing.allocator.destroy(stream);
    stream.* = .{
        .gpa = testing.allocator,
        .ctx = .{
            .io = testing.io,
            .log = undefined,
            .threading = undefined,
            .cache_dir = null,
        },
        .uid = base_streams.nextUid(),
        .path = try testing.allocator.dupe(u8, ""),
        .refs = .init(1),
    };
    defer {
        stream.loaded.deinit(testing.allocator);
        stream.changed.deinit(testing.allocator);
        stream.errored.deinit(testing.allocator);
        if (stream.message) |message| testing.allocator.free(message);
        testing.allocator.free(stream.path);
    }

    try testing.expect(!stream.isReady());
    try testing.expectError(error.AudioStreamUnavailable, stream.maxTime());
    try testing.expectEqualStrings(unavailable_message, stream.lastMessage());
    try testing.expectError(error.AudioStreamUnavailable, stream.channelCount());
    try testing.expectError(error.AudioStreamUnavailable, stream.sampleRate());
    try testing.expectError(error.AudioStreamUnavailable, stream.sampleCount());
    try testing.expectError(error.AudioStreamUnavailable, stream.minTime());
    try testing.expectEqual(@as(i64, 0), stream.delay());

    var samples: [8]f32 = undefined;
    try testing.expectError(error.AudioStreamUnavailable, stream.getSamples(0, 4, &samples));
    var raw: [16]u8 = undefined;
    try testing.expectError(error.AudioStreamUnavailable, stream.getSamplesRaw(0, 4, &raw));
}

test "delay updates emit changed" {
    const stream = try testing.allocator.create(AudioStream);
    defer testing.allocator.destroy(stream);
    stream.* = .{
        .gpa = testing.allocator,
        .ctx = .{ .io = testing.io, .log = undefined, .threading = undefined, .cache_dir = null },
        .uid = base_streams.nextUid(),
        .path = try testing.allocator.dupe(u8, ""),
        .refs = .init(1),
    };
    defer {
        stream.loaded.deinit(testing.allocator);
        stream.changed.deinit(testing.allocator);
        stream.errored.deinit(testing.allocator);
        if (stream.message) |message| testing.allocator.free(message);
        testing.allocator.free(stream.path);
    }

    var events: LoadEvents = .{};
    try events.connect(stream);

    stream.setDelay(250);
    try testing.expectEqual(@as(i64, 250), stream.delay());
    try testing.expectEqual(@as(usize, 1), events.changed);
    // The Python setter emits unconditionally, even for the same value.
    stream.setDelay(250);
    try testing.expectEqual(@as(usize, 2), events.changed);
    stream.setDelay(-120);
    try testing.expectEqual(@as(i64, -120), stream.delay());
    try testing.expectEqual(@as(usize, 3), events.changed);
}

test "loading the sample yields its audio properties and samples" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};

    const stream = try f.load(path, null, &events);
    defer {
        stream.loaded.disconnect(&events, LoadEvents.onLoaded);
        stream.errored.disconnect(&events, LoadEvents.onErrored);
        stream.changed.disconnect(&events, LoadEvents.onChanged);
        stream.release();
    }

    try testing.expectEqual(@as(usize, 1), events.loaded);
    try testing.expectEqual(@as(usize, 0), events.errored);
    try testing.expect(stream.isReady());
    try testing.expectEqualStrings(path, stream.path);

    try testing.expectEqual(@as(u32, 44100), try stream.sampleRate());
    try testing.expectEqual(@as(u32, 2), try stream.channelCount());
    try testing.expectEqual(@as(u32, 16), try stream.bitsPerSample());
    try testing.expectEqual(media.SampleFormat.s16, try stream.sampleFormat());
    try testing.expectEqual(@as(i64, 88200), try stream.sampleCount());
    try testing.expectEqual(@as(i64, 0), try stream.minTime());
    try testing.expectEqual(@as(i64, 1985), try stream.maxTime());

    // A whole period of the 1 kHz sine: a healthy peak, same on both channels.
    var samples: [4410 * 2]f32 = undefined;
    const frames = try stream.getSamples(0, 4410, &samples);
    try testing.expectEqual(@as(usize, 4410), frames);
    var peak: f32 = 0;
    for (samples) |value| peak = @max(peak, @abs(value));
    try testing.expect(peak > 0.06);
    try testing.expect(peak < 0.13);
    try testing.expectEqual(samples[0], samples[1]);
    try testing.expectEqual(samples[2], samples[3]);

    // Requests past the end are clamped like Python's `get_samples`.
    const total = try stream.sampleCount();
    var tail: [100 * 2]f32 = undefined;
    const got = try stream.getSamples(total - 10, 100, &tail);
    try testing.expectEqual(@as(usize, 10), got);
    const none = try stream.getSamples(total, 100, &tail);
    try testing.expectEqual(@as(usize, 0), none);
    const beyond = try stream.getSamples(total + 500, 100, &tail);
    try testing.expectEqual(@as(usize, 0), beyond);
    // Negative start frames yield no samples (numpy slicing in Python never
    // produced any either).
    const negative = try stream.getSamples(-5, 100, &tail);
    try testing.expectEqual(@as(usize, 0), negative);

    // Native samples (s16 interleaved).
    var raw: [100 * 4]u8 = undefined;
    const raw_frames = try stream.getSamplesRaw(0, 100, &raw);
    try testing.expectEqual(@as(usize, 100), raw_frames);
    const ints: []const i16 = @alignCast(std.mem.bytesAsSlice(i16, raw[0..400]));
    // Both channels carry the same `sine` source, and the first milliseconds
    // of a 1 kHz sine already leave the zero crossing.
    try testing.expect(ints[0] == ints[1]);
    var peak_i: i32 = 0;
    var frame: usize = 0;
    while (frame < 100) : (frame += 1) {
        const value: i32 = ints[frame * 2];
        peak_i = @max(peak_i, if (value < 0) -value else value);
    }
    try testing.expect(peak_i > 500);

    // A too small buffer is refused instead of overflowing.
    try testing.expectError(error.InvalidArgument, stream.getSamples(0, 4410, samples[0..10]));
}

test "save_wav writes a delay-aware pcm file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const wav_path = try std.fs.path.join(testing.allocator, &.{ dir, "out.wav" });
    defer testing.allocator.free(wav_path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try f.load(path, null, &events);
    defer {
        stream.loaded.disconnect(&events, LoadEvents.onLoaded);
        stream.errored.disconnect(&events, LoadEvents.onErrored);
        stream.release();
    }
    try testing.expectEqual(@as(usize, 1), events.loaded);

    // 100 ms .. 200 ms without delay: 44100 * 0.1 = 4410 frames.
    try stream.saveWav(wav_path, 100, 200);
    const file = try tmp.dir.readFileAlloc(testing.io, "out.wav", testing.allocator, .limited(1 << 22));
    defer testing.allocator.free(file);
    try testing.expectEqualStrings("RIFF", file[0..4]);
    try testing.expectEqualStrings("WAVE", file[8..12]);
    // PCM s16 (the source is s16), 2 channels, 44100 Hz.
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, file[20..22], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, file[22..24], .little));
    try testing.expectEqual(@as(u32, 44100), std.mem.readInt(u32, file[24..28], .little));
    try testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, file[34..36], .little));
    try testing.expectEqualStrings("data", file[36..40]);
    try testing.expectEqual(@as(u32, 4410 * 4), std.mem.readInt(u32, file[40..44], .little));
    try testing.expectEqual(@as(usize, 44 + 4410 * 4), file.len);

    // A delay shifts the window: 100 ms of delay starts the file at 0 ms.
    stream.setDelay(100);
    try stream.saveWav(wav_path, 200, 300);
    const shifted = try tmp.dir.readFileAlloc(testing.io, "out.wav", testing.allocator, .limited(1 << 22));
    defer testing.allocator.free(shifted);
    try testing.expectEqual(@as(u32, 4410 * 4), std.mem.readInt(u32, shifted[40..44], .little));
    // The delayed window starts where the undelayed one did: same first frame.
    try testing.expectEqualSlices(u8, file[44..52], shifted[44..52]);

    // Negative frame counts are rejected like Python's `ValueError`.
    try testing.expectError(error.NegativeFrameCount, stream.saveWav(wav_path, 200, 100));
    try testing.expectEqualStrings("negative number of frames", stream.lastMessage());
}

test "loading a missing file logs the Python message and errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const missing = try std.fs.path.join(testing.allocator, &.{ dir, "nope.mkv" });
    defer testing.allocator.free(missing);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try f.load(missing, null, &events);
    defer {
        stream.loaded.disconnect(&events, LoadEvents.onLoaded);
        stream.errored.disconnect(&events, LoadEvents.onErrored);
        stream.release();
    }

    try testing.expectEqual(@as(usize, 1), events.errored);
    try testing.expectEqual(@as(usize, 0), events.loaded);
    try testing.expect(!stream.isReady());
    try testing.expectError(error.AudioStreamUnavailable, stream.maxTime());
}

test "loading a file without an audio track errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A text file: ffms2 cannot even open it, which is the same failure path
    // (logged message + errored signal) as a file without audio.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "text.mkv", .data = "not a video" });
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "text.mkv" });
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try f.load(path, null, &events);
    defer {
        stream.loaded.disconnect(&events, LoadEvents.onLoaded);
        stream.errored.disconnect(&events, LoadEvents.onErrored);
        stream.release();
    }
    try testing.expectEqual(@as(usize, 1), events.errored);
    try testing.expect(!stream.isReady());
}

test "the index is cached in cache_dir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const cache_dir = try std.fs.path.join(testing.allocator, &.{ dir, "cache" });
    defer testing.allocator.free(cache_dir);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var events: LoadEvents = .{};
        const stream = try f.load(path, cache_dir, &events);
        defer {
            stream.loaded.disconnect(&events, LoadEvents.onLoaded);
            stream.errored.disconnect(&events, LoadEvents.onErrored);
            stream.release();
        }
        try testing.expectEqual(@as(usize, 1), events.loaded);
    }

    const expected = try media.ffms.cachePath(testing.allocator, testing.io, path, cache_dir);
    defer testing.allocator.free(expected);
    try Io.Dir.cwd().access(testing.io, expected, .{});
}
