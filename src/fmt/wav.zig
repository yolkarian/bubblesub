//! WAV export, written by libsndfile (`libsndfile`) — the library behind
//! `scipy.io.wavfile.write`, whose code `bubblesub/fmt/wav.py` carried over.
//!
//! [`writeWav`] feeds the caller's interleaved samples to a `SNDFILE` opened
//! over a growable in-memory buffer with `sf_open_virtual` (WAV needs a seek
//! back to the header, so the destination cannot be a plain stream) and then
//! copies the finished file to the caller's sink.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c_sndfile");

/// Format of the samples to write, i.e. the numpy dtype SciPy looked at.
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

    /// libsndfile's WAV subtype for this sample format. `s16` becomes
    /// `SF_FORMAT_PCM_16` (16-bit PCM), `s32` `SF_FORMAT_PCM_32`, `f32`
    /// `SF_FORMAT_FLOAT` and `f64` `SF_FORMAT_DOUBLE` — the same tags SciPy
    /// wrote. 8-bit samples are unsigned in WAV, which is what `PCM_U8` is.
    pub fn subtype(self: SampleFormat) c_int {
        return switch (self) {
            .u8 => c.SF_FORMAT_PCM_U8,
            .s16 => c.SF_FORMAT_PCM_16,
            .s32 => c.SF_FORMAT_PCM_32,
            .f32 => c.SF_FORMAT_FLOAT,
            .f64 => c.SF_FORMAT_DOUBLE,
        };
    }
};

/// Why a WAV file could not be written.
pub const WriteError = error{
    /// Python's `ValueError(f"unsupported data type {dtype!r}")`.
    UnsupportedSampleFormat,
    /// `sf_open_virtual` or one of the write calls failed.
    WriteFailed,
    /// The buffer libsndfile writes into could not be grown.
    OutOfMemory,
};

/// Growable byte buffer behind libsndfile's virtual I/O.
const MemoryFile = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    /// Read/write position, like a `FILE *`'s.
    position: usize = 0,

    fn deinit(self: *MemoryFile) void {
        self.bytes.deinit(self.gpa);
    }

    fn reserve(self: *MemoryFile, size: usize) WriteError![]u8 {
        if (size > self.bytes.items.len) {
            self.bytes.resize(self.gpa, size) catch return error.OutOfMemory;
        }
        return self.bytes.items;
    }

    fn getFileLen(user_data: ?*anyopaque) callconv(.c) c.sf_count_t {
        const self: *MemoryFile = @ptrCast(@alignCast(user_data));
        return @intCast(self.bytes.items.len);
    }

    fn seek(offset: c.sf_count_t, whence: c_int, user_data: ?*anyopaque) callconv(.c) c.sf_count_t {
        const self: *MemoryFile = @ptrCast(@alignCast(user_data));
        const len: i64 = @intCast(self.bytes.items.len);
        const target: i64 = switch (whence) {
            std.c.SEEK.SET => offset,
            std.c.SEEK.CUR => @as(i64, @intCast(self.position)) + offset,
            std.c.SEEK.END => len + offset,
            else => return -1,
        };
        if (target < 0 or target > len) return -1;
        self.position = @intCast(target);
        return target;
    }

    fn read(ptr: ?*anyopaque, count: c.sf_count_t, user_data: ?*anyopaque) callconv(.c) c.sf_count_t {
        const self: *MemoryFile = @ptrCast(@alignCast(user_data));
        if (count <= 0) return 0;
        const available = self.bytes.items.len - self.position;
        const n: usize = @min(@as(usize, @intCast(count)), available);
        if (n == 0) return 0;
        const dest: [*]u8 = @ptrCast(ptr.?);
        @memcpy(dest[0..n], self.bytes.items[self.position..][0..n]);
        self.position += n;
        return @intCast(n);
    }

    fn write(ptr: ?*const anyopaque, count: c.sf_count_t, user_data: ?*anyopaque) callconv(.c) c.sf_count_t {
        const self: *MemoryFile = @ptrCast(@alignCast(user_data));
        if (count <= 0) return 0;
        const n: usize = @intCast(count);
        const bytes = self.reserve(self.position + n) catch return 0;
        const src: [*]const u8 = @ptrCast(ptr.?);
        @memcpy(bytes[self.position..][0..n], src[0..n]);
        self.position += n;
        return @intCast(n);
    }

    fn tell(user_data: ?*anyopaque) callconv(.c) c.sf_count_t {
        const self: *MemoryFile = @ptrCast(@alignCast(user_data));
        return @intCast(self.position);
    }

    /// The callbacks libsndfile drives this buffer with. A module-level
    /// variable, since `sf_open_virtual` takes a mutable pointer.
    var vtable: c.SF_VIRTUAL_IO = .{
        .get_filelen = MemoryFile.getFileLen,
        .seek = MemoryFile.seek,
        .read = MemoryFile.read,
        .write = MemoryFile.write,
        .tell = MemoryFile.tell,
    };
};

