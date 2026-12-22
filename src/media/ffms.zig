//! Thin, safe wrapper over ffms2 (the C library, imported as `c_ffms`).
//!
//! Port of the parts of the Python `ffms2` binding that bubblesub uses in
//! `api/audio_stream.py` and `api/video_stream.py`:
//!
//! * `Index`/`indexFile` — index a file with every track enabled (audio and
//!   video) and optionally cache the index file on disk;
//! * `Indexer` — the step-by-step form (`track_index_settings`,
//!   `set_progress_callback`, `do_indexing2`);
//! * `VideoSource` — properties, timecodes in milliseconds, keyframe indexes,
//!   RGB frame grabbing;
//! * `AudioSource` — properties and raw sample decoding.
//!
//! Every C call that can fail fills an `FFMS_ErrorInfo` buffer; the message is
//! copied into the `Diagnostic` the caller passed, so the GUI can log the same
//! text the Python code logged. The Zig error alone carries no message.

const std = @import("std");
const c = @import("c_ffms");
const util = @import("util");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    /// `FFMS_ERROR_CANCELLED` — the progress callback aborted indexing.
    Cancelled,
    IndexCreateFailed,
    IndexingFailed,
    IndexReadFailed,
    IndexWriteFailed,
    /// The cached index does not belong to the given source file
    /// (`FFMS_IndexBelongsToFile`).
    IndexMismatch,
    /// The file has no track of the requested type.
    NoSuitableTrack,
    VideoSourceCreateFailed,
    AudioSourceCreateFailed,
    FrameDecodeFailed,
    OutputFormatFailed,
    AudioDecodeFailed,
    /// Python's `ValueError("bad frame")` from `VideoStream.get_frame`.
    BadFrame,
    /// Nonsensical arguments (negative start, short output buffer, …).
    InvalidArgument,
    OutOfMemory,
};

/// Message buffer for one ffms2 call.
///
/// Mirrors `FFMS_ErrorInfo`: ffms2 zeroes the buffer and copies at most
/// `BufferSize - 1` bytes of its message into it.
pub const Diagnostic = struct {
    pub const capacity = 1024;

    buffer: [capacity]u8 = @splat(0),
    len: usize = 0,
    error_type: c_int = 0,
    sub_type: c_int = 0,

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn clear(self: *Diagnostic) void {
        self.len = 0;
        self.error_type = 0;
        self.sub_type = 0;
        self.buffer[0] = 0;
    }

    /// Store `text`, truncating anything that does not fit.
    pub fn set(self: *Diagnostic, text: []const u8) void {
        const len = @min(text.len, capacity - 1);
        @memcpy(self.buffer[0..len], text[0..len]);
        self.buffer[len] = 0;
        self.len = len;
    }

    /// Format a message into the buffer, truncating whatever does not fit.
    pub fn print(self: *Diagnostic, comptime format: []const u8, args: anytype) void {
        var fixed = std.Io.Writer.fixed(self.buffer[0 .. capacity - 1]);
        fixed.print(format, args) catch {};
        self.len = fixed.end;
        self.buffer[self.len] = 0;
    }
};

/// Scratch diagnostic used when the caller does not want the message; one per
/// thread so concurrent load failures cannot clobber each other.
threadlocal var discard_diag: Diagnostic = .{};

/// `FFMS_ErrorInfo` pointing at a `Diagnostic`, plus the error-mapping helper
/// shared by every wrapper call.
const ErrorInfo = struct {
    info: c.FFMS_ErrorInfo,
    diag: *Diagnostic,

    fn init(diag: ?*Diagnostic) ErrorInfo {
        const d = diag orelse &discard_diag;
        d.clear();
        return .{
            .info = .{
                .ErrorType = 0,
                .SubType = 0,
                .BufferSize = @intCast(Diagnostic.capacity),
                .Buffer = &d.buffer,
            },
            .diag = d,
        };
    }

    /// Record the ffms2 message in the diagnostic (if any) and map `ErrorType`
    /// to a Zig error.
    fn fail(self: *ErrorInfo, default: Error) Error {
        const d = self.diag;
        // ffms2 writes its NUL-terminated message straight into
        // `d.buffer`, so the length only has to be measured (copying would
        // alias when the caller did not pass its own diagnostic).
        if (self.info.Buffer != null) {
            const msg = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(self.info.Buffer)), 0);
            if (msg.len > 0) {
                if (@intFromPtr(msg.ptr) == @intFromPtr(&d.buffer)) {
                    d.len = msg.len;
                } else {
                    d.set(msg);
                }
            }
        }
        d.error_type = self.info.ErrorType;
        d.sub_type = self.info.SubType;
        if (self.info.ErrorType == c.FFMS_ERROR_CANCELLED) return error.Cancelled;
        return default;
    }
};

/// Process-wide `FFMS_Init`. ffms2 keeps global state (registered codecs,
/// log level), so it must run exactly once even when several threads index
/// files concurrently. Idempotent.
var init_state = std.atomic.Value(u8).init(0);

