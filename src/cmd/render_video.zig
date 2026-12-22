//! `video-cuts` and `render-video`: visual shot-cut detection and tiled
//! video contact sheets for final-stage subtitle verification (shot boundaries,
//! on-screen speaker changes, and lip/mouth opening and closing).
//!
//! Intended as the final filter after audio metrics (`audio-speech`,
//! `sub-check-timing`) and `render-audio` have narrowed the candidate
//! boundaries: `video-cuts` finds true visual shot changes (filtering out
//! periodic GOP keyframes), and `render-video` packs 2–24 timestamped frames
//! into a single Set-of-Mark PNG (`F1, F2…`) with optional native-resolution
//! `--crop` zooming onto a character's face or mouth.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");
const media = @import("media");

const analysis = @import("audio_analysis.zig");
const common = @import("common/root.zig");
const render_audio = @import("render_audio.zig");
const sub_util = @import("sub_util.zig");
const png_filter = @import("save_screenshot.zig").png_filter;

const Rgb = render_audio.Rgb;
const Canvas = render_audio.Canvas;
const video_cuts_mod = media.video_cuts;

const default_span_ms: i64 = 1500;
const max_span_ms: i64 = 60_000;
const min_span_ms: i64 = 80;
const tile_gutter: u32 = 2;

const bg_color: Rgb = .{ 10, 10, 14 };
const label_bg: Rgb = .{ 12, 12, 16 };
const time_color: Rgb = .{ 255, 232, 92 };
const id_color: Rgb = .{ 245, 245, 245 };
const cut_color: Rgb = .{ 245, 200, 45 };
const dark_text: Rgb = .{ 12, 12, 16 };
const bar_colors = [2]Rgb{ .{ 40, 80, 160 }, .{ 110, 60, 150 } };
const start_color: Rgb = .{ 40, 220, 60 };
const end_color: Rgb = .{ 240, 60, 60 };

/// Returns the current ready video stream or fails with a clear hint.
pub fn readyVideo(ctx: *api.Context) anyerror!*api.VideoStream {
    const stream = ctx.api.video.currentStream() catch
        return ctx.unavailable("no video is loaded (load-video -p FILE)", .{});
    if (stream.hasFailed()) return ctx.unavailable("the video failed to load: {s}", .{stream.lastMessage()});
    if (!stream.isReady()) return ctx.unavailable("the video is still loading (bubblesub-cli wait media-ready)", .{});
    return stream;
}

/// Writes one visual shot cut object (`C1`, `C2`, …) into JSON.
pub fn writeCut(ctx: *api.Context, js: *std.json.Stringify, id_num: usize, cut: video_cuts_mod.Cut) !void {
    var id_buf: [16]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "C{d}", .{id_num}) catch unreachable;
    try js.beginObject();
    try js.objectField("id");
    try js.write(id);
    try js.objectField("pts");
    try ctx.writeTime(js, cut.pts);
    try js.objectField("frame");
    try js.write(cut.frame);
    try js.objectField("prev_pts");
    try ctx.writeTime(js, cut.prev_pts);
    try js.objectField("two_frames_before");
    try ctx.writeTime(js, cut.two_frames_before);
    try js.objectField("score");
    try js.write(analysis.round(cut.score, 1000));
    try js.endObject();
}

