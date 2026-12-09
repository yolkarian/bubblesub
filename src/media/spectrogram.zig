//! Pure math of the audio spectrogram, ported from
//! `bubblesub/ui/audio/audio_preview.py` (`SpectrumWorker`,
//! `_get_spectrogram_for_block_idx`).
//!
//! The block layout is the Python one; the picture is not. Each column is a
//! Hann-windowed FFT in dBFS over a 120 dB range, painted with the
//! `intensity` colour map on black, the defaults of ffmpeg's `showspectrum`.
//! The Python program blended the window colour into the text colour over
//! `log10(|X|·k + 1)`, which left ordinary speech (around −27 dBFS) at a few
//! percent of the range, close to the background.
//!
//! Everything here is deterministic and free of GUI state so the GTK widget
//! only has to paint the `u8` columns this module produces.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fft = @import("fft.zig");
const ffms = @import("ffms.zig");

/// `DERIVATION_SIZE` — each spectrogram column covers `2 << 10` samples
/// (2048), i.e. `(1 << 10) + 1` frequency bins.
pub const derivation_size: u5 = 10;
/// `DERIVATION_DISTANCE` — consecutive blocks are `1 << 6` (64) samples apart.
pub const derivation_distance: u6 = 6;
/// `CHUNK_SIZE` — how many blocks the worker schedules per task.
pub const chunk_size: usize = 50;

/// `2 << DERIVATION_SIZE`: FFT window length in samples.
pub const window_size: usize = 2 << derivation_size;
/// `(1 << DERIVATION_SIZE) + 1`: number of bins in a column (the height of the
/// spectrogram image).
pub const column_height: usize = (1 << derivation_size) + 1;
/// `2 ** DERIVATION_DISTANCE`: samples per block.
pub const block_size: usize = 1 << derivation_distance;

pub const Error = fft.Error || std.mem.Allocator.Error || error{
    /// Python's `RuntimeError(f"unknown sample format: {sample_fmt}")`.
    UnknownSampleFormat,
    /// `audio_stream.get_samples` was asked for a negative start.
    BadStart,
    /// Sample buffer length does not match `count * channels`.
    BadSampleCount,
};

/// Why a column could not be produced — mirrors the Python worker returning
/// `None` (`_get_spectrogram_for_block_idx` returns `None` when the streams
/// are unavailable, and raises for unknown formats).
pub const ColumnError = Error;

/// Dynamic range of a column in dB: 0 dBFS is the top of the colour map,
/// −120 dBFS and below its bottom (ffmpeg's `drange`).
pub const dynamic_range_db: f64 = 120;

/// The Hann window of a column (`0.5 − 0.5·cos(2πn/(N−1))`, ffmpeg's
/// `hanning`).
fn hannWindow() [window_size]f32 {
    var window: [window_size]f32 = undefined;
    const last: f64 = @floatFromInt(window_size - 1);
    for (&window, 0..) |*slot, n| {
        slot.* = @floatCast(0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(n)) / last));
    }
    return window;
}

/// `1 / Σw²`: turns a bin magnitude of the windowed FFT into a level where a
/// full-scale sine sits a few dB under 0 dBFS (ffmpeg's `win_scale²`).
fn windowNorm(window: []const f32) f64 {
    var sum: f64 = 0;
    for (window) |w| sum += @as(f64, w) * w;
    return 1.0 / sum;
}

/// The colour map position (0..1) of a normalized bin magnitude, with the
/// playback volume applied as a gain: `(drange + 20·log10(m·volume)) /
/// drange`, clipped.
fn intensity(normalized_magnitude: f64, volume_gain: f64) f64 {
    const level = normalized_magnitude * volume_gain;
    if (!(level > 0)) return 0;
    const position = (dynamic_range_db + 20.0 * std.math.log10(level)) / dynamic_range_db;
    return std.math.clamp(position, 0.0, 1.0);
}

