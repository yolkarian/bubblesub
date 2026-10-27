//! Video stream (port of `bubblesub/api/video_stream.py`).
//!
//! A `VideoStream` indexes its file in the background, opens an
//! `ffms2.VideoSource` on the first indexed video track and only then exposes
//! its properties. Until that happens every property raises
//! `error.VideoStreamUnavailable` (Python's `VideoStreamUnavailable`), a
//! `ResourceUnavailable`.
//!
//! Besides the properties the stream offers the PTS alignment helpers the
//! audio panel uses to snap the cursor to frames, frame grabbing (for the
//! video band) and `screenshot` (a decoded frame with the subtitles burnt in).
//!
//! Streams are reference counted, so a load in flight can never outlive the
//! object: the manager holds one reference and the scheduled callback holds
//! another until it ran.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const media = @import("media");
const pixman = @import("c_pixman");
const util = @import("util");

const base_streams = @import("base_streams.zig");
const LogApi = @import("log.zig").LogApi;
const SubtitlesApi = @import("subs.zig").SubtitlesApi;
const ThreadingApi = @import("threading.zig").ThreadingApi;

/// Python's `VideoStreamUnavailable` (`StreamUnavailable`).
pub const VideoStreamUnavailable = error{VideoStreamUnavailable};

/// Message Python's exception carries.
pub const unavailable_message = "video stream is not available right now";

/// `ValueError("bad frame")` from `get_frame`.
pub const BadFrame = error{BadFrame};

/// `ValueError("cannot take a screenshot at negative resolution")`.
pub const BadResolution = error{BadResolution};

/// `timecodes.index(pts)`: the aligned PTS is not one of the frame PTS (a
/// `ValueError` in Python).
pub const BadFrameIndex = error{BadFrameIndex};

/// A fraction, like Python's `Fraction` (kept as a pair so no precision is
/// lost; `Fraction.__eq__` compares values, hence `eql`).
pub const Ratio = struct {
    num: u32,
    den: u32,

    pub fn toFloat(self: Ratio) f64 {
        if (self.den == 0) return 0;
        return @as(f64, @floatFromInt(self.num)) / @as(f64, @floatFromInt(self.den));
    }

    pub fn eql(a: Ratio, b: Ratio) bool {
        return @as(u64, a.num) * b.den == @as(u64, b.num) * a.den;
    }
};

/// Everything read from the source (`VideoStream._got_source`).
pub const Source = struct {
    /// The decoder. `null` only for a stream built from synthetic timecodes
    /// (`createForTesting`).
    video: ?media.VideoSource = null,
    /// Frame PTS in milliseconds, ascending. Aliases `video.timecodes` when
    /// there is a decoder, otherwise the stream owns it.
    pts: []const i64,
    /// Keyframe indexes, ascending. Aliases `video.keyframes` when there is a
    /// decoder.
    keys: []const usize,
    fps_num: u32 = 0,
    fps_den: u32 = 1,
    aspect_num: u32 = 1,
    aspect_den: u32 = 1,
    width: u32 = 0,
    height: u32 = 0,

    fn deinit(self: *Source, gpa: Allocator) void {
        if (self.video) |*video| {
            // Frees the timecode/keyframe arrays this struct aliases.
            video.deinit();
        } else {
            gpa.free(self.pts);
            gpa.free(self.keys);
        }
        gpa.destroy(self);
    }
};

