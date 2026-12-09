//! libass renderer: port of `ref/ass_renderer/ass_renderer/{libass,renderer}.py`.
//!
//! Python's `AssRenderer` builds a libass library + renderer, feeds the ASS
//! text through `ass_read_memory`, sets frame and storage size, configures
//! fontconfig with `ass_set_fonts(..., FONTPROVIDER_AUTODETECT, ...)`, then
//! alpha-composites the `ASS_Image` linked list returned by `ass_render_frame`
//! into an RGBA bitmap and resizes it horizontally by the pixel aspect ratio.
//!
//! The compositing `renderer.py` did per pixel with numpy
//! (`out = colour * src_alpha + dst * dst_alpha * (1 - src_alpha)`, i.e. the
//! premultiplied "over" operator, starting from a fully transparent
//! destination) is one `z2d.compositor.SurfaceCompositor.run` batch per layer:
//! the layer's colour (a `z2d.pixel.RGBA` pixel source) composited `.dst_in`
//! with the layer's coverage as a `z2d` a8 mask surface, then `.src_over` onto
//! the RGBA canvas. The horizontal Lanczos resize keeps `sws_scale` with
//! `SWS_LANCZOS`, the filter PIL used (no Zig package resizes images).

const std = @import("std");
const c = @import("c_ass");
const swscale = @import("c_swscale");
const z2d = @import("z2d");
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
    /// `sws_scale` refused to resize the subtitle layer.
    ResizeFailed,
    OutOfMemory,
    /// A dimension does not fit z2d's `i32` geometry.
    ResolutionTooLarge,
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

        var canvas = try Canvas.init(self.allocator, width, height);
        defer canvas.deinit();

        const layers = try self.renderRaw(time_ms, self.allocator);
        defer self.allocator.free(layers);
        for (layers) |layer| try canvas.blend(layer);
        @memcpy(out_rgba[0..total], std.mem.sliceAsBytes(canvas.pixels()));

        // `int(width * aspect_ratio)`, kept only when it stays inside the
        // frame and actually changes the width.
        const scaled: f64 = @floatFromInt(width);
        const scaled_width: i64 = @intFromFloat(scaled * aspect_ratio);
        if (scaled_width > 0 and scaled_width != @as(i64, @intCast(width))) {
            const target: u32 = @intCast(scaled_width);
            try canvas.resizeHorizontally(out_rgba[0..total], width, height, target);
        }
    }
};