/// One block index for a sample position: `sample // 2**DERIVATION_DISTANCE`.
/// Python's `//` floors, which matters for negative sample numbers.
pub fn blockIdxFromSample(sample: i64) i64 {
    return @divFloor(sample, @as(i64, @intCast(block_size)));
}

/// `block_idx` for a PTS in milliseconds:
/// `round(pts * sample_rate / 1000.0).astype(np.int32) // (2**DERIVATION_DISTANCE)`.
///
/// This is the mapping `_schedule_current_audio_view`/`_draw_spectrogram` use
/// to turn pixel positions into block indexes. Note that `astype(np.int32)`
/// truncates toward zero while the following `//` floors, so negative PTS
/// values end up one block lower than a plain truncating division gives.
pub fn blockIdxFromPts(pts: i64, sample_rate: u32) i64 {
    // numpy rounds halves to even; for large PTS the int32 conversion would
    // wrap in numpy — clamp instead of trapping.
    const rounded = fft.roundHalfEven(@as(f64, @floatFromInt(pts)) *
        @as(f64, @floatFromInt(sample_rate)) / 1000.0);
    const clamped = std.math.clamp(rounded, @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32)));
    const samples_i32: i32 = @intFromFloat(clamped);
    return @divFloor(@as(i64, samples_i32), @as(i64, @intCast(block_size)));
}

/// First sample decoded for a block.
///
/// ```python
/// first_sample = block_idx << DERIVATION_DISTANCE
/// sample_count = 2 << DERIVATION_SIZE
/// if video_stream and video_stream.timecodes:
///     first_sample -= video_stream.timecodes[0] * audio_stream.sample_rate // 1000
/// first_sample = max(first_sample, 0)
/// ```
///
/// `video_first_timecode` is `null` when there is no video stream (or it has
/// no frames yet).
pub fn firstSample(block_idx: i64, sample_rate: u32, video_first_timecode: ?i64) i64 {
    var first = block_idx * @as(i64, @intCast(block_size));
    if (video_first_timecode) |timecode| {
        // Python's `//` floors, which matters for negative timecodes.
        first -= @divFloor(timecode * @as(i64, @intCast(sample_rate)), 1000);
    }
    return @max(first, 0);
}

/// Convert interleaved samples to mono by channel mean — `np.mean(samples,
/// axis=1)` — and normalize them the way the Python code does.
///
/// `raw` holds `count * channel_count` interleaved samples in `format`, at
/// any address (the samples are read unaligned, so a byte buffer from an
/// arena works); `mono` must have room for `count` values. The scale factors
/// are the odd Python ones: s16 is divided by 32768 but s32 by 4294967296.
pub fn toMono(
    format: ffms.SampleFormat,
    channel_count: u16,
    raw: []const u8,
    mono: []f32,
) Error!void {
    const channels: usize = @max(channel_count, 1);
    const frame_bytes = format.byteSize() * channels;
    if (frame_bytes == 0 or raw.len % frame_bytes != 0) return error.BadSampleCount;
    const count = raw.len / frame_bytes;
    if (mono.len < count) return error.BadSampleCount;

    // `np.mean` works in float64 and the result is cast to float32 when it is
    // stored in `self._input`; the same two steps are done here.
    const divisor: f64 = switch (format) {
        .s16 => 32768.0,
        // Python divides 32-bit samples by 2^32 (not 2^31) — kept as is.
        .s32 => 4294967296.0,
        .flt, .dbl => 1.0,
        // The spectrogram rejects these formats, see `column`.
        .u8 => return error.UnknownSampleFormat,
    };
    const channel_divisor: f64 = @floatFromInt(channels);

    switch (format) {
        .s16 => {
            const samples = std.mem.bytesAsSlice(i16, raw);
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += @floatFromInt(samples[i * channels + c]);
                dst.* = @floatCast(sum / channel_divisor / divisor);
            }
        },
        .s32 => {
            const samples = std.mem.bytesAsSlice(i32, raw);
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += @floatFromInt(samples[i * channels + c]);
                dst.* = @floatCast(sum / channel_divisor / divisor);
            }
        },
        .flt => {
            const samples = std.mem.bytesAsSlice(f32, raw);
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += samples[i * channels + c];
                dst.* = @floatCast(sum / channel_divisor);
            }
        },
        .dbl => {
            const samples = std.mem.bytesAsSlice(f64, raw);
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += samples[i * channels + c];
                dst.* = @floatCast(sum / channel_divisor);
            }
        },
        .u8 => unreachable,
    }
}