/// `video-cuts [-s 0] [-e END] [--threshold 0.10]`.
pub const video_cuts: api.Command = .{
    .names = &.{"video-cuts"},
    .category = .query,
    .kind = .query,
    .help_text = "Finds visual shot cuts in the loaded video.",
    .help_text_extra = "Scans downscaled video frames and finds abrupt shot changes while ignoring " ++
        "periodic GOP keyframes and camera pans. Each cut reports pts (the first frame of the new " ++
        "shot), prev_pts, two_frames_before (standard pre-cut subtitle out-point), frame index and " ++
        "difference score. Results are cached on the video stream for the session so later " ++
        "sub-check-timing --video and render-video calls reuse them immediately.",
    .args = &.{
        .{ .dest = "start", .value_type = .time, .flags = &.{ "-s", "--start", "--from" }, .default = "0", .help = "start of the range (default: 0)" },
        .{ .dest = "end", .value_type = .time, .flags = &.{ "-e", "--end", "--to" }, .help = "end of the range, +N relative to --start (default: end of the video)" },
        .{ .dest = "threshold", .value_type = .string, .flags = &.{"--threshold"}, .default = "0.10", .help = "minimum normalized pixel difference in 0.02..0.60 for a shot cut (default: 0.10)" },
    },
    .examples = &.{
        .{ .cmdline = "video-cuts -s 10:00 -e +120s", .help = "visual shot cuts in a two-minute stretch" },
        .{ .cmdline = "video-cuts -s 's12.s-2s' -e 's12.e+2s'", .help = "shot cuts around line 12" },
    },
    .run = runVideoCuts,
};

fn runVideoCuts(ctx: *api.Context) anyerror!void {
    const stream = try readyVideo(ctx);
    const max_pts = try stream.maxPts();
    const from = try sub_util.ptsValue(ctx, "start", null, false) orelse 0;
    const to = try sub_util.ptsValue(ctx, "end", from, false) orelse max_pts;
    if (to <= from) return ctx.fail("the range is empty: {d} ms to {d} ms", .{ from, to });
    const min_mad = try parseThreshold(ctx);

    const cuts = try stream.detectShotCuts(ctx.arena, from, to, .{ .min_mad = min_mad });
    const fps = (try stream.frameRate()).toFloat();
    const frame_ms: f64 = if (fps > 0) 1000.0 / fps else 0;

    const js = try ctx.out();
    try js.objectField("start");
    try ctx.writeTime(js, from);
    try js.objectField("end");
    try ctx.writeTime(js, to);
    try js.objectField("fps");
    try js.write(@round(fps * 1000.0) / 1000.0);
    try js.objectField("frame_ms");
    try js.write(@round(frame_ms * 10.0) / 10.0);
    try js.objectField("cuts");
    try js.beginArray();
    for (cuts, 0..) |cut, i| try writeCut(ctx, js, i + 1, cut);
    try js.endArray();
    try js.objectField("count");
    try js.write(cuts.len);
}

