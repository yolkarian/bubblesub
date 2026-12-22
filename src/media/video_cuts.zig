//! Visual shot-cut detection, intra-shot localized motion ROI, and
//! aspect-preserving RGB crop/resize helpers for video-assisted subtitle timing.
//!
//! Pure pixel/array functions (no FFMS2 or CLI dependency) so unit tests run
//! deterministically on synthetic frames while `VideoStream` and `render-video`
//! feed decoded RGB frames into them.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Downscaled thumbnail size used for fast sequential shot-cut scanning.
pub const thumb_width: u32 = 48;
pub const thumb_height: u32 = 27;

/// One visual shot cut between `frame - 1` and `frame`.
pub const Cut = struct {
    /// First frame index of the new shot.
    frame: usize,
    /// PTS (ms) of the first frame of the new shot.
    pts: i64,
    /// PTS (ms) of the last frame of the previous shot (`frame - 1`).
    prev_pts: i64,
    /// PTS (ms) two frames before the cut (`frame -| 2`), the standard
    /// pre-cut subtitle out-point when timing to shot changes.
    two_frames_before: i64,
    /// Frame-to-frame normalized mean absolute difference in `[0, 1]`.
    score: f32,
};

pub const Options = struct {
    /// Minimum normalized pixel MAD `[0, 1]` to qualify as a hard cut.
    min_mad: f32 = 0.10,
    /// Minimum ratio over the local median MAD (suppresses pans/camera motion).
    min_ratio: f32 = 3.5,
    /// Minimum frames between consecutive cuts (non-maximum suppression).
    min_gap_frames: usize = 10,
};

/// Normalized crop rectangle in `[0, 1]` relative to the source video frame.
pub const CropRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn clamped(self: CropRect) CropRect {
        const x = std.math.clamp(self.x, 0.0, 0.99);
        const y = std.math.clamp(self.y, 0.0, 0.99);
        // `1.0 - 0.99` rounds just below `0.01` in f32, and `clamp` asserts
        // `lower <= upper`: keep the upper bound >= the 0.01 minimum.
        const w = std.math.clamp(self.w, 0.01, @max(0.01, 1.0 - x));
        const h = std.math.clamp(self.h, 0.01, @max(0.01, 1.0 - y));
        return .{ .x = x, .y = y, .w = w, .h = h };
    }
};

/// A localized intra-shot motion region (e.g. moving mouth/face or gesture)
/// expressed as a normalized crop box ready for `render-video --crop`.
pub const MotionBox = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    peak: f32,
};

pub const MotionResult = struct {
    /// Localized intra-shot motion per frame in `[0, 100]` (`0` on frame 0 and
    /// on shot cuts).
    tile_motion: []f32,
    /// Up to 2 highest-activity localized regions across non-cut transitions.
    boxes: []MotionBox,

    pub fn deinit(self: MotionResult, allocator: Allocator) void {
        allocator.free(self.tile_motion);
        allocator.free(self.boxes);
    }
};

/// Normalized mean absolute difference `[0, 1]` between two equal-sized RGB buffers.
pub fn frameMad(a: []const u8, b: []const u8) f32 {
    const n = @min(a.len, b.len);
    if (n == 0) return 0;
    var sum: u64 = 0;
    for (a[0..n], b[0..n]) |pa, pb| {
        sum += if (pa >= pb) pa - pb else pb - pa;
    }
    return @as(f32, @floatFromInt(sum)) / (@as(f32, @floatFromInt(n)) * 255.0);
}