pub const VideoStream = struct {
    /// Dependencies handed to every stream by `VideoApi`.
    pub const Context = struct {
        io: Io,
        log: *LogApi,
        threading: *ThreadingApi,
        subs: *SubtitlesApi,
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

    /// Guards `source` and `message`.
    mutex: Io.Mutex = .init,
    /// Python's `_SAMPLER_LOCK`: one decode at a time across all streams.
    sampler_mutex: Io.Mutex = .init,

    source: ?*Source = null,
    /// Set once the load finished without a source (`errored` was emitted).
    failed: bool = false,
    message: ?[]u8 = null,

    /// `AssRenderer` for subtitles burnt into screenshots (`_ass_renderer`),
    /// created on first use.
    renderer: ?media.AssRenderer = null,

    loaded: util.Signal(*Self) = .{},
    changed: util.Signal(*Self) = .{},
    errored: util.Signal(*Self) = .{},

    // -- lifetime ----------------------------------------------------------

    /// Allocates the stream and starts loading `path` in the background
    /// (`VideoStream.__init__`).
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

        self.ctx.log.info("video: loading {s}", .{self.path});

        self.retain();
        if (!self.ctx.threading.schedule(loadWorker, .{self}, applySource, self)) {
            // `schedule` already logged the failure; deliver it like a load
            // result so the listeners connected after `create` still see it.
            self.announceLoadFailure();
        }
        return self;
    }

    /// Builds a ready stream from known timecodes, without a decoder — the
    /// fixture of `tests/api/test_video_stream.py`, which patches the
    /// `timecodes` property. `loaded` is not emitted, so callers can connect
    /// their listeners afterwards exactly like the test does.
    pub fn createForTesting(gpa: Allocator, ctx: Context, frame_pts: []const i64) Allocator.Error!*Self {
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);
        const owned_pts = try gpa.dupe(i64, frame_pts);
        errdefer gpa.free(owned_pts);
        const source = try gpa.create(Source);
        errdefer gpa.destroy(source);
        source.* = .{
            .pts = owned_pts,
            .keys = try gpa.alloc(usize, 0),
        };
        self.* = .{
            .gpa = gpa,
            .ctx = ctx,
            .uid = base_streams.nextUid(),
            .path = try gpa.dupe(u8, ""),
            .refs = .init(1),
            .source = source,
        };
        return self;
    }

    pub fn retain(self: *Self) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Drops one reference; destroys the stream at zero.
    pub fn release(self: *Self) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.source) |source| source.deinit(self.gpa);
        if (self.renderer) |*renderer| renderer.deinit();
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

    fn getSource(self: *Self) VideoStreamUnavailable!*Source {
        self.mutex.lockUncancelable(self.ctx.io);
        const source = self.source;
        self.mutex.unlock(self.ctx.io);
        return source orelse {
            self.setMessage("{s}", .{unavailable_message});
            return error.VideoStreamUnavailable;
        };
    }

    /// `frame_rate` (Python's `Fraction(numerator, denominator)`).
    pub fn frameRate(self: *Self) VideoStreamUnavailable!Ratio {
        const source = try self.getSource();
        return .{ .num = source.fps_num, .den = source.fps_den };
    }

    pub fn width(self: *Self) VideoStreamUnavailable!u32 {
        return (try self.getSource()).width;
    }

    pub fn height(self: *Self) VideoStreamUnavailable!u32 {
        return (try self.getSource()).height;
    }

    /// `aspect_ratio` (1/1 when the file has no sample aspect ratio).
    pub fn aspectRatio(self: *Self) VideoStreamUnavailable!Ratio {
        const source = try self.getSource();
        return .{ .num = source.aspect_num, .den = source.aspect_den };
    }

    /// `aspect_ratio` as a float.
    pub fn aspectRatioFloat(self: *Self) VideoStreamUnavailable!f64 {
        return (try self.aspectRatio()).toFloat();
    }

    /// `timecodes`: frame PTS in milliseconds, ascending.
    pub fn timecodes(self: *Self) VideoStreamUnavailable![]const i64 {
        return (try self.getSource()).pts;
    }

    /// `keyframes`: indexes of the frames that start a GOP.
    pub fn keyframes(self: *Self) VideoStreamUnavailable![]const usize {
        return (try self.getSource()).keys;
    }

    /// `min_pts`: PTS of the first frame (0 for an empty track).
    pub fn minPts(self: *Self) VideoStreamUnavailable!i64 {
        const frame_pts = try self.timecodes();
        return if (frame_pts.len == 0) 0 else frame_pts[0];
    }

    /// `max_pts`: PTS of the last frame (0 for an empty track).
    pub fn maxPts(self: *Self) VideoStreamUnavailable!i64 {
        const frame_pts = try self.timecodes();
        return if (frame_pts.len == 0) 0 else frame_pts[frame_pts.len - 1];
    }

    /// Message of the last error this stream reported (`""` when none).
    pub fn lastMessage(self: *Self) []const u8 {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        return if (self.message) |message| message else "";
    }

    // -- PTS alignment -----------------------------------------------------

    /// `align_pts_to_near_frame`: the frame PTS closest to `pts` (ties pick
    /// the earlier frame, like Python's `min(…, key=abs)`).
    pub fn alignPtsToNearFrame(self: *Self, pts: i64) VideoStreamUnavailable!i64 {
        const frame_pts = try self.timecodes();
        if (frame_pts.len == 0) return pts;
        const max_index = frame_pts.len - 1;
        const right = upperBound(frame_pts, pts);
        const left = lowerBound(frame_pts, pts);
        const idx1: usize = @min(max_index, if (right == 0) 0 else right - 1);
        const idx2: usize = @min(max_index, left);
        const candidate1 = frame_pts[idx1];
        const candidate2 = frame_pts[idx2];
        const distance1 = @abs(@as(i128, candidate1) - pts);
        const distance2 = @abs(@as(i128, candidate2) - pts);
        // `min([...], key=abs)` keeps the first minimum.
        return if (distance2 < distance1) candidate2 else candidate1;
    }

    /// `align_pts_to_prev_frame`: the last frame PTS that is `<= pts`; a PTS
    /// before the first frame is returned unchanged.
    pub fn alignPtsToPrevFrame(self: *Self, pts: i64) VideoStreamUnavailable!i64 {
        const frame_pts = try self.timecodes();
        if (frame_pts.len == 0) return pts;
        const right = upperBound(frame_pts, pts);
        // `bisect_right(...) - 1 == -1`: Python then indexes `frame_pts[-1]`,
        // but `pts` is smaller than every timecode there, so it is returned.
        if (right == 0) return pts;
        const idx = right - 1;
        if (idx >= frame_pts.len) return frame_pts[frame_pts.len - 1];
        if (pts < frame_pts[idx]) return pts;
        return frame_pts[idx];
    }

    /// `align_pts_to_next_frame`: the first frame PTS that is `>= pts`; a PTS
    /// past the last frame is returned unchanged (a negative PTS before the
    /// first frame maps to the first frame, as in Python).
    pub fn alignPtsToNextFrame(self: *Self, pts: i64) VideoStreamUnavailable!i64 {
        const frame_pts = try self.timecodes();
        if (frame_pts.len == 0) return pts;
        const idx = lowerBound(frame_pts, pts);
        if (idx >= frame_pts.len) return pts;
        if (pts < 0) return frame_pts[0];
        return frame_pts[idx];
    }

    /// `frame_idx_from_pts` for a single PTS: the index of the frame that
    /// contains it, 0 for a PTS before the first frame, -1 when the stream has
    /// no timecodes. `getFrame` accepts the result as is.
    pub fn frameIdxFromPts(self: *Self, pts: f64) VideoStreamUnavailable!i64 {
        const frame_pts = try self.timecodes();
        if (frame_pts.len == 0) return -1;
        const right = upperBoundFloat(frame_pts, pts);
        return @max(@as(i64, @intCast(right)) - 1, 0);
    }

    // -- frames ------------------------------------------------------------

    /// `get_frame`: RGB24 pixels (`width * height * 3` bytes, tightly packed)
    /// of frame `frame_idx`, scaled to `width × height`.
    ///
    /// `frame_idx` is signed because `frame_idx_from_pts` yields -1 for a
    /// stream without timecodes, exactly like the numpy version. Thread-safe.
    pub fn getFrame(self: *Self, frame_idx: i64, out_width: u32, out_height: u32, out: []u8) !void {
        self.sampler_mutex.lockUncancelable(self.ctx.io);
        defer self.sampler_mutex.unlock(self.ctx.io);

        const source = try self.getSource();
        if (frame_idx < 0 or frame_idx >= source.pts.len) {
            self.setMessage("bad frame", .{});
            return error.BadFrame;
        }
        const video = if (source.video) |*decoder| decoder else {
            self.setMessage("bad frame", .{});
            return error.BadFrame;
        };
        try video.getFrameRgb(@intCast(frame_idx), out_width, out_height, out);
    }

    /// The output size `screenshot` picks from the optional `width`/`height`,
    /// keeping the source's aspect ratio.
    pub fn screenshotSize(self: *Self, want_width: ?u32, want_height: ?u32) !struct { w: u32, h: u32 } {
        const source_width = try self.width();
        const source_height = try self.height();
        var grab_width = source_width;
        var grab_height = source_height;
        if (want_width != null and want_height != null) {
            grab_width = want_width.?;
            grab_height = want_height.?;
        } else if (want_height) |h| {
            grab_width = if (source_height == 0) 0 else @intCast(@divTrunc(@as(i64, source_width) * h, source_height));
            grab_height = h;
        } else if (want_width) |w| {
            grab_height = if (source_width == 0) 0 else @intCast(@divTrunc(@as(i64, source_height) * w, source_width));
            grab_width = w;
        }
        if (grab_width <= 0 or grab_height <= 0) {
            self.setMessage("cannot take a screenshot at negative resolution", .{});
            return error.BadResolution;
        }
        return .{ .w = grab_width, .h = grab_height };
    }

    /// `screenshot`: save the frame at `pts` (aligned to the previous frame)
    /// as a PNG, optionally with the subtitles burnt in.
    ///
    /// The subtitle layer is rendered with libass at the output resolution
    /// with the stream's aspect ratio, then composited over the frame exactly
    /// like `PIL.Image.composite(subs_image, image, subs_image)`: the
    /// subtitle layer is also the mask, so its alpha band decides how much of
    /// the subtitle wins over the frame.
    pub fn screenshot(
        self: *Self,
        pts: i64,
        path: []const u8,
        include_subs: bool,
        want_width: ?u32,
        want_height: ?u32,
    ) !void {
        const size = try self.screenshotSize(want_width, want_height);
        const grab_width = size.w;
        const grab_height = size.h;

        const aligned = try self.alignPtsToPrevFrame(pts);
        const frame_pts = try self.timecodes();
        const frame_idx = indexOfScalar(frame_pts, aligned) orelse {
            self.setMessage("{d} is not in list", .{aligned});
            return error.BadFrameIndex;
        };

        const pixel_count = @as(usize, grab_width) * grab_height;
        const frame = try self.gpa.alloc(u8, pixel_count * 3);
        defer self.gpa.free(frame);
        try self.getFrame(@intCast(frame_idx), grab_width, grab_height, frame);

        if (!include_subs) {
            try writePng(self.gpa, self.ctx.io, path, grab_width, grab_height, frame);
            return;
        }

        if (self.renderer == null) self.renderer = try media.AssRenderer.init(self.gpa);
        const renderer = &self.renderer.?;
        const ass_text = try self.ctx.subs.assToOwnedString(self.gpa);
        defer self.gpa.free(ass_text);
        try renderer.setSource(ass_text, grab_width, grab_height);

        const subs = try self.gpa.alloc(u8, pixel_count * 4);
        defer self.gpa.free(subs);
        try renderer.render(aligned, try self.aspectRatioFloat(), subs, grab_width, grab_height);

        const composited = try self.gpa.alloc(u8, pixel_count * 3);
        defer self.gpa.free(composited);
        try compositeSubtitles(self.gpa, grab_width, grab_height, frame, subs, composited);

        try writePng(self.gpa, self.ctx.io, path, grab_width, grab_height, composited);
    }

    // -- internals ---------------------------------------------------------

    fn setMessage(self: *Self, comptime format: []const u8, args: anytype) void {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        if (self.message) |message| self.gpa.free(message);
        self.message = self.gpa.print(format, args) catch null;
    }

    /// Worker thread: create the source (`_load_video_source`). Never fails:
    /// problems are logged, exactly like the Python helper that returns
    /// `None`.
    fn loadWorker(self: *Self) ?*Source {
        const log = self.ctx.log;
        const io = self.ctx.io;
        const gpa = self.gpa;
        log.info("video {d} started loading ({s})", .{ self.uid, self.path });

        if (!fileExists(io, self.path)) {
            log.err("error loading video {d} (file {s} not found)", .{ self.uid, self.path });
            return null;
        }

        base_streams.lockIndexing(io);
        defer base_streams.unlockIndexing(io);

        var diag: media.ffms.Diagnostic = .{};
        var index = media.Index.loadOrCreate(gpa, io, self.path, self.ctx.cache_dir) catch |err| {
            log.err("error loading video {d} ({s})", .{ self.uid, describe(err, &diag, "video") });
            return null;
        };
        defer index.deinit();

        const video = media.VideoSource.open(gpa, io, self.path, &index, .{ .diag = &diag }) catch |err| {
            log.err("error loading video {d} ({s})", .{ self.uid, describe(err, &diag, "video") });
            return null;
        };

        const source = gpa.create(Source) catch {
            var doomed = video;
            doomed.deinit();
            log.err("error loading video {d} (out of memory)", .{self.uid});
            return null;
        };
        source.* = .{
            .video = video,
            .pts = video.timecodes,
            .keys = video.keyframes,
            .fps_num = video.fps_num,
            .fps_den = video.fps_den,
            .aspect_num = video.sar_num,
            .aspect_den = video.sar_den,
            .width = video.width,
            .height = video.height,
        };

        log.info("video {d} finished loading", .{self.uid});
        return source;
    }

    /// Posts `applySource(null)` to the main thread, for the rare case where
    /// the background thread could not even be started.
    fn announceLoadFailure(self: *Self) void {
        const Job = struct {
            stream: *VideoStream,

            fn run(raw: *anyopaque) void {
                const job: *@This() = @ptrCast(@alignCast(raw));
                const stream = job.stream;
                stream.gpa.destroy(job);
                VideoStream.applySource(stream, null);
            }
        };
        const job = self.gpa.create(Job) catch {
            self.release();
            return;
        };
        job.* = .{ .stream = self };
        self.ctx.threading.dispatcher.post(.{ .ctx = job, .run = Job.run });
    }

    /// Main thread: `_got_source`.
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

