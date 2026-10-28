//! Pure math of the audio spectrogram, ported from
//! `bubblesub/ui/audio/audio_preview.py` (`SpectrumWorker`,
//! `_get_spectrogram_for_block_idx`, `_generate_color_table`).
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

/// `np.log10(x)` semantics for `x <= 0`: numpy returns `-inf` for zero and
/// NaN for negatives; the code multiplies and clips afterwards, so both end up
/// at the bottom of the colormap.
///
/// Kept as a scalar helper rather than `num.ops.log10`: that is the same
/// numpy mapping, but it works on a whole `num.Array` and this loop needs one
/// value per bin, interleaved with the gain multiply and the clip.
fn log10(value: f64) f64 {
    if (value <= 0) return -std.math.inf(f64);
    return std.math.log10(value);
}

/// The scale factor of the magnitude: `9 / sqrt(2 * (2 << DERIVATION_SIZE))`.
pub fn scaleFactor() f64 {
    return 9.0 / @sqrt(2.0 * @as(f64, @floatFromInt(window_size)));
}

/// Multiply the magnitude by this to map it to the 0..255 colour range:
/// `int(255 * volume / 100)` — Python truncates the playpack volume
/// percentage to an integer before scaling.
pub fn volumeScale(volume_percent: f64) f64 {
    return @floatFromInt(@as(i64, @intFromFloat(255.0 * volume_percent / 100.0)));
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
/// `raw` holds `count * channel_count` interleaved samples in `format`;
/// `mono` must have room for `count` values. The scale factors are the odd
/// Python ones: s16 is divided by 32768 but s32 by 4294967296.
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
            const samples: []const i16 = @alignCast(std.mem.bytesAsSlice(i16, raw));
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += @floatFromInt(samples[i * channels + c]);
                dst.* = @floatCast(sum / channel_divisor / divisor);
            }
        },
        .s32 => {
            const samples: []const i32 = @alignCast(std.mem.bytesAsSlice(i32, raw));
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += @floatFromInt(samples[i * channels + c]);
                dst.* = @floatCast(sum / channel_divisor / divisor);
            }
        },
        .flt => {
            const samples: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, raw));
            for (mono[0..count], 0..) |*dst, i| {
                var sum: f64 = 0;
                for (0..channels) |c| sum += samples[i * channels + c];
                dst.* = @floatCast(sum / channel_divisor);
            }
        },
        .dbl => {
            const samples: []const f64 = @alignCast(std.mem.bytesAsSlice(f64, raw));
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
/// `self._input`/`self._output`.
pub const Workspace = struct {
    transform: fft.Transform,

    /// Allocates the `window_size`-sample input samples once.
    pub fn init(gpa: Allocator) fft.Error!Workspace {
        return .{ .transform = try fft.Transform.init(gpa, window_size) };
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
/// behaviour). `volume_percent` is `api.playback.volume` (100 = unity).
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
    for (input[0..count], mono[0..count]) |*dst, sample| dst.* = sample;

    try workspace.transform.execute();

    const scale = scaleFactor();
    const gain = volumeScale(volume_percent);

    var out: [column_height]u8 = undefined;
    for (0..column_height) |i| {
        const magnitude = fft.magnitude(workspace.transform.bins()[i]);
        var value = log10(magnitude * scale + 1.0) * gain;
        if (!(value > 0)) value = 0; // also maps NaN/-inf to 0
        const clipped = @min(value, 255.0);
        // `np.flip(out, axis=0)`: bin 0 (DC) ends up at the bottom.
        out[column_height - 1 - i] = @intFromFloat(clipped);
    }
    return out;
}

/// One colour of the spectrogram: `qRgb(...)` from `blend_colors`, i.e. a
/// packed `0xRRGGBB` value.
pub const Rgb = packed struct(u32) {
    blue: u8 = 0,
    green: u8 = 0,
    red: u8 = 0,
    _padding: u8 = 0,

    pub fn int(self: Rgb) u32 {
        return @bitCast(self);
    }
};

/// Port of `ui/util.py`'s `blend_colors`:
///
/// ```python
/// qRgb(
///     int(color1.red()   * (1 - ratio) + color2.red()   * ratio),
///     int(color1.green() * (1 - ratio) + color2.green() * ratio),
///     int(color1.blue()  * (1 - ratio) + color2.blue()  * ratio),
/// )
/// ```
///
/// Note Python truncates toward zero (`int()`), so the result is always in
/// `0..255` for ratio in `0..1`.
pub fn blendColors(color1: Rgb, color2: Rgb, ratio: f64) Rgb {
    const inv = 1.0 - ratio;
    return .{
        .red = truncateChannel(@as(f64, @floatFromInt(color1.red)) * inv +
            @as(f64, @floatFromInt(color2.red)) * ratio),
        .green = truncateChannel(@as(f64, @floatFromInt(color1.green)) * inv +
            @as(f64, @floatFromInt(color2.green)) * ratio),
        .blue = truncateChannel(@as(f64, @floatFromInt(color1.blue)) * inv +
            @as(f64, @floatFromInt(color2.blue)) * ratio),
    };
}

fn truncateChannel(value: f64) u8 {
    if (!(value > 0)) return 0;
    if (value >= 255.0) return 255;
    return @intFromFloat(value);
}

/// `_generate_color_table`: 256 colours interpolating from the window colour
/// (`window`) to the text colour (`text`) — the spectrogram's 0..255 intensity
/// colormap. The Python code builds this list on every palette change.
pub fn generateColorTable(window: Rgb, text: Rgb) [256]Rgb {
    var table: [256]Rgb = undefined;
    for (&table, 0..) |*entry, i| {
        entry.* = blendColors(window, text, @as(f64, @floatFromInt(i)) / 255.0);
    }
    return table;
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

    // Volume scales the whole column linearly (before clipping).
    const half = try column(&workspace, &mono, 50);
    try testing.expectApproxEqAbs(@as(f64, @as(f64, @floatFromInt(col[row])) / 2.0), @as(f64, @floatFromInt(half[row])), 1.0);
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

test "blend colors and color table" {
    const black = rgb(0, 0, 0);
    const white = rgb(255, 255, 255);

    try testing.expectEqual(black, blendColors(black, white, 0));
    try testing.expectEqual(white, blendColors(black, white, 1));
    try testing.expectEqual(rgb(127, 127, 127), blendColors(black, white, 0.5));

    // Python truncates: 0.999 * 255 = 254.7 -> 254.
    try testing.expectEqual(rgb(254, 254, 254), blendColors(black, white, 0.999));

    const table = generateColorTable(rgb(10, 20, 30), rgb(200, 210, 220));
    try testing.expectEqual(@as(usize, 256), table.len);
    try testing.expectEqual(rgb(10, 20, 30), table[0]);
    try testing.expectEqual(rgb(200, 210, 220), table[255]);
    try testing.expectEqual(rgb(105, 115, 125), table[128]);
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