/// Detects hard visual shot cuts from adjacent-frame MAD values.
///
/// `mads[i]` is the MAD between frame `first_frame + i` and
/// `first_frame + i + 1`. Requires both an absolute jump (`min_mad`), strong
/// contrast against the surrounding local median (`min_ratio`), and a sharp
/// single-frame peak over immediate neighbors (rejects sustained pans/fades).
pub fn detectFromMads(
    allocator: Allocator,
    mads: []const f32,
    first_frame: usize,
    timecodes: []const i64,
    options: Options,
) Allocator.Error![]Cut {
    if (mads.len == 0 or timecodes.len < 2) return allocator.alloc(Cut, 0);

    var cuts: std.ArrayList(Cut) = .empty;
    errdefer cuts.deinit(allocator);

    var nbr_buf: [16]f32 = undefined;
    for (mads, 0..) |m, i| {
        if (m < options.min_mad) continue;

        const target_frame = first_frame + i + 1;
        if (target_frame >= timecodes.len) break;

        // Local background MAD in ±8 frames excluding immediate neighbors ±1.
        var nbr_len: usize = 0;
        const lo = i -| 8;
        const hi = @min(mads.len, i + 9);
        for (lo..hi) |j| {
            const dist = if (j >= i) j - i else i - j;
            if (dist <= 1) continue;
            nbr_buf[nbr_len] = mads[j];
            nbr_len += 1;
        }
        const bg = if (nbr_len > 0) medianInPlace(nbr_buf[0..nbr_len]) else 0.0;
        if (m < @max(bg * options.min_ratio, bg + 0.08) and !(m >= 0.30 and m >= bg + 0.16)) continue;

        // Require a crisp single-frame spike over immediate neighbors unless
        // the change is unmistakable (>= 0.28).
        const prev_m = if (i > 0) mads[i - 1] else 0.0;
        const next_m = if (i + 1 < mads.len) mads[i + 1] else 0.0;
        if (m < @max(prev_m, next_m) * 1.5 and m < 0.28) continue;

        const cut: Cut = .{
            .frame = target_frame,
            .pts = timecodes[target_frame],
            .prev_pts = timecodes[target_frame - 1],
            .two_frames_before = timecodes[target_frame -| 2],
            .score = m,
        };

        if (cuts.items.len > 0 and target_frame - cuts.items[cuts.items.len - 1].frame < options.min_gap_frames) {
            if (m > cuts.items[cuts.items.len - 1].score) {
                cuts.items[cuts.items.len - 1] = cut;
            }
        } else {
            try cuts.append(allocator, cut);
        }
    }

    return cuts.toOwnedSlice(allocator);
}

fn medianInPlace(values: []f32) f32 {
    if (values.len == 0) return 0;
    std.mem.sort(f32, values, {}, std.sort.asc(f32));
    const mid = values.len / 2;
    if (values.len % 2 == 1) return values[mid];
    return 0.5 * (values[mid - 1] + values[mid]);
}