/// The RGBA canvas every `ASS_Image` layer is composited onto: a
/// `z2d.Surface` of `image_surface_rgba` pixels (`z2d.pixel.RGBA`, i.e. the
/// `R,G,B,A` byte layout the renderer's output contract promises).
///
/// The surface owns its buffer (`z2d.Surface.init`), because z2d addresses
/// pixels as `[]pixel.RGBA` (4-byte aligned) while `render` writes into the
/// caller's byte slice; [`pixels`] is copied out when the layers are done.
const Canvas = struct {
    surface: z2d.Surface,
    gpa: Allocator,
    /// Scratch coverage of the layer being composited, tightly packed.
    mask: std.ArrayListUnmanaged(z2d.pixel.Alpha8) = .empty,

    fn init(gpa: Allocator, width: u32, height: u32) Error!Canvas {
        if (width > std.math.maxInt(i32) or height > std.math.maxInt(i32)) {
            return error.ResolutionTooLarge;
        }
        const surface = z2d.Surface.init(
            .image_surface_rgba,
            gpa,
            @intCast(width),
            @intCast(height),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidWidth, error.InvalidHeight => return error.ResolutionTooLarge,
        };
        return .{ .surface = surface, .gpa = gpa };
    }

    fn deinit(self: *Canvas) void {
        self.surface.deinit(self.gpa);
        self.mask.deinit(self.gpa);
    }

    /// The canvas pixels as the packed `R,G,B,A` bytes of the output contract.
    fn pixels(self: *const Canvas) []const z2d.pixel.RGBA {
        return self.surface.image_surface_rgba.buf;
    }

    /// Blends one `ASS_Image` layer, following `renderer.py`:
    ///
    /// ```python
    /// overlay[..., 3] = (mask * (1.0 - alpha / 255.0)).astype(np.uint8)
    /// src_alpha = overlay[..., 3] / 255
    /// out_alpha = src_alpha + dst_alpha * (1 - src_alpha)
    /// out_color = colour * src_alpha + dst_color * dst_alpha * (1 - src_alpha)
    /// ```
    ///
    /// The layer's alpha factor is folded into the mask (as `astype(uint8)`
    /// truncates it); the layer's colour becomes a `z2d` pixel source, the mask
    /// an a8 surface (`dst_in` multiplies the colour by the coverage), and
    /// `src_over` does the premultiplied "over" arithmetic:
    /// `out = colour * mask + dst * (1 - mask)`.
    fn blend(self: *Canvas, layer: Layer) Error!void {
        if (layer.w == 0 or layer.h == 0) return;
        const bitmap = layer.bitmap orelse return;

        const width: u32 = @intCast(self.surface.getWidth());
        const height: u32 = @intCast(self.surface.getHeight());

        // The mask rect placed on the canvas, intersected with the canvas.
        const left: i64 = @max(layer.dst_x, 0);
        const top: i64 = @max(layer.dst_y, 0);
        const right: i64 = @min(layer.dst_x + @as(i64, @intCast(layer.w)), @as(i64, width));
        const bottom: i64 = @min(layer.dst_y + @as(i64, @intCast(layer.h)), @as(i64, height));
        if (left >= right or top >= bottom) return;

        const columns: u32 = @intCast(right - left);
        const rows: u32 = @intCast(bottom - top);

        // The mask surface is tightly packed; the layer's bitmap keeps its own
        // stride, so rows are read through it.
        const needed = std.math.mul(usize, columns, rows) catch return error.OutOfMemory;
        try self.mask.resize(self.gpa, needed);

        var mask_surface = z2d.Surface.initBuffer(
            .image_surface_alpha8,
            null,
            self.mask.items,
            @intCast(columns),
            @intCast(rows),
        );

        const alpha_factor = 1.0 - @as(f64, @floatFromInt(layer.alpha)) / 255.0;
        for (0..rows) |row| {
            const src_row: usize = @intCast(top + @as(i64, @intCast(row)) - layer.dst_y);
            const src_offset = src_row * layer.stride + @as(usize, @intCast(left - layer.dst_x));
            const src = bitmap[src_offset..][0..columns];
            const dst = mask_surface.image_surface_alpha8.buf[row * columns ..][0..columns];
            for (src, dst) |coverage, *out| {
                // numpy's `astype(np.uint8)`: truncate toward zero.
                const value = @as(f64, @floatFromInt(coverage)) * alpha_factor;
                out.* = .{ .a = if (value > 0) @intFromFloat(@min(value, 255.0)) else 0 };
            }
        }

        const color: z2d.pixel.RGBA = .{
            .r = layer.red,
            .g = layer.green,
            .b = layer.blue,
            .a = 255,
        };
        z2d.compositor.SurfaceCompositor.run(&self.surface, @intCast(left), @intCast(top), 2, .{
            // colour IN mask: the layer's premultiplied colour for this rect.
            .{ .operator = .dst_in, .dst = .{ .pixel = .{ .rgba = color } }, .src = .{ .surface = &mask_surface } },
            // ... composited over the canvas.
            .{ .operator = .src_over },
        }, .{});
    }

    /// `PIL.Image.resize((scaled_width, height), LANCZOS)` on the horizontal
    /// axis alone, then `final.paste(ret, ((width - scaled_width) // 2, 0))`
    /// onto a transparent frame-sized canvas.
    fn resizeHorizontally(self: *Canvas, out_rgba: []u8, width: u32, height: u32, scaled_width: u32) Error!void {
        const row_bytes = std.math.mul(usize, scaled_width, 4) catch return error.OutOfMemory;
        const scaled = try self.gpa.alloc(u8, row_bytes * height);
        defer self.gpa.free(scaled);

        const context = swscale.sws_getContext(
            @intCast(width),
            @intCast(height),
            swscale.AV_PIX_FMT_RGBA,
            @intCast(scaled_width),
            @intCast(height),
            swscale.AV_PIX_FMT_RGBA,
            swscale.SWS_LANCZOS,
            null,
            null,
            null,
        ) orelse return error.OutOfMemory;
        defer swscale.sws_freeContext(context);

        const source_planes = [4]?[*]const u8{ out_rgba.ptr, null, null, null };
        const source_strides = [4]c_int{ @intCast(width * 4), 0, 0, 0 };
        const dest_planes = [4]?[*]u8{ scaled.ptr, null, null, null };
        const dest_strides = [4]c_int{ @intCast(row_bytes), 0, 0, 0 };
        if (swscale.sws_scale(context, &source_planes, &source_strides, 0, @intCast(height), &dest_planes, &dest_strides) < 0) {
            return error.ResizeFailed;
        }

        // `paste` overwrites: the scaled layer is copied at its centred
        // offset, and a negative offset crops it at the left.
        @memset(out_rgba, 0);
        const paste_x: i64 = @divFloor(@as(i64, @intCast(width)) - @as(i64, @intCast(scaled_width)), 2);
        for (0..height) |row| {
            const dst_left = @max(paste_x, 0);
            const src_left = @max(-paste_x, 0);
            const count = @min(@as(i64, @intCast(scaled_width)) - src_left, @as(i64, @intCast(width)) - dst_left);
            if (count <= 0) continue;
            const dst_offset = (@as(usize, row) * width + @as(usize, @intCast(dst_left))) * 4;
            const src_offset = (@as(usize, row) * scaled_width + @as(usize, @intCast(src_left))) * 4;
            @memcpy(
                out_rgba[dst_offset..][0 .. @as(usize, @intCast(count)) * 4],
                scaled[src_offset..][0 .. @as(usize, @intCast(count)) * 4],
            );
        }
    }
};