/// `bisect.bisect_right` for i64: first index whose value is `> value`.
pub fn upperBound(items: []const i64, value: i64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid] <= value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// `bisect.bisect_right` with a float probe (numpy semantics on a sorted
/// integer array).
pub fn upperBoundFloat(items: []const i64, value: f64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (@as(f64, @floatFromInt(items[mid])) <= value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// `bisect.bisect_left` for i64: first index whose value is `>= value`.
pub fn lowerBound(items: []const i64, value: i64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid] < value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn indexOfScalar(items: []const i64, value: i64) ?usize {
    for (items, 0..) |item, index| {
        if (item == value) return index;
    }
    return null;
}

/// `PIL.Image.composite(subs_image, image, subs_image)`.
///
/// `composite(image1, image2, mask)` is `image2.copy().paste(image1, None,
/// mask)`; with an RGBA mask `Image.paste` blends with the mask's alpha band:
/// `out = (src * alpha + dst * (255 - alpha)) / 255` per channel, where the
/// subtitle layer is premultiplied (libass already scaled its colour by the
/// coverage), which makes it exactly the premultiplied "over" operator. That
/// is `pixman_image_composite32(PIXMAN_OP_OVER, ...)`.
///
/// pixman addresses pixels through 32-bit rows, so the frame is staged in an
/// RGBA buffer (alpha 255, i.e. an opaque backdrop) and the colour channels
/// are copied out afterwards.
fn compositeSubtitles(
    gpa: Allocator,
    width: u32,
    height: u32,
    frame: []const u8,
    subs_rgba: []const u8,
    out: []u8,
) !void {
    const pixels = @as(usize, width) * height;
    std.debug.assert(frame.len == out.len);
    std.debug.assert(frame.len == pixels * 3);
    std.debug.assert(subs_rgba.len == pixels * 4);
    if (width == 0 or height == 0) return;

    // One pixel is four bytes; the buffer holds `height` rows of them.
    const stride = @as(usize, width) * 4;
    const byte_count = pixels * 4;

    const staged = try gpa.alloc(u8, byte_count);
    defer gpa.free(staged);
    for (0..pixels) |i| {
        staged[i * 4 + 0] = frame[i * 3 + 0];
        staged[i * 4 + 1] = frame[i * 3 + 1];
        staged[i * 4 + 2] = frame[i * 3 + 2];
        staged[i * 4 + 3] = 255;
    }

    const dest = pixman.pixman_image_create_bits(
        pixman.PIXMAN_a8b8g8r8,
        @intCast(width),
        @intCast(height),
        @ptrCast(@alignCast(staged.ptr)),
        @intCast(stride),
    ) orelse return error.OutOfMemory;
    defer _ = pixman.pixman_image_unref(dest);

    const source = pixman.pixman_image_create_bits(
        pixman.PIXMAN_a8b8g8r8,
        @intCast(width),
        @intCast(height),
        @ptrCast(@alignCast(@constCast(subs_rgba.ptr))),
        @intCast(stride),
    ) orelse return error.OutOfMemory;
    defer _ = pixman.pixman_image_unref(source);

    pixman.pixman_image_composite32(
        pixman.PIXMAN_OP_OVER,
        source,
        null,
        dest,
        0,
        0,
        0,
        0,
        0,
        0,
        @intCast(width),
        @intCast(height),
    );

    for (0..pixels) |i| {
        out[i * 3 + 0] = staged[i * 4 + 0];
        out[i * 3 + 1] = staged[i * 4 + 1];
        out[i * 3 + 2] = staged[i * 4 + 2];
    }
}

fn writePng(gpa: Allocator, io: Io, path: []const u8, width: u32, height: u32, pixels: []const u8) !void {
    var file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try media.png.write(gpa, &writer.interface, width, height, 3, pixels);
    try writer.interface.flush();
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
// Tests: the port of `bubblesub/tests/api/test_video_stream.py`
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Python's fixture: `VideoStream(threading_api, log_api, subs_api,
/// Path("dummy"))` with the `timecodes` property patched to a fixed list.
const TestStream = struct {
    stream: *VideoStream,
    gpa: Allocator,

    fn init(gpa: Allocator, timecodes: []const i64) !TestStream {
        // None of the callbacks the synthetic stream could use exist in the
        // alignment tests, but `create` needs a full context: the stream never
        // touches `log`/`threading`/`subs` because no load is scheduled.
        const stream = try VideoStream.createForTesting(gpa, .{
            .io = testing.io,
            .log = undefined,
            .threading = undefined,
            .subs = undefined,
            .cache_dir = null,
        }, timecodes);
        return .{ .stream = stream, .gpa = gpa };
    }

    fn deinit(self: *TestStream) void {
        self.stream.release();
    }
};

/// `_test_align_pts_to_frame`: align a single PTS, checking one alignment
/// function.
const AlignFn = enum { prev, next, near };

fn expectAlign(origin: i64, expected: i64, which: AlignFn) !void {
    var s = try TestStream.init(testing.allocator, &.{ 0, 10, 20 });
    defer s.deinit();
    const actual = switch (which) {
        .prev => try s.stream.alignPtsToPrevFrame(origin),
        .next => try s.stream.alignPtsToNextFrame(origin),
        .near => try s.stream.alignPtsToNearFrame(origin),
    };
    try testing.expectEqual(expected, actual);
}

test "align_pts_to_prev_frame" {
    const cases = [_][2]i64{
        .{ -1000, -1000 },
        .{ -1, -1 },
        .{ 0, 0 },
        .{ 1, 0 },
        .{ 9, 0 },
        .{ 10, 10 },
        .{ 11, 10 },
        .{ 19, 10 },
        .{ 20, 20 },
        .{ 21, 20 },
        .{ 1000, 20 },
    };
    for (cases) |case| try expectAlign(case[0], case[1], .prev);
}

test "align_pts_to_next_frame" {
    const cases = [_][2]i64{
        .{ -1000, 0 },
        .{ -1, 0 },
        .{ 0, 0 },
        .{ 1, 10 },
        .{ 9, 10 },
        .{ 10, 10 },
        .{ 11, 20 },
        .{ 19, 20 },
        .{ 20, 20 },
        .{ 21, 21 },
        .{ 1000, 1000 },
    };
    for (cases) |case| try expectAlign(case[0], case[1], .next);
}

test "align_pts_to_near_frame" {
    const cases = [_][2]i64{
        .{ -1000, 0 },
        .{ -1, 0 },
        .{ 0, 0 },
        .{ 1, 0 },
        .{ 5, 0 },
        .{ 6, 10 },
        .{ 9, 10 },
        .{ 10, 10 },
        .{ 11, 10 },
        .{ 15, 10 },
        .{ 16, 20 },
        .{ 19, 20 },
        .{ 20, 20 },
        .{ 21, 20 },
        .{ 1000, 20 },
    };
    for (cases) |case| try expectAlign(case[0], case[1], .near);
}

test "frame_idx_from_pts" {
    // no timecodes
    {
        var s = try TestStream.init(testing.allocator, &.{});
        defer s.deinit();
        try testing.expectEqual(@as(i64, -1), try s.stream.frameIdxFromPts(-1));
        try testing.expectEqual(@as(i64, -1), try s.stream.frameIdxFromPts(0));
        try testing.expectEqual(@as(i64, -1), try s.stream.frameIdxFromPts(2.2));
    }
    // integers and floating points
    const cases = [_][2]f64{
        .{ -1, 0 },
        .{ 0, 0 },
        .{ 1, 0 },
        .{ 9, 0 },
        .{ 10, 1 },
        .{ 11, 1 },
        .{ 19, 1 },
        .{ 20, 2 },
        .{ 21, 2 },
        .{ 0.1, 0 },
        .{ 9.9, 0 },
        .{ 10.0 - 1e-5, 0 },
        .{ 10.0, 1 },
        .{ 50.0, 2 },
    };
    var s = try TestStream.init(testing.allocator, &.{ 0, 10, 20 });
    defer s.deinit();
    for (cases) |case| {
        const actual = try s.stream.frameIdxFromPts(case[0]);
        try testing.expectEqual(@as(i64, @intFromFloat(case[1])), actual);
    }
    // numpy array: `[-1, 0, 1, 9, 10, 19, 20, 21] -> [0, 0, 0, 0, 1, 1, 2, 2]`
    const array = [_]f64{ -1, 0, 1, 9, 10, 19, 20, 21 };
    const expected = [_]i64{ 0, 0, 0, 0, 1, 1, 2, 2 };
    for (array, expected) |pts, want| try testing.expectEqual(want, try s.stream.frameIdxFromPts(pts));
    // `[0.1, 9.9, 10 - 1e5, 10.0, 50.0] -> [0, 0, 0, 1, 2]`
    const floats = [_]f64{ 0.1, 9.9, 10.0 - 1e5, 10.0, 50.0 };
    const float_expected = [_]i64{ 0, 0, 0, 1, 2 };
    for (floats, float_expected) |pts, want| try testing.expectEqual(want, try s.stream.frameIdxFromPts(pts));
}

test "min_pts and max_pts of an empty and a populated track" {
    var empty = try TestStream.init(testing.allocator, &.{});
    defer empty.deinit();
    try testing.expectEqual(@as(i64, 0), try empty.stream.minPts());
    try testing.expectEqual(@as(i64, 0), try empty.stream.maxPts());

    var filled = try TestStream.init(testing.allocator, &.{ 0, 10, 20 });
    defer filled.deinit();
    try testing.expectEqual(@as(i64, 0), try filled.stream.minPts());
    try testing.expectEqual(@as(i64, 20), try filled.stream.maxPts());
}

test "a stream without a source reports the Python message" {
    // `createForTesting` always provides a source; a stream whose load failed
    // is modelled by the stream the manager creates and never completes.
    const stream = try testing.allocator.create(VideoStream);
    defer testing.allocator.destroy(stream);
    stream.* = .{
        .gpa = testing.allocator,
        .ctx = .{
            .io = testing.io,
            .log = undefined,
            .threading = undefined,
            .subs = undefined,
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
    try testing.expectError(error.VideoStreamUnavailable, stream.maxPts());
    try testing.expectEqualStrings(unavailable_message, stream.lastMessage());
    try testing.expectError(error.VideoStreamUnavailable, stream.timecodes());
    try testing.expectError(error.VideoStreamUnavailable, stream.alignPtsToNearFrame(5));

    var buffer: [3 * 3 * 3]u8 = undefined;
    try testing.expectError(error.VideoStreamUnavailable, stream.getFrame(0, 3, 3, &buffer));
    try testing.expectError(error.VideoStreamUnavailable, stream.screenshot(0, "x.png", false, null, null));
}

test "screenshot size keeps the aspect ratio" {
    const stream = try testing.allocator.create(VideoStream);
    defer testing.allocator.destroy(stream);
    const source = try testing.allocator.create(Source);
    defer testing.allocator.destroy(source);
    source.* = .{ .pts = &.{}, .keys = &.{}, .width = 64, .height = 48 };
    stream.* = .{
        .gpa = testing.allocator,
        .ctx = .{ .io = testing.io, .log = undefined, .threading = undefined, .subs = undefined, .cache_dir = null },
        .uid = base_streams.nextUid(),
        .path = try testing.allocator.dupe(u8, ""),
        .refs = .init(1),
        .source = source,
    };
    defer {
        stream.loaded.deinit(testing.allocator);
        stream.changed.deinit(testing.allocator);
        stream.errored.deinit(testing.allocator);
        if (stream.message) |message| testing.allocator.free(message);
        testing.allocator.free(stream.path);
    }

    // Neither given: the source resolution.
    {
        const size = try stream.screenshotSize(null, null);
        try testing.expectEqual(@as(u32, 64), size.w);
        try testing.expectEqual(@as(u32, 48), size.h);
    }
    // Both given: exactly that.
    {
        const size = try stream.screenshotSize(16, 8);
        try testing.expectEqual(@as(u32, 16), size.w);
        try testing.expectEqual(@as(u32, 8), size.h);
    }
    // Only height: width follows the aspect ratio (`int(width * h / height)`).
    {
        const size = try stream.screenshotSize(null, 24);
        try testing.expectEqual(@as(u32, 32), size.w);
        try testing.expectEqual(@as(u32, 24), size.h);
    }
    // Only width: height follows.
    {
        const size = try stream.screenshotSize(32, null);
        try testing.expectEqual(@as(u32, 32), size.w);
        try testing.expectEqual(@as(u32, 24), size.h);
    }
    // Truncation toward zero, like `int(...)`.
    {
        const size = try stream.screenshotSize(null, 7);
        try testing.expectEqual(@as(u32, 9), size.w); // 64 * 7 / 48 = 9.33
        try testing.expectEqual(@as(u32, 7), size.h);
    }
    // A zero dimension is rejected with the Python message.
    try testing.expectError(error.BadResolution, stream.screenshotSize(0, 8));
    try testing.expectEqualStrings("cannot take a screenshot at negative resolution", stream.lastMessage());
}

// ---------------------------------------------------------------------------
// Tests over the committed media sample
// ---------------------------------------------------------------------------

const cfg_mod = @import("cfg");

/// `src/media/testdata/sample.mkv`: 64×48 FFV1 at 24000/1001 fps (48 frames, a
/// keyframe every 12), plus 2 s of 44.1 kHz stereo s16 audio. The tests run
/// with the package root as the working directory.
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

/// `round(index * 1001 / 24)`: the expected frame timestamps at 24000/1001 fps.
fn expectedTimecode(index: usize) i64 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(index)) * 1001.0 / 24.0));
}

/// Everything a `VideoStream` needs, wiring the same dependencies `Api` does.
const Fixture = struct {
    config: cfg_mod.Config,
    queue: util.QueueDispatcher,
    log: LogApi,
    threading: ThreadingApi,
    subs: SubtitlesApi,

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
    }

    fn deinit(self: *Fixture) void {
        self.subs.deinit();
        self.threading.deinit();
        self.log.deinit();
        self.queue.deinit();
        self.config.deinit();
    }

    fn context(self: *Fixture, cache_dir: ?[]const u8) VideoStream.Context {
        return .{
            .io = testing.io,
            .log = &self.log,
            .threading = &self.threading,
            .subs = &self.subs,
            .cache_dir = cache_dir,
        };
    }
};