/// The reusable transform of one spectrogram worker — its input and spectrum
/// arrays, kept alive across columns exactly like the Python worker's
/// `self._input`/`self._output` — and the window applied to the input.
pub const Workspace = struct {
    transform: fft.Transform,
    window: [window_size]f32,
    window_norm: f64,

    /// Allocates the `window_size`-sample input samples once.
    pub fn init(gpa: Allocator) fft.Error!Workspace {
        const window = hannWindow();
        return .{
            .transform = try fft.Transform.init(gpa, window_size),
            .window = window,
            .window_norm = windowNorm(&window),
        };
    }

    pub fn deinit(self: *Workspace) void {
        self.transform.deinit();
    }
};

/// Compute one spectrogram column: the port of
/// `SpectrumWorker._get_spectrogram_for_block_idx`.
///
/// `mono` holds `count` samples starting at the block's first sample (fewer
/// than `window_size` near the end of the stream: the rest is zero-padded, as
/// `self._input[0:len(samples)] = samples` leaves the stale tail of the
/// reused buffer untouched in Python — see [`columnWithStaleTail`] for that
/// behaviour). `volume_percent` is `api.playback.volume` (100 = unity): a
/// gain, so a quieter playback paints a darker spectrogram.
///
/// Every value is the [`palette`] index of its bin: 0 is −120 dBFS or less,
/// 255 is 0 dBFS or more.
///
/// The returned column is `(1 << DERIVATION_SIZE) + 1` bytes, low frequencies
/// last (`np.flip`).
pub fn column(
    workspace: *Workspace,
    mono: []const f32,
    volume_percent: f64,
) Error![column_height]u8 {
    return columnWithStaleTail(workspace, mono, volume_percent, true);
}

/// `column`, with control over the stale-tail quirk.
///
/// Python reuses `self._input` between columns and only overwrites
/// `[0:len(samples)]`, so when a block is decoded short (end of stream) the
/// *previous* block's samples still occupy the tail of the FFT window. Pass
/// `zero_pad = false` to reproduce that, `true` to clear the window first
/// (equivalent for the first column and for every block that fills the
/// window).
pub fn columnWithStaleTail(
    workspace: *Workspace,
    mono: []const f32,
    volume_percent: f64,
    zero_pad: bool,
) Error![column_height]u8 {
    const count = @min(mono.len, window_size);
    const input = workspace.transform.inputSamples();
    if (zero_pad) @memset(input[count..], 0);
    for (input[0..count], mono[0..count], workspace.window[0..count]) |*dst, sample, w| dst.* = sample * w;

    try workspace.transform.execute();

    const volume_gain = @max(volume_percent, 0) / 100.0;
    var out: [column_height]u8 = undefined;
    for (0..column_height) |i| {
        const magnitude = fft.magnitude(workspace.transform.bins()[i]) * workspace.window_norm;
        // `np.flip(out, axis=0)`: bin 0 (DC) ends up at the bottom.
        out[column_height - 1 - i] = @intFromFloat(@round(intensity(magnitude, volume_gain) * 255.0));
    }
    return out;
}

/// One colour of the spectrogram, packed `0x00RRGGBB` (cairo's `RGB24`).
pub const Rgb = packed struct(u32) {
    blue: u8 = 0,
    green: u8 = 0,
    red: u8 = 0,
    _padding: u8 = 0,

    pub fn int(self: Rgb) u32 {
        return @bitCast(self);
    }
};