pub fn init() void {
    // 0 = untouched, 1 = initializing, 2 = done.
    if (init_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
        c.FFMS_Init(0, 0);
        init_state.store(2, .release);
        return;
    }
    while (init_state.load(.acquire) != 2) std.atomic.spinLoopHint();
}

/// Track type (`FFMS_TrackType`).
pub const TrackType = enum {
    unknown,
    video,
    audio,
    data,
    subtitle,
    attachment,

    fn fromC(value: c_int) TrackType {
        return switch (value) {
            c.FFMS_TYPE_VIDEO => .video,
            c.FFMS_TYPE_AUDIO => .audio,
            c.FFMS_TYPE_DATA => .data,
            c.FFMS_TYPE_SUBTITLE => .subtitle,
            c.FFMS_TYPE_ATTACHMENT => .attachment,
            else => .unknown,
        };
    }

    fn toC(self: TrackType) c_int {
        return switch (self) {
            .unknown => c.FFMS_TYPE_UNKNOWN,
            .video => c.FFMS_TYPE_VIDEO,
            .audio => c.FFMS_TYPE_AUDIO,
            .data => c.FFMS_TYPE_DATA,
            .subtitle => c.FFMS_TYPE_SUBTITLE,
            .attachment => c.FFMS_TYPE_ATTACHMENT,
        };
    }
};

/// Sample format of an audio track (`FFMS_SampleFormat`).
pub const SampleFormat = enum(c_int) {
    u8 = c.FFMS_FMT_U8,
    s16 = c.FFMS_FMT_S16,
    s32 = c.FFMS_FMT_S32,
    flt = c.FFMS_FMT_FLT,
    dbl = c.FFMS_FMT_DBL,

    pub fn byteSize(self: SampleFormat) usize {
        return switch (self) {
            .u8 => 1,
            .s16 => 2,
            .s32, .flt => 4,
            .dbl => 8,
        };
    }

    pub fn isFloat(self: SampleFormat) bool {
        return self == .flt or self == .dbl;
    }

    /// The number Python sees in `source.properties.SampleFormat`.
    pub fn int(self: SampleFormat) c_int {
        return @backingInt(self);
    }
};

/// Map an `FFMS_SampleFormat` integer to `SampleFormat`, `null` when unknown.
fn sampleFormatFromInt(value: c_int) ?SampleFormat {
    return switch (value) {
        c.FFMS_FMT_U8 => .u8,
        c.FFMS_FMT_S16 => .s16,
        c.FFMS_FMT_S32 => .s32,
        c.FFMS_FMT_FLT => .flt,
        c.FFMS_FMT_DBL => .dbl,
        else => null,
    };
}

/// Indexing progress/cancellation hooks.
pub const Progress = struct {
    /// Called with `(current, total)` byte positions during indexing.
    callback: ?*const fn (current: i64, total: i64, ctx: ?*anyopaque) void = null,
    ctx: ?*anyopaque = null,
    /// Polled from the progress callback; setting it aborts indexing with
    /// `error.Cancelled`.
    cancel: ?*std.atomic.Value(bool) = null,

    /// ffms2 callback: returning non-zero cancels indexing.
    fn poll(current: i64, total: i64, ctx: ?*anyopaque) callconv(.c) c_int {
        const self: *Progress = @ptrCast(@alignCast(ctx orelse return 0));
        if (self.cancel) |flag| {
            if (flag.load(.monotonic)) return 1;
        }
        if (self.callback) |cb| cb(current, total, self.ctx);
        return 0;
    }

    fn needsCallback(self: Progress) bool {
        return self.callback != null or self.cancel != null;
    }
};

/// One track as reported by an `Indexer` before indexing.
pub const TrackInfo = struct {
    num: c_int,
    kind: TrackType,
    /// Codec name owned by ffms2; valid while the `Indexer` lives.
    codec_name: []const u8,
};

