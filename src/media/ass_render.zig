//! libass renderer: port of `ref/ass_renderer/ass_renderer/{libass,renderer}.py`.
//!
//! Python's `AssRenderer` builds a libass library + renderer, feeds the ASS
//! text through `ass_read_memory`, sets frame and storage size, configures
//! fontconfig with `ass_set_fonts(..., FONTPROVIDER_AUTODETECT, ...)`, then
//! alpha-composites the `ASS_Image` linked list returned by `ass_render_frame`
//! into an RGBA bitmap and resizes it horizontally by the pixel aspect ratio.
//!
//! The blend follows `renderer.py` operation by operation:
//!
//! ```python
//! overlay[..., :3] = (red, green, blue)
//! overlay[..., 3] = mask
//! overlay[..., 3] = (overlay[..., 3] * (1.0 - alpha / 255.0)).astype(uint8)
//! src_color = overlay[..., :3] / 255
//! src_alpha = overlay[..., 3] / 255
//! out_alpha = src_alpha + dst_alpha * (1 - src_alpha)
//! out_color = src_color * src_alpha + dst_color * dst_alpha * (1 - src_alpha)
//! ```
//!
//! so the result is premultiplied (the colour is *not* divided by the output
//! alpha), starting from a fully transparent destination.

const std = @import("std");
const c = @import("c_ass");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// `ass_library_init()` returned NULL.
    LibraryInitFailed,
    /// `ass_renderer_init()` returned NULL.
    RendererInitFailed,
    /// `ass_read_memory()` returned NULL (empty or unparsable ASS).
    ReadMemoryFailed,
    /// Python's `ValueError("need source to render")`.
    NoSource,
    /// Python's `ValueError("resolution needs to be a positive integer")`.
    BadResolution,
    /// The output buffer does not hold `width * height * 4` bytes.
    BadOutputSize,
    OutOfMemory,
};

/// `MessageLevel.MSGL_NONE` — the Python code only logged messages at or below
/// this level, i.e. none at all.
const message_level_none: c_int = -1;

/// `AssRenderer.FONTPROVIDER_AUTODETECT`.
const font_provider_autodetect: c_int = c.ASS_FONTPROVIDER_AUTODETECT;

/// Frame size `_after_init` starts with.
const default_resolution: u32 = 640;

/// One RGBA layer of the `ASS_Image` list (Python's `AssImage`).
pub const Layer = struct {
    w: u32,
    h: u32,
    stride: usize,
    bitmap: ?[*]const u8,
    /// `AssImage.rgba`.
    red: u8,
    green: u8,
    blue: u8,
    alpha: u8,
    dst_x: i64,
    dst_y: i64,
};