/// Write an interleaved WAV file of `sample_rate` Hz and `channels` channels
/// through `w`.
///
/// `samples` is a slice of `i16`, `i32`, `u8`, `f32` or `f64` frames, its type
/// choosing the file's sample format (SciPy derived it from the numpy dtype).
/// Pass `channels = 1` for mono data.
pub fn write(
    gpa: Allocator,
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
    return writeRaw(
        gpa,
        w,
        sample_rate,
        channel_count,
        sample_format,
        frame_count,
        std.mem.sliceAsBytes(samples),
    );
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

/// Write `frame_count` frames of raw interleaved `sample_format` samples.
///
/// The samples go through `sf_write_raw`, which expects the file's own sample
/// representation (`SF_FORMAT_PCM_16`/`_32`/`_U8`/`FLOAT`/`DOUBLE`), i.e. the
/// native little-endian integers and IEC floats the callers already hold.
pub fn writeRaw(
    gpa: Allocator,
    w: *std.Io.Writer,
    sample_rate: u32,
    channels: u16,
    sample_format: SampleFormat,
    frame_count: usize,
    samples: []const u8,
) (std.Io.Writer.Error || WriteError)!void {
    const channel_count: u16 = @max(channels, 1);
    const block_align: usize = @as(usize, channel_count) * sample_format.byteSize();
    const needed = std.math.mul(usize, frame_count, block_align) catch return error.WriteFailed;
    std.debug.assert(samples.len >= needed);
    if (frame_count > std.math.maxInt(c.sf_count_t)) return error.WriteFailed;

    var info = std.mem.zeroes(c.SF_INFO);
    info.samplerate = @intCast(sample_rate);
    info.channels = @intCast(channel_count);
    info.format = c.SF_FORMAT_WAV | sample_format.subtype();

    var file: MemoryFile = .{ .gpa = gpa };
    defer file.deinit();

    const snd = c.sf_open_virtual(&MemoryFile.vtable, c.SFM_WRITE, &info, &file) orelse
        return error.WriteFailed;
    {
        // `sf_close` rewrites the RIFF and `data` sizes from the seekable
        // position, so the file is only complete after it runs.
        defer _ = c.sf_close(snd);
        if (needed > 0) {
            const written = c.sf_write_raw(snd, samples.ptr, @intCast(needed));
            if (written != @as(c.sf_count_t, @intCast(needed))) return error.WriteFailed;
        }
    }

    try w.writeAll(file.bytes.items);
}

const testing = std.testing;

/// Read a WAV file back through libsndfile: the `SF_INFO` fields and the raw
/// sample bytes (`sf_read_raw`, which returns the file's own representation).
const ReadBack = struct {
    format: c_int,
    sample_rate: u32,
    channels: u16,
    frames: usize,
    raw: []u8,
    gpa: Allocator,

    fn deinit(self: *ReadBack) void {
        self.gpa.free(self.raw);
    }

    fn subtype(self: ReadBack) c_int {
        return self.format & c.SF_FORMAT_SUBMASK;
    }

    fn container(self: ReadBack) c_int {
        return self.format & c.SF_FORMAT_TYPEMASK;
    }
};

fn readBack(gpa: Allocator, bytes: []const u8) !ReadBack {
    var file: MemoryFile = .{ .gpa = gpa };
    defer file.deinit();
    try file.bytes.appendSlice(gpa, bytes);

    var info = std.mem.zeroes(c.SF_INFO);
    const snd = c.sf_open_virtual(&MemoryFile.vtable, c.SFM_READ, &info, &file) orelse
        return error.OpenFailed;
    defer _ = c.sf_close(snd);

    const channels: usize = @intCast(@max(info.channels, 1));
    const frames: usize = @intCast(info.frames);
    const raw = try gpa.alloc(u8, frames * channels * @as(usize, @intCast(subtypeBytes(info.format))));
    errdefer gpa.free(raw);

    const got = c.sf_read_raw(snd, raw.ptr, @intCast(raw.len));
    if (got != @as(c.sf_count_t, @intCast(raw.len))) return error.ReadFailed;

    return .{
        .format = info.format,
        .sample_rate = @intCast(info.samplerate),
        .channels = @intCast(info.channels),
        .frames = frames,
        .raw = raw,
        .gpa = gpa,
    };
}

/// Bytes per sample of a libsndfile WAV format code.
fn subtypeBytes(format: c_int) u16 {
    return switch (format & c.SF_FORMAT_SUBMASK) {
        c.SF_FORMAT_PCM_U8 => 1,
        c.SF_FORMAT_PCM_16 => 2,
        c.SF_FORMAT_PCM_24 => 3,
        c.SF_FORMAT_PCM_32, c.SF_FORMAT_FLOAT => 4,
        else => 8,
    };
}

test "writes mono 16-bit pcm" {
    const gpa = testing.allocator;
    const samples = [_]i16{ 0, 1, -1, 256, -32768, 32767 };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, 8000, 1, &samples);

    const bytes = aw.written();
    try testing.expectEqualSlices(u8, "RIFF", bytes[0..4]);
    try testing.expectEqualSlices(u8, "WAVE", bytes[8..12]);
    try testing.expectEqual(@as(u32, @intCast(bytes.len - 8)), std.mem.readInt(u32, bytes[4..8], .little));

    var back = try readBack(gpa, bytes);
    defer back.deinit();
    try testing.expectEqual(@as(c_int, c.SF_FORMAT_PCM_16), back.subtype());
    try testing.expectEqual(@as(c_int, c.SF_FORMAT_WAV), back.container());
    try testing.expectEqual(@as(u32, 8000), back.sample_rate);
    try testing.expectEqual(@as(u16, 1), back.channels);
    try testing.expectEqual(@as(usize, samples.len), back.frames);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&samples), back.raw);
}