/// `FFMS_Indexer`: collects per-track settings, then runs the indexing pass.
pub const Indexer = struct {
    /// `null` once the indexer has been consumed by `doIndexing`.
    ptr: ?*c.FFMS_Indexer,
    gpa: Allocator,
    /// `null` once freed; keeps `deinit` idempotent.
    path_z: ?[:0]u8,

    /// Python's `ffms2.Indexer(source_file)`. ffms2 opens the file right away
    /// to read its format headers.
    pub fn open(gpa: Allocator, path: []const u8, diag: ?*Diagnostic) Error!Indexer {
        init();
        const path_z = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(path_z);
        var ei = ErrorInfo.init(diag);
        const ptr = c.FFMS_CreateIndexer(path_z.ptr, &ei.info) orelse
            return ei.fail(error.IndexCreateFailed);
        return .{ .ptr = ptr, .gpa = gpa, .path_z = path_z };
    }

    /// The live indexer handle; calling this after `doIndexing` is a bug.
    fn handle(self: *Indexer) *c.FFMS_Indexer {
        return self.ptr orelse unreachable;
    }

    /// Release the indexer without finishing indexing (`FFMS_CancelIndexing`).
    /// Safe to call twice (and after `doIndexing`, which frees the indexer).
    pub fn deinit(self: *Indexer) void {
        if (self.ptr) |ptr| {
            c.FFMS_CancelIndexing(ptr);
            self.ptr = null;
        }
        if (self.path_z) |path_z| {
            self.gpa.free(path_z);
            self.path_z = null;
        }
    }

    /// Number of tracks in the file (`FFMS_GetNumTracksI`).
    pub fn numTracks(self: *Indexer) usize {
        return @intCast(@max(c.FFMS_GetNumTracksI(self.handle()), 0));
    }

    /// `indexer.track_info_list`: number, type and codec name of every track.
    /// The result is owned by the caller (the codec names are not).
    pub fn trackInfos(self: *Indexer, gpa: Allocator) Error![]TrackInfo {
        const infos = try gpa.alloc(TrackInfo, self.numTracks());
        for (infos, 0..) |*info, n| {
            const num: c_int = @intCast(n);
            const name = c.FFMS_GetCodecNameI(self.handle(), num);
            info.* = .{
                .num = num,
                .kind = TrackType.fromC(c.FFMS_GetTrackTypeI(self.handle(), num)),
                .codec_name = if (name == null) "" else std.mem.sliceTo(name, 0),
            };
        }
        return infos;
    }

    /// `indexer.track_index_settings(track, index, dump)`.
    pub fn trackIndexSettings(self: *Indexer, track: c_int, index: bool) void {
        c.FFMS_TrackIndexSettings(self.handle(), track, @intFromBool(index), 0);
    }

    /// Enable or disable indexing for every track of a given type.
    pub fn trackTypeIndexSettings(self: *Indexer, kind: TrackType, index: bool) void {
        c.FFMS_TrackTypeIndexSettings(self.handle(), kind.toC(), @intFromBool(index), 0);
    }

    /// `indexer.set_progress_callback(...)`. `progress` must stay alive until
    /// `doIndexing` returns.
    pub fn setProgress(self: *Indexer, progress: ?*Progress) void {
        if (progress) |p| {
            c.FFMS_SetProgressCallback(self.handle(), Progress.poll, p);
        } else {
            c.FFMS_SetProgressCallback(self.handle(), null, null);
        }
    }

    /// `indexer.do_indexing2()`: ffms2 frees the indexer, so this consumes it.
    ///
    /// Uses `FFMS_IEH_STOP_TRACK` (the Python default) and indexes whatever
    /// tracks were enabled.
    pub fn doIndexing(self: *Indexer, diag: ?*Diagnostic) Error!Index {
        var ei = ErrorInfo.init(diag);
        // `FFMS_DoIndexing2` frees the indexer even when it fails, so the
        // handle must be forgotten before the error path can touch it again.
        const handle_ptr = self.handle();
        self.ptr = null;
        if (self.path_z) |path_z| {
            self.gpa.free(path_z);
            self.path_z = null;
        }
        const ptr = c.FFMS_DoIndexing2(handle_ptr, c.FFMS_IEH_STOP_TRACK, &ei.info);
        const index = ptr orelse return ei.fail(error.IndexingFailed);
        return .{ .ptr = index };
    }
};