/// libass renderer with its library and track — the equivalent of
/// `ass_renderer.AssRenderer`.
pub const AssRenderer = struct {
    library: *c.ASS_Library,
    renderer: *c.ASS_Renderer,
    track: ?*c.ASS_Track = null,
    /// Resolution handed to `setSource` (Python's `video_resolution`).
    video_width: u32 = default_resolution,
    video_height: u32 = default_resolution,
    /// Frame size currently configured on the libass renderer, so a `render`
    /// with different dimensions re-configures it.
    frame_width: u32 = default_resolution,
    frame_height: u32 = default_resolution,
    allocator: Allocator,

    /// `libass.AssLibrary()` + `make_renderer()` + `renderer.set_fonts()`.
    ///
    /// Also re-applies the defaults `AssRenderer._after_init` sets: frame and
    /// storage size 640×480, zero margins, `use_margins = True`,
    /// `font_scale = 1`, `line_spacing = 0`, `pixel_aspect = 1.0`.
    pub fn init(gpa: Allocator) Error!AssRenderer {
        const library = c.ass_library_init() orelse return error.LibraryInitFailed;
        errdefer c.ass_library_done(library);

        // `ass_set_extract_fonts(library, False)`: bubblesub never used
        // fonts embedded in the script.
        c.ass_set_extract_fonts(library, 0);
        c.ass_set_message_cb(library, messageCallback, null);

        const renderer = c.ass_renderer_init(library) orelse return error.RendererInitFailed;
        errdefer c.ass_renderer_done(renderer);

        c.ass_set_frame_size(renderer, default_resolution, default_resolution);
        c.ass_set_storage_size(renderer, default_resolution, default_resolution);
        c.ass_set_margins(renderer, 0, 0, 0, 0);
        c.ass_set_use_margins(renderer, 1);
        c.ass_set_font_scale(renderer, 1.0);
        c.ass_set_line_spacing(renderer, 0.0);
        c.ass_set_pixel_aspect(renderer, 1.0);

        // `set_fonts(None, None, None)`: fontconfig's default configuration.
        c.ass_set_fonts(renderer, null, null, font_provider_autodetect, null, 1);

        return .{ .library = library, .renderer = renderer, .allocator = gpa };
    }

    pub fn deinit(self: *AssRenderer) void {
        if (self.track) |track| c.ass_free_track(track);
        c.ass_renderer_done(self.renderer);
        c.ass_library_done(self.library);
        self.* = undefined;
    }

    /// `AssRenderer.set_source(ass_file, video_resolution)`: parse ASS text
    /// and point libass at the given frame size.
    ///
    /// The Python code serialized its `AssFile` back to text and called
    /// `ass_process_data`; `ass_read_memory` is the same libass entry point
    /// used by the `ass_renderer` library for whole files.
    pub fn setSource(self: *AssRenderer, ass_text: []const u8, video_width: u32, video_height: u32) Error!void {
        if (self.track) |old| {
            c.ass_free_track(old);
            self.track = null;
        }

        // libass keeps the buffer for the lifetime of the track, so it has to
        // stay alive: copy the text into an owned, NUL-terminated buffer that
        // is freed right after parsing (libass copies what it needs there;
        // `ass_read_memory` duplicating the data is why Python could pass a
        // temporary bytes object).
        const buffer = try self.allocator.allocSentinel(u8, ass_text.len, 0);
        defer self.allocator.free(buffer);
        @memcpy(buffer, ass_text);

        self.track = c.ass_read_memory(self.library, buffer.ptr, ass_text.len, null) orelse
            return error.ReadMemoryFailed;

        self.video_width = video_width;
        self.video_height = video_height;
        // Python: `self._renderer.storage_size = video_resolution` and
        // `self._renderer.frame_size = video_resolution`.
        c.ass_set_storage_size(self.renderer, @intCast(video_width), @intCast(video_height));
        c.ass_set_frame_size(self.renderer, @intCast(video_width), @intCast(video_height));
        self.frame_width = video_width;
        self.frame_height = video_height;
    }

    /// `AssRenderer.render_raw(time)`: the layer list libass produced, in
    /// painting order.
    ///
    /// The bitmaps point into libass memory that stays valid until the next
    /// `render`/`setSource`, so consume them first.
    pub fn renderRaw(self: *AssRenderer, time_ms: i64, gpa: Allocator) Error![]Layer {
        const track = self.track orelse return error.NoSource;
        var layers: std.ArrayList(Layer) = .empty;
        errdefer layers.deinit(gpa);

        var detect_change: c_int = 0;
        var image = c.ass_render_frame(self.renderer, track, @intCast(time_ms), &detect_change);
        while (image != null) {
            const current = image[0];
            const packed_color = current.color;
            // `AssImage.rgba`: alpha = color & 0xff, blue = >> 8,
            // green = >> 16, red = >> 24.
            try layers.append(gpa, .{
                .w = @intCast(@max(current.w, 0)),
                .h = @intCast(@max(current.h, 0)),
                .stride = @intCast(@max(current.stride, 0)),
                .bitmap = if (current.bitmap == null) null else @ptrCast(current.bitmap),
                .red = @truncate(packed_color >> 24),
                .green = @truncate(packed_color >> 16),
                .blue = @truncate(packed_color >> 8),
                .alpha = @truncate(packed_color),
                .dst_x = current.dst_x,
                .dst_y = current.dst_y,
            });
            image = current.next;
        }
        return layers.toOwnedSlice(gpa);
    }

    /// `AssRenderer.render(time, aspect_ratio)`, written into `out_rgba`
    /// (`width * height * 4` bytes, RGBA rows).
    ///
    /// Python rendered at the frame size, resized the bitmap to
    /// `int(width * aspect_ratio) × height` (LANCZOS) and pasted it centered
    /// on a transparent frame-sized canvas. Here `width`/`height` are that
    /// frame size (the resolution passed to `setSource`), so the horizontal
    /// resize is skipped when the target width is unchanged.
    pub fn render(
        self: *AssRenderer,
        time_ms: i64,
        aspect_ratio: f64,
        out_rgba: []u8,
        width: u32,
        height: u32,
    ) Error!void {
        if (self.track == null) return error.NoSource;
        if (width == 0 or height == 0) return error.BadResolution;
        const total = @as(usize, width) * @as(usize, height) * 4;
        if (out_rgba.len < total) return error.BadOutputSize;

        if (self.frame_width != width or self.frame_height != height) {
            c.ass_set_frame_size(self.renderer, @intCast(width), @intCast(height));
            self.frame_width = width;
            self.frame_height = height;
        }

        @memset(out_rgba[0..total], 0);

        const layers = try self.renderRaw(time_ms, self.allocator);
        defer self.allocator.free(layers);
        for (layers) |layer| composite(layer, out_rgba, width, height);

        const scaled_width: i64 = @intFromFloat(@as(f64, @floatFromInt(width)) * aspect_ratio);
        if (scaled_width != @as(i64, @intCast(width)) and scaled_width > 0) {
            try resizeHorizontally(self.allocator, out_rgba, width, height, scaled_width);
        }
    }
};

