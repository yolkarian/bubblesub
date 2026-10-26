//! Minimal PNG encoder (RGB8 and RGBA8), used for screenshots
//! (`VideoStream.screenshot` saved through PIL in the Python code).
//!
//! Writes the same structure PIL produces: 8-bit colour type 2 (RGB) or 6
//! (RGBA), no interlace, zlib-compressed scanlines with filter type 0
//! ("none"), CRC32 over every chunk and an Adler-32 footer in the zlib
//! stream. The compressed data is streamed, so the encoder needs no
//! allocator: the deflate output is flushed as one or more `IDAT` chunks
//! whenever the fixed buffer fills up (PNG allows the zlib stream to be split
//! across any number of `IDAT` chunks).

const std = @import("std");
const Writer = std.Io.Writer;
const Crc32 = std.hash.Crc32;

pub const Error = Writer.Error || error{
    /// `channels` must be 3 or 4.
    UnsupportedChannels,
    /// A dimension is zero or the pixel buffer is too small.
    BadDimensions,
};

pub const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

/// PNG colour type for a channel count.
fn colorType(channels: u8) Error!u8 {
    return switch (channels) {
        3 => 2,
        4 => 6,
        else => error.UnsupportedChannels,
    };
}

fn writeChunk(w: *Writer, kind: *const [4]u8, data: []const u8) Writer.Error!void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

/// Writer sink that buffers the deflate output and emits it as `IDAT` chunks
/// of up to `buffer_size` bytes, computing each chunk CRC on the way. The zlib
/// stream may be split across any number of `IDAT` chunks.
const ChunkSink = struct {
    const buffer_size = 64 * 1024;

    out: *Writer,
    buffer: [buffer_size]u8 = undefined,
    writer: Writer = undefined,

    fn init(self: *ChunkSink, out: *Writer) void {
        self.out = out;
        // `writer.buffer` must point at the field *after* the value has found
        // its final address, hence the separate initializer.
        self.writer = .{ .vtable = &.{ .drain = drain }, .buffer = &self.buffer };
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *ChunkSink = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            try self.emit(w.buffered());
            w.end = 0;
        }
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.append(bytes);
            written += bytes.len;
        }
        const pattern = data[data.len - 1];
        var remaining = splat;
        while (remaining > 0) : (remaining -= 1) {
            try self.append(pattern);
            written += pattern.len;
        }
        return written;
    }

    fn append(self: *ChunkSink, bytes: []const u8) Writer.Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const space = self.buffer.len - self.writer.end;
            const n = @min(space, bytes.len - offset);
            @memcpy(self.buffer[self.writer.end..][0..n], bytes[offset..][0..n]);
            self.writer.end += n;
            offset += n;
            if (self.writer.end == self.buffer.len) {
                try self.emit(self.buffer[0..]);
                self.writer.end = 0;
            }
        }
    }

    fn emit(self: *ChunkSink, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        var crc = Crc32.init();
        crc.update("IDAT");
        crc.update(bytes);
        try self.out.writeInt(u32, @intCast(bytes.len), .big);
        try self.out.writeAll("IDAT");
        try self.out.writeAll(bytes);
        try self.out.writeInt(u32, crc.final(), .big);
    }

    /// Flush whatever is still buffered as one last `IDAT` chunk.
    fn finish(self: *ChunkSink) Writer.Error!void {
        if (self.writer.end > 0) {
            try self.emit(self.writer.buffered());
            self.writer.end = 0;
        }
    }
};

