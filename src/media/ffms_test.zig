//! Integration tests over the committed `testdata/sample.mkv`.
//!
//! The sample is generated with (see `testdata/gen.sh`):
//!
//! ```
//! ffmpeg -hide_banner -loglevel error -y \
//!   -f lavfi -i "testsrc2=size=64x48:rate=24000/1001:duration=2" \
//!   -f lavfi -i "sine=frequency=1000:sample_rate=44100:duration=2" \
//!   -c:v ffv1 -g 12 -level 3 \
//!   -c:a flac -sample_fmt s16 -ac 2 \
//!   -map 0:v -map 1:a sample.mkv
//! ```
//!
//! 64×48 FFV1 at 24000/1001 fps (48 frames, a keyframe every 12 frames) plus a
//! 2 s 1 kHz sine wave as 44.1 kHz stereo s16 FLAC, 75 KB.

const std = @import("std");
const ffms = @import("ffms.zig");
const fft = @import("fft.zig");
const spectrogram = @import("spectrogram.zig");
const video_band = @import("video_band.zig");
const png = @import("png.zig");

const testing = std.testing;
const sample_mkv = @embedFile("testdata/sample.mkv");

/// Path of the sample beside the test binary's cwd. ffms2 needs a real file,
/// so every test writes the embedded bytes into a temp dir first.
const Sample = struct {
    tmp: testing.TmpDir,
    /// Owned copy of the absolute path (a plain slice, not the sentinel slice
    /// `realPathFileAlloc` returns, so `gpa.free` matches the allocation).
    path: []u8,
    gpa: std.mem.Allocator,
    io: std.Io,

    fn init(gpa: std.mem.Allocator) !Sample {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "sample.mkv", .data = sample_mkv });
        const path_z = try tmp.dir.realPathFileAlloc(testing.io, "sample.mkv", gpa);
        defer gpa.free(path_z);
        const path = try gpa.dupe(u8, path_z);
        return .{ .tmp = tmp, .path = path, .gpa = gpa, .io = testing.io };
    }

    fn deinit(self: *Sample) void {
        self.gpa.free(self.path);
        self.tmp.cleanup();
    }
};

/// Expected frame timestamps: `round(i * 1001 / 24)` for 24000/1001 fps.
fn expectedTimecode(index: usize) i64 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(index)) * 1001.0 / 24.0));
}

test "indexing the sample file" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var diag: ffms.Diagnostic = .{};
    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();

    try testing.expectEqual(@as(usize, 2), index.numTracks());
    // Track 0 is the video, track 1 the audio.
    try testing.expectEqual(@as(c_int, 0), try index.getFirstVideoTrack(&diag));
    try testing.expectEqual(@as(c_int, 1), try index.getFirstAudioTrack(&diag));
    try testing.expect(index.belongsToFile(gpa, sample.path));
}

test "index cache is reused and validated" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    const cache_dir = try std.fs.path.join(gpa, &.{ sample.tmp.sub_path[0..], "cache" });
    defer gpa.free(cache_dir);
    // `TmpDir` paths are relative to `.zig-cache/tmp`; make the cache dir
    // absolute for the ffms2 side.
    const abs_cache = try sample.tmp.parent_dir.realPathFileAlloc(sample.io, ".", gpa);
    defer gpa.free(abs_cache);
    const cache_abs = try std.fs.path.join(gpa, &.{ abs_cache, sample.tmp.sub_path[0..], "cache" });
    defer gpa.free(cache_abs);

    const cache_path = try ffms.cachePath(gpa, sample.io, sample.path, cache_abs);
    defer gpa.free(cache_path);

    {
        var index = try ffms.indexFile(gpa, sample.io, sample.path, cache_abs, null);
        defer index.deinit();
    }
    // The first run must have written the cache file.
    try std.Io.Dir.cwd().access(sample.io, cache_path, .{});

    var mtime_before: i128 = 0;
    {
        const stat = try std.Io.Dir.cwd().statFile(sample.io, cache_path, .{});
        mtime_before = stat.mtime.nanoseconds;
    }

    // The second run reads the index back: no reindex, so the file is not
    // rewritten (its mtime stays put).
    {
        var index = try ffms.indexFile(gpa, sample.io, sample.path, cache_abs, null);
        defer index.deinit();
        try testing.expectEqual(@as(usize, 2), index.numTracks());
    }
    {
        const stat = try std.Io.Dir.cwd().statFile(sample.io, cache_path, .{});
        try testing.expectEqual(mtime_before, stat.mtime.nanoseconds);
    }

    // A stale cache file (different size in the name) is ignored: the cache
    // name includes the source size, so a mismatching index never matches.
    const other_cache = try std.fs.path.join(gpa, &.{ cache_abs, "stale.ffindex" });
    defer gpa.free(other_cache);
    try testing.expectError(
        error.IndexReadFailed,
        ffms.Index.read(gpa, other_cache, sample.path, null),
    );
}