/// `FFMS_Index` handle. bubbling indexes *every* track, so one index serves
/// both the video and the audio source of a file.
pub const Index = struct {
    ptr: *c.FFMS_Index,

    pub fn deinit(self: *Index) void {
        c.FFMS_DestroyIndex(self.ptr);
        self.* = undefined;
    }

    pub fn numTracks(self: *const Index) usize {
        return @intCast(@max(c.FFMS_GetNumTracks(self.ptr), 0));
    }

    /// `index.get_first_indexed_track_of_type(...)`; `error.NoSuitableTrack`
    /// when the file has no such track.
    pub fn getFirstIndexedTrackOfType(self: *const Index, kind: TrackType, diag: ?*Diagnostic) Error!c_int {
        var ei = ErrorInfo.init(diag);
        const track = c.FFMS_GetFirstIndexedTrackOfType(self.ptr, kind.toC(), &ei.info);
        if (track < 0) {
            if (diag) |d| {
                if (d.len == 0) d.set(switch (kind) {
                    .video => "no video track",
                    .audio => "no audio track",
                    else => "no suitable track",
                });
            }
            return error.NoSuitableTrack;
        }
        return track;
    }

    pub fn getFirstVideoTrack(self: *const Index, diag: ?*Diagnostic) Error!c_int {
        return self.getFirstIndexedTrackOfType(.video, diag);
    }

    pub fn getFirstAudioTrack(self: *const Index, diag: ?*Diagnostic) Error!c_int {
        return self.getFirstIndexedTrackOfType(.audio, diag);
    }

    /// `index.belongs_to_file(source_file)`.
    pub fn belongsToFile(self: *const Index, gpa: Allocator, path: []const u8) bool {
        const path_z = gpa.dupeSentinel(u8, path, 0) catch return false;
        defer gpa.free(path_z);
        var ei = ErrorInfo.init(null);
        return c.FFMS_IndexBelongsToFile(self.ptr, path_z.ptr, &ei.info) == 0;
    }

    /// `index.write(index_file)`.
    pub fn write(self: *const Index, gpa: Allocator, index_file: []const u8, diag: ?*Diagnostic) Error!void {
        init();
        const path_z = try gpa.dupeSentinel(u8, index_file, 0);
        defer gpa.free(path_z);
        var ei = ErrorInfo.init(diag);
        if (c.FFMS_WriteIndex(path_z.ptr, self.ptr, &ei.info) != 0)
            return ei.fail(error.IndexWriteFailed);
    }

    /// `FFMS_ReadIndex` plus the `belongs_to_file` check Python's
    /// `Index.read(source_file=...)` performs.
    pub fn read(gpa: Allocator, index_file: []const u8, source_file: ?[]const u8, diag: ?*Diagnostic) Error!Index {
        init();
        const path_z = try gpa.dupeSentinel(u8, index_file, 0);
        defer gpa.free(path_z);
        var ei = ErrorInfo.init(diag);
        const ptr = c.FFMS_ReadIndex(path_z.ptr, &ei.info) orelse
            return ei.fail(error.IndexReadFailed);
        const index: Index = .{ .ptr = ptr };
        errdefer c.FFMS_DestroyIndex(ptr);
        if (source_file) |source| {
            if (!index.belongsToFile(gpa, source)) {
                if (diag) |d| d.set("index does not belong to the source file");
                return error.IndexMismatch;
            }
        }
        return index;
    }

    /// Index `path` with all tracks enabled, reading/writing a cached index
    /// file when `cache_dir` is given.
    pub fn loadOrCreate(gpa: Allocator, io: Io, path: []const u8, cache_dir: ?[]const u8) Error!Index {
        return indexFile(gpa, io, path, cache_dir, null);
    }
};

/// Options for `indexFileOptions`.
pub const IndexOptions = struct {
    /// Directory for the cached `.ffindex` file; `null` disables caching.
    cache_dir: ?[]const u8 = null,
    /// Polled during indexing; setting it aborts with `error.Cancelled`.
    cancel: ?*std.atomic.Value(bool) = null,
    diag: ?*Diagnostic = null,
    progress: ?*const fn (current: i64, total: i64, ctx: ?*anyopaque) void = null,
    progress_ctx: ?*anyopaque = null,
};

/// Index `path` with all tracks enabled.
pub fn indexFile(
    gpa: Allocator,
    io: Io,
    path: []const u8,
    cache_dir: ?[]const u8,
    cancel: ?*std.atomic.Value(bool),
) Error!Index {
    return indexFileOptions(gpa, io, path, .{ .cache_dir = cache_dir, .cancel = cancel });
}

/// Index `path` with all tracks enabled, reusing a cached index file when it
/// still matches the source file.
///
/// Python (`audio_stream._load_audio_source`) does:
///
/// ```python
/// indexer = ffms2.Indexer(str(path))
/// for track in indexer.track_info_list:
///     indexer.track_index_settings(track.num, 1, 0)
/// index = indexer.do_indexing2()
/// ```
pub fn indexFileOptions(gpa: Allocator, io: Io, path: []const u8, opts: IndexOptions) Error!Index {
    init();

    var cache_path: ?[]u8 = null;
    defer if (cache_path) |p| gpa.free(p);

    if (opts.cache_dir) |cache_dir| {
        cache_path = try cachePath(gpa, io, path, cache_dir);
        if (Index.read(gpa, cache_path.?, path, opts.diag)) |cached| {
            return cached;
        } else |_| {
            // Missing, unreadable or stale: (re)index, and overwrite below.
        }
    }

    var progress: Progress = .{
        .callback = opts.progress,
        .ctx = opts.progress_ctx,
        .cancel = opts.cancel,
    };

    var indexer = try Indexer.open(gpa, path, opts.diag);
    errdefer indexer.deinit();
    if (indexer.numTracks() == 0) {
        if (opts.diag) |d| d.set("no tracks found");
        return error.NoSuitableTrack;
    }
    // Python enables indexing for *every* track, so both the audio and the
    // video source can be opened from the resulting index.
    for (0..indexer.numTracks()) |n| indexer.trackIndexSettings(@intCast(n), true);
    if (progress.needsCallback()) indexer.setProgress(&progress);

    var index = try indexer.doIndexing(opts.diag);

    if (cache_path) |cache_file| {
        std.Io.Dir.cwd().createDirPath(io, opts.cache_dir.?) catch {};
        // A failed cache write must not fail the load: the in-memory index is
        // valid, only the next load has to reindex.
        index.write(gpa, cache_file, null) catch {};
    }

    return index;
}