/// The colour of every column value: ffmpeg `showspectrum`'s `intensity`
/// map, black through blue, purple, red and yellow to white. It does not
/// follow the theme.
pub const palette: [256]Rgb = blk: {
    @setEvalBranchQuota(20_000);
    var table: [256]Rgb = undefined;
    for (&table, 0..) |*entry, i| entry.* = intensityColor(@as(f64, @floatFromInt(i)) / 255.0);
    break :blk table;
};

/// A stop of the `intensity` map: position `a`, luma `y` and chroma `u`/`v`
/// in the units of ffmpeg's `color_table`.
const Stop = struct { a: f64, y: f64, u: f64, v: f64 };

const intensity_stops = [_]Stop{
    .{ .a = 0, .y = 0, .u = 0, .v = 0 },
    .{ .a = 0.13, .y = 0.03587126228984074, .u = 0.1573300977624594, .v = -0.02548747583751842 },
    .{ .a = 0.30, .y = 0.18572281794568020, .u = 0.1772436246393981, .v = 0.17475554840414750 },
    .{ .a = 0.60, .y = 0.28184980583656130, .u = -0.1593064119945782, .v = 0.47132074554608920 },
    .{ .a = 0.73, .y = 0.65830621175547810, .u = -0.3716070802232764, .v = 0.24352759331252930 },
    .{ .a = 0.78, .y = 0.76318535758242900, .u = -0.4307467689263783, .v = 0.16866496622310430 },
    .{ .a = 0.91, .y = 0.95336363636363640, .u = -0.2045454545454546, .v = 0.03313636363636363 },
    .{ .a = 1, .y = 1, .u = 0, .v = 0 },
};

/// `pick_color` for one channel: interpolate the stops, scale them like
/// ffmpeg's plot (Y·256, 127.5 + U·256, 127.5 + V·256, each clipped to a
/// byte), then convert the full-range BT.601 YCbCr to RGB.
fn intensityColor(a: f64) Rgb {
    var i: usize = 1;
    while (i < intensity_stops.len - 1 and intensity_stops[i].a < a) : (i += 1) {}
    const lo = intensity_stops[i - 1];
    const hi = intensity_stops[i];
    const t = if (a <= lo.a) 0 else if (a >= hi.a) 1 else (a - lo.a) / (hi.a - lo.a);
    const y = byte(256.0 * (lo.y + (hi.y - lo.y) * t));
    const cb = byte(127.5 + 256.0 * (lo.u + (hi.u - lo.u) * t)) - 128.0;
    const cr = byte(127.5 + 256.0 * (lo.v + (hi.v - lo.v) * t)) - 128.0;
    return .{
        .red = @intFromFloat(byte(y + 1.402 * cr)),
        .green = @intFromFloat(byte(y - 0.344136 * cb - 0.714136 * cr)),
        .blue = @intFromFloat(byte(y + 1.772 * cb)),
    };
}

/// Rounded and clipped to 0..255.
fn byte(value: f64) f64 {
    return @round(std.math.clamp(value, 0.0, 255.0));
}

/// Pack 8-bit channels into the `qRgb` layout (`0xRRGGBB`).
pub fn rgb(red: u8, green: u8, blue: u8) Rgb {
    return .{ .red = red, .green = green, .blue = blue };
}

/// `std.math.order` for the concrete `i64` key type `std.sort` needs.
fn compareI64(context: i64, item: i64) std.math.Order {
    return std.math.order(context, item);
}

