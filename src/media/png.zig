//! PNG screenshots, encoded and decoded by the `zigimg` package — the Zig
//! replacement for the libpng calls `PIL.Image.save`/`Image.open` made in the
//! Python code.
//!
//! [`encode`] wraps the caller's packed pixels in a `zigimg.Image`
//! (`Image.fromRawPixels`) and lets `Image.writeToMemory` produce the file,
//! [`writeFile`] hands the image to `Image.writeToFilePath`, and [`decode`]
//! parses a file with `Image.fromMemory` and converts the result to RGB or
//! RGBA with zigimg's pixel format converter.

const std = @import("std");
const zigimg = @import("zigimg");

pub const Error = zigimg.Image.ReadError || zigimg.Image.WriteError ||
    zigimg.Image.ConvertError || error{
    /// `channels` must be 3 or 4.
    UnsupportedChannels,
    /// A dimension is zero or the pixel buffer is too small.
    BadDimensions,
    /// The buffer does not start with the PNG signature.
    NotPng,
};

/// The PNG file signature (`zigimg`'s `png.magic_header`).
pub const signature = "\x89PNG\r\n\x1a\n".*;

/// A `zigimg.Image` of `width × height` pixels in the packed layout of
/// `channels` channels per pixel, owning a copy of `pixels`.
fn imageFor(gpa: std.mem.Allocator, width: u32, height: u32, channels: u8, pixels: []const u8) Error!zigimg.Image {
    const format: zigimg.PixelFormat = switch (channels) {
        3 => .rgb24,
        4 => .rgba32,
        else => return error.UnsupportedChannels,
    };
    if (width == 0 or height == 0) return error.BadDimensions;
    const row = std.math.mul(usize, width, channels) catch return error.BadDimensions;
    const needed = std.math.mul(usize, row, height) catch return error.BadDimensions;
    if (pixels.len < needed) return error.BadDimensions;
    // `fromRawPixels` copies; zigimg also wants exactly the pixel bytes.
    return zigimg.Image.fromRawPixels(gpa, width, height, pixels[0..needed], format);
}

/// Bytes the encoder may need for a `width × height` image of `channels`
/// channels: the filtered pixel bytes, deflate's stored-block worst case (five
/// bytes per 65535-byte block, the `zigimg` deflate code's maximum), the zlib
/// wrapper and the PNG chunks `Image.writeToMemory` writes (signature, IHDR,
/// IEND and one 12-byte header per 16 KiB IDAT chunk).
fn encodedCapacity(width: u32, height: u32, channels: u8) Error!usize {
    const row = std.math.mul(usize, width, channels + 1) catch return error.BadDimensions;
    const filtered = std.math.mul(usize, row, height) catch return error.BadDimensions;
    return filtered + filtered / 65535 * 5 + filtered / 16384 * 12 + 1024;
}

/// Encode an RGB (`channels == 3`) or RGBA (`channels == 4`) image and return
/// the PNG bytes, owned by the caller.
///
/// `zigimg.Image.writeToMemory` writes into a caller-provided buffer, so the
/// buffer is sized for the encoder's worst case and then shrunk to the file.
pub fn encode(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    channels: u8,
    pixels: []const u8,
) Error![]u8 {
    var image = try imageFor(gpa, width, height, channels, pixels);
    defer image.deinit(gpa);

    const buffer = try gpa.alloc(u8, try encodedCapacity(width, height, channels));
    errdefer gpa.free(buffer);
    const written = try image.writeToMemory(gpa, buffer, .{ .png = .{} });
    return gpa.realloc(buffer, written.len) catch {
        const exact = try gpa.dupe(u8, written);
        gpa.free(buffer);
        return exact;
    };
}

/// An image decoded by `zigimg.Image.fromMemory`: the pixel data of a PNG file
/// as an RGB (`channels == 3`) or RGBA (`channels == 4`) buffer.
pub const Decoded = struct {
    width: u32,
    height: u32,
    channels: u8,
    pixels: []u8,

    pub fn deinit(self: Decoded, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
    }
};

/// Whether zigimg's pixel format carries an alpha channel.
fn hasAlpha(format: zigimg.PixelFormat) bool {
    return switch (format) {
        .rgba32, .bgra32, .rgba64, .grayscale8Alpha, .grayscale16Alpha, .float32 => true,
        else => false,
    };
}