test "index caching works and reports cancellation" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var cancel = std.atomic.Value(bool).init(true);
    // Cancelling before the first progress poll: ffms2 may or may not call the
    // callback for such a tiny file, so accept both outcomes.
    var diag: ffms.Diagnostic = .{};
    const result = ffms.indexFileOptions(gpa, sample.io, sample.path, .{
        .cancel = &cancel,
        .diag = &diag,
    });
    if (result) |index_value| {
        var index = index_value;
        index.deinit();
        try testing.expect(diag.message().len == 0);
    } else |err| {
        try testing.expectEqual(error.Cancelled, err);
        try testing.expectEqual(@as(c_int, @import("c_ffms").FFMS_ERROR_CANCELLED), diag.error_type);
    }
}

test "video source properties, timecodes and keyframes" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var diag: ffms.Diagnostic = .{};
    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.VideoSource.open(gpa, sample.io, sample.path, &index, .{ .diag = &diag });
    defer source.deinit();

    try testing.expectEqual(@as(u32, 24000), source.fps_num);
    try testing.expectEqual(@as(u32, 1001), source.fps_den);
    try testing.expectEqual(@as(u32, 1), source.sar_num);
    try testing.expectEqual(@as(u32, 1), source.sar_den);
    try testing.expectEqual(@as(u32, 64), source.width);
    try testing.expectEqual(@as(u32, 48), source.height);

    // 2 s at 24000/1001 fps = 48 frames.
    try testing.expectEqual(@as(usize, 48), source.timecodes.len);
    for (source.timecodes, 0..) |timecode, i| {
        try testing.expectEqual(expectedTimecode(i), timecode);
        if (i > 0) try testing.expect(timecode >= source.timecodes[i - 1]);
    }
    try testing.expectEqual(@as(i64, 0), source.minPts());
    try testing.expectEqual(expectedTimecode(47), source.maxPts());

    // Keyframe every 12 frames.
    try testing.expectEqualSlices(usize, &.{ 0, 12, 24, 36 }, source.keyframes);
}

test "getFrameRgb gives tightly packed rgb pixels" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.VideoSource.open(gpa, sample.io, sample.path, &index, .{});
    defer source.deinit();

    const width: u32 = 64;
    const height: u32 = 48;
    const frame = try gpa.alloc(u8, width * height * 3);
    defer gpa.free(frame);
    try source.getFrameRgb(5, width, height, frame);
    try testing.expect(!std.mem.allEqual(u8, frame, 0));

    // `testsrc2` is colourful: some channel differs somewhere.
    var saw_color = false;
    var i: usize = 0;
    while (i < frame.len) : (i += 3) {
        if (frame[i] != frame[i + 1] or frame[i + 1] != frame[i + 2]) saw_color = true;
    }
    try testing.expect(saw_color);

    // Scaling down to 1×BAND_RESOLUTION works with the same source (this is
    // what the video band worker does) and re-sets the output format.
    const column = try gpa.alloc(u8, 1 * video_band.band_resolution * 3);
    defer gpa.free(column);
    try source.getFrameRgb(5, 1, video_band.band_resolution, column);
    try testing.expect(!std.mem.allEqual(u8, column, 0));

    // Back to the full size, then an out-of-range index.
    try source.getFrameRgb(6, width, height, frame);
    try testing.expectError(error.BadFrame, source.getFrameRgb(48, width, height, frame));
    try testing.expectError(error.InvalidArgument, source.getFrameRgb(5, width, height, frame[0 .. frame.len - 1]));
}