/// Write an RGB (`channels == 3`) or RGBA (`channels == 4`) PNG of `width ×
/// height` pixels to `w`. `pixels.len` must be at least
/// `width * height * channels`.
pub fn write(
    w: *Writer,
    width: u32,
    height: u32,
    channels: u8,
    pixels: []const u8,
) Error!void {
    if (width == 0 or height == 0) return error.BadDimensions;
    const ctype = try colorType(channels);
    const row_bytes = std.math.mul(usize, width, channels) catch return error.BadDimensions;
    const needed = std.math.mul(usize, row_bytes, height) catch return error.BadDimensions;
    if (pixels.len < needed) return error.BadDimensions;

    try w.writeAll(&signature);

    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8] = 8; // bit depth
    header[9] = ctype;
    header[10] = 0; // compression method: deflate
    header[11] = 0; // filter method: adaptive, only type 0 is written
    header[12] = 0; // interlace: none
    try writeChunk(w, "IHDR", &header);

    var sink: ChunkSink = undefined;
    sink.init(w);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(
        &sink.writer,
        &window,
        .zlib,
        std.compress.flate.Compress.Options.default,
    );

    // Scanline by scanline: the filter-type byte followed by `row_bytes` of
    // pixel data. Rows are copied through a small stack buffer so the caller's
    // pixel layout (`w * h * channels`, tightly packed) is untouched.
    var row: [4096]u8 = undefined;
    for (0..height) |y| {
        try compressor.writer.writeByte(0);
        const src = pixels[y * row_bytes ..][0..row_bytes];
        var offset: usize = 0;
        while (offset < src.len) {
            const chunk = @min(row.len, src.len - offset);
            @memcpy(row[0..chunk], src[offset..][0..chunk]);
            try compressor.writer.writeAll(row[0..chunk]);
            offset += chunk;
        }
    }
    try compressor.finish();
    try sink.finish();

    try writeChunk(w, "IEND", &.{});
}

/// Convenience wrapper around `write` that returns the encoded bytes.
pub fn encode(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    channels: u8,
    pixels: []const u8,
) (Error || std.mem.Allocator.Error)![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try write(&aw.writer, width, height, channels, pixels);
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Independent PNG reader for the tests: checks the signature and every chunk
/// CRC, then inflates the (possibly split) `IDAT` stream and strips the filter
/// bytes.
const Decoded = struct {
    width: u32,
    height: u32,
    color_type: u8,
    pixels: []u8,

    fn deinit(self: Decoded, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
    }
};

fn decode(gpa: std.mem.Allocator, png: []const u8) !Decoded {
    try testing.expect(png.len > 8);
    try testing.expectEqualSlices(u8, &signature, png[0..8]);

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var color_type: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var saw_ihdr = false;
    var saw_iend = false;
    var idat_chunks: usize = 0;

    while (pos + 12 <= png.len) {
        const length = std.mem.readInt(u32, png[pos..][0..4], .big);
        const kind = png[pos + 4 ..][0..4];
        try testing.expect(pos + 12 + length <= png.len);
        const data = png[pos + 8 ..][0..length];
        const expected_crc = std.mem.readInt(u32, png[pos + 8 + length ..][0..4], .big);
        var crc = Crc32.init();
        crc.update(kind);
        crc.update(data);
        try testing.expectEqual(expected_crc, crc.final());

        if (std.mem.eql(u8, kind, "IHDR")) {
            saw_ihdr = true;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            try testing.expectEqual(@as(u8, 8), data[8]);
            color_type = data[9];
            try testing.expectEqual(@as(u8, 0), data[10]);
            try testing.expectEqual(@as(u8, 0), data[11]);
            try testing.expectEqual(@as(u8, 0), data[12]);
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            idat_chunks += 1;
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            saw_iend = true;
            try testing.expectEqual(@as(u32, 0), length);
        }
        pos += 12 + length;
    }

    try testing.expect(saw_ihdr);
    try testing.expect(saw_iend);
    try testing.expectEqual(png.len, pos);
    try testing.expect(idat_chunks >= 1);
    try testing.expect(idat.items.len > 6);

    // zlib header: deflate, 32 KiB window, header checksum divisible by 31.
    try testing.expectEqual(@as(u8, 0x78), idat.items[0]);
    try testing.expectEqual(@as(u16, (@as(u16, idat.items[0]) << 8) | idat.items[1]) % 31, 0);

    const channels: usize = switch (color_type) {
        2 => 3,
        6 => 4,
        else => return error.UnsupportedChannels,
    };
    const row_bytes = @as(usize, width) * channels;
    const raw_len = (row_bytes + 1) * @as(usize, height);

    var in_reader = std.Io.Reader.fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&in_reader, .zlib, &window);
    const raw = try decompress.reader.allocRemaining(gpa, .limited(raw_len));
    defer gpa.free(raw);
    try testing.expectEqual(raw_len, raw.len);

    const pixels = try gpa.alloc(u8, row_bytes * @as(usize, height));
    errdefer gpa.free(pixels);
    for (0..height) |y| {
        try testing.expectEqual(@as(u8, 0), raw[y * (row_bytes + 1)]);
        @memcpy(
            pixels[y * row_bytes ..][0..row_bytes],
            raw[y * (row_bytes + 1) + 1 ..][0..row_bytes],
        );
    }

    // The zlib footer carries an Adler-32 of the inflated bytes.
    var adler: std.hash.Adler32 = .{};
    adler.update(raw);
    const footer = std.mem.readInt(u32, idat.items[idat.items.len - 4 ..][0..4], .big);
    try testing.expectEqual(adler.adler, footer);

    return .{ .width = width, .height = height, .color_type = color_type, .pixels = pixels };
}