/// Decode a PNG file into an RGB or RGBA buffer: rgba when the file has an
/// alpha channel, rgb otherwise.
pub fn decode(gpa: std.mem.Allocator, png: []const u8) Error!Decoded {
    if (!std.mem.startsWith(u8, png, &signature)) return error.NotPng;

    var image = try zigimg.Image.fromMemory(gpa, png);
    defer image.deinit(gpa);

    if (image.width == 0 or image.height == 0) return error.BadDimensions;
    if (image.width > std.math.maxInt(u32) or image.height > std.math.maxInt(u32)) {
        return error.BadDimensions;
    }

    const channels: u8 = if (hasAlpha(image.pixelFormat())) 4 else 3;
    // `Image.convert` runs zigimg's pixel format converter, which handles every
    // format the PNG decoder produces (indexed, gray, rgb, rgba).
    try image.convert(gpa, if (channels == 4) .rgba32 else .rgb24);

    const pixels = try gpa.dupe(u8, image.rawBytes());
    errdefer gpa.free(pixels);
    return .{
        .width = @intCast(image.width),
        .height = @intCast(image.height),
        .channels = channels,
        .pixels = pixels,
    };
}

/// Write an RGB or RGBA PNG of `width × height` pixels to `path` with
/// `zigimg.Image.writeToFilePath`.
pub fn writeFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    width: u32,
    height: u32,
    channels: u8,
    pixels: []const u8,
) Error!void {
    var image = try imageFor(gpa, width, height, channels, pixels);
    defer image.deinit(gpa);

    // `writeToFilePath` opens (and creates) the file itself and streams the
    // chunks through this buffer, so file errors reach the caller unchanged.
    var buffer: [64 * 1024]u8 = undefined;
    try image.writeToFilePath(gpa, io, path, &buffer, .{ .png = .{} });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn samplePixels(gpa: std.mem.Allocator, count: usize, channels: u8) ![]u8 {
    const pixels = try gpa.alloc(u8, count * channels);
    for (pixels, 0..) |*slot, i| slot.* = @truncate(i * 7 + i / 13);
    return pixels;
}

/// Absolute path of a temporary directory, for the file-based APIs.
fn dirPath(dir: std.Io.Dir, gpa: std.mem.Allocator) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &buffer);
    return gpa.dupe(u8, buffer[0..len]);
}

test "rgba round trip through zigimg" {
    const gpa = testing.allocator;
    const width = 4;
    const height = 3;
    const pixels = try samplePixels(gpa, width * height, 4);
    defer gpa.free(pixels);

    const png = try encode(gpa, width, height, 4, pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqual(@as(u32, width), decoded.width);
    try testing.expectEqual(@as(u32, height), decoded.height);
    try testing.expectEqual(@as(u8, 4), decoded.channels);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "rgb round trip through zigimg" {
    const gpa = testing.allocator;
    const width = 7;
    const height = 5;
    const pixels = try samplePixels(gpa, width * height, 3);
    defer gpa.free(pixels);

    const png = try encode(gpa, width, height, 3, pixels);
    defer gpa.free(png);
    try testing.expectEqualSlices(u8, &signature, png[0..signature.len]);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqual(@as(u32, width), decoded.width);
    try testing.expectEqual(@as(u32, height), decoded.height);
    try testing.expectEqual(@as(u8, 3), decoded.channels);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "large image round trips" {
    const gpa = testing.allocator;
    const width = 1920;
    const height = 1080;
    const pixels = try gpa.alloc(u8, width * height * 4);
    defer gpa.free(pixels);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    prng.random().bytes(pixels);

    const png = try encode(gpa, width, height, 4, pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "writes a file that decodes back" {
    const gpa = testing.allocator;
    const width = 5;
    const height = 2;
    const pixels = try samplePixels(gpa, width * height, 3);
    defer gpa.free(pixels);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "sample.png" });
    defer gpa.free(path);

    try writeFile(gpa, testing.io, path, width, height, 3, pixels);

    const file = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 20));
    defer gpa.free(file);
    const decoded = try decode(gpa, file);
    defer decoded.deinit(gpa);
    try testing.expectEqual(@as(u32, width), decoded.width);
    try testing.expectEqual(@as(u32, height), decoded.height);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "rejects bad arguments" {
    const gpa = testing.allocator;
    const pixels = [_]u8{ 0, 0, 0 };
    try testing.expectError(error.BadDimensions, encode(gpa, 0, 1, 3, &pixels));
    try testing.expectError(error.BadDimensions, encode(gpa, 2, 1, 3, &pixels));
    try testing.expectError(error.UnsupportedChannels, encode(gpa, 1, 1, 5, &pixels));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try dirPath(tmp.dir, testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "bad.png" });
    defer gpa.free(path);
    try testing.expectError(error.UnsupportedChannels, writeFile(gpa, testing.io, path, 1, 1, 2, &pixels));

    // A buffer without the PNG signature is not decoded.
    try testing.expectError(error.NotPng, decode(gpa, "not a png"));
}