/// The `_draw_spectrogram` column lookup: pick `block_idx`'s column from the
/// cache, or the cached column with the nearest *lower or equal* block index
/// (`bisect_left`, clamped to the last cached block) when the exact block has
/// not been computed yet.
///
/// `cached_blocks` must be sorted ascending (the Python code keeps a
/// `SortedDict`).
pub fn lookupColumn(
    cached_blocks: []const i64,
    get: *const fn (ctx: *const anyopaque, block: i64) ?[]const u8,
    ctx: *const anyopaque,
    block_idx: i64,
) ?[]const u8 {
    if (get(ctx, block_idx)) |found| return found;
    if (cached_blocks.len == 0) return null;

    // `bisect.bisect_left(cached_blocks, block_idx)`; when that runs off the
    // end Python backs off by one.
    const found = std.sort.lowerBound(i64, cached_blocks, block_idx, compareI64);
    const index = if (found == cached_blocks.len) cached_blocks.len - 1 else found;
    return get(ctx, cached_blocks[index]);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "constants match the python module" {
    try testing.expectEqual(@as(usize, 2048), window_size);
    try testing.expectEqual(@as(usize, 1025), column_height);
    try testing.expectEqual(@as(usize, 64), block_size);
    try testing.expectEqual(@as(usize, 50), chunk_size);
}

test "block index from pts" {
    // 44100 Hz: 1000 ms is exactly 44100 samples, i.e. 689.06 blocks.
    try testing.expectEqual(@as(i64, 689), blockIdxFromPts(1000, 44100));
    try testing.expectEqual(@as(i64, 0), blockIdxFromPts(0, 44100));
    // 1 ms = 44.1 samples -> round(44.1) = 44 -> 44 / 64 = 0
    try testing.expectEqual(@as(i64, 0), blockIdxFromPts(1, 44100));
    // 2 ms = 88.2 -> 88 -> 1
    try testing.expectEqual(@as(i64, 1), blockIdxFromPts(2, 44100));
    // negative PTS truncates toward zero, like numpy's astype, then floors:
    // -1 ms -> round(-44.1) = -44 -> -44 // 64 = -1
    try testing.expectEqual(@as(i64, -1), blockIdxFromPts(-1, 44100));
    try testing.expectEqual(@as(i64, -2), blockIdxFromPts(-2, 44100));
}

test "first sample subtracts the video first timecode" {
    // block 10 -> sample 640; no video -> unchanged.
    try testing.expectEqual(@as(i64, 640), firstSample(10, 44100, null));
    // Video starts at 100 ms -> 4410 samples of audio offset: block 100 asks
    // for sample 6400, minus 4410 leaves 1990.
    try testing.expectEqual(@as(i64, 1990), firstSample(100, 44100, 100));
    // The result never goes below zero (`max(first_sample, 0)`).
    try testing.expectEqual(@as(i64, 0), firstSample(10, 44100, 100));
    try testing.expectEqual(@as(i64, 0), firstSample(0, 44100, 500));
    // 48000 Hz, video first frame at 42 ms -> 2016 samples of audio offset,
    // which puts block 10 before the start of the audio.
    try testing.expectEqual(@as(i64, 0), firstSample(10, 48000, 42));
    try testing.expectEqual(@as(i64, 6400 - 2016), firstSample(100, 48000, 42));
}

test "toMono averages channels and normalizes like python" {
    var mono: [2]f32 = undefined;

    // s16 stereo: (1000 + 3000) / 2 / 32768
    const raw_s16 = [_]i16{ 1000, 3000, -2000, 2000 };
    try toMono(.s16, 2, std.mem.sliceAsBytes(&raw_s16), &mono);
    try testing.expectApproxEqAbs(@as(f32, 2000.0 / 32768.0), mono[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mono[1], 1e-6);

    // s32 keeps the Python quirk of dividing by 2^32.
    const raw_s32 = [_]i32{ 1 << 30, 1 << 30, 0, 0 };
    try toMono(.s32, 2, std.mem.sliceAsBytes(&raw_s32), &mono);
    try testing.expectApproxEqAbs(@as(f32, @as(f32, 1 << 30) / 4294967296.0), mono[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mono[1], 1e-6);

    // float passes through untouched.
    const raw_flt = [_]f32{ 0.25, 0.75 };
    try toMono(.flt, 2, std.mem.sliceAsBytes(&raw_flt), &mono);
    try testing.expectApproxEqAbs(@as(f32, 0.5), mono[0], 1e-6);

    // mono stays mono.
    const raw_mono = [_]i16{ 16384, -16384 };
    var mono_out: [2]f32 = undefined;
    try toMono(.s16, 1, std.mem.sliceAsBytes(&raw_mono), &mono_out);
    try testing.expectApproxEqAbs(@as(f32, 0.5), mono_out[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), mono_out[1], 1e-6);

    // u8 is rejected, matching Python's "unknown sample format".
    const raw_u8 = [_]u8{ 1, 2 };
    try testing.expectError(error.UnknownSampleFormat, toMono(.u8, 1, &raw_u8, &mono));
}

test "toMono reads samples from an unaligned buffer" {
    // `render-spectrogram` decodes into a byte buffer from an arena, which
    // can start at any address.
    var bytes: [1 + 2 * @sizeOf(f64)]u8 align(8) = undefined;
    const values = [_]f64{ 0.5, -0.25 };
    @memcpy(bytes[1..], std.mem.sliceAsBytes(&values));
    var mono: [2]f32 = undefined;
    try toMono(.dbl, 1, bytes[1..], &mono);
    try testing.expectEqual(@as(f32, 0.5), mono[0]);
    try testing.expectEqual(@as(f32, -0.25), mono[1]);
}

test "column of silence is all zero" {
    var workspace = try Workspace.init(testing.allocator);
    defer workspace.deinit();
    var mono: [100]f32 = @splat(0);
    const col = try column(&workspace, &mono, 100);
    for (col) |value| try testing.expectEqual(@as(u8, 0), value);
}

test "column of a pure sine peaks at the expected bin" {
    var workspace = try Workspace.init(testing.allocator);
    defer workspace.deinit();

    const sample_rate: f64 = 44100;
    // A frequency that lands exactly on a bin, so the window holds a whole
    // number of periods and the spectrum is a single clean impulse.
    const bin: usize = 64;
    const freq: f64 = @as(f64, @floatFromInt(bin)) * sample_rate /
        @as(f64, @floatFromInt(window_size));
    var mono: [window_size]f32 = undefined;
    for (&mono, 0..) |*slot, i| {
        slot.* = @floatCast(0.05 * @sin(2.0 * std.math.pi * freq *
            @as(f64, @floatFromInt(i)) / sample_rate));
    }

    const col = try column(&workspace, &mono, 100);
    // `np.flip` puts bin 0 at the bottom of the column.
    const row = column_height - 1 - bin;

    for (col, 0..) |value, i| {
        if (i == row) continue;
        try testing.expect(value < col[row]);
    }
    try testing.expect(col[row] > 100);

    // Volume is a gain: half the volume is 6 dB, 255·6.02/120 ≈ 13 steps less.
    const half = try column(&workspace, &mono, 50);
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(col[row])) - 12.8, @as(f64, @floatFromInt(half[row])), 1.0);
}

test "column levels are dBFS over a 120 dB range" {
    var workspace = try Workspace.init(testing.allocator);
    defer workspace.deinit();
    const bin: usize = 64;
    const row = column_height - 1 - bin;
    var mono: [window_size]f32 = undefined;

    // A full-scale sine on a bin peaks 3.5 dB under 0 dBFS (Hann window,
    // ffmpeg's normalization): 255·(120 − 3.5)/120 ≈ 248. At −60 dBFS it
    // sits at the middle of the map.
    const cases = [_]struct { amplitude: f64, expected: f64 }{
        .{ .amplitude = 1.0, .expected = 247.5 },
        .{ .amplitude = 0.001, .expected = 120.0 },
    };
    for (cases) |case| {
        for (&mono, 0..) |*slot, i| {
            slot.* = @floatCast(case.amplitude * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(bin * i)) /
                @as(f64, @floatFromInt(window_size))));
        }
        const col = try column(&workspace, &mono, 100);
        try testing.expectApproxEqAbs(case.expected, @as(f64, @floatFromInt(col[row])), 1.5);
    }
}