/// Byte of a layer's mask row; `null` when the layer has no bitmap.
fn layerRow(layer: Layer, y: usize) ?[]const u8 {
    const bitmap = layer.bitmap orelse return null;
    if (layer.stride == 0 or layer.w == 0) return null;
    return bitmap[y * layer.stride ..][0..layer.w];
}

/// Composite one `ASS_Image` layer into `out_rgba`, following `renderer.py`
/// operation by operation.
fn composite(layer: Layer, out_rgba: []u8, width: u32, height: u32) void {
    if (layer.w == 0 or layer.h == 0) return;

    const out_width: i64 = @intCast(width);
    const out_height: i64 = @intCast(height);
    const layer_w: i64 = @intCast(layer.w);
    const layer_h: i64 = @intCast(layer.h);

    // `image_data[dst_y : dst_y + h, dst_x : dst_x + w]`: libass clips its
    // bitmaps to the frame, so negative placements only need the source index
    // to start further in (`src_x = dst_x - layer.dst_x` handles that).
    const dst_x_start: i64 = @max(layer.dst_x, 0);
    const dst_y_start: i64 = @max(layer.dst_y, 0);
    const dst_x_end: i64 = @min(layer.dst_x + layer_w, out_width);
    const dst_y_end: i64 = @min(layer.dst_y + layer_h, out_height);
    if (dst_x_start >= dst_x_end or dst_y_start >= dst_y_end) return;

    // `overlay[..., 3] * (1.0 - alpha / 255.0)` then `.astype(np.uint8)`:
    // numpy truncates toward zero, so the mask is quantized before it is used.
    const alpha_factor: f64 = 1.0 - @as(f64, @floatFromInt(layer.alpha)) / 255.0;
    const src_color_r: f64 = @as(f64, @floatFromInt(layer.red)) / 255.0;
    const src_color_g: f64 = @as(f64, @floatFromInt(layer.green)) / 255.0;
    const src_color_b: f64 = @as(f64, @floatFromInt(layer.blue)) / 255.0;

    var dst_y = dst_y_start;
    while (dst_y < dst_y_end) : (dst_y += 1) {
        const src_y: usize = @intCast(dst_y - layer.dst_y);
        const row = layerRow(layer, src_y) orelse break;
        var dst_x = dst_x_start;
        while (dst_x < dst_x_end) : (dst_x += 1) {
            const src_x: usize = @intCast(dst_x - layer.dst_x);
            const mask = row[src_x];
            const quantized: u8 = truncateChannel(@as(f64, @floatFromInt(mask)) * alpha_factor);
            const src_alpha: f64 = @as(f64, @floatFromInt(quantized)) / 255.0;

            const offset = (@as(usize, @intCast(dst_y)) * width + @as(usize, @intCast(dst_x))) * 4;
            const dst_r = @as(f64, @floatFromInt(out_rgba[offset + 0])) / 255.0;
            const dst_g = @as(f64, @floatFromInt(out_rgba[offset + 1])) / 255.0;
            const dst_b = @as(f64, @floatFromInt(out_rgba[offset + 2])) / 255.0;
            const dst_alpha = @as(f64, @floatFromInt(out_rgba[offset + 3])) / 255.0;

            const inv = 1.0 - src_alpha;
            const out_alpha = src_alpha + dst_alpha * inv;
            const dst_scale = dst_alpha * inv;
            out_rgba[offset + 0] = truncateChannel((src_color_r * src_alpha + dst_r * dst_scale) * 255.0);
            out_rgba[offset + 1] = truncateChannel((src_color_g * src_alpha + dst_g * dst_scale) * 255.0);
            out_rgba[offset + 2] = truncateChannel((src_color_b * src_alpha + dst_b * dst_scale) * 255.0);
            out_rgba[offset + 3] = truncateChannel(out_alpha * 255.0);
        }
    }
}

/// numpy's `astype(np.uint8)`: truncate toward zero and clamp.
fn truncateChannel(value: f64) u8 {
    if (!(value > 0)) return 0;
    if (value >= 255.0) return 255;
    return @intFromFloat(value);
}

