//! WAV file writer (port of `bubblesub/fmt/wav.py`, which itself comes from
//! SciPy's `scipy.io.wavfile.write`).
//!
//! Only writing is supported: bubblesub uses it to export a selection of the
//! audio stream (`api/audio_stream.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const wave_format_pcm: u16 = 0x0001;
pub const wave_format_ieee_float: u16 = 0x0003;

/// Format of the samples to write.
pub const SampleFormat = enum {
    u8,
    s16,
    s32,
    f32,
    f64,

    pub fn byteSize(self: SampleFormat) u16 {
        return switch (self) {
            .u8 => 1,
            .s16 => 2,
            .s32, .f32 => 4,
            .f64 => 8,
        };
    }

    pub fn isFloat(self: SampleFormat) bool {
        return self == .f32 or self == .f64;
    }

    pub fn formatTag(self: SampleFormat) u16 {
        return if (self.isFloat()) wave_format_ieee_float else wave_format_pcm;
    }
};

/// Why a WAV file could not be written.
pub const WriteError = error{
    /// Python's `ValueError(f"unsupported data type {dtype!r}")`.
    UnsupportedSampleFormat,
    /// Python's `ValueError("data exceeds wave file size limit")`.
    DataTooLarge,
};

/// Writes a single uncompressed WAV file from interleaved samples.
///
/// `samples` is a slice of `i16`, `i32`, `u8` or `f32` (or `f64`) values
/// interleaved per frame; its type decides the file's sample format, like the
/// numpy dtype does in SciPy. Pass `channels = 1` for mono data. The byte
/// layout is identical to `scipy.io.wavfile.write`, including the `fact` chunk
/// for non-integer formats and the RIFF size fixup.
pub fn write(
    w: *std.Io.Writer,
    sample_rate: u32,
    channels: u16,
    samples: anytype,
) (std.Io.Writer.Error || WriteError)!void {
    // Accept slices and (possibly pointer-to) arrays so that both
    // `&[_]i16{…}` and `slice` work.
    const Arg = @TypeOf(samples);
    const T = switch (@typeInfo(Arg)) {
        .pointer => |p| switch (@typeInfo(p.child)) {
            .array => |a| a.child,
            else => p.child,
        },
        .array => |a| a.child,
        else => @compileError("samples must be a slice or an array"),
    };

    const sample_format = comptime sampleFormatOf(T);
    const channel_count: u16 = @max(channels, 1);
    const frame_count = samples.len / channel_count;
    // Samples are written in native byte order; SciPy byte-swaps on
    // big-endian hosts, but no supported target of this program is big-endian.
    comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
    return writeRaw(w, sample_rate, channel_count, sample_format, frame_count, std.mem.sliceAsBytes(samples));
}

/// The sample format matching a sample type.
fn sampleFormatOf(comptime T: type) SampleFormat {
    return switch (T) {
        u8 => .u8,
        i16 => .s16,
        i32 => .s32,
        f32 => .f32,
        f64 => .f64,
        else => @compileError("unsupported sample type " ++ @typeName(T)),
    };
}

/// Writes `frame_count` frames of raw interleaved `sample_format` samples.
pub fn writeRaw(
    w: *std.Io.Writer,
    sample_rate: u32,
    channels: u16,
    sample_format: SampleFormat,
    frame_count: usize,
    samples: []const u8,
) (std.Io.Writer.Error || WriteError)!void {
    const channel_count: u16 = @max(channels, 1);
    const bits_per_sample: u16 = 8 * sample_format.byteSize();
    const bytes_per_sample: u16 = sample_format.byteSize();
    const block_align: u16 = channel_count *% bytes_per_sample;
    const bytes_per_second: u32 = sample_rate *% @as(u32, block_align);
    const data_size: usize = frame_count * @as(usize, block_align);
    std.debug.assert(samples.len >= data_size);

    if (data_size > std.math.maxInt(u32)) return error.DataTooLarge;

    // Everything except the RIFF size and the data size, plus the `data`
    // chunk header, must fit in 32 bits together (Python checks
    // `(len(header_data) - 4 - 4) + (4 + 4 + data.nbytes) > 0xFFFFFFFF`).
    const is_float = sample_format.isFloat();
    const fmt_chunk_size: u32 = if (is_float) 18 else 16;
    const fact_size: usize = if (is_float) 12 else 0;
    const header_size: usize = 12 + 8 + fmt_chunk_size + fact_size;
    const total_after_riff_size: usize = header_size - 8 + 8 + data_size;
    if (total_after_riff_size > std.math.maxInt(u32)) return error.DataTooLarge;

    try w.writeAll("RIFF");
    try w.writeInt(u32, @intCast(total_after_riff_size), .little);
    try w.writeAll("WAVE");

    // fmt chunk
    try w.writeAll("fmt ");
    try w.writeInt(u32, fmt_chunk_size, .little);
    try w.writeInt(u16, sample_format.formatTag(), .little);
    try w.writeInt(u16, channel_count, .little);
    try w.writeInt(u32, sample_rate, .little);
    try w.writeInt(u32, bytes_per_second, .little);
    try w.writeInt(u16, block_align, .little);
    try w.writeInt(u16, bits_per_sample, .little);
    if (is_float) try w.writeInt(u16, 0, .little); // cbSize

    // fact chunk (non-PCM files)
    if (is_float) {
        try w.writeAll("fact");
        try w.writeInt(u32, 4, .little);
        try w.writeInt(u32, @intCast(frame_count), .little);
    }

    try w.writeAll("data");
    try w.writeInt(u32, @intCast(data_size), .little);
    try w.writeAll(samples[0..data_size]);
}