/// `render-video [-s cf] [-e +1.5s] [-p PATH] [--frames 8] [--cols 4]
/// [--tile-width 320] [--crop X,Y,W,H] [--times T[,T…]] [--no-subs]
/// [--threshold 0.10]`.
pub const render_video: api.Command = .{
    .names = &.{"render-video"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Saves a tiled contact sheet of video frames as a PNG image, to check mouths and shot cuts.",
    .help_text_extra = "Packs 2 to 24 timestamped video frames into a single PNG with Set-of-Mark tile " ++
        "labels (F1, F2…) for Vision LLMs to verify on-screen mouth openings, speaker changes and " ++
        "shot cuts as a final timing filter. Tiles crossing a detected visual shot cut are outlined " ++
        "in gold with a CUT badge; active subtitles appear as numbered bars along the bottom (green " ++
        "start, red end). Use --crop X,Y,W,H (normalized 0..1) to zoom into a speaker's face or mouth " ++
        "at native video sharpness; full-frame renders report motion_boxes (top localized intra-shot " ++
        "motion regions) and per-tile local_motion in JSON.",
    .args = &.{
        .{ .dest = "start", .value_type = .time, .flags = &.{ "-s", "--start", "--from" }, .default = "cf", .help = "start of the contact sheet (default: current frame)" },
        .{ .dest = "end", .value_type = .time, .flags = &.{ "-e", "--end", "--to" }, .help = "end of the contact sheet, +N relative to --start (default: 1.5 s after --start)" },
        .{ .dest = "path", .value_type = .path, .flags = &.{ "-p", "--path" }, .default = "", .help = "PNG file to write" },
        .{ .dest = "frames", .value_type = .int, .flags = &.{"--frames"}, .default = "8", .help = "number of tiles to draw (2..24, default: 8)" },
        .{ .dest = "cols", .value_type = .int, .flags = &.{"--cols"}, .default = "4", .help = "tiles per row (1..8, default: 4)" },
        .{ .dest = "tile_width", .value_type = .int, .flags = &.{"--tile-width"}, .default = "320", .help = "width of each tile in pixels (160..640, default: 320)" },
        .{ .dest = "crop", .value_type = .string, .flags = &.{"--crop"}, .metavar = "X,Y,W,H", .help = "normalized 0..1 rectangle to zoom into at native resolution (e.g. a face/mouth)" },
        .{ .dest = "times", .value_type = .string, .flags = &.{"--times"}, .metavar = "T[,T…]", .help = "explicit comma-separated timestamps to inspect instead of evenly spacing -s..-e" },
        .{ .dest = "no_subs", .flags = &.{"--no-subs"}, .action = .store_true, .help = "omit active subtitle bars from the tiles" },
        .{ .dest = "threshold", .value_type = .string, .flags = &.{"--threshold"}, .default = "0.10", .help = "minimum normalized pixel difference in 0.02..0.60 for shot-cut highlights" },
    },
    .examples = &.{
        .{ .cmdline = "render-video -s 10:35.6 -e +1.2s -p mouth.png", .help = "eight frames over 1.2 s to see when a mouth opens" },
        .{ .cmdline = "render-video -s 10:35.7 -e +1s --crop 0.17,0.12,0.24,0.38 -p face.png", .help = "native-resolution zoom onto one speaker's mouth" },
        .{ .cmdline = "render-video --times 635800,636000,636150,636350 -p check.png", .help = "compare four candidate timestamps side by side" },
    },
    .run = runRenderVideo,
};

const TileInfo = struct {
    frame_idx: usize,
    pts: i64,
    cut_index: ?usize = null,
    local_motion: f32 = 0,
    lines: []const usize = &.{},
};

fn runRenderVideo(ctx: *api.Context) anyerror!void {
    const stream = try readyVideo(ctx);
    const timecodes = try stream.timecodes();
    if (timecodes.len == 0) return ctx.unavailable("the video has no frames", .{});

    const src_w = try stream.width();
    const src_h = try stream.height();
    if (src_w == 0 or src_h == 0) return ctx.unavailable("the video has zero resolution", .{});

    const min_mad = try parseThreshold(ctx);
    const crop = try parseCrop(ctx);
    const tile_w: u32 = @intCast(try intInRange(ctx, "tile_width", "--tile-width", 160, 640));
    const raw_tile_h_f = @round(@as(f64, @floatFromInt(tile_w)) * @as(f64, @floatFromInt(src_h)) / @as(f64, @floatFromInt(src_w)));
    const raw_tile_h: u32 = if (std.math.isFinite(raw_tile_h_f) and raw_tile_h_f >= 64.0)
        @min(3840, @as(u32, @intFromFloat(@min(raw_tile_h_f, 3840.0))))
    else
        64;
    const tile_h: u32 = (raw_tile_h + 1) & ~@as(u32, 1);

    const explicit_times = try parseTimes(ctx);
    var sample_pts: []i64 = undefined;
    var win_start: i64 = 0;
    var win_end: i64 = 0;

    if (explicit_times.len > 0) {
        if (explicit_times.len > 24) return ctx.fail("argument --times: at most 24 timestamps per contact sheet", .{});
        sample_pts = explicit_times;
        win_start = explicit_times[0];
        win_end = explicit_times[0];
        for (explicit_times[1..]) |t| {
            win_start = @min(win_start, t);
            win_end = @max(win_end, t);
        }
        if (win_end - win_start > max_span_ms) {
            return ctx.fail("timestamps span more than {d} s; inspect one window at a time", .{max_span_ms / 1000});
        }
    } else {
        const from = try sub_util.ptsValue(ctx, "start", null, false) orelse 0;
        const to = try sub_util.ptsValue(ctx, "end", from, false) orelse from +| default_span_ms;
        const span = to -| from;
        if (span < min_span_ms) return ctx.fail("the contact sheet needs at least {d} ms: {d} ms to {d} ms", .{ min_span_ms, from, to });
        if (span > max_span_ms) return ctx.fail("one contact sheet covers at most {d} s, asked for {d} ms", .{ max_span_ms / 1000, span });
        const count: usize = @intCast(try intInRange(ctx, "frames", "--frames", 2, 24));
        sample_pts = try ctx.arena.alloc(i64, count);
        for (0..count) |i| {
            const frac = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count - 1));
            sample_pts[i] = from + @as(i64, @intFromFloat(@round(frac * @as(f64, @floatFromInt(span)))));
        }
        win_start = from;
        win_end = to;
    }

    const n_tiles = sample_pts.len;
    const req_cols: u32 = @intCast(try intInRange(ctx, "cols", "--cols", 1, 8));
    const cols: u32 = @min(req_cols, @as(u32, @intCast(n_tiles)));
    const rows: u32 = @intCast((n_tiles + cols - 1) / cols);

    var path: common.FancyPath = .{ .api = ctx.api, .value = ctx.str("path") orelse "" };
    const default_name = try std.fmt.allocPrint(ctx.arena, "video-{d}-{d}.png", .{ win_start, win_end });
    const resolved = path.getSavePath(ctx.arena, png_filter, null, default_name) catch |err| switch (err) {
        error.CommandCanceled => return error.CommandCanceled,
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return error.OutOfMemory,
    };

    // Detect visual shot cuts over `[win_start, win_end]` (reuses cached wider scan when present).
    const cuts = if (win_end > win_start)
        try stream.detectShotCuts(ctx.arena, win_start, win_end, .{ .min_mad = min_mad })
    else
        &.{};

    // Decode each tile frame.
    const tile_bytes = @as(usize, tile_w) * tile_h * 3;
    const raw_tiles = try ctx.arena.alloc([]u8, n_tiles);
    const tile_infos = try ctx.arena.alloc(TileInfo, n_tiles);
    var full_buf: []u8 = &.{};
    if (crop != null) {
        full_buf = try ctx.arena.alloc(u8, @as(usize, src_w) * src_h * 3);
    }

    for (0..n_tiles) |i| {
        const frame_i64 = try stream.frameIdxFromPts(@floatFromInt(sample_pts[i]));
        const frame_idx: usize = @min(timecodes.len - 1, @as(usize, @intCast(@max(0, frame_i64))));
        const frame_pts = timecodes[frame_idx];
        const buf = try ctx.arena.alloc(u8, tile_bytes);
        if (crop) |c| {
            try stream.getFrame(@intCast(frame_idx), src_w, src_h, full_buf);
            video_cuts_mod.cropAndResizeRgb(full_buf, src_w, src_h, c, buf, tile_w, tile_h);
        } else {
            try stream.getFrame(@intCast(frame_idx), tile_w, tile_h, buf);
        }
        raw_tiles[i] = buf;
        tile_infos[i] = .{ .frame_idx = frame_idx, .pts = frame_pts };
    }

    // Match visual shot cuts to the first tile on or after each cut.
    for (cuts, 0..) |cut, ci| {
        for (tile_infos, 0..) |*info, ti| {
            const hit = if (ti == 0)
                @abs(cut.pts - info.pts) <= 25
            else
                (cut.pts > tile_infos[ti - 1].pts and cut.pts <= info.pts);
            if (hit and info.cut_index == null) {
                info.cut_index = ci;
                break;
            }
        }
    }

    // Localized intra-shot motion analysis (full-frame boxes are ready for --crop).
    const const_tiles = try ctx.arena.alloc([]const u8, n_tiles);
    for (0..n_tiles) |i| const_tiles[i] = raw_tiles[i];
    const motion = try video_cuts_mod.analyzeMotion(ctx.arena, const_tiles, tile_w, tile_h);
    for (tile_infos, 0..) |*info, i| info.local_motion = motion.tile_motion[i];

    // Compose mosaic canvas.
    const out_w: u32 = cols * tile_w + (cols - 1) * tile_gutter;
    const out_h: u32 = rows * tile_h + (rows - 1) * tile_gutter;
    const pixels = try ctx.arena.alloc(u8, @as(usize, out_w) * out_h * 3);
    const canvas: Canvas = .{ .pixels = pixels, .width = out_w, .height = out_h };
    canvas.fill(0, 0, out_w, out_h, bg_color);

    const events = ctx.api.subs.events().slice();
    const show_subs = !ctx.flag("no_subs");

    for (tile_infos, 0..) |*info, i| {
        const col: u32 = @intCast(i % cols);
        const row: u32 = @intCast(i / cols);
        const ox: u32 = col * (tile_w + tile_gutter);
        const oy: u32 = row * (tile_h + tile_gutter);

        video_cuts_mod.blitRgb(pixels, out_w, out_h, ox, oy, raw_tiles[i], tile_w, tile_h);

        // Top-left badge: "F1 10:36.00"
        var tbuf: [32]u8 = undefined;
        var lbuf: [48]u8 = undefined;
        const ts_str = render_audio.formatTick(&tbuf, info.pts, 10);
        const id_str = std.fmt.bufPrint(&lbuf, "F{d}", .{i + 1}) catch unreachable;
        const id_w = render_audio.textWidth(id_str.len);
        const ts_w = render_audio.textWidth(ts_str.len);
        const pill_w = @min(tile_w, id_w + ts_w + 18);
        const pill_h: u32 = 20;
        drawSemiBox(canvas, ox, oy, pill_w, pill_h, label_bg, 195);
        canvas.text(ox + 4, oy + 3, id_str, id_color);
        canvas.text(ox + 12 + id_w, oy + 3, ts_str, time_color);

        // Gold border + CUT badge on tiles right after a visual shot cut.
        if (info.cut_index != null) {
            drawBorder(canvas, ox, oy, tile_w, tile_h, 3, cut_color);
            const cut_w = render_audio.textWidth(3) + 8;
            const cx = ox + tile_w -| (cut_w + 3);
            canvas.fill(cx, oy + 3, cut_w, 18, cut_color);
            canvas.text(cx + 4, oy + 5, "CUT", dark_text);
        }

        // Collect active subtitles covering this frame's PTS.
        var active: std.ArrayList(usize) = .empty;
        const step_half: i64 = if (n_tiles > 1)
            @max(42, @divTrunc(win_end -| win_start, @as(i64, @intCast(n_tiles - 1)) * 2))
        else
            80;
        for (events, 0..) |ev, ev_idx| {
            if (ev.is_comment or ev.end <= ev.start) continue;
            if (ev.start <= info.pts and info.pts < ev.end) {
                try active.append(ctx.arena, ev_idx);
            }
        }
        info.lines = active.items;

        if (show_subs and active.items.len > 0) {
            const bar_h: u32 = 20;
            const by = oy + tile_h -| bar_h;
            var cursor_x: u32 = ox + 4;
            for (active.items) |ev_idx| {
                const ev = events[ev_idx];
                var nbuf: [16]u8 = undefined;
                const nlabel = std.fmt.bufPrint(&nbuf, "#{d}", .{ev_idx + 1}) catch unreachable;
                const nw = render_audio.textWidth(nlabel.len) + 10;
                if (cursor_x + nw > ox + tile_w -| 4) break;
                const col_rgb = bar_colors[ev_idx % bar_colors.len];
                canvas.fill(cursor_x -| 1, by + 1, nw + 2, bar_h - 2, label_bg);
                canvas.fill(cursor_x, by + 2, nw, bar_h - 4, col_rgb);
                // Green left tick if the line started within this tile's slice.
                if (info.pts - ev.start >= 0 and info.pts - ev.start <= step_half * 2) {
                    canvas.fill(cursor_x, by + 2, 3, bar_h - 4, start_color);
                }
                // Red right tick if the line ends within this tile's slice.
                if (ev.end - info.pts > 0 and ev.end - info.pts <= step_half * 2) {
                    canvas.fill(cursor_x + nw -| 3, by + 2, 3, bar_h - 4, end_color);
                }
                canvas.text(cursor_x + 5, by + 3, nlabel, id_color);
                cursor_x += nw + 4;
            }
        }
    }

    try media.png.writeFile(ctx.arena, ctx.api.io, resolved, out_w, out_h, 3, pixels);

    const fps = (try stream.frameRate()).toFloat();
    const frame_ms: f64 = if (fps > 0) 1000.0 / fps else 0;

    const js = try ctx.out();
    try js.objectField("path");
    try js.write(resolved);
    try js.objectField("start");
    try ctx.writeTime(js, win_start);
    try js.objectField("end");
    try ctx.writeTime(js, win_end);
    try js.objectField("width");
    try js.write(out_w);
    try js.objectField("height");
    try js.write(out_h);
    try js.objectField("tile_width");
    try js.write(tile_w);
    try js.objectField("tile_height");
    try js.write(tile_h);
    try js.objectField("cols");
    try js.write(cols);
    try js.objectField("rows");
    try js.write(rows);
    try js.objectField("fps");
    try js.write(@round(fps * 1000.0) / 1000.0);
    try js.objectField("frame_ms");
    try js.write(@round(frame_ms * 10.0) / 10.0);
    if (crop) |c| {
        try js.objectField("crop");
        try js.beginObject();
        try js.objectField("x");
        try js.write(analysis.round(c.x, 1000));
        try js.objectField("y");
        try js.write(analysis.round(c.y, 1000));
        try js.objectField("w");
        try js.write(analysis.round(c.w, 1000));
        try js.objectField("h");
        try js.write(analysis.round(c.h, 1000));
        try js.endObject();
    }
    try js.objectField("cuts");
    try js.beginArray();
    for (cuts, 0..) |cut, i| try writeCut(ctx, js, i + 1, cut);
    try js.endArray();

    if (crop == null) {
        try js.objectField("motion_boxes");
        try js.beginArray();
        for (motion.boxes) |box| {
            try js.beginObject();
            try js.objectField("x");
            try js.write(analysis.round(box.x, 1000));
            try js.objectField("y");
            try js.write(analysis.round(box.y, 1000));
            try js.objectField("w");
            try js.write(analysis.round(box.w, 1000));
            try js.objectField("h");
            try js.write(analysis.round(box.h, 1000));
            try js.objectField("peak");
            try js.write(analysis.round(box.peak, 10));
            try js.endObject();
        }
        try js.endArray();
    }

    try js.objectField("tiles");
    try js.beginArray();
    for (tile_infos, 0..) |info, i| {
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "F{d}", .{i + 1}) catch unreachable;
        try js.beginObject();
        try js.objectField("id");
        try js.write(id);
        try js.objectField("pts");
        try ctx.writeTime(js, info.pts);
        try js.objectField("frame");
        try js.write(info.frame_idx);
        try js.objectField("cut");
        if (info.cut_index) |ci| {
            var cbuf: [16]u8 = undefined;
            const cid = std.fmt.bufPrint(&cbuf, "C{d}", .{ci + 1}) catch unreachable;
            try js.write(cid);
        } else {
            try js.write(null);
        }
        try js.objectField("local_motion");
        try js.write(analysis.round(info.local_motion, 10));
        try js.objectField("lines");
        try js.beginArray();
        for (info.lines) |ev_idx| try js.write(ev_idx + 1);
        try js.endArray();
        try js.endObject();
    }
    try js.endArray();
}