/// Path of the ffms2 index cache file for `path`.
///
/// Mirrors `cache.py`'s naming scheme (`sanitize_file_name(path)` plus a
/// fingerprint): the sanitized absolute path followed by the file size and
/// modification time, so a rebuilt source file can never match a stale index.
/// `FFMS_IndexBelongsToFile` is checked on top of that.
pub fn cachePath(gpa: Allocator, io: Io, path: []const u8, cache_dir: []const u8) Error![]u8 {
    const cwd = std.Io.Dir.cwd();
    const real_path: ?[:0]u8 = cwd.realPathFileAlloc(io, path, gpa) catch null;
    defer if (real_path) |buffer| gpa.free(buffer);
    const absolute: []const u8 = if (real_path) |buffer| buffer else path;

    const stat: ?std.Io.File.Stat = cwd.statFile(io, path, .{}) catch null;
    const size: u64 = if (stat) |s| s.size else 0;
    const mtime_ns: u64 = if (stat) |s| blk: {
        const ns = s.mtime.nanoseconds;
        break :blk if (ns < 0) 0 else @intCast(ns);
    } else 0;

    const sanitized = try util.sanitizeFileName(gpa, absolute);
    defer gpa.free(sanitized);

    return gpa.print("{s}{c}{s}-{d}-{d}-index.ffindex", .{
        cache_dir,
        std.fs.path.sep,
        sanitized,
        size,
        mtime_ns,
    });
}

/// `FFMS_SeekMode` for `VideoSource.open`.
pub const SeekMode = enum(c_int) {
    /// `FFMS_SEEK_LINEAR_NO_RW` — never seeks backwards.
    linear_no_rw = c.FFMS_SEEK_LINEAR_NO_RW,
    /// `FFMS_SEEK_LINEAR`.
    linear = c.FFMS_SEEK_LINEAR,
    /// `FFMS_SEEK_NORMAL` — the Python binding's default.
    normal = c.FFMS_SEEK_NORMAL,
    /// `FFMS_SEEK_UNSAFE`.
    unsafe = c.FFMS_SEEK_UNSAFE,
    /// `FFMS_SEEK_AGGRESSIVE`.
    aggressive = c.FFMS_SEEK_AGGRESSIVE,
};

/// Options for `VideoSource.open`.
pub const VideoOpenOptions = struct {
    /// `FFMS_CreateVideoSource(Threads)`: 0 means one thread per logical CPU
    /// (the Python default).
    num_threads: c_int = 0,
    seek_mode: SeekMode = .normal,
    diag: ?*Diagnostic = null,
};