test "rgba round trip" {
    const gpa = testing.allocator;
    const width = 4;
    const height = 3;
    var pixels: [width * height * 4]u8 = undefined;
    for (&pixels, 0..) |*slot, i| slot.* = @intCast(i * 3 % 256);

    const png = try encode(gpa, width, height, 4, &pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqual(@as(u32, width), decoded.width);
    try testing.expectEqual(@as(u32, height), decoded.height);
    try testing.expectEqual(@as(u8, 6), decoded.color_type);
    try testing.expectEqualSlices(u8, &pixels, decoded.pixels);
}

test "rgb round trip" {
    const gpa = testing.allocator;
    const width = 7;
    const height = 5;
    var pixels: [width * height * 3]u8 = undefined;
    for (&pixels, 0..) |*slot, i| slot.* = @truncate(i * 7);

    const png = try encode(gpa, width, height, 3, &pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqual(@as(u8, 2), decoded.color_type);
    try testing.expectEqualSlices(u8, &pixels, decoded.pixels);
}

test "large image is split into several IDAT chunks" {
    const gpa = testing.allocator;
    const width = 400;
    const height = 400;
    const pixels = try gpa.alloc(u8, width * height * 3);
    defer gpa.free(pixels);
    // Random-ish, incompressible-ish content: enough output to overflow the
    // 64 KiB chunk buffer.
    var prng = std.Random.DefaultPrng.init(0x5eed);
    prng.random().bytes(pixels);

    const png = try encode(gpa, width, height, 3, pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "signature and header of a single pixel" {
    const gpa = testing.allocator;
    const pixels = [_]u8{ 1, 2, 3, 4 };
    const png = try encode(gpa, 1, 1, 4, &pixels);
    defer gpa.free(png);

    try testing.expectEqualSlices(u8, &signature, png[0..8]);
    // IHDR is always the first chunk: 13 bytes of data.
    try testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, png[8..12], .big));
    try testing.expectEqualSlices(u8, "IHDR", png[12..16]);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, png[16..20], .big));
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, png[20..24], .big));
}

test "rejects bad arguments" {
    const gpa = testing.allocator;
    const pixels = [_]u8{ 0, 0, 0 };
    try testing.expectError(error.BadDimensions, encode(gpa, 0, 1, 3, &pixels));
    try testing.expectError(error.BadDimensions, encode(gpa, 2, 1, 3, &pixels));
    try testing.expectError(error.UnsupportedChannels, encode(gpa, 1, 1, 5, &pixels));
}