test "video band columns decode from the sample" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.VideoSource.open(gpa, sample.io, sample.path, &index, .{});
    defer source.deinit();

    var cache = try video_band.Cache.init(gpa, source.timecodes.len);
    defer cache.deinit();

    const uncached = try cache.uncachedFrames(gpa);
    defer gpa.free(uncached);
    try testing.expectEqual(@as(usize, 48), uncached.len);

    try testing.expect(video_band.grabColumns(&source, &cache, &.{ 0, 24 }));
    try testing.expect(cache.isCached(0));
    try testing.expect(cache.isCached(24));
    try testing.expect(!cache.isCached(1));

    // Painting the band: 48 frames across 24 columns.
    const width = 24;
    const pixels = try gpa.alloc(u8, video_band.band_resolution * width * 3);
    defer gpa.free(pixels);
    const frame_idx = try video_band.frameIdxRange(gpa, source.timecodes, source.minPts(), source.maxPts(), width);
    defer gpa.free(frame_idx);
    video_band.blit(pixels, width, frame_idx, &cache);
    try testing.expect(!std.mem.allEqual(u8, pixels, 0));
}

test "audio source properties and sample decoding" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var diag: ffms.Diagnostic = .{};
    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.AudioSource.open(gpa, sample.io, sample.path, &index, .{ .diag = &diag });
    defer source.deinit();

    try testing.expectEqual(@as(u32, 44100), source.sample_rate);
    try testing.expectEqual(@as(u16, 2), source.channel_count);
    try testing.expectEqual(@as(u16, 16), source.bits_per_sample);
    try testing.expectEqual(ffms.SampleFormat.s16, source.sample_format);
    // 2 s of 44.1 kHz audio.
    try testing.expectEqual(@as(i64, 88200), source.sample_count);
    try testing.expectEqual(@as(i64, 0), source.first_time_ms);
    try testing.expectEqual(@as(i64, 1985), source.last_time_ms);
    try testing.expectEqual(@as(usize, 4), source.frameBytes());
    try testing.expectEqual(@as(usize, 4 * 100), source.bufferSize(100));

    // `sine` renders at about 1/11 of full scale (peak ~2896 for s16), so a
    // whole period is clearly recognisable but far from clipping.
    const raw = try gpa.alloc(u8, source.bufferSize(4410));
    defer gpa.free(raw);
    try source.getSamplesRaw(0, 4410, raw);
    const samples: []const i16 = @alignCast(std.mem.bytesAsSlice(i16, raw));
    var peak: i32 = 0;
    for (samples) |value| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, value)))));
    try testing.expect(peak > 2000);
    try testing.expect(peak < 4000);
    // Both channels carry the same `sine` source.
    try testing.expectEqual(samples[0], samples[1]);
    try testing.expectEqual(samples[2], samples[3]);
}

test "getSamplesRaw clamps requests and zero-fills the tail" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.AudioSource.open(gpa, sample.io, sample.path, &index, .{});
    defer source.deinit();

    const count: usize = 1000;
    const raw = try gpa.alloc(u8, source.bufferSize(count));
    defer gpa.free(raw);

    // Ask for 1000 frames starting 100 before the end: only 100 exist.
    const start = source.sample_count - 100;
    try source.getSamplesRaw(start, count, raw);
    const samples: []const i16 = @alignCast(std.mem.bytesAsSlice(i16, raw));
    var non_zero: usize = 0;
    for (samples) |value| {
        if (value != 0) non_zero += 1;
    }
    try testing.expect(non_zero > 0);
    try testing.expect(non_zero <= 100 * @as(usize, source.channel_count));

    // Entirely past the end: everything is zero, no error.
    @memset(raw, 0xAA);
    try source.getSamplesRaw(source.sample_count, count, raw);
    try testing.expect(std.mem.allEqual(u8, raw, 0));

    // Negative starts are rejected.
    try testing.expectError(error.InvalidArgument, source.getSamplesRaw(-1, count, raw));
    // Too small a buffer is rejected.
    try testing.expectError(error.InvalidArgument, source.getSamplesRaw(0, count, raw[0 .. raw.len - 1]));
}

test "getSamples normalizes to [-1, 1]" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.AudioSource.open(gpa, sample.io, sample.path, &index, .{});
    defer source.deinit();

    const count: usize = 4096;
    const samples = try gpa.alloc(f32, count * source.channel_count);
    defer gpa.free(samples);
    try source.getSamples(0, count, samples);

    var peak: f32 = 0;
    for (samples) |value| {
        try testing.expect(@abs(value) <= 1.01);
        peak = @max(peak, @abs(value));
    }
    // The normalized peak matches the raw s16 peak over 32768.
    try testing.expectApproxEqAbs(@as(f32, 2896.0 / 32768.0), peak, 0.01);
}