/// `PIL.Image.resize(..., LANCZOS)` in the horizontal direction only, followed
/// by `final.paste(ret, ((frame_width - ret.width) // 2, 0))` on a transparent
/// frame-sized canvas.
///
/// Mirrors PIL's resampler: Lanczos-3 kernel (`3·sin(πx)·sin(πx/3)/(π²x²)`),
/// support widened by the downscale factor so the filter stays anti-aliased.
fn resizeHorizontally(
    gpa: Allocator,
    out_rgba: []u8,
    width: u32,
    height: u32,
    scaled_width: i64,
) Error!void {
    const source_width: usize = width;
    const target_width: usize = @intCast(scaled_width);
    const row_len = source_width * 4;
    const total = row_len * @as(usize, height);

    const source = try gpa.dupe(u8, out_rgba[0..total]);
    defer gpa.free(source);
    @memset(out_rgba[0..total], 0);

    const paste_x: i64 = @divFloor(@as(i64, @intCast(width)) - scaled_width, 2);

    // Precompute the filter for every target column: PIL normalizes the
    // weights and clamps the window to the source.
    const scale = @as(f64, @floatFromInt(source_width)) / @as(f64, @floatFromInt(target_width));
    const filter_scale = @max(scale, 1.0);
    const support = 3.0 * filter_scale;

    var column: usize = 0;
    var first_sample: std.ArrayList(usize) = .empty;
    defer first_sample.deinit(gpa);
    var weights: std.ArrayList(f64) = .empty;
    defer weights.deinit(gpa);

    while (column < target_width) : (column += 1) {
        const center = (@as(f64, @floatFromInt(column)) + 0.5) * scale;
        const window_start: i64 = @max(0, @as(i64, @intFromFloat(@floor(center - support))));
        const window_end: i64 = @min(@as(i64, @intCast(source_width)), std.math.lossyCast(i64, @ceil(center + support)));

        first_sample.clearRetainingCapacity();
        weights.clearRetainingCapacity();
        var weight_sum: f64 = 0;
        var sample = window_start;
        while (sample < window_end) : (sample += 1) {
            const distance = (@as(f64, @floatFromInt(sample)) + 0.5 - center) / filter_scale;
            const weight = lanczos(distance);
            weight_sum += weight;
            try first_sample.append(gpa, @intCast(sample));
            try weights.append(gpa, weight);
        }
        if (weight_sum == 0) continue;

        const dst_x = paste_x + @as(i64, @intCast(column));
        if (dst_x < 0 or dst_x >= @as(i64, @intCast(width))) continue;
        const dst_column: usize = @intCast(dst_x);

        for (0..height) |y| {
            const row_offset = y * row_len;
            var accum = [4]f64{ 0, 0, 0, 0 };
            for (first_sample.items, weights.items) |sample_index, weight| {
                const src = row_offset + sample_index * 4;
                for (0..4) |channel| {
                    accum[channel] += @as(f64, @floatFromInt(source[src + channel])) * weight;
                }
            }
            const dst = row_offset + dst_column * 4;
            for (0..4) |channel| {
                out_rgba[dst + channel] = roundChannel(accum[channel] / weight_sum);
            }
        }
    }
}

/// `sin(πx)·sin(πx/3) / (π²x²/3)` — PIL's `lanczos_filter`.
fn lanczos(x: f64) f64 {
    if (x == 0) return 1;
    const abs = @abs(x);
    if (abs >= 3.0) return 0;
    const pi_x = std.math.pi * x;
    return 3.0 * @sin(pi_x) * @sin(pi_x / 3.0) / (pi_x * pi_x);
}

/// PIL's `clip8`: round to nearest and clamp.
fn roundChannel(value: f64) u8 {
    if (!(value > 0)) return 0;
    if (value >= 255.0) return 255;
    return @intFromFloat(value + 0.5);
}

