//! Pure helpers behind the video band in
//! `bubblesub/ui/audio/video_preview.py`.
//!
//! `VideoBandWorker` decodes every frame at `1 × BAND_RESOLUTION` and stores it
//! as a `BAND_RESOLUTION`-pixel-tall RGB column; `VideoPreview._draw_video_band`
//! then maps x positions to frames and blits the columns. Both halves are
//! math-only here so the widget just paints.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ffms = @import("ffms.zig");
const fft = @import("fft.zig");

/// `BAND_RESOLUTION`: height in pixels of the decoded video band column.
pub const band_resolution: u32 = 30;
/// `VIDEO_BAND_SIZE`: the widget's height in the audio panel.
pub const video_band_size: u32 = 10;
/// `CHUNK_SIZE`: frames the worker schedules per task.
pub const chunk_size: usize = 500;

pub const Error = ffms.Error;

/// Bytes of one cached frame column: `BAND_RESOLUTION * 3`.
pub const column_bytes: usize = band_resolution * 3;

/// `frame_idx_from_pts` of a single PTS: the index of the frame containing it.
///
/// ```python
/// ret = np.searchsorted(self.timecodes, pts, "right").astype(np.int32)
/// ret = np.clip(ret - 1, a_min=0 if self.timecodes else -1, a_max=None)
/// ```
///
/// Returns `-1` for a stream without timecodes.
pub fn frameIdxFromPts(timecodes: []const i64, pts: f64) i64 {
    if (timecodes.len == 0) return -1;
    // `np.searchsorted(..., "right")`: first index whose value is > pts.
    const found = std.sort.upperBound(i64, timecodes, pts, compareToFloat);
    const index: i64 = @as(i64, @intCast(found)) - 1;
    return @max(index, 0);
}

/// Order of a frame PTS against a float probe (`np.searchsorted` on an integer
/// array with a float value).
///
/// A NaN probe compares below every timecode, which makes
/// `std.sort.upperBound` return 0 — `std.math.order` would trap on NaN.
fn compareToFloat(pts: f64, timecode: i64) std.math.Order {
    if (std.math.isNan(pts)) return .lt;
    return std.math.order(pts, @as(f64, @floatFromInt(timecode)));
}

/// `current_stream.frame_idx_from_pts(np.linspace(min_pts, max_pts, width))`:
/// one frame index per pixel column. Returns `-1` for every column when the
/// stream has no timecodes (Python's `np.clip(..., a_min=-1)`).
pub fn frameIdxRange(
    gpa: Allocator,
    timecodes: []const i64,
    min_pts: i64,
    max_pts: i64,
    width: usize,
) Allocator.Error![]i64 {
    const out = try gpa.alloc(i64, width);
    errdefer gpa.free(out);
    if (timecodes.len == 0) {
        @memset(out, -1);
        return out;
    }
    const pts_range = try fft.linspace(gpa, @floatFromInt(min_pts), @floatFromInt(max_pts), width);
    defer gpa.free(pts_range);
    for (out, pts_range) |*slot, pts| slot.* = frameIdxFromPts(timecodes, pts);
    return out;
}

