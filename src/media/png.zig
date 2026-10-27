//! PNG screenshots, written by libpng's simplified API — the library `PIL`
//! used under the hood for `Image.save(path)` in the Python code.
//!
//! [`encode`] describes the image with `png_image` (`PNG_FORMAT_RGB` or
//! `PNG_FORMAT_RGBA`, 8-bit) and lets `png_image_write_to_memory` produce the
//! file, [`write`] hands those bytes to the caller's sink. The simplified API
//! reports failures through its return value and `png_image.message`, so no
//! `setjmp`/`longjmp` error handling is involved.

const std = @import("std");
const c = @import("c_png");

pub const Error = std.Io.Writer.Error || error{
    /// `channels` must be 3 or 4.
    UnsupportedChannels,
    /// A dimension is zero or the pixel buffer is too small.
    BadDimensions,
    /// libpng refused to encode or decode the image; see [`lastError`].
    EncodeFailed,
    /// The buffer does not start with the PNG signature.
    NotPng,
    OutOfMemory,
};

/// The PNG file signature, `\x89PNG\r\n\x1a\n`.
pub const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

/// Error text of the last failed libpng call on this thread. The simplified
/// API copies its diagnostic into the `png_image` it was given; it is only
/// valid until the next call.
threadlocal var message: [64]u8 = @splat(0);

/// The libpng error text of the last failure (empty when it produced none).
pub fn lastError() []const u8 {
    return std.mem.sliceTo(&message, 0);
}

/// libpng's pixel format code for a channel count.
fn formatCode(channels: u8) Error!c.png_uint_32 {
    return switch (channels) {
        3 => c.PNG_FORMAT_RGB,
        4 => c.PNG_FORMAT_RGBA,
        else => error.UnsupportedChannels,
    };
}

/// A `png_image` describing an 8-bit `width × height` image of `channels`
/// channels per pixel.
fn descriptor(width: u32, height: u32, channels: u8) Error!c.png_image {
    if (width == 0 or height == 0) return error.BadDimensions;
    if (width > std.math.maxInt(c.png_uint_32) or height > std.math.maxInt(c.png_uint_32)) {
        return error.BadDimensions;
    }
    var image: c.png_image = std.mem.zeroes(c.png_image);
    image.version = c.PNG_IMAGE_VERSION;
    image.width = width;
    image.height = height;
    image.format = try formatCode(channels);
    return image;
}

/// Bytes of a packed pixel buffer: `width * height * channels`.
fn pixelBytes(width: u32, height: u32, channels: u8) Error!usize {
    const row = std.math.mul(usize, width, channels) catch return error.BadDimensions;
    return std.math.mul(usize, row, height) catch return error.BadDimensions;
}

fn check(result: c_int, image: *const c.png_image) Error!void {
    if (result != 0) return;
    if (image.warning_or_error != 0) @memcpy(&message, &image.message);
    return error.EncodeFailed;
}

/// Encode an RGB (`channels == 3`) or RGBA (`channels == 4`) image and return
/// the PNG bytes. `pixels.len` must be at least `width * height * channels`.
///
/// libpng is asked for the output size first (`png_image_write_to_memory` with
/// a NULL buffer) and then writes into one allocation of that size, so no
/// fixed-size guess is involved.
pub fn encode(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    channels: u8,
    pixels: []const u8,
) Error![]u8 {
    var image = try descriptor(width, height, channels);
    const needed = try pixelBytes(width, height, channels);
    if (pixels.len < needed) return error.BadDimensions;

    var size: c.png_alloc_size_t = 0;
    try check(c.png_image_write_to_memory(&image, null, &size, 1, pixels.ptr, 0, null), &image);
    if (size == 0) return error.EncodeFailed;

    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    var written = size;
    try check(c.png_image_write_to_memory(&image, out.ptr, &written, 1, pixels.ptr, 0, null), &image);
    if (written > out.len) return error.EncodeFailed;
    return gpa.realloc(out, written);
}

/// An image decoded by libpng's simplified API (`png_image_begin_read_from_*`
/// + `png_image_finish_read`): the pixel data of a PNG file as an RGB
/// (`channels == 3`) or RGBA (`channels == 4`) buffer.
pub const Decoded = struct {
    width: u32,
    height: u32,
    channels: u8,
    pixels: []u8,

    pub fn deinit(self: Decoded, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
    }
};

/// Decode a PNG file into an RGB or RGBA buffer.
pub fn decode(gpa: std.mem.Allocator, png: []const u8) Error!Decoded {
    if (png.len < signature.len or !std.mem.eql(u8, &signature, png[0..signature.len])) {
        return error.NotPng;
    }

    var image: c.png_image = std.mem.zeroes(c.png_image);
    image.version = c.PNG_IMAGE_VERSION;
    try check(c.png_image_begin_read_from_memory(&image, png.ptr, png.len), &image);
    defer c.png_image_free(&image);

    const channels: u8 = switch (image.format) {
        c.PNG_FORMAT_RGB => 3,
        c.PNG_FORMAT_RGBA => 4,
        else => return error.UnsupportedChannels,
    };
    const width: u32 = image.width;
    const height: u32 = image.height;
    const bytes = try gpa.alloc(u8, try pixelBytes(width, height, channels));
    errdefer gpa.free(bytes);

    // libpng fills the buffer in the descriptor's own 8-bit format; a row
    // stride of 0 lets it use the tightly packed one.
    image.format = if (channels == 3) c.PNG_FORMAT_RGB else c.PNG_FORMAT_RGBA;
    try check(c.png_image_finish_read(&image, null, bytes.ptr, 0, null), &image);
    return .{ .width = width, .height = height, .channels = channels, .pixels = bytes };
}

/// Write an RGB or RGBA PNG of `width × height` pixels to `w`.
pub fn write(
    gpa: std.mem.Allocator,
    w: *std.Io.Writer,
    width: u32,
    height: u32,
    channels: u8,
    pixels: []const u8,
) Error!void {
    const bytes = try encode(gpa, width, height, channels, pixels);
    defer gpa.free(bytes);
    try w.writeAll(bytes);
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

test "rgba round trip through libpng" {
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

test "rgb round trip through libpng" {
    const gpa = testing.allocator;
    const width = 7;
    const height = 5;
    const pixels = try samplePixels(gpa, width * height, 3);
    defer gpa.free(pixels);

    const png = try encode(gpa, width, height, 3, pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqual(@as(u32, width), decoded.width);
    try testing.expectEqual(@as(u32, height), decoded.height);
    try testing.expectEqual(@as(u8, 3), decoded.channels);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "large image round trips" {
    const gpa = testing.allocator;
    const width = 400;
    const height = 300;
    const pixels = try gpa.alloc(u8, width * height * 3);
    defer gpa.free(pixels);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    prng.random().bytes(pixels);

    const png = try encode(gpa, width, height, 3, pixels);
    defer gpa.free(png);

    const decoded = try decode(gpa, png);
    defer decoded.deinit(gpa);
    try testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "writes through a sink" {
    const gpa = testing.allocator;
    const width = 5;
    const height = 2;
    const pixels = try samplePixels(gpa, width * height, 3);
    defer gpa.free(pixels);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(gpa, &aw.writer, width, height, 3, pixels);

    const decoded = try decode(gpa, aw.written());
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

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try testing.expectError(error.UnsupportedChannels, write(gpa, &aw.writer, 1, 1, 2, &pixels));
}