fn drawSemiBox(canvas: Canvas, x: u32, y: u32, w: u32, h: u32, color: Rgb, alpha: u16) void {
    var row = y;
    const y_end = @min(canvas.height, y +| h);
    while (row < y_end) : (row += 1) {
        canvas.blendRow(row, x, @min(canvas.width, x +| w), color, alpha);
    }
}

fn drawBorder(canvas: Canvas, x: u32, y: u32, w: u32, h: u32, thickness: u32, color: Rgb) void {
    canvas.fill(x, y, w, thickness, color);
    canvas.fill(x, y + h -| thickness, w, thickness, color);
    canvas.fill(x, y, thickness, h, color);
    canvas.fill(x + w -| thickness, y, thickness, h, color);
}

fn parseThreshold(ctx: *api.Context) anyerror!f32 {
    const raw = ctx.str("threshold") orelse return 0.10;
    const val = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch
        return ctx.fail("argument --threshold: expected number, got '{s}'", .{raw});
    if (std.math.isNan(val) or val < 0.02 or val > 0.60) {
        return ctx.fail("argument --threshold: use between 0.02 and 0.60", .{});
    }
    return val;
}

fn parseCrop(ctx: *api.Context) anyerror!?video_cuts_mod.CropRect {
    const raw = ctx.str("crop") orelse return null;
    if (raw.len == 0) return null;
    var parts = std.mem.splitScalar(u8, raw, ',');
    var vals: [4]f32 = undefined;
    for (0..4) |i| {
        const piece = parts.next() orelse
            return ctx.fail("argument --crop: expected X,Y,W,H in 0..1, got '{s}'", .{raw});
        const v = std.fmt.parseFloat(f32, std.mem.trim(u8, piece, " \t")) catch
            return ctx.fail("argument --crop: invalid number '{s}'", .{piece});
        if (std.math.isNan(v) or v < 0.0 or v > 1.0) {
            return ctx.fail("argument --crop: values must be in 0..1", .{});
        }
        vals[i] = v;
    }
    if (parts.next() != null) return ctx.fail("argument --crop: expected 4 numbers X,Y,W,H", .{});
    if (vals[2] <= 0.01 or vals[3] <= 0.01) {
        return ctx.fail("argument --crop: W and H must be greater than 0.01", .{});
    }
    const rect: video_cuts_mod.CropRect = .{ .x = vals[0], .y = vals[1], .w = vals[2], .h = vals[3] };
    return rect.clamped();
}