/// Video decoding source, opened on the first indexed video track.
pub const VideoSource = struct {
    ptr: *c.FFMS_VideoSource,
    gpa: Allocator,
    io: Io,
    /// `source.track.timecodes` in milliseconds, rounded and sorted, exactly
    /// like `VideoStream._got_source` (`sorted(int(round(pts)) for pts in …)`).
    timecodes: []i64,
    /// `sorted(source.track.keyframes[:])`.
    keyframes: []usize,
    fps_num: u32,
    fps_den: u32,
    /// `Fraction(SARNum, SARDen)`, or 1/1 when the file has no SAR.
    sar_num: u32,
    sar_den: u32,
    /// `frame.EncodedWidth` of the first frame.
    width: u32,
    /// `int(frame.EncodedHeight / aspect_ratio)` of the first frame.
    height: u32,
    /// Last `(width, height)` handed to `FFMS_SetOutputFormatV2`: Python keeps
    /// `_last_output_fmt` and only calls `set_output_format` when it changes.
    output_width: u32 = 0,
    output_height: u32 = 0,
    output_set: bool = false,
    /// `_SAMPLER_LOCK` — one decode at a time per source.
    mutex: Io.Mutex = .init,

    /// `ffms2.VideoSource(path, track_number, index)`. The caller opens the
    /// index first (`indexFile`) and keeps it alive for the source's lifetime.
    pub fn open(
        gpa: Allocator,
        io: Io,
        path: []const u8,
        index: *const Index,
        opts: VideoOpenOptions,
    ) Error!VideoSource {
        init();
        const track = try index.getFirstVideoTrack(opts.diag);

        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);

        var ei = ErrorInfo.init(opts.diag);
        const ptr = c.FFMS_CreateVideoSource(
            path_z.ptr,
            track,
            index.ptr,
            opts.num_threads,
            @backingInt(opts.seek_mode),
            &ei.info,
        ) orelse return ei.fail(error.VideoSourceCreateFailed);
        errdefer c.FFMS_DestroyVideoSource(ptr);

        const props_ptr = c.FFMS_GetVideoProperties(ptr);
        if (props_ptr == null) {
            if (opts.diag) |d| d.set("could not read video properties");
            return error.VideoSourceCreateFailed;
        }
        const props = props_ptr[0];

        const timecodes = try readTimecodes(gpa, index.ptr, track, opts.diag);
        errdefer gpa.free(timecodes);
        const keyframes = try readKeyframes(gpa, index.ptr, track, opts.diag);
        errdefer gpa.free(keyframes);

        // Python: `Fraction(SARNum, SARDen) if SARNum and SARDen else 1/1`.
        const has_sar = props.SARNum > 0 and props.SARDen > 0;
        const sar_num: u32 = if (has_sar) @intCast(props.SARNum) else 1;
        const sar_den: u32 = if (has_sar) @intCast(props.SARDen) else 1;
        const aspect = @as(f64, @floatFromInt(sar_num)) / @as(f64, @floatFromInt(sar_den));

        // Python reads the encoded size off frame 0:
        //     self._width = frame.EncodedWidth
        //     self._height = int(frame.EncodedHeight / self.aspect_ratio)
        const frame_ptr = c.FFMS_GetFrame(ptr, 0, &ei.info) orelse
            return ei.fail(error.FrameDecodeFailed);
        const width: u32 = @intCast(@max(frame_ptr[0].EncodedWidth, 0));
        const height: u32 = @intFromFloat(@max(
            @as(f64, @floatFromInt(frame_ptr[0].EncodedHeight)) / aspect,
            0,
        ));

        return .{
            .ptr = ptr,
            .gpa = gpa,
            .io = io,
            .timecodes = timecodes,
            .keyframes = keyframes,
            .fps_num = @intCast(@max(props.FPSNumerator, 0)),
            .fps_den = @intCast(@max(props.FPSDenominator, 0)),
            .sar_num = sar_num,
            .sar_den = sar_den,
            .width = width,
            .height = height,
        };
    }

    pub fn deinit(self: *VideoSource) void {
        c.FFMS_DestroyVideoSource(self.ptr);
        self.gpa.free(self.timecodes);
        self.gpa.free(self.keyframes);
        self.* = undefined;
    }

    /// `Fraction(SARNum, SARDen)` as a float.
    pub fn aspectRatio(self: *const VideoSource) f64 {
        return @as(f64, @floatFromInt(self.sar_num)) / @as(f64, @floatFromInt(self.sar_den));
    }

    /// `stream.min_pts`.
    pub fn minPts(self: *const VideoSource) i64 {
        return if (self.timecodes.len == 0) 0 else self.timecodes[0];
    }

    /// `stream.max_pts`.
    pub fn maxPts(self: *const VideoSource) i64 {
        return if (self.timecodes.len == 0) 0 else self.timecodes[self.timecodes.len - 1];
    }

    /// Grab frame `idx` as tightly packed RGB24 in `out`
    /// (`out.len == width * height * 3`), rescaling with `FFMS_RESIZER_AREA`
    /// like `VideoStream.get_frame`. Thread-safe.
    pub fn getFrameRgb(self: *VideoSource, idx: usize, width: u32, height: u32, out: []u8) Error!void {
        const row_bytes = @as(usize, width) * 3;
        const expected = row_bytes * @as(usize, height);
        if (width == 0 or height == 0) return error.InvalidArgument;
        if (out.len < expected) return error.InvalidArgument;
        if (idx >= self.timecodes.len) return error.BadFrame;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var ei = ErrorInfo.init(null);

        // Python re-sets the output format only when
        // `(pix_fmt, width, height, resizer)` changed, because
        // `FFMS_SetOutputFormatV2` reconfigures swscale.
        if (!self.output_set or self.output_width != width or self.output_height != height) {
            const formats = [_]c_int{ c.FFMS_GetPixFmt("rgb24"), -1 };
            if (c.FFMS_SetOutputFormatV2(
                self.ptr,
                &formats,
                @intCast(width),
                @intCast(height),
                c.FFMS_RESIZER_AREA,
                &ei.info,
            ) != 0) return ei.fail(error.OutputFormatFailed);
            self.output_width = width;
            self.output_height = height;
            self.output_set = true;
        }

        // Python's binding retries a failed decode once ("seems to fail
        // sometimes").
        const frame = c.FFMS_GetFrame(self.ptr, @intCast(idx), &ei.info) orelse
            (c.FFMS_GetFrame(self.ptr, @intCast(idx), &ei.info) orelse
                return ei.fail(error.FrameDecodeFailed));

        const linesize = frame[0].Linesize[0];
        if (linesize < 0) return error.FrameDecodeFailed;
        const stride: usize = @intCast(linesize);
        const data = frame[0].Data[0] orelse return error.FrameDecodeFailed;
        if (stride < row_bytes) return error.FrameDecodeFailed;
        // Python reshapes the plane to `(height, Linesize[0])` and keeps the
        // first `width * 3` bytes of every row.
        for (0..height) |y| {
            @memcpy(
                out[y * row_bytes ..][0..row_bytes],
                data[y * stride ..][0..row_bytes],
            );
        }
    }
};