/// Counts the stream's signals while it loads.
const LoadEvents = struct {
    loaded: usize = 0,
    errored: usize = 0,

    fn connect(self: *LoadEvents, stream: *VideoStream) !void {
        try stream.loaded.connect(testing.allocator, self, LoadEvents.onLoaded);
        try stream.errored.connect(testing.allocator, self, LoadEvents.onErrored);
    }

    fn disconnect(self: *LoadEvents, stream: *VideoStream) void {
        stream.loaded.disconnect(self, LoadEvents.onLoaded);
        stream.errored.disconnect(self, LoadEvents.onErrored);
    }

    fn onLoaded(self: *LoadEvents, stream: *VideoStream) void {
        _ = stream;
        self.loaded += 1;
    }

    fn onErrored(self: *LoadEvents, stream: *VideoStream) void {
        _ = stream;
        self.errored += 1;
    }
};

/// Creates a stream and drains the dispatcher until its load finished.
fn loadStream(f: *Fixture, path: []const u8, cache_dir: ?[]const u8, events: *LoadEvents) !*VideoStream {
    const stream = try VideoStream.create(testing.allocator, f.context(cache_dir), path);
    errdefer stream.release();
    try events.connect(stream);
    // The load may finish before the recorder is connected, so the stream's
    // own state decides when to stop.
    var tries: usize = 0;
    while (tries < 5_000) : (tries += 1) {
        _ = f.queue.drain();
        if (stream.isReady() or stream.hasFailed()) return stream;
        Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return error.LoadTimeout;
}

test "loading the sample yields its video properties" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try loadStream(&f, path, null, &events);
    defer {
        events.disconnect(stream);
        stream.release();
    }

    try testing.expectEqual(@as(usize, 1), events.loaded);
    try testing.expectEqual(@as(usize, 0), events.errored);
    try testing.expect(stream.isReady());
    try testing.expectEqualStrings(path, stream.path);
    try testing.expectEqual(@as(u32, 64), try stream.width());
    try testing.expectEqual(@as(u32, 48), try stream.height());
    try testing.expect((Ratio{ .num = 24000, .den = 1001 }).eql(try stream.frameRate()));
    try testing.expect((Ratio{ .num = 1, .den = 1 }).eql(try stream.aspectRatio()));
    try testing.expectEqual(@as(f64, 1.0), try stream.aspectRatioFloat());

    const frame_pts = try stream.timecodes();
    try testing.expectEqual(@as(usize, 48), frame_pts.len);
    for (frame_pts, 0..) |pts, index| try testing.expectEqual(expectedTimecode(index), pts);
    try testing.expectEqualSlices(usize, &.{ 0, 12, 24, 36 }, try stream.keyframes());
    try testing.expectEqual(@as(i64, 0), try stream.minPts());
    try testing.expectEqual(expectedTimecode(47), try stream.maxPts());

    // Alignment works against the real timecodes, too.
    try testing.expectEqual(@as(i64, 0), try stream.alignPtsToPrevFrame(5));
    try testing.expectEqual(expectedTimecode(1), try stream.alignPtsToNextFrame(5));
    try testing.expectEqual(@as(i64, 0), try stream.frameIdxFromPts(0.0));
    try testing.expectEqual(@as(i64, 47), try stream.frameIdxFromPts(@floatFromInt(try stream.maxPts())));
}