/// `AssLibrary._message_cb`: log libass messages at or below
/// `message_level`. The Python code passed `MSGL_NONE`, which no message
/// satisfies, so nothing is ever logged. libass wants a C callback anyway.
fn messageCallback(
    level: c_int,
    fmt: [*c]const u8,
    args: [*c]c.struct___va_list_tag_1,
    data: ?*anyopaque,
) callconv(.c) void {
    _ = level;
    _ = fmt;
    _ = args;
    _ = data;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The ASS file of `ref/ass_renderer/ass_renderer/tests/test_renderer.py`.
pub const test_ass_file =
    "\xEF\xBB\xBF[Script Info]\n" ++
    "WrapStyle: 0\n" ++
    "ScaledBorderAndShadow: yes\n" ++
    "YCbCr Matrix: TV.601\n" ++
    "PlayResX: 1920\n" ++
    "PlayResY: 1080\n" ++
    "\n" ++
    "[V4+ Styles]\n" ++
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n" ++
    "Style: Default,Arial,55,&H00E7F4FF,&H000000FF,&H0025315A,&H00000000,-1,0,0,0,100,100,0,0,1,2.5,0,2,10,10,10,1\n" ++
    "\n" ++
    "[Events]\n" ++
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" ++
    "Dialogue: 0,0:00:06.21,0:00:07.22,Default,,0,0,0,,Ako!{NOTE:アコ}\n" ++
    "Dialogue: 0,0:00:08.71,0:00:10.95,Default,,0,0,0,,- Shizu!\\N- Ako!\n";

test "renderer renders nothing before its first event" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try renderer.setSource(test_ass_file, 800, 600);

    const width: u32 = 800;
    const height: u32 = 600;
    const pixels = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(pixels);

    try renderer.render(0, 1.0, pixels, width, height);
    try testing.expect(std.mem.allEqual(u8, pixels, 0));
}

test "renderer draws an event in the lower half of the frame" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try renderer.setSource(test_ass_file, 800, 600);

    const width: u32 = 800;
    const height: u32 = 600;
    const pixels = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(pixels);

    try renderer.render(6210, 1.0, pixels, width, height);

    // Alignment 2 / MarginV 10 at PlayResY 1080 -> a bottom-centred line.
    var opaque_pixels: usize = 0;
    var min_y: usize = height;
    var max_y: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            if (pixels[(y * width + x) * 4 + 3] > 0) {
                opaque_pixels += 1;
                min_y = @min(min_y, y);
                max_y = @max(max_y, y);
            }
        }
    }
    try testing.expect(opaque_pixels > 1000);
    try testing.expect(min_y > height / 2);
    try testing.expect(max_y < height);

    // At 9 s the second, different event is on screen instead.
    const other = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(other);
    try renderer.render(9000, 1.0, other, width, height);
    try testing.expect(!std.mem.eql(u8, pixels, other));
}

test "renderer composites premultiplied rgba" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try renderer.setSource(test_ass_file, 200, 100);

    const width: u32 = 200;
    const height: u32 = 100;
    const pixels = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(pixels);

    try renderer.render(6210, 1.0, pixels, width, height);

    // Every touched pixel is premultiplied: each colour channel is at most the
    // alpha channel.
    for (0..height) |y| {
        for (0..width) |x| {
            const offset = (y * width + x) * 4;
            const alpha = pixels[offset + 3];
            try testing.expect(pixels[offset + 0] <= alpha);
            try testing.expect(pixels[offset + 1] <= alpha);
            try testing.expect(pixels[offset + 2] <= alpha);
        }
    }
}

test "renderer rejects a missing source, a zero resolution and a short buffer" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();

    var pixels: [64]u8 = @splat(0);
    try testing.expectError(error.NoSource, renderer.render(0, 1.0, &pixels, 2, 2));

    try renderer.setSource(test_ass_file, 4, 4);
    try testing.expectError(error.BadResolution, renderer.render(0, 1.0, &pixels, 0, 2));
    try testing.expectError(error.BadOutputSize, renderer.render(0, 1.0, pixels[0..8], 2, 2));
}

test "setSource twice replaces the track" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();

    try renderer.setSource(test_ass_file, 320, 240);
    try renderer.setSource(test_ass_file, 640, 480);

    const pixels = try testing.allocator.alloc(u8, 640 * 480 * 4);
    defer testing.allocator.free(pixels);
    try renderer.render(6210, 1.0, pixels, 640, 480);
    try testing.expect(!std.mem.allEqual(u8, pixels, 0));
}

test "empty ass text is reported" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try testing.expectError(error.ReadMemoryFailed, renderer.setSource("", 640, 480));
}

test "aspect ratio widens and centers the frame" {
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try renderer.setSource(test_ass_file, 200, 100);

    const width: u32 = 200;
    const height: u32 = 100;
    const pixels = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(pixels);

    // aspect 0.5 halves the width and centers it: the outer columns stay
    // transparent, the middle carries the subtitle.
    try renderer.render(6210, 0.5, pixels, width, height);
    var left_opaque = false;
    var middle_opaque = false;
    for (0..height) |y| {
        if (pixels[(y * width + 5) * 4 + 3] > 0) left_opaque = true;
        if (pixels[(y * width + width / 2) * 4 + 3] > 0) middle_opaque = true;
    }
    try testing.expect(!left_opaque);
    try testing.expect(middle_opaque);
}