fn readTimecodes(
    gpa: Allocator,
    index: *c.FFMS_Index,
    track_number: c_int,
    diag: ?*Diagnostic,
) Error![]i64 {
    const track = c.FFMS_GetTrackFromIndex(index, track_number) orelse {
        if (diag) |d| d.set("could not read track from index");
        return error.NoSuitableTrack;
    };
    const num_frames = c.FFMS_GetNumFrames(track);
    if (num_frames <= 0) return gpa.alloc(i64, 0);

    const base = c.FFMS_GetTimeBase(track) orelse {
        if (diag) |d| d.set("could not read track time base");
        return error.NoSuitableTrack;
    };
    const num: f64 = @floatFromInt(base[0].Num);
    const den: f64 = @floatFromInt(base[0].Den);
    if (den == 0) {
        if (diag) |d| d.set("invalid track time base");
        return error.NoSuitableTrack;
    }

    const out = try gpa.alloc(i64, @intCast(num_frames));
    errdefer gpa.free(out);
    // `timecodes[i] = frame_info.PTS * num / den`, then rounded and sorted.
    for (out, 0..) |*slot, n| {
        const info = c.FFMS_GetFrameInfo(track, @intCast(n));
        const pts: i64 = if (info == null) 0 else info[0].PTS;
        slot.* = @intFromFloat(@round(@as(f64, @floatFromInt(pts)) * num / den));
    }
    std.mem.sort(i64, out, {}, std.sort.asc(i64));
    return out;
}

fn readKeyframes(
    gpa: Allocator,
    index: *c.FFMS_Index,
    track_number: c_int,
    diag: ?*Diagnostic,
) Error![]usize {
    const track = c.FFMS_GetTrackFromIndex(index, track_number) orelse {
        if (diag) |d| d.set("could not read track from index");
        return error.NoSuitableTrack;
    };
    const num_frames = c.FFMS_GetNumFrames(track);
    if (num_frames <= 0) return gpa.alloc(usize, 0);

    var frames: std.ArrayList(usize) = .empty;
    errdefer frames.deinit(gpa);
    for (0..@intCast(num_frames)) |n| {
        const info = c.FFMS_GetFrameInfo(track, @intCast(n));
        if (info == null) continue;
        if (info[0].KeyFrame != 0) try frames.append(gpa, n);
    }
    const out = try frames.toOwnedSlice(gpa);
    std.mem.sort(usize, out, {}, std.sort.asc(usize));
    return out;
}

/// `FFMS_AudioDelayModes` for `AudioSource.open`.
pub const DelayMode = enum(c_int) {
    /// `FFMS_DELAY_FIRST_VIDEO_TRACK` — the Python default.
    first_video_track = c.FFMS_DELAY_FIRST_VIDEO_TRACK,
    /// `FFMS_DELAY_TIME_ZERO`.
    time_zero = c.FFMS_DELAY_TIME_ZERO,
    /// `FFMS_DELAY_NO_SHIFT`.
    no_shift = c.FFMS_DELAY_NO_SHIFT,
};

/// Options for `AudioSource.open`.
pub const AudioOpenOptions = struct {
    delay_mode: DelayMode = .first_video_track,
    diag: ?*Diagnostic = null,
};