test "get_frame returns packed rgb pixels and rejects bad indexes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try loadStream(&f, path, null, &events);
    defer {
        events.disconnect(stream);
        stream.release();
    }

    const frame = try testing.allocator.alloc(u8, 64 * 48 * 3);
    defer testing.allocator.free(frame);
    try stream.getFrame(5, 64, 48, frame);
    try testing.expect(!std.mem.allEqual(u8, frame, 0));
    var saw_color = false;
    var i: usize = 0;
    while (i < frame.len) : (i += 3) {
        if (frame[i] != frame[i + 1] or frame[i + 1] != frame[i + 2]) saw_color = true;
    }
    try testing.expect(saw_color);

    // The video band decodes single-pixel-wide columns.
    const column = try testing.allocator.alloc(u8, 30 * 3);
    defer testing.allocator.free(column);
    try stream.getFrame(0, 1, 30, column);
    try testing.expect(!std.mem.allEqual(u8, column, 0));

    try testing.expectError(error.BadFrame, stream.getFrame(48, 64, 48, frame));
    try testing.expectEqualStrings("bad frame", stream.lastMessage());
    try testing.expectError(error.InvalidArgument, stream.getFrame(0, 64, 48, frame[0 .. frame.len - 1]));
}

test "screenshot writes a png with and without subtitles" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const plain = try std.fs.path.join(testing.allocator, &.{ dir, "plain.png" });
    defer testing.allocator.free(plain);
    const with_subs = try std.fs.path.join(testing.allocator, &.{ dir, "subs.png" });
    defer testing.allocator.free(with_subs);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try loadStream(&f, path, null, &events);
    defer {
        events.disconnect(stream);
        stream.release();
    }

    // A subtitle that covers the whole frame in a bright colour, so the burnt
    // in version must differ from the plain one.
    try f.subs.restoreFromString(
        \\[Script Info]
        \\ScriptType: v4.00+
        \\PlayResX: 64
        \\PlayResY: 48
        \\
        \\[V4+ Styles]
        \\Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        \\Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,-1,0,0,0,100,100,0,0,1,2,0,7,0,0,0,1
        \\
        \\[Events]
        \\Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
        \\Dialogue: 0,0:00:00.00,0:00:02.00,Default,,0,0,0,,XXXXXX
        \\
    );

    // `pts` is aligned to the previous frame first; without subtitles the
    // file is just the decoded frame at the source resolution.
    try stream.screenshot(5, plain, false, null, null);
    const plain_png = try tmp.dir.readFileAlloc(testing.io, "plain.png", testing.allocator, .limited(1 << 22));
    defer testing.allocator.free(plain_png);
    try testing.expectEqualSlices(u8, &media.png.signature, plain_png[0..8]);
    // IHDR follows the signature: width, height, bit depth, colour type.
    try testing.expectEqual(@as(u32, 64), std.mem.readInt(u32, plain_png[16..20], .big));
    try testing.expectEqual(@as(u32, 48), std.mem.readInt(u32, plain_png[20..24], .big));
    try testing.expectEqual(@as(u8, 2), plain_png[25]); // colour type: RGB

    // An explicit size is honoured (`width` given, height follows the ratio).
    try stream.screenshot(5, plain, false, 32, null);
    const scaled = try tmp.dir.readFileAlloc(testing.io, "plain.png", testing.allocator, .limited(1 << 22));
    defer testing.allocator.free(scaled);
    try testing.expectEqual(@as(u32, 32), std.mem.readInt(u32, scaled[16..20], .big));
    try testing.expectEqual(@as(u32, 24), std.mem.readInt(u32, scaled[20..24], .big));

    // With subtitles the PNG differs from the plain frame (the subtitle text
    // is painted over it), and it is still a valid RGB PNG of that size.
    try stream.screenshot(5, with_subs, true, null, null);
    const subs_png = try tmp.dir.readFileAlloc(testing.io, "subs.png", testing.allocator, .limited(1 << 22));
    defer testing.allocator.free(subs_png);
    try testing.expectEqualSlices(u8, &media.png.signature, subs_png[0..8]);
    try testing.expectEqual(@as(u32, 64), std.mem.readInt(u32, subs_png[16..20], .big));
    try testing.expectEqual(@as(u32, 48), std.mem.readInt(u32, subs_png[20..24], .big));
    try testing.expect(!std.mem.eql(u8, plain_png, subs_png));

    // A zero resolution is rejected before anything is written.
    try testing.expectError(error.BadResolution, stream.screenshot(5, plain, false, 0, 0));
}