/// Measures localized intra-shot motion (such as lip-flap or head/hand
/// movement against a relatively steady background) across a sequence of
/// equal-sized RGB frames.
pub fn analyzeMotion(
    allocator: Allocator,
    frames: []const []const u8,
    width: u32,
    height: u32,
) Allocator.Error!MotionResult {
    const grid_x: usize = 16;
    const grid_y: usize = 9;
    const cell_count = grid_x * grid_y;

    const tile_motion = try allocator.alloc(f32, frames.len);
    errdefer allocator.free(tile_motion);
    @memset(tile_motion, 0);

    if (frames.len < 2 or width < grid_x or height < grid_y) {
        return .{ .tile_motion = tile_motion, .boxes = try allocator.alloc(MotionBox, 0) };
    }

    // Keep top-3 excess readings per cell so brief mouth flips stand out
    // without a single stray compression artifact dominating.
    var top3: [cell_count][3]f32 = @splat(.{ 0, 0, 0 });
    var valid_pairs: usize = 0;

    var cell_mads: [cell_count]f32 = undefined;
    var sorted_mads: [cell_count]f32 = undefined;
    var excess: [cell_count]f32 = undefined;

    for (1..frames.len) |k| {
        const prev = frames[k - 1];
        const curr = frames[k];
        if (prev.len < @as(usize, width) * height * 3 or curr.len < @as(usize, width) * height * 3) continue;

        var global_sum: f64 = 0;
        for (0..grid_y) |ty| {
            const y0 = ty * height / grid_y;
            const y1 = (ty + 1) * height / grid_y;
            for (0..grid_x) |tx| {
                const x0 = tx * width / grid_x;
                const x1 = (tx + 1) * width / grid_x;
                var sum: u64 = 0;
                var count: usize = 0;
                var y = y0;
                while (y < y1) : (y += 1) {
                    const row_off = y * width * 3;
                    var x = x0;
                    while (x < x1) : (x += 1) {
                        const off = row_off + x * 3;
                        inline for (0..3) |c| {
                            const pa = prev[off + c];
                            const pb = curr[off + c];
                            sum += if (pa >= pb) pa - pb else pb - pa;
                        }
                        count += 3;
                    }
                }
                const cm = if (count > 0) @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(count)) else 0;
                cell_mads[ty * grid_x + tx] = cm;
                global_sum += cm;
            }
        }

        const global_mean = global_sum / @as(f64, @floatFromInt(cell_count));
        // Skip shot-cut transitions (> ~10% of full 255 range).
        if (global_mean >= 25.0) continue;
        valid_pairs += 1;

        @memcpy(&sorted_mads, &cell_mads);
        const bg = medianInPlace(&sorted_mads);

        for (0..cell_count) |idx| {
            const ex = @max(0.0, cell_mads[idx] - bg);
            excess[idx] = ex;
            // Insert into per-cell descending top-3.
            if (ex > top3[idx][0]) {
                top3[idx][2] = top3[idx][1];
                top3[idx][1] = top3[idx][0];
                top3[idx][0] = ex;
            } else if (ex > top3[idx][1]) {
                top3[idx][2] = top3[idx][1];
                top3[idx][1] = ex;
            } else if (ex > top3[idx][2]) {
                top3[idx][2] = ex;
            }
        }

        // Peak 2×2 neighborhood excess captures localized face/mouth changes.
        var peak_block: f32 = 0;
        for (0..grid_y - 1) |ty| {
            for (0..grid_x - 1) |tx| {
                const avg = 0.25 * (excess[ty * grid_x + tx] +
                    excess[ty * grid_x + tx + 1] +
                    excess[(ty + 1) * grid_x + tx] +
                    excess[(ty + 1) * grid_x + tx + 1]);
                if (avg > peak_block) peak_block = avg;
            }
        }
        tile_motion[k] = @min(100.0, peak_block * 2.0);
    }

    if (valid_pairs == 0) {
        return .{ .tile_motion = tile_motion, .boxes = try allocator.alloc(MotionBox, 0) };
    }

    const denom: f32 = @floatFromInt(@min(valid_pairs, 3));
    var activity: [cell_count]f32 = undefined;
    for (0..cell_count) |idx| {
        activity[idx] = (top3[idx][0] + top3[idx][1] + top3[idx][2]) / denom;
    }

    var boxes: std.ArrayList(MotionBox) = .empty;
    errdefer boxes.deinit(allocator);
    var picked_cells: [2][2]usize = undefined;
    var picked_count: usize = 0;

    while (picked_count < 2) {
        var best_val: f32 = 1.2; // ignore sub-noise compression jitter
        var best_tx: usize = 0;
        var best_ty: usize = 0;
        var found = false;

        for (0..grid_y) |ty| {
            for (0..grid_x) |tx| {
                const val = activity[ty * grid_x + tx];
                if (val <= best_val) continue;
                var too_close = false;
                for (picked_cells[0..picked_count]) |prev_pick| {
                    const dx = if (tx >= prev_pick[0]) tx - prev_pick[0] else prev_pick[0] - tx;
                    const dy = if (ty >= prev_pick[1]) ty - prev_pick[1] else prev_pick[1] - ty;
                    if (dx <= 3 and dy <= 2) {
                        too_close = true;
                        break;
                    }
                }
                if (too_close) continue;
                best_val = val;
                best_tx = tx;
                best_ty = ty;
                found = true;
            }
        }
        if (!found) break;

        picked_cells[picked_count] = .{ best_tx, best_ty };
        picked_count += 1;

        const cx = (@as(f32, @floatFromInt(best_tx)) + 0.5) / @as(f32, @floatFromInt(grid_x));
        const cy = (@as(f32, @floatFromInt(best_ty)) + 0.5) / @as(f32, @floatFromInt(grid_y));
        const bw: f32 = 0.25;
        const bh: f32 = 0.36;
        const bx = std.math.clamp(cx - bw * 0.5, 0.0, 1.0 - bw);
        const by = std.math.clamp(cy - bh * 0.5, 0.0, 1.0 - bh);
        try boxes.append(allocator, .{
            .x = bx,
            .y = by,
            .w = bw,
            .h = bh,
            .peak = best_val,
        });
    }

    return .{
        .tile_motion = tile_motion,
        .boxes = try boxes.toOwnedSlice(allocator),
    };
}