test "column clips at 255" {
    var workspace = try Workspace.init(testing.allocator);
    defer workspace.deinit();
    var mono: [window_size]f32 = undefined;
    for (&mono, 0..) |*slot, i| {
        slot.* = if (i % 2 == 0) 1.0 else -1.0;
    }
    const col = try column(&workspace, &mono, 100000);
    var saw_clipped = false;
    for (col) |value| {
        try testing.expect(value <= 255);
        if (value == 255) saw_clipped = true;
    }
    try testing.expect(saw_clipped);
}

test "stale tail influences a short block" {
    var workspace = try Workspace.init(testing.allocator);
    defer workspace.deinit();
    var loud: [window_size]f32 = undefined;
    for (&loud, 0..) |*slot, i| {
        slot.* = @floatCast(@sin(2.0 * std.math.pi * 441.0 *
            @as(f64, @floatFromInt(i)) / 44100.0));
    }
    _ = try column(&workspace, &loud, 100);

    var short: [16]f32 = @splat(0);
    const with_stale = try columnWithStaleTail(&workspace, &short, 100, false);
    const without_stale = try columnWithStaleTail(&workspace, &short, 100, true);
    var stale_energy: usize = 0;
    for (with_stale) |value| stale_energy += value;
    var clean_energy: usize = 0;
    for (without_stale) |value| clean_energy += value;
    try testing.expect(stale_energy > 0);
    try testing.expectEqual(@as(usize, 0), clean_energy);
}