test "loading a missing file errors with the Python log message" {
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
    const stream = try loadStream(&f, missing, null, &events);
    defer {
        events.disconnect(stream);
        stream.release();
    }

    try testing.expectEqual(@as(usize, 1), events.errored);
    try testing.expectEqual(@as(usize, 0), events.loaded);
    try testing.expect(!stream.isReady());
    try testing.expectError(error.VideoStreamUnavailable, stream.maxPts());
}

test "the video index is cached in cache_dir" {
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
        const stream = try loadStream(&f, path, cache_dir, &events);
        defer {
            events.disconnect(stream);
            stream.release();
        }
        try testing.expectEqual(@as(usize, 1), events.loaded);
    }

    const expected = try media.ffms.cachePath(testing.allocator, testing.io, path, cache_dir);
    defer testing.allocator.free(expected);
    try Io.Dir.cwd().access(testing.io, expected, .{});
}

test "compositeSubtitles blends with the subtitle alpha" {
    const gpa = testing.allocator;
    // A 3x2 frame and an RGBA subtitle layer with varying coverage: fully
    // transparent, half transparent, fully opaque, and premultiplied colours.
    const width: u32 = 3;
    const height: u32 = 2;
    const pixels: usize = @as(usize, width) * height;
    const frame = try gpa.alloc(u8, pixels * 3);
    defer gpa.free(frame);
    const subs = try gpa.alloc(u8, pixels * 4);
    defer gpa.free(subs);
    const out = try gpa.alloc(u8, pixels * 3);
    defer gpa.free(out);

    for (frame, 0..) |*slot, i| slot.* = @intCast(20 + i * 11);
    for (0..pixels) |i| {
        // Premultiplied RGBA: the colour is already scaled by the coverage.
        const alpha: u32 = @intCast((i * 51) % 256);
        subs[i * 4 + 0] = @intCast(@as(u32, 200) * alpha / 255);
        subs[i * 4 + 1] = @intCast(@as(u32, 100) * alpha / 255);
        subs[i * 4 + 2] = @intCast(@as(u32, 50) * alpha / 255);
        subs[i * 4 + 3] = @intCast(alpha);
    }

    try compositeSubtitles(gpa, width, height, frame, subs, out);

    for (0..pixels) |i| {
        const alpha: u32 = subs[i * 4 + 3];
        for (0..3) |channel| {
            const source: u32 = subs[i * 4 + channel];
            const target: u32 = frame[i * 3 + channel];
            // Premultiplied "over" onto an opaque backdrop:
            // out = src + dst * (1 - alpha). pixman rounds, the reference
            // truncates, so allow one step.
            const expected: u32 = source + target * (255 - alpha) / 255;
            try testing.expect(@abs(@as(i32, out[i * 3 + channel]) - @as(i32, @intCast(expected))) <= 1);
        }
    }

    // A fully transparent layer leaves the frame untouched; a fully opaque one
    // replaces it.
    @memset(subs, 0);
    try compositeSubtitles(gpa, width, height, frame, subs, out);
    try testing.expectEqualSlices(u8, frame, out);
    for (0..pixels) |i| {
        subs[i * 4 + 0] = 11;
        subs[i * 4 + 1] = 22;
        subs[i * 4 + 2] = 33;
        subs[i * 4 + 3] = 255;
    }
    try compositeSubtitles(gpa, width, height, frame, subs, out);
    for (0..pixels) |i| {
        try testing.expectEqual(@as(u8, 11), out[i * 3 + 0]);
        try testing.expectEqual(@as(u8, 22), out[i * 3 + 1]);
        try testing.expectEqual(@as(u8, 33), out[i * 3 + 2]);
    }
}