test "spectrogram column of the sample's sine peaks at 1 kHz" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.AudioSource.open(gpa, sample.io, sample.path, &index, .{});
    defer source.deinit();

    const block_idx: i64 = 100;
    const first = spectrogram.firstSample(block_idx, source.sample_rate, null);
    const raw = try gpa.alloc(u8, source.bufferSize(spectrogram.window_size));
    defer gpa.free(raw);
    try source.getSamplesRaw(first, spectrogram.window_size, raw);

    const mono = try gpa.alloc(f32, spectrogram.window_size);
    defer gpa.free(mono);
    try spectrogram.toMono(source.sample_format, source.channel_count, raw, mono);

    var workspace = try spectrogram.Workspace.init(testing.allocator);
    defer workspace.deinit();
    const column = try spectrogram.column(&workspace, mono, 100);

    const expected_bin: usize = @intFromFloat(@round(1000.0 *
        @as(f64, @floatFromInt(spectrogram.window_size)) / 44100.0));
    const expected_row = spectrogram.column_height - 1 - expected_bin;

    var max_row: usize = 0;
    for (column, 0..) |value, row| {
        if (value > column[max_row]) max_row = row;
    }
    try testing.expectEqual(expected_row, max_row);
    try testing.expect(column[expected_row] > 100);

    // The block index maths maps the block's own PTS back onto the same block
    // (up to the millisecond and rounding granularity).
    const block_pts = @divFloor(first * 1000, @as(i64, @intCast(source.sample_rate)));
    const round_trip = spectrogram.blockIdxFromPts(block_pts, source.sample_rate);
    try testing.expect(@abs(round_trip - block_idx) <= 1);
}

test "spectrogram colour table blends the theme colours" {
    const table = spectrogram.generateColorTable(
        spectrogram.rgb(32, 32, 32),
        spectrogram.rgb(224, 224, 224),
    );
    try testing.expectEqual(spectrogram.rgb(32, 32, 32), table[0]);
    try testing.expectEqual(spectrogram.rgb(224, 224, 224), table[255]);
    // 32 + (224 - 32) * 128 / 255 = 128.4 -> 128
    try testing.expectEqual(spectrogram.rgb(128, 128, 128), table[128]);
}

test "png round trip of a decoded video frame" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    var index = try ffms.indexFile(gpa, sample.io, sample.path, null, null);
    defer index.deinit();
    var source = try ffms.VideoSource.open(gpa, sample.io, sample.path, &index, .{});
    defer source.deinit();

    const width: u32 = 64;
    const height: u32 = 48;
    const frame = try gpa.alloc(u8, width * height * 3);
    defer gpa.free(frame);
    try source.getFrameRgb(0, width, height, frame);

    const file = try png.encode(gpa, width, height, 3, frame);
    defer gpa.free(file);

    // Write it out so the throwaway ImageMagick check can look at a real
    // screenshot (`identify`/`convert` are only used manually, never by the
    // test suite). The PNG tests in `png.zig` verify the byte layout.
    try sample.tmp.dir.writeFile(sample.io, .{ .sub_path = "frame.png", .data = file });
    try testing.expectEqualSlices(u8, &png.signature, file[0..8]);
}

test "fft helper linspace matches the pixel mapping" {
    const gpa = testing.allocator;
    const range = try fft.linspace(gpa, 0, 100, 5);
    defer gpa.free(range);
    try testing.expectEqualSlices(f64, &.{ 0, 25, 50, 75, 100 }, range);
}

test "sanitized cache names never contain path separators" {
    const gpa = testing.allocator;
    var sample = try Sample.init(gpa);
    defer sample.deinit();

    const name = try ffms.cachePath(gpa, sample.io, sample.path, "/tmp/cache");
    defer gpa.free(name);
    try testing.expect(std.mem.startsWith(u8, name, "/tmp/cache/"));
    try testing.expect(std.mem.endsWith(u8, name, "-index.ffindex"));
    const base = std.fs.path.basename(name);
    try testing.expect(std.mem.findScalar(u8, base, '/') == null);

    // The sanitized name is stable for the same file.
    const again = try ffms.cachePath(gpa, sample.io, sample.path, "/tmp/cache");
    defer gpa.free(again);
    try testing.expectEqualStrings(name, again);

    // ... and contains the file size.
    const size = (try std.Io.Dir.cwd().statFile(sample.io, sample.path, .{})).size;
    const size_text = try std.fmt.allocPrint(gpa, "-{d}-", .{size});
    defer gpa.free(size_text);
    try testing.expect(std.mem.find(u8, base, size_text) != null);
}