test "writes stereo float samples" {
    const gpa = testing.allocator;
    const samples = [_]f32{ 0.5, -0.5, 0.25, -0.25, 1.0, -1.0 };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, 44_100, 2, &samples);

    var back = try readBack(gpa, aw.written());
    defer back.deinit();
    try testing.expectEqual(@as(c_int, c.SF_FORMAT_FLOAT), back.subtype());
    try testing.expectEqual(@as(u32, 44_100), back.sample_rate);
    try testing.expectEqual(@as(u16, 2), back.channels);
    try testing.expectEqual(@as(usize, 3), back.frames);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&samples), back.raw);
}

test "floating point formats get a fact chunk" {
    // SciPy adds `fact` for non-integer formats; libsndfile does the same, and
    // players rely on it to know the frame count.
    const gpa = testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, 22_050, 1, &[_]f64{0.5});
    try testing.expect(std.mem.indexOf(u8, aw.written(), "fact") != null);

    var pcm: std.Io.Writer.Allocating = .init(gpa);
    defer pcm.deinit();
    try write(gpa, &pcm.writer, 22_050, 1, &[_]i16{1});
    try testing.expect(std.mem.indexOf(u8, pcm.written(), "fact") == null);
}

test "keeps every sample format of the source" {
    const Case = struct {
        name: []const u8,
        format: SampleFormat,
        expected: c_int,
    };
    const cases = [_]Case{
        .{ .name = "u8", .format = .u8, .expected = c.SF_FORMAT_PCM_U8 },
        .{ .name = "s16", .format = .s16, .expected = c.SF_FORMAT_PCM_16 },
        .{ .name = "s32", .format = .s32, .expected = c.SF_FORMAT_PCM_32 },
        .{ .name = "f32", .format = .f32, .expected = c.SF_FORMAT_FLOAT },
        .{ .name = "f64", .format = .f64, .expected = c.SF_FORMAT_DOUBLE },
    };

    for (cases) |case| {
        const gpa = testing.allocator;
        // Raw bytes of four frames of the format's own representation.
        const raw = try gpa.alloc(u8, 4 * case.format.byteSize());
        defer gpa.free(raw);
        for (raw, 0..) |*slot, i| slot.* = @truncate(i * 11 + 1);

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeRaw(gpa, &aw.writer, 48_000, 1, case.format, 4, raw);

        var back = try readBack(gpa, aw.written());
        defer back.deinit();
        try testing.expectEqual(case.expected, back.subtype());
        try testing.expectEqual(@as(usize, 4), back.frames);
        try testing.expectEqual(@as(u32, 48_000), back.sample_rate);
        try testing.expectEqual(@as(u16, 1), back.channels);
        try testing.expectEqualSlices(u8, raw, back.raw);
    }
}

test "empty data still writes a valid header" {
    const gpa = testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, 8000, 1, &[_]i16{});

    var back = try readBack(gpa, aw.written());
    defer back.deinit();
    try testing.expectEqual(@as(usize, 0), back.frames);
    try testing.expectEqual(@as(u32, 8000), back.sample_rate);
}

test "channels default to 1" {
    const gpa = testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, 8000, 0, &[_]u8{ 1, 2, 3, 4 });

    var back = try readBack(gpa, aw.written());
    defer back.deinit();
    try testing.expectEqual(@as(u16, 1), back.channels);
    try testing.expectEqual(@as(usize, 4), back.frames);
}

test "round trips int32 samples exactly" {
    const gpa = testing.allocator;
    const samples = [_]i32{ std.math.minInt(i32), -1, 0, 1, std.math.maxInt(i32) };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, 16_000, 1, &samples);

    var back = try readBack(gpa, aw.written());
    defer back.deinit();
    try testing.expectEqual(@as(c_int, c.SF_FORMAT_PCM_32), back.subtype());
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&samples), back.raw);
}