/// Crops `crop` (normalized `[0, 1]`) out of `src` (`src_w × src_h` RGB24)
/// and scales it bilinearly into `dst` (`dst_w × dst_h` RGB24), preserving the
/// crop's aspect ratio with dark letterboxing when needed.
pub fn cropAndResizeRgb(
    src: []const u8,
    src_w: u32,
    src_h: u32,
    crop: CropRect,
    dst: []u8,
    dst_w: u32,
    dst_h: u32,
) void {
    if (src_w == 0 or src_h == 0 or dst_w == 0 or dst_h == 0) return;

    // Dark letterbox background matching render-audio canvas.
    var p: usize = 0;
    while (p + 3 <= dst.len) : (p += 3) {
        dst[p + 0] = 10;
        dst[p + 1] = 10;
        dst[p + 2] = 14;
    }

    const c = crop.clamped();
    const sx0_f = c.x * @as(f32, @floatFromInt(src_w));
    const sy0_f = c.y * @as(f32, @floatFromInt(src_h));
    const sw_f = @max(1.0, c.w * @as(f32, @floatFromInt(src_w)));
    const sh_f = @max(1.0, c.h * @as(f32, @floatFromInt(src_h)));

    // Fit `(sw_f, sh_f)` inside `(dst_w, dst_h)` without distortion.
    const dst_wf: f32 = @floatFromInt(dst_w);
    const dst_hf: f32 = @floatFromInt(dst_h);
    const scale = @min(dst_wf / sw_f, dst_hf / sh_f);
    // Guard against NaN/inf from extreme inputs before converting to u32.
    const raw_ow = sw_f * scale;
    const raw_oh = sh_f * scale;
    const out_w: u32 = if (std.math.isFinite(raw_ow) and raw_ow >= 1.0)
        @min(dst_w, @as(u32, @intFromFloat(@round(@min(raw_ow, dst_wf)))))
    else
        1;
    const out_h: u32 = if (std.math.isFinite(raw_oh) and raw_oh >= 1.0)
        @min(dst_h, @as(u32, @intFromFloat(@round(@min(raw_oh, dst_hf)))))
    else
        1;
    const ox = (dst_w - out_w) / 2;
    const oy = (dst_h - out_h) / 2;

    const max_sx: f32 = @floatFromInt(src_w - 1);
    const max_sy: f32 = @floatFromInt(src_h - 1);

    for (0..out_h) |dy| {
        const v = (@as(f32, @floatFromInt(dy)) + 0.5) / @as(f32, @floatFromInt(out_h));
        const sy = std.math.clamp(sy0_f + v * sh_f - 0.5, 0.0, max_sy);
        const y0: usize = @intFromFloat(@floor(sy));
        const y1: usize = @min(src_h - 1, y0 + 1);
        const fy = sy - @as(f32, @floatFromInt(y0));

        const dst_row = (@as(usize, oy) + dy) * dst_w * 3;
        for (0..out_w) |dx| {
            const u = (@as(f32, @floatFromInt(dx)) + 0.5) / @as(f32, @floatFromInt(out_w));
            const sx = std.math.clamp(sx0_f + u * sw_f - 0.5, 0.0, max_sx);
            const x0: usize = @intFromFloat(@floor(sx));
            const x1: usize = @min(src_w - 1, x0 + 1);
            const fx = sx - @as(f32, @floatFromInt(x0));

            const p00 = (y0 * src_w + x0) * 3;
            const p10 = (y0 * src_w + x1) * 3;
            const p01 = (y1 * src_w + x0) * 3;
            const p11 = (y1 * src_w + x1) * 3;
            const out_off = dst_row + (@as(usize, ox) + dx) * 3;

            const w00 = (1.0 - fx) * (1.0 - fy);
            const w10 = fx * (1.0 - fy);
            const w01 = (1.0 - fx) * fy;
            const w11 = fx * fy;

            inline for (0..3) |ch| {
                const val = @as(f32, @floatFromInt(src[p00 + ch])) * w00 +
                    @as(f32, @floatFromInt(src[p10 + ch])) * w10 +
                    @as(f32, @floatFromInt(src[p01 + ch])) * w01 +
                    @as(f32, @floatFromInt(src[p11 + ch])) * w11;
                dst[out_off + ch] = @intFromFloat(std.math.clamp(@round(val), 0.0, 255.0));
            }
        }
    }
}