/// Cache layout of the video band: `[frame][BAND_RESOLUTION][3]` `u8`, exactly
/// the `np.zeros([len(timecodes), BAND_RESOLUTION, 3])` array the worker
/// keeps (and pickles through `cache.load_cache`/`save_cache`).
pub const Cache = struct {
    gpa: Allocator,
    /// `frame_count * column_bytes` bytes, all zero until frames are decoded.
    pixels: []u8,
    frame_count: usize,

    pub fn init(gpa: Allocator, frame_count: usize) Allocator.Error!Cache {
        const pixels = try gpa.alloc(u8, frame_count * column_bytes);
        @memset(pixels, 0);
        return .{ .gpa = gpa, .pixels = pixels, .frame_count = frame_count };
    }

    pub fn deinit(self: *Cache) void {
        self.gpa.free(self.pixels);
        self.* = undefined;
    }

    /// The column of `frame_idx`, or `null` when out of range.
    pub fn column(self: *const Cache, frame_idx: i64) ?[]const u8 {
        if (frame_idx < 0) return null;
        const index: usize = @intCast(frame_idx);
        if (index >= self.frame_count) return null;
        return self.pixels[index * column_bytes ..][0..column_bytes];
    }

    /// Mutable column, `null` when out of range.
    pub fn columnMut(self: *Cache, frame_idx: i64) ?[]u8 {
        if (frame_idx < 0) return null;
        const index: usize = @intCast(frame_idx);
        if (index >= self.frame_count) return null;
        return self.pixels[index * column_bytes ..][0..column_bytes];
    }

    /// `not np.count_nonzero(cache[frame_idx])` — frames never decoded yet are
    /// all zero, which `_on_video_stream_load` uses to find work.
    pub fn isCached(self: *const Cache, frame_idx: usize) bool {
        const col = self.column(@intCast(frame_idx)) orelse return false;
        return !std.mem.allEqual(u8, col, 0);
    }

    /// Frame indexes that still need decoding, in ascending order
    /// (`_on_video_stream_load`'s `not_cached_frames`).
    pub fn uncachedFrames(self: *const Cache, gpa: Allocator) Allocator.Error![]usize {
        var list: std.ArrayList(usize) = .empty;
        errdefer list.deinit(gpa);
        for (0..self.frame_count) |index| {
            if (!self.isCached(index)) try list.append(gpa, index);
        }
        return list.toOwnedSlice(gpa);
    }
};

/// Decode frame `frame_idx` into its band column.
pub fn grabColumn(source: *ffms.VideoSource, frame_idx: usize, out: []u8) Error!void {
    if (out.len < column_bytes) return error.InvalidArgument;
    // `stream.get_frame(frame_idx, 1, BAND_RESOLUTION)` then
    // `frame.reshape(BAND_RESOLUTION, 3)`.
    try source.getFrameRgb(frame_idx, 1, band_resolution, out[0..column_bytes]);
}

/// Decode a batch of frames into `cache` (`_process_task`). Frames that fail
/// to decode are skipped, exactly like the Python `if frame is None: continue`.
/// Returns whether anything was written.
pub fn grabColumns(source: *ffms.VideoSource, cache: *Cache, frames: []const usize) bool {
    var changed = false;
    for (frames) |frame_idx| {
        const column = cache.columnMut(@intCast(frame_idx)) orelse continue;
        grabColumn(source, frame_idx, column) catch continue;
        changed = true;
    }
    return changed;
}

/// `_draw_video_band`'s pixel loop: for every x, write the cached column of the
/// frame at that x into `pixels` (`[BAND_RESOLUTION][width][3]`, the widget's
/// `self._pixels` before the transpose).
///
/// Columns whose frame has no cached bitmap (or is out of range) are left
/// untouched, like the Python loop that only writes when a cache exists.
pub fn blit(
    pixels: []u8,
    width: usize,
    frame_indexes: []const i64,
    cache: ?*const Cache,
) void {
    const cache_value = cache orelse return;
    for (0..width) |x| {
        const frame_idx = frame_indexes[x];
        const column = cache_value.column(frame_idx) orelse continue;
        for (0..band_resolution) |y| {
            const dst = (y * width + x) * 3;
            if (dst + 3 > pixels.len) return;
            @memcpy(pixels[dst..][0..3], column[y * 3 ..][0..3]);
        }
    }
}

/// `pts_from_x` of `BaseLocalAudioWidget` — the widget's own
/// `int(x * view_size / width + view_start)`.
pub fn ptsFromX(x: f64, width: usize, view_start: i64, view_size: i64) i64 {
    if (width == 0) return view_start;
    const scale = @as(f64, @floatFromInt(view_size)) / @as(f64, @floatFromInt(width));
    return @intFromFloat(x * scale + @as(f64, @floatFromInt(view_start)));
}

/// `pts_to_x`.
pub fn ptsToX(pts: i64, width: usize, view_start: i64, view_size: i64) f64 {
    if (view_size == 0) return 0;
    const scale = @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(view_size));
    return @as(f64, @floatFromInt(pts - view_start)) * scale;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "constants match the python module" {
    try testing.expectEqual(@as(u32, 30), band_resolution);
    try testing.expectEqual(@as(u32, 10), video_band_size);
    try testing.expectEqual(@as(usize, 500), chunk_size);
    try testing.expectEqual(@as(usize, 90), column_bytes);
}