fn parseTimes(ctx: *api.Context) anyerror![]i64 {
    const raw = ctx.str("times") orelse return &.{};
    if (raw.len == 0) return &.{};
    var out: std.ArrayList(i64) = .empty;
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |piece| {
        const trimmed = std.mem.trim(u8, piece, " \t");
        if (trimmed.len == 0) continue;
        if (fmt.ass.util.pyInt(trimmed, 10)) |ms| {
            try out.append(ctx.arena, ms);
            continue;
        } else |_| {}
        var expr: common.Pts = .{ .api = ctx.api, .expr = trimmed };
        const pts = expr.get(ctx.arena, null, false) catch |err| switch (err) {
            error.CommandError => return ctx.fail("argument --times: {s}", .{expr.message}),
            error.CommandCanceled => return error.CommandCanceled,
            error.ResourceUnavailable => return error.ResourceUnavailable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        try out.append(ctx.arena, pts);
    }
    return out.items;
}

fn intInRange(ctx: *api.Context, dest: []const u8, flag: []const u8, lo: i64, hi: i64) anyerror!i64 {
    const value = try sub_util.intArg(ctx, dest, flag) orelse lo;
    if (value < lo or value > hi) return ctx.fail("argument {s}: use between {d} and {d}", .{ flag, lo, hi });
    return value;
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &video_cuts, &render_video };