/// Copies a `src_w × src_h` RGB24 image into `dst` (`dst_w × dst_h`) at `(dst_x, dst_y)`.
pub fn blitRgb(
    dst: []u8,
    dst_w: u32,
    dst_h: u32,
    dst_x: u32,
    dst_y: u32,
    src: []const u8,
    src_w: u32,
    src_h: u32,
) void {
    const copy_w = @min(src_w, dst_w -| dst_x);
    const copy_h = @min(src_h, dst_h -| dst_y);
    if (copy_w == 0 or copy_h == 0) return;
    const row_bytes = @as(usize, copy_w) * 3;
    for (0..copy_h) |y| {
        const s_off = y * @as(usize, src_w) * 3;
        const d_off = ((@as(usize, dst_y) + y) * @as(usize, dst_w) + dst_x) * 3;
        @memcpy(dst[d_off..][0..row_bytes], src[s_off..][0..row_bytes]);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "detectFromMads finds hard cuts and rejects sustained camera pans" {
    const gpa = testing.allocator;
    // 30 frames at ~42 ms spacing (24 fps).
    var timecodes: [30]i64 = undefined;
    for (&timecodes, 0..) |*t, i| t.* = @intCast(i * 42);

    var mads: [29]f32 = @splat(0.01);
    // Hard cut entering frame 10 (transition index 9).
    mads[9] = 0.21;
    // Sustained pan across transitions 17..23 (all ~0.14): must NOT trigger a cut.
    for (17..24) |i| mads[i] = 0.14;
    // Double flash at frames 26 & 27: NMS keeps stronger frame 27.
    mads[25] = 0.30;
    mads[26] = 0.42;

    const cuts = try detectFromMads(gpa, &mads, 0, &timecodes, .{});
    defer gpa.free(cuts);

    try testing.expectEqual(@as(usize, 2), cuts.len);
    try testing.expectEqual(@as(usize, 10), cuts[0].frame);
    try testing.expectEqual(@as(i64, 420), cuts[0].pts);
    try testing.expectEqual(@as(i64, 378), cuts[0].prev_pts);
    try testing.expectEqual(@as(i64, 336), cuts[0].two_frames_before);
    try testing.expectEqual(@as(usize, 27), cuts[1].frame);
    try testing.expectApproxEqAbs(@as(f32, 0.42), cuts[1].score, 1e-4);
}

test "analyzeMotion locates localized mouth flip and skips shot cuts" {
    const gpa = testing.allocator;
    const w: u32 = 64;
    const h: u32 = 36;
    const frame_bytes = @as(usize, w) * h * 3;

    // 6 frames: static background (40,40,40), except frame 2->3->4 toggles a
    // bright patch around (x=16..24, y=12..16) -> normalized ~(0.31, 0.39).
    // Frame 5 is a full-frame shot cut (200,200,200) that must be excluded.
    var raw: [6][frame_bytes]u8 = undefined;
    for (0..5) |f| @memset(&raw[f], 40);
    @memset(&raw[5], 200);

    // Paint mouth opening on frames 2 and 4.
    for ([_]usize{ 2, 4 }) |f| {
        for (12..17) |y| {
            for (16..24) |x| {
                const off = (y * w + x) * 3;
                raw[f][off + 0] = 220;
                raw[f][off + 1] = 100;
                raw[f][off + 2] = 100;
            }
        }
    }

    var slices: [6][]const u8 = undefined;
    for (0..6) |f| slices[f] = &raw[f];

    const res = try analyzeMotion(gpa, &slices, w, h);
    defer res.deinit(gpa);

    try testing.expectEqual(@as(usize, 6), res.tile_motion.len);
    // Frame 1 had zero motion; frame 2 had the mouth open spike; frame 5 (cut) is 0.
    try testing.expectEqual(@as(f32, 0), res.tile_motion[1]);
    try testing.expect(res.tile_motion[2] > 5.0);
    try testing.expectEqual(@as(f32, 0), res.tile_motion[5]);

    try testing.expect(res.boxes.len >= 1);
    const b = res.boxes[0];
    // Box should enclose normalized mouth center (0.31, 0.39).
    try testing.expect(b.x <= 0.31 and b.x + b.w >= 0.31);
    try testing.expect(b.y <= 0.39 and b.y + b.h >= 0.39);
}

test "cropAndResizeRgb extracts target quadrant without stretching" {
    const src_w: u32 = 20;
    const src_h: u32 = 10;
    var src: [src_w * src_h * 3]u8 = @splat(0);
    // Fill bottom-right quadrant (x>=10, y>=5) with bright green.
    for (5..10) |y| {
        for (10..20) |x| {
            const off = (y * src_w + x) * 3;
            src[off + 0] = 10;
            src[off + 1] = 240;
            src[off + 2] = 20;
        }
    }

    const dst_w: u32 = 16;
    const dst_h: u32 = 8;
    var dst: [dst_w * dst_h * 3]u8 = undefined;
    cropAndResizeRgb(&src, src_w, src_h, .{ .x = 0.5, .y = 0.5, .w = 0.5, .h = 0.5 }, &dst, dst_w, dst_h);

    // Center pixel of dst must be bright green.
    const mid = ((dst_h / 2) * dst_w + (dst_w / 2)) * 3;
    try testing.expectEqual(@as(u8, 10), dst[mid + 0]);
    try testing.expectEqual(@as(u8, 240), dst[mid + 1]);
    try testing.expectEqual(@as(u8, 20), dst[mid + 2]);
}

test "CropRect.clamped handles extreme corners without trapping" {
    const corner: CropRect = .{ .x = 0.999, .y = 0.995, .w = 0.9, .h = 0.9 };
    const c = corner.clamped();
    try testing.expect(c.x <= 0.99 and c.y <= 0.99);
    try testing.expect(c.w >= 0.01 and c.h >= 0.01);
    try testing.expect(c.x + c.w <= 1.001 and c.y + c.h <= 1.001);
}