test "frame index from pts" {
    const timecodes = [_]i64{ 0, 42, 83, 125, 167 };
    try testing.expectEqual(@as(i64, 0), frameIdxFromPts(&timecodes, 0));
    try testing.expectEqual(@as(i64, 0), frameIdxFromPts(&timecodes, 41.9));
    try testing.expectEqual(@as(i64, 1), frameIdxFromPts(&timecodes, 42));
    try testing.expectEqual(@as(i64, 1), frameIdxFromPts(&timecodes, 50));
    try testing.expectEqual(@as(i64, 4), frameIdxFromPts(&timecodes, 10000));
    // Before the first frame the clip to 0 applies.
    try testing.expectEqual(@as(i64, 0), frameIdxFromPts(&timecodes, -100));
    // No timecodes at all -> -1.
    try testing.expectEqual(@as(i64, -1), frameIdxFromPts(&.{}, 42));
}

test "frame index range follows linspace" {
    const gpa = testing.allocator;
    const timecodes = [_]i64{ 0, 100, 200, 300 };
    const range = try frameIdxRange(gpa, &timecodes, 0, 300, 4);
    defer gpa.free(range);
    try testing.expectEqualSlices(i64, &.{ 0, 1, 2, 3 }, range);

    const empty = try frameIdxRange(gpa, &.{}, 0, 300, 3);
    defer gpa.free(empty);
    try testing.expectEqualSlices(i64, &.{ -1, -1, -1 }, empty);
}

test "cache layout and uncached frames" {
    const gpa = testing.allocator;
    var cache = try Cache.init(gpa, 3);
    defer cache.deinit();

    try testing.expectEqual(@as(usize, 3 * column_bytes), cache.pixels.len);
    try testing.expect(cache.column(-1) == null);
    try testing.expect(cache.column(3) == null);
    try testing.expect(!cache.isCached(0));

    // Mark frame 1 as decoded.
    const column = cache.columnMut(1).?;
    column[0] = 9;

    const uncached = try cache.uncachedFrames(gpa);
    defer gpa.free(uncached);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, uncached);
}

test "blit copies cached columns into the pixel matrix" {
    const gpa = testing.allocator;
    var cache = try Cache.init(gpa, 2);
    defer cache.deinit();

    const first = cache.columnMut(0).?;
    @memset(first, 0x11);
    const second = cache.columnMut(1).?;
    @memset(second, 0x22);

    const width = 3;
    const pixels_len = band_resolution * width * 3;
    var pixels: [pixels_len]u8 = @splat(0);
    blit(&pixels, width, &.{ 0, 1, 7 }, &cache);

    // x=0 -> frame 0, x=1 -> frame 1, x=2 -> out of range (untouched).
    for (0..band_resolution) |y| {
        for (0..3) |c| {
            try testing.expectEqual(@as(u8, 0x11), pixels[(y * width + 0) * 3 + c]);
            try testing.expectEqual(@as(u8, 0x22), pixels[(y * width + 1) * 3 + c]);
            try testing.expectEqual(@as(u8, 0), pixels[(y * width + 2) * 3 + c]);
        }
    }

    // A missing cache leaves everything black.
    var untouched: [pixels_len]u8 = @splat(0);
    blit(&untouched, width, &.{ 0, 0, 0 }, null);
    try testing.expect(std.mem.allEqual(u8, &untouched, 0));
}

test "pts to x and back" {
    try testing.expectEqual(@as(f64, 0), ptsToX(1000, 100, 1000, 1000));
    try testing.expectEqual(@as(f64, 50), ptsToX(1500, 100, 1000, 1000));
    try testing.expectEqual(@as(f64, 0), ptsToX(1000, 100, 1000, 0));
    try testing.expectEqual(@as(i64, 1500), ptsFromX(50, 100, 1000, 1000));
    try testing.expectEqual(@as(i64, 1000), ptsFromX(0, 0, 1000, 1000));
}