const testing = std.testing;

test "writes mono pcm header" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const samples = [_]i16{ 0, 1, -1, 256 };
    try write(&aw.writer, 8000, 1, &samples);

    const bytes = aw.written();
    try testing.expectEqualStrings("RIFF", bytes[0..4]);
    try testing.expectEqual(@as(u32, 52 - 8), std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqualStrings("WAVE", bytes[8..12]);
    try testing.expectEqualStrings("fmt ", bytes[12..16]);
    try testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, bytes[16..20], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[20..22], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[22..24], .little));
    try testing.expectEqual(@as(u32, 8000), std.mem.readInt(u32, bytes[24..28], .little));
    try testing.expectEqual(@as(u32, 16_000), std.mem.readInt(u32, bytes[28..32], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[32..34], .little));
    try testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, bytes[34..36], .little));
    try testing.expectEqualStrings("data", bytes[36..40]);
    try testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, bytes[40..44], .little));
    try testing.expectEqual(@as(i16, 256), std.mem.readInt(i16, bytes[50..52], .little));
    try testing.expectEqual(@as(usize, 52), bytes.len);
}

test "writes stereo float with fact chunk" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const samples = [_]f32{ 0.5, -0.5, 0.25, -0.25 };
    try write(&aw.writer, 44_100, 2, &samples);

    const bytes = aw.written();
    try testing.expectEqual(@as(u32, 74 - 8), std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqual(@as(u32, 18), std.mem.readInt(u32, bytes[16..20], .little));
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[20..22], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[22..24], .little));
    try testing.expectEqual(@as(u32, 44_100), std.mem.readInt(u32, bytes[24..28], .little));
    try testing.expectEqual(@as(u32, 352_800), std.mem.readInt(u32, bytes[28..32], .little));
    try testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, bytes[32..34], .little));
    try testing.expectEqual(@as(u16, 32), std.mem.readInt(u16, bytes[34..36], .little));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, bytes[36..38], .little));
    try testing.expectEqualStrings("fact", bytes[38..42]);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, bytes[42..46], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[46..50], .little));
    try testing.expectEqualStrings("data", bytes[50..54]);
    try testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, bytes[54..58], .little));
    try testing.expectEqual(@as(usize, 74), bytes.len);
}

test "empty data" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, 8000, 1, &[_]u8{});
    const bytes = aw.written();
    try testing.expectEqual(@as(u32, 44 - 8), std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bytes[40..44], .little));
}

test "channels default to 1" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, 8000, 0, &[_]u8{ 1, 2, 3, 4 });
    const bytes = aw.written();
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[22..24], .little));
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, bytes[40..44], .little));
}

test "bytes match scipy.io.wavfile.write" {
    // Expected bytes produced by the Python reference:
    //   numpy + bubblesub.fmt.wav.write_wav(handle, rate, array)
    const Case = struct { name: []const u8, hex: []const u8 };
    const cases = [_]Case{
        .{ .name = "s16 mono", .hex = "524946462c00000057415645666d74201000000001000100401f0000803e000002001000646174610800000000000100ffff0001" },
        .{ .name = "f32 stereo", .hex = "524946464200000057415645666d7420120000000300020044ac00002062050008002000000066616374040000000200000064617461100000000000003f000000bf0000803e000080be" },
        .{ .name = "u8 mono", .hex = "524946462700000057415645666d74201000000001000100401f0000401f00000100080064617461030000000080ff" },
        .{ .name = "i32 mono", .hex = "524946462c00000057415645666d74201000000001000100803e000000fa000004002000646174610800000000000080ffffff7f" },
        .{ .name = "f64 mono", .hex = "524946463a00000057415645666d742012000000030001002256000010b102000800400000006661637404000000010000006461746108000000000000000000e03f" },
        .{ .name = "empty s16", .hex = "524946462400000057415645666d74201000000001000100401f0000803e0000020010006461746100000000" },
        .{ .name = "s16 stereo", .hex = "524946462c00000057415645666d7420100000000100020044ac000010b102000400100064617461080000000100020003000400" },
    };

    for (cases) |case| {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        if (std.mem.startsWith(u8, case.name, "s16 mono")) {
            try write(&aw.writer, 8000, 1, &[_]i16{ 0, 1, -1, 256 });
        } else if (std.mem.startsWith(u8, case.name, "f32")) {
            try write(&aw.writer, 44_100, 2, &[_]f32{ 0.5, -0.5, 0.25, -0.25 });
        } else if (std.mem.startsWith(u8, case.name, "u8")) {
            try write(&aw.writer, 8000, 1, &[_]u8{ 0, 128, 255 });
        } else if (std.mem.startsWith(u8, case.name, "i32")) {
            try write(&aw.writer, 16_000, 1, &[_]i32{ std.math.minInt(i32), std.math.maxInt(i32) });
        } else if (std.mem.startsWith(u8, case.name, "f64")) {
            try write(&aw.writer, 22_050, 1, &[_]f64{0.5});
        } else if (std.mem.startsWith(u8, case.name, "empty")) {
            try write(&aw.writer, 8000, 1, &[_]i16{});
        } else {
            try write(&aw.writer, 44_100, 2, &[_]i16{ 1, 2, 3, 4 });
        }

        var expected: [256]u8 = undefined;
        const expected_len = case.hex.len / 2;
        _ = try std.fmt.hexToBytes(expected[0..expected_len], case.hex);
        testing.expectEqualSlices(u8, expected[0..expected_len], aw.written()) catch |err| {
            std.debug.print("wav case \"{s}\" differs\n", .{case.name});
            return err;
        };
    }
}