/// The `va_list` parameter of libass's message callback as the translated
/// header spells it: its C type is target specific (a pointer to
/// `struct __va_list_tag` on x86_64, `char *` on arm64 Darwin).
const MessageArgs = blk: {
    const Callback = @typeInfo(@typeInfo(@TypeOf(c.ass_set_message_cb)).@"fn".param_types[1].?).optional.child;
    break :blk @typeInfo(@typeInfo(Callback).pointer.child).@"fn".param_types[2].?;
};

/// `AssLibrary._message_cb`: log libass messages at or below
/// `message_level`. The Python code passed `MSGL_NONE`, which no message
/// satisfies, so nothing is ever logged. libass wants a C callback anyway.
fn messageCallback(
    level: c_int,
    fmt: [*c]const u8,
    args: MessageArgs,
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

test "widening stretches the subtitle horizontally" {
    // A wider aspect ratio resamples the layer to a wider canvas; the drawn
    // pixels must spread out past the narrow frame's right edge.
    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try renderer.setSource(test_ass_file, 200, 100);

    const width: u32 = 200;
    const height: u32 = 100;
    const narrow = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(narrow);
    const wide = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(wide);

    try renderer.render(6210, 1.0, narrow, width, height);
    try renderer.render(6210, 2.0, wide, width, height);

    var narrow_columns: usize = 0;
    var wide_columns: usize = 0;
    for (0..width) |x| {
        var in_narrow = false;
        var in_wide = false;
        for (0..height) |y| {
            if (narrow[(y * width + x) * 4 + 3] > 0) in_narrow = true;
            if (wide[(y * width + x) * 4 + 3] > 0) in_wide = true;
        }
        if (in_narrow) narrow_columns += 1;
        if (in_wide) wide_columns += 1;
    }
    try testing.expect(wide_columns > narrow_columns);
}

test "a bottom centred event paints opaque pixels near the bottom" {
    // The reporter's file: PlayRes 640x360 rendered into a 640x480 frame, a
    // white event with a dark outline at the bottom centre.
    const ass =
        "[Script Info]\n" ++
        "ScriptType: v4.00+\n" ++
        "PlayResX: 640\n" ++
        "PlayResY: 360\n" ++
        "\n" ++
        "[V4+ Styles]\n" ++
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n" ++
        "Style: Default,DejaVu Sans,40,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,1,2,10,10,20,1\n" ++
        "\n" ++
        "[Events]\n" ++
        "Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\n" ++
        "Dialogue: 0,0:00:00.50,0:00:01.20,Default,Bob,0,0,0,,Second line\n";

    var renderer = try AssRenderer.init(testing.allocator);
    defer renderer.deinit();
    try renderer.setSource(ass, 640, 480);

    const width: u32 = 640;
    const height: u32 = 480;
    const pixels = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(pixels);

    try renderer.render(700, 1.0, pixels, width, height);

    // `ASS_Image` bitmaps are premultiplied: a covered pixel has alpha and a
    // colour at most as bright as that alpha, and the painted pixels sit in
    // the lower half (alignment 2, MarginV 20 at PlayResY 360).
    var covered: usize = 0;
    var bottom_half: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            const offset = (y * width + x) * 4;
            const alpha = pixels[offset + 3];
            if (alpha == 0) continue;
            covered += 1;
            if (y >= height / 2) bottom_half += 1;
            try testing.expect(pixels[offset + 0] <= alpha);
            try testing.expect(pixels[offset + 1] <= alpha);
            try testing.expect(pixels[offset + 2] <= alpha);
        }
    }
    try testing.expect(covered > 1000);
    try testing.expect(bottom_half * 100 >= covered * 99);

    // 700 ms is inside the event; before it nothing is painted.
    try renderer.render(0, 1.0, pixels, width, height);
    try testing.expect(std.mem.allEqual(u8, pixels, 0));
}