test "screenshot burns the subtitle into the frame" {
    // The reporter's ASS file: PlayRes 640x360 over a 64x48 sample, a bottom
    // aligned white event with a dark outline, screenshotted at 640x480.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeSample(tmp.dir, testing.allocator);
    defer testing.allocator.free(path);
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const plain = try std.fs.path.join(testing.allocator, &.{ dir, "plain.png" });
    defer testing.allocator.free(plain);
    const burnt = try std.fs.path.join(testing.allocator, &.{ dir, "burnt.png" });
    defer testing.allocator.free(burnt);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var events: LoadEvents = .{};
    const stream = try loadStream(&f, path, null, &events);
    defer {
        events.disconnect(stream);
        stream.release();
    }

    try f.subs.restoreFromString(
        \\[Script Info]
        \\ScriptType: v4.00+
        \\PlayResX: 640
        \\PlayResY: 360
        \\
        \\[V4+ Styles]
        \\Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        \\Style: Default,DejaVu Sans,40,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,1,2,10,10,20,1
        \\
        \\[Events]
        \\Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
        \\Dialogue: 0,0:00:00.50,0:00:01.20,Default,Bob,0,0,0,,Second line
        \\
    );

    try stream.screenshot(700, plain, false, 640, null);
    try stream.screenshot(700, burnt, true, 640, null);

    const plain_png = try tmp.dir.readFileAlloc(testing.io, "plain.png", testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(plain_png);
    const burnt_png = try tmp.dir.readFileAlloc(testing.io, "burnt.png", testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(burnt_png);

    const plain_pixels = try media.png.decode(testing.allocator, plain_png);
    defer plain_pixels.deinit(testing.allocator);
    const burnt_pixels = try media.png.decode(testing.allocator, burnt_png);
    defer burnt_pixels.deinit(testing.allocator);
    try testing.expectEqual(plain_pixels.width, burnt_pixels.width);
    try testing.expectEqual(plain_pixels.height, burnt_pixels.height);

    // The subtitle sits in the bottom band; count near-white pixels there, the
    // fill colour of the event.
    const top = burnt_pixels.height / 2;
    var near_white_plain: usize = 0;
    var near_white_burnt: usize = 0;
    for (top..burnt_pixels.height) |y| {
        for (0..burnt_pixels.width) |x| {
            const offset = (y * burnt_pixels.width + x) * 3;
            const plain_rgb = plain_pixels.pixels[offset..][0..3];
            const burnt_rgb = burnt_pixels.pixels[offset..][0..3];
            if (plain_rgb[0] > 200 and plain_rgb[1] > 200 and plain_rgb[2] > 200) near_white_plain += 1;
            if (burnt_rgb[0] > 200 and burnt_rgb[1] > 200 and burnt_rgb[2] > 200) near_white_burnt += 1;
        }
    }
    try testing.expect(near_white_burnt > near_white_plain + 500);
}