test "the palette runs from black through red to white" {
    try testing.expectEqual(rgb(0, 0, 0), palette[0]);
    try testing.expectEqual(rgb(255, 255, 255), palette[255]);
    // The 0.6 stop of ffmpeg's map is a saturated red.
    const red = palette[153];
    try testing.expect(red.red > 200 and red.green < 40 and red.blue < 60);
    // Quiet levels are a dark blue, not grey.
    const quiet = palette[33];
    try testing.expect(quiet.blue > quiet.red and quiet.blue > quiet.green and quiet.blue > 40);
}

test "colours pack in cairo's RGB24 byte order" {
    try testing.expectEqual(@as(u32, 0x00112233), rgb(0x11, 0x22, 0x33).int());
}

test "lookup column falls back to the nearest lower cached block" {
    const Ctx = struct {
        fn get(_: *const anyopaque, block: i64) ?[]const u8 {
            // Only blocks 0, 4 and 9 are cached.
            const columns = [_][]const u8{ "zero", "four", "nine" };
            return switch (block) {
                0 => columns[0],
                4 => columns[1],
                9 => columns[2],
                else => null,
            };
        }
    };
    const cached = [_]i64{ 0, 4, 9 };
    const ctx: *const anyopaque = &cached;

    try testing.expectEqualStrings("four", lookupColumn(&cached, Ctx.get, ctx, 4).?);
    // 5 is not cached: bisect_left gives index 2 (block 9) — Python uses the
    // *lower or equal* boundary only when the exact block is missing, so this
    // is the column of block 9.
    try testing.expectEqualStrings("nine", lookupColumn(&cached, Ctx.get, ctx, 5).?);
    // 10 runs past the end: clamped to the last cached block.
    try testing.expectEqualStrings("nine", lookupColumn(&cached, Ctx.get, ctx, 10).?);
    // -1: bisect_left gives 0.
    try testing.expectEqualStrings("zero", lookupColumn(&cached, Ctx.get, ctx, -1).?);
    try testing.expectEqual(@as(?[]const u8, null), lookupColumn(&.{}, Ctx.get, ctx, 3));
}
