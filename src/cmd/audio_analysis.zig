//! Audio for scripts that cannot look at the GUI: the spectrogram of the
//! audio panel as a PNG (`render-spectrogram`) and the loudness over time
//! (`audio-levels`), for finding where speech starts and ends.
//!
//! Both map times to samples the way the audio panel does
//! (`media.spectrogram`): with a video loaded, the audio is aligned to its
//! first frame.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const media = @import("media");

const common = @import("common/root.zig");
const sub_util = @import("sub_util.zig");
const png_filter = @import("save_screenshot.zig").png_filter;

const spectrogram = media.spectrogram;

const range_args = [_]api.ArgSpec{
    .{ .dest = "from", .value_type = .time, .flags = &.{"--from"}, .default = "av.s", .help = "start of the range (default: the start of the audio view)" },
    .{ .dest = "to", .value_type = .time, .flags = &.{"--to"}, .default = "av.e", .help = "end of the range (default: the end of the audio view)" },
};

fn readyAudio(ctx: *api.Context) anyerror!*api.AudioStream {
    const stream = ctx.api.audio.currentStream() catch
        return ctx.unavailable("no audio is loaded (load-audio -p FILE)", .{});
    if (stream.hasFailed()) return ctx.unavailable("the audio failed to load: {s}", .{stream.lastMessage()});
    if (!stream.isReady()) return ctx.unavailable("the audio is still loading (bubblesub-cli wait media-ready)", .{});
    return stream;
}

fn readRange(ctx: *api.Context) anyerror![2]i64 {
    const from = try sub_util.ptsValue(ctx, "from", null, false) orelse 0;
    const to = try sub_util.ptsValue(ctx, "to", null, false) orelse 0;
    if (to <= from) return ctx.fail("the range is empty: {d} ms to {d} ms", .{ from, to });
    return .{ from, to };
}

/// The first video frame time the audio panel aligns the audio to.
fn videoFirstTimecode(a: *api.Api) ?i64 {
    const stream = a.video.currentStream() catch return null;
    if (!stream.isReady()) return null;
    const timecodes = stream.timecodes() catch return null;
    return if (timecodes.len > 0) timecodes[0] else null;
}