/// Audio decoding source, opened on the first indexed audio track.
pub const AudioSource = struct {
    ptr: *c.FFMS_AudioSource,
    gpa: Allocator,
    io: Io,
    sample_rate: u32,
    channel_count: u16,
    /// FFmpeg's channel mask (`AV_CH_*` bits, in channel order); 0 when the
    /// file does not say.
    channel_layout: u64,
    bits_per_sample: u16,
    sample_count: i64,
    sample_format: SampleFormat,
    /// `round(source.properties.FirstTime * 1000)`.
    first_time_ms: i64,
    /// `round(source.properties.LastTime * 1000)`.
    last_time_ms: i64,
    /// `_SAMPLER_LOCK` — one decode at a time per source.
    mutex: Io.Mutex = .init,

    pub fn open(
        gpa: Allocator,
        io: Io,
        path: []const u8,
        index: *const Index,
        opts: AudioOpenOptions,
    ) Error!AudioSource {
        init();
        const track = try index.getFirstAudioTrack(opts.diag);

        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);

        var ei = ErrorInfo.init(opts.diag);
        const ptr = c.FFMS_CreateAudioSource(
            path_z.ptr,
            track,
            index.ptr,
            @backingInt(opts.delay_mode),
            &ei.info,
        ) orelse return ei.fail(error.AudioSourceCreateFailed);
        errdefer c.FFMS_DestroyAudioSource(ptr);

        const props_ptr = c.FFMS_GetAudioProperties(ptr);
        if (props_ptr == null) {
            if (opts.diag) |d| d.set("could not read audio properties");
            return error.AudioSourceCreateFailed;
        }
        const props = props_ptr[0];
        const sample_format = sampleFormatFromInt(props.SampleFormat) orelse {
            if (opts.diag) |d| d.print("unknown sample format: {d}", .{props.SampleFormat});
            return error.AudioSourceCreateFailed;
        };

        return .{
            .ptr = ptr,
            .gpa = gpa,
            .io = io,
            .sample_rate = @intCast(@max(props.SampleRate, 0)),
            .channel_count = @intCast(@max(props.Channels, 0)),
            .channel_layout = @bitCast(props.ChannelLayout),
            .bits_per_sample = @intCast(@max(props.BitsPerSample, 0)),
            .sample_count = props.NumSamples,
            .sample_format = sample_format,
            .first_time_ms = @intFromFloat(@round(props.FirstTime * 1000.0)),
            .last_time_ms = @intFromFloat(@round(props.LastTime * 1000.0)),
        };
    }

    pub fn deinit(self: *AudioSource) void {
        c.FFMS_DestroyAudioSource(self.ptr);
        self.* = undefined;
    }

    /// `stream.min_time` (Python's `_min_time`).
    pub fn minTime(self: *const AudioSource) i64 {
        return self.first_time_ms;
    }

    /// `stream.max_time` (Python's `_max_time`).
    pub fn maxTime(self: *const AudioSource) i64 {
        return self.last_time_ms;
    }

    pub fn bytesPerSample(self: *const AudioSource) usize {
        return self.sample_format.byteSize();
    }

    /// Bytes of one frame (all channels).
    pub fn frameBytes(self: *const AudioSource) usize {
        return self.bytesPerSample() * self.channel_count;
    }

    /// Size of the buffer `getSamplesRaw` fills for `count` frames.
    pub fn bufferSize(self: *const AudioSource, count: usize) usize {
        return self.frameBytes() * count;
    }

    /// Decode `count` frames starting at frame `start` into `out`, as native
    /// interleaved samples (`out.len == count * channels * bytes_per_sample`).
    ///
    /// Port of `AudioStream.get_samples`: when `start + count` runs past the
    /// end of the stream the request is shortened; frames that FFMS cannot
    /// deliver (the tail Python never asked for) are zero-filled.
    /// Thread-safe.
    pub fn getSamplesRaw(self: *AudioSource, start: i64, count: usize, out: []u8) Error!void {
        const frame_bytes = self.frameBytes();
        if (start < 0 or frame_bytes == 0) return error.InvalidArgument;
        const total = std.math.mul(usize, count, frame_bytes) catch return error.InvalidArgument;
        if (out.len < total) return error.InvalidArgument;

        const wanted_count: i64 = if (count > std.math.maxInt(i64))
            std.math.maxInt(i64)
        else
            @intCast(count);
        // Python: `if start_frame + count > sample_count:
        //              count = max(0, sample_count - start_frame)`
        const available = self.sample_count - start;
        const wanted: i64 = if (@as(i128, start) + wanted_count > self.sample_count)
            @max(0, available)
        else
            wanted_count;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var ei = ErrorInfo.init(null);
        if (wanted > 0) {
            if (c.FFMS_GetAudio(self.ptr, out.ptr, start, wanted, &ei.info) != 0)
                return ei.fail(error.AudioDecodeFailed);
        }
        const written: usize = @as(usize, @intCast(wanted)) * frame_bytes;
        @memset(out[written..total], 0);
    }

    /// Same as `getSamplesRaw`, but normalized `f32` (`out.len == count *
    /// channel_count`).
    pub fn getSamples(self: *AudioSource, start: i64, count: usize, out: []f32) Error!void {
        const frames = count * self.channel_count;
        if (out.len < frames) return error.InvalidArgument;
        const frame_bytes = self.frameBytes();
        const total = frames * self.bytesPerSample();
        const raw = try self.gpa.alignedAlloc(u8, .@"8", total);
        defer self.gpa.free(raw);
        _ = frame_bytes;
        try self.getSamplesRaw(start, count, raw);
        convertSamples(self.sample_format, raw, out[0..frames]);
    }
};

/// Convert native interleaved samples into `[-1, 1]` `f32`.
///
/// The scale factors are the ones the Python spectrogram code used
/// (`S16 / 32768.0`, `S32 / 4_294_967_296.0` — the latter is Python's quirk,
/// the correct divisor would be 2^31); float formats pass through unchanged.
pub fn convertSamples(format: SampleFormat, raw: []const u8, out: []f32) void {
    const n = out.len;
    switch (format) {
        // Not used by the spectrogram (it rejects `u8`), but a total mapping
        // keeps the function honest.
        .u8 => for (out, 0..) |*dst, i| {
            dst.* = (@as(f32, @floatFromInt(raw[i])) - 128.0) / 128.0;
        },
        .s16 => {
            const samples: []const i16 = @alignCast(std.mem.bytesAsSlice(i16, raw[0 .. n * 2]));
            for (out, samples) |*dst, s| dst.* = @as(f32, @floatFromInt(s)) / 32768.0;
        },
        .s32 => {
            const samples: []const i32 = @alignCast(std.mem.bytesAsSlice(i32, raw[0 .. n * 4]));
            for (out, samples) |*dst, s| dst.* = @as(f32, @floatFromInt(s)) / 4294967296.0;
        },
        .flt => {
            const samples: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, raw[0 .. n * 4]));
            @memcpy(out, samples);
        },
        .dbl => {
            const samples: []const f64 = @alignCast(std.mem.bytesAsSlice(f64, raw[0 .. n * 8]));
            for (out, samples) |*dst, s| dst.* = @floatCast(s);
        },
    }
}

test {
    std.testing.refAllDecls(@This());
}