/// `render-spectrogram [--from av.s] [--to av.e] [-p PATH] [--width 1000]
/// [--height 256] [--lines]`.
pub const render_spectrogram: api.Command = .{
    .names = &.{"render-spectrogram"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Saves the spectrogram of an audio range as a PNG image.",
    .help_text_extra = "Time runs left to right, low frequencies are at the bottom and louder is brighter, " ++
        "like the audio panel. --lines marks where subtitles start (green) and end (red).",
    .args = &(range_args ++ [_]api.ArgSpec{
        .{ .dest = "path", .value_type = .path, .flags = &.{ "-p", "--path" }, .default = "", .help = "PNG file to write" },
        .{ .dest = "width", .value_type = .int, .flags = &.{"--width"}, .default = "1000", .help = "image width in pixels" },
        .{ .dest = "height", .value_type = .int, .flags = &.{"--height"}, .default = "256", .help = "image height in pixels" },
        .{ .dest = "lines", .flags = &.{"--lines"}, .action = .store_true, .help = "mark the starts and ends of the subtitles" },
    }),
    .examples = &.{
        .{ .cmdline = "render-spectrogram --from 's12.s-1000ms' --to 's12.e+1000ms' --lines -p line12.png", .help = "line 12 with a second around it" },
    },
    .run = runSpectrogram,
};

fn runSpectrogram(ctx: *api.Context) anyerror!void {
    const stream = try readyAudio(ctx);
    const range = try readRange(ctx);
    const width = try dimension(ctx, "width", "--width");
    const height = try dimension(ctx, "height", "--height");

    var path: common.FancyPath = .{ .api = ctx.api, .value = ctx.str("path") orelse "" };
    const default_name = try std.fmt.allocPrint(ctx.arena, "spectrogram-{d}-{d}.png", .{ range[0], range[1] });
    const resolved = path.getSavePath(ctx.arena, png_filter, null, default_name) catch |err| switch (err) {
        error.CommandCanceled => return error.CommandCanceled,
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return error.OutOfMemory,
    };

    const pixels = try renderPixels(ctx.api, ctx.arena, stream, range, width, height);
    if (ctx.flag("lines")) markLines(ctx.api, pixels, range, width, height);
    media.png.writeFile(ctx.api.gpa, ctx.api.io, resolved, width, height, 3, pixels) catch |err|
        return ctx.fail("cannot write {s}: {s}", .{ resolved, @errorName(err) });

    const js = try ctx.out();
    try js.objectField("path");
    try js.write(resolved);
    try js.objectField("from");
    try ctx.writeTime(js, range[0]);
    try js.objectField("to");
    try ctx.writeTime(js, range[1]);
    try js.objectField("width");
    try js.write(width);
    try js.objectField("height");
    try js.write(height);
}

fn dimension(ctx: *api.Context, dest: []const u8, flag: []const u8) anyerror!u32 {
    const value = try sub_util.intArg(ctx, dest, flag) orelse 0;
    if (value < 16 or value > 8192) return ctx.fail("argument {s}: expected 16 to 8192", .{flag});
    return @intCast(value);
}

/// RGB pixels of the spectrogram: one FFT column per image column, the
/// column's frequency bins squeezed into the image height (the loudest bin
/// of each pixel row wins, so narrow lines stay visible).
fn renderPixels(a: *api.Api, arena: Allocator, stream: *api.AudioStream, range: [2]i64, width: u32, height: u32) ![]u8 {
    const sample_rate = try stream.sampleRate();
    const format = try stream.sampleFormat();
    const channels = try stream.channelCount();
    const frame_bytes = format.byteSize() * @as(usize, @max(channels, 1));
    const video_first = videoFirstTimecode(a);

    const raw = try arena.alloc(u8, frame_bytes * spectrogram.window_size);
    const mono = try arena.alloc(f32, spectrogram.window_size);
    var workspace = try spectrogram.Workspace.init(a.gpa);
    defer workspace.deinit();
    const colors = spectrogram.generateColorTable(spectrogram.rgb(0, 0, 0), spectrogram.rgb(255, 255, 255));

    const pixels = try arena.alloc(u8, @as(usize, width) * height * 3);
    @memset(pixels, 0);
    const span: f64 = @floatFromInt(range[1] - range[0]);
    for (0..width) |x| {
        const pts = range[0] + @as(i64, @intFromFloat(span * (@as(f64, @floatFromInt(x)) + 0.5) / @as(f64, @floatFromInt(width))));
        const block = spectrogram.blockIdxFromPts(pts, sample_rate);
        const first = spectrogram.firstSample(block, sample_rate, video_first);
        const frames = stream.getSamplesRaw(first, spectrogram.window_size, raw) catch 0;
        if (frames == 0) continue;
        try spectrogram.toMono(format, @intCast(channels), raw[0 .. frames * frame_bytes], mono);
        const column = try spectrogram.column(&workspace, mono[0..frames], 100);
        for (0..height) |y| {
            const bin_start = y * spectrogram.column_height / height;
            const bin_end = @max(bin_start + 1, (y + 1) * spectrogram.column_height / height);
            var loudest: u8 = 0;
            for (column[bin_start..bin_end]) |value| loudest = @max(loudest, value);
            const color = colors[loudest];
            const offset = (y * width + x) * 3;
            pixels[offset] = color.red;
            pixels[offset + 1] = color.green;
            pixels[offset + 2] = color.blue;
        }
    }
    return pixels;
}

/// Vertical lines where subtitles start (green) and end (red).
fn markLines(a: *api.Api, pixels: []u8, range: [2]i64, width: u32, height: u32) void {
    const span: f64 = @floatFromInt(range[1] - range[0]);
    for (a.subs.events().slice()) |event| {
        const marks = [2]struct { pts: i64, rgb: [3]u8 }{
            .{ .pts = event.start, .rgb = .{ 0, 200, 0 } },
            .{ .pts = event.end, .rgb = .{ 220, 0, 0 } },
        };
        for (marks) |mark| {
            if (mark.pts < range[0] or mark.pts > range[1]) continue;
            const x: usize = @min(width - 1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(mark.pts - range[0])) * @as(f64, @floatFromInt(width)) / span)));
            for (0..height) |y| @memcpy(pixels[(y * width + x) * 3 ..][0..3], &mark.rgb);
        }
    }
}

/// `audio-levels [--from av.s] [--to av.e] [--step 100] [--limit 2000]`.
pub const audio_levels: api.Command = .{
    .names = &.{"audio-levels"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Measures the loudness of the audio over time.",
    .help_text_extra = "Each step reports the RMS and the peak level in dBFS (0 is full scale, -100 is " ++
        "silence); speech stands out from the quiet between lines.",
    .args = &(range_args ++ [_]api.ArgSpec{
        .{ .dest = "step", .value_type = .time, .flags = &.{"--step"}, .default = "100ms", .help = "length of one measurement" },
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "2000", .help = "most measurements in the answer (0: no limit)" },
    }),
    .examples = &.{
        .{ .cmdline = "audio-levels --from 's12.s-500ms' --to 's12.e+500ms' --step 50", .help = "where the speech of line 12 begins and ends" },
    },
    .run = runLevels,
};

fn runLevels(ctx: *api.Context) anyerror!void {
    const stream = try readyAudio(ctx);
    const range = try readRange(ctx);
    const step = try sub_util.ptsValue(ctx, "step", 0, false) orelse 100;
    if (step < 10) return ctx.fail("argument --step: use at least 10 ms", .{});
    const limit_value = try sub_util.intArg(ctx, "limit", "--limit") orelse 2000;
    if (limit_value < 0) return ctx.fail("argument --limit: must not be negative", .{});
    const limit: usize = if (limit_value == 0) std.math.maxInt(usize) else @intCast(limit_value);

    const sample_rate: i64 = try stream.sampleRate();
    const channels: usize = @max(1, try stream.channelCount());
    const offset: i64 = if (videoFirstTimecode(ctx.api)) |first| @divFloor(first * sample_rate, 1000) else 0;
    const frames_per_step: usize = @intCast(@max(1, @divTrunc(step * sample_rate, 1000)));
    const buffer = try ctx.arena.alloc(f32, frames_per_step * channels);

    const js = try ctx.out();
    try js.objectField("step");
    try ctx.writeTime(js, step);
    try js.objectField("levels");
    try js.beginArray();
    var count: usize = 0;
    var pts = range[0];
    while (pts < range[1]) : (pts += step) {
        count += 1;
        if (count > limit) continue;
        const first = @max(0, @divFloor(pts * sample_rate, 1000) - offset);
        const frames = stream.getSamples(first, frames_per_step, buffer) catch 0;
        const samples = buffer[0 .. frames * channels];
        var sum: f64 = 0;
        var peak: f64 = 0;
        for (samples) |sample| {
            const value: f64 = sample;
            sum += value * value;
            peak = @max(peak, @abs(value));
        }
        const rms = if (samples.len > 0) @sqrt(sum / @as(f64, @floatFromInt(samples.len))) else 0;
        try js.beginObject();
        try js.objectField("pts");
        try ctx.writeTime(js, pts);
        try js.objectField("rms");
        try js.write(decibels(rms));
        try js.objectField("peak");
        try js.write(decibels(peak));
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("count");
    try js.write(count);
    try js.objectField("truncated");
    try js.write(count > limit);
}

/// dBFS rounded to 0.1, -100 for silence.
fn decibels(amplitude: f64) f64 {
    if (amplitude <= 1e-5) return -100;
    return @round(20.0 * std.math.log10(amplitude) * 10.0) / 10.0;
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &render_spectrogram, &audio_levels };

test decibels {
    try std.testing.expectEqual(@as(f64, 0), decibels(1.0));
    try std.testing.expectEqual(@as(f64, -6), decibels(0.5));
    try std.testing.expectEqual(@as(f64, -100), decibels(0));
}
