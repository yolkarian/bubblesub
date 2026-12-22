//! `render-audio`: a picture of a few seconds of audio to read speech
//! boundaries off — speech level over the noise floor (coloured by voiced /
//! unvoiced / BGM, with syllable dots), pitch F0 and timbre-shift novelty,
//! floor-relative spectrogram, a labelled time ruler with Set-of-Mark anchor
//! badges, and the subtitles as numbered bars — for Vision LLMs and scripts
//! that look instead of listen.
//!
//! The numbers of `audio-speech` and `sub-check-timing` (`audio_analysis.zig`)
//! come from the same frames; `--speech` draws them into the picture along
//! with `D1, D2…` dip badges and `U1…` unvoiced-vocal badges whose exact
//! timestamps and metrics appear in the returned `anchors` JSON array.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const media = @import("media");

const analysis = @import("audio_analysis.zig");
const common = @import("common/root.zig");
const sub_util = @import("sub_util.zig");
const png_filter = @import("save_screenshot.zig").png_filter;

const spectrogram = media.spectrogram;

/// Span of a picture without `--end`.
const default_span_ms = 6000;
/// Longest span of one picture: wider, a pixel spans too much time to tell
/// anything apart.
const max_span_ms = 60_000;
const min_span_ms = 100;

/// `render-audio [-s av.s] [-e +6s] [-p PATH] [--width 1200]
/// [--max-freq 5000] [--speech] [--mark T[,T…]] [detection]`.
pub const render_audio: api.Command = .{
    .names = &.{"render-audio"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Saves a picture of a few seconds of audio as a PNG image, to time subtitles by eye.",
    .help_text_extra = "Top to bottom: Set-of-Mark anchor badges (when --speech or video keyframes exist) " ++
        "and a labelled time ruler; speech level over the noise floor (0 at middle, 48 dB at edges, " ++
        "blue = centre voiced, amber = unvoiced/sibilant/gasp, muted grey = side/BGM, white dots = " ++
        "syllable peaks, dotted lines = --threshold); pitch F0 (log 75-450 Hz, colour-coded by pitch " ++
        "band) with red timbre-shift spikes at speaker switches; spectrogram up to 60 dB over each " ++
        "frequency's floor with 1 kHz lines; subtitles as numbered bars with green/red edge ticks; and " ++
        "with --speech, detected stretches (yellow speech, orange unvoiced vocal, grey noise) with " ++
        "score-scaled white dip ticks linked to D1/D2/U1 badges whose exact timestamps and metrics are " ++
        "in the JSON anchors array. --mark draws cyan lines on top of every panel. Move and zoom with " ++
        "-s/--start and -e/--end (default 6 s, up to 60 s).",
    .args = &([_]api.ArgSpec{
        .{ .dest = "start", .value_type = .time, .flags = &.{ "-s", "--start", "--from" }, .default = "av.s", .help = "start of the picture (default: the start of the audio view)" },
        .{ .dest = "end", .value_type = .time, .flags = &.{ "-e", "--end", "--to" }, .help = "end of the picture, +N relative to --start (default: 6 s after --start)" },
        .{ .dest = "path", .value_type = .path, .flags = &.{ "-p", "--path" }, .default = "", .help = "PNG file to write" },
        .{ .dest = "width", .value_type = .int, .flags = &.{"--width"}, .default = "1200", .help = "image width in pixels" },
        .{ .dest = "max_freq", .value_type = .int, .flags = &.{"--max-freq"}, .default = "5000", .help = "highest frequency of the spectrogram in Hz (the harmonics of a voice are below 4000)" },
        .{ .dest = "speech", .flags = &.{"--speech"}, .action = .store_true, .help = "draw detected speech/vocal stretches, dip ticks and Set-of-Mark anchor badges" },
        .{ .dest = "mark", .flags = &.{"--mark"}, .metavar = "T[,T…]", .help = "times to mark with a cyan line on top of every panel (bare numbers are milliseconds)" },
    } ++ analysis.detection_args),
    .examples = &.{
        .{ .cmdline = "render-audio -s 1:02 -p a.png", .help = "six seconds from 1:02" },
        .{ .cmdline = "render-audio -s 1:00 -e +60s -p overview.png", .help = "a minute at a glance, to see where the speech is" },
        .{ .cmdline = "render-audio -s 's12.s-1s' -e 's12.e+1s' --speech -p line12.png", .help = "line 12 with speech stretches and Set-of-Mark dip anchors" },
        .{ .cmdline = "render-audio -s 10:34 -e +3s --speech --mark 635060 -p split.png", .help = "whether 635060 sits in the pause between two sentences" },
    },
    .run = runRender,
};

pub const Rgb = [3]u8;

const background: Rgb = .{ 10, 10, 14 };
const ruler_color: Rgb = .{ 28, 28, 32 };
const badge_strip_color: Rgb = .{ 18, 20, 26 };
const header_color: Rgb = .{ 40, 40, 48 };
const text_color: Rgb = .{ 235, 235, 235 };
const dark_text: Rgb = .{ 12, 12, 16 };
const header_text: Rgb = .{ 195, 195, 210 };
const voiced_color: Rgb = .{ 100, 185, 255 };
const unvoiced_color: Rgb = .{ 255, 168, 64 };
const side_bgm_color: Rgb = .{ 95, 102, 125 };
const syllable_dot_color: Rgb = .{ 255, 255, 255 };
const threshold_color: Rgb = .{ 200, 170, 60 };
const axis_color: Rgb = .{ 60, 60, 70 };
const timbre_spike_color: Rgb = .{ 245, 85, 85 };
const bar_colors = [2]Rgb{ .{ 40, 80, 160 }, .{ 110, 60, 150 } };
const start_color: Rgb = .{ 40, 220, 60 };
const end_color: Rgb = .{ 240, 60, 60 };
const speech_color: Rgb = .{ 230, 190, 40 };
const vocal_color: Rgb = .{ 245, 130, 45 };
const noise_color: Rgb = .{ 150, 150, 160 };
const dip_color: Rgb = .{ 255, 255, 255 };
const dip_badge_bg: Rgb = .{ 55, 125, 200 };
const vocal_badge_bg: Rgb = .{ 230, 125, 35 };
const keyframe_color: Rgb = .{ 240, 200, 50 };
const mark_color: Rgb = .{ 0, 240, 240 };

/// Dip score drawn at full height of the speech lane.
const dip_full_score = 18.0;

const badge_strip_height = 22;
const ruler_height = 26;
const header_height = 18;
const level_height = 130;
const pitch_height = 84;
const spectrogram_height = 140;
const lane_height = 18;
const speech_lane_height = 20;
const max_lanes = 3;
/// Length of the subtitle boundary marks at the edges of the audio panels.
const boundary_tick = 10;
/// Top of the level scale: dB over the noise floor at the panel's edges.
const level_range_db = 48.0;
/// Range of the spectrogram over the floor of each frequency.
const spectrogram_range_db = 60.0;
/// The floor of a frequency is its quietest fifth over the picture.
const spectrogram_floor_quantile = 0.2;
/// Log pitch plot range (Hz).
const pitch_plot_min_hz = 75.0;
const pitch_plot_max_hz = 450.0;
/// Cosine timbre novelty range mapped to red spike height (quiet below floor).
const timbre_plot_floor = 0.30;
const timbre_plot_ceil = 1.20;

/// A region of the picture, reported with the result.
const Panel = struct { name: []const u8, top: u32, height: u32 };

/// A subtitle drawn as a bar.
const Bar = struct { index: usize, start: i64, end: i64, lane: u32 };

/// One Set-of-Mark visual anchor printed as a badge on the image and listed
/// with exact coordinates and metrics in the JSON response.
const AnchorKind = enum { dip, vocal, keyframe };
const Anchor = struct {
    id: []const u8,
    kind: AnchorKind,
    x: u32,
    at: i64,
    priority: f32,
    dip: ?analysis.Dip = null,
    stretch: ?analysis.Stretch = null,
};

const TickMark = struct { x: u32, pts: i64 };

fn runRender(ctx: *api.Context) anyerror!void {
    const stream = try analysis.readyAudio(ctx);
    const mode = try analysis.channelMode(ctx);
    const from = try sub_util.ptsValue(ctx, "start", null, false) orelse 0;
    const to = try sub_util.ptsValue(ctx, "end", from, false) orelse from +| default_span_ms;
    const span = to -| from;
    if (span < min_span_ms) return ctx.fail("the picture needs at least {d} ms: {d} ms to {d} ms", .{ min_span_ms, from, to });
    if (span > max_span_ms) return ctx.fail(
        "one picture covers at most {d} s, asked for {d} ms: draw it window by window (-s T -e +6s)",
        .{ max_span_ms / 1000, span },
    );
    const width = try intInRange(ctx, "width", "--width", 400, 4000);
    var mono = try analysis.Mono.init(ctx, stream, mode);
    const nyquist: i64 = mono.sample_rate / 2;
    const max_freq = @min(nyquist, try intInRange(ctx, "max_freq", "--max-freq", 1000, 96000));
    const options = try analysis.detectionOptions(ctx);

    var path: common.FancyPath = .{ .api = ctx.api, .value = ctx.str("path") orelse "" };
    const default_name = try std.fmt.allocPrint(ctx.arena, "audio-{d}-{d}.png", .{ from, to });
    const resolved = path.getSavePath(ctx.arena, png_filter, null, default_name) catch |err| switch (err) {
        error.CommandCanceled => return error.CommandCanceled,
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return error.OutOfMemory,
    };

    const marks = try markTimes(ctx);
    const bars = try collectBars(ctx, from, to);
    const keyframes = try analysis.videoKeyframes(ctx, from, to);
    var lanes: u32 = 1;
    for (bars) |bar| lanes = @max(lanes, bar.lane + 1);

    const frames = try analysis.analyze(ctx, &mono, from, to);
    const over = try media.speech.levelOverFloor(ctx.arena, frames.frames);
    const high_over = try media.speech.highOverFloor(ctx.arena, frames.frames);
    const peaks = try media.speech.syllablePeaks(ctx.arena, over, options.threshold);
    const novelty = try media.speech.timbreNovelty(ctx.arena, frames.frames, over);

    const show_speech = ctx.flag("speech");
    var stretches: []const analysis.Stretch = &.{};
    if (show_speech) {
        const segments = try media.speech.detect(ctx.arena, frames.frames, options);
        stretches = try analysis.stretchesFrom(ctx, frames, segments, over, peaks, from, to);
    }

    const mapping: Mapping = .{ .from = from, .span = span, .width = width };
    const anchors = try selectAnchors(ctx.arena, mapping, stretches, keyframes, from, to, show_speech);
    const show_badges = anchors.len > 0;
    const ruler_top: u32 = if (show_badges) badge_strip_height else 0;

    // Layout: optional badge strip, ruler, then a titled strip per panel.
    var panels: std.ArrayList(Panel) = .empty;
    var titles: std.ArrayList([]const u8) = .empty;
    var y: u32 = ruler_top + ruler_height;
    const level_title = if (frames.spatial)
        "SPEECH LEVEL  BLUE VOICED  AMBER UNVOICED  GREY BGM  DOTS SYLLABLES"
    else
        "SPEECH LEVEL OVER FLOOR  BLUE VOICED  AMBER UNVOICED  DOTS SYLLABLES";
    const panel_specs = [_]struct { name: []const u8, title: []const u8, height: u32, shown: bool }{
        .{ .name = "level", .title = level_title, .height = level_height, .shown = true },
        .{ .name = "pitch", .title = "PITCH F0 75-450 HZ & TIMBRE SHIFT", .height = pitch_height, .shown = true },
        .{ .name = "spectrogram", .title = try std.fmt.allocPrint(ctx.arena, "SPECTROGRAM  0-{d} HZ  0-60 DB OVER FLOOR", .{max_freq}), .height = spectrogram_height, .shown = true },
        .{ .name = "lines", .title = "LINES  #INDEX  START GREEN  END RED", .height = lanes * lane_height, .shown = true },
        .{ .name = "speech", .title = "SPEECH YELLOW  VOCAL ORANGE  DIPS WHITE  NOISE GREY", .height = speech_lane_height, .shown = show_speech },
    };
    for (panel_specs) |spec| {
        if (!spec.shown) continue;
        try titles.append(ctx.arena, spec.title);
        y += header_height;
        try panels.append(ctx.arena, .{ .name = spec.name, .top = y, .height = spec.height });
        y += spec.height;
    }
    const height = y;
    const canvas: Canvas = .{
        .pixels = try ctx.arena.alloc(u8, @as(usize, width) * height * 3),
        .width = width,
        .height = height,
    };
    canvas.fill(0, 0, width, height, background);
    if (show_badges) canvas.fill(0, 0, width, badge_strip_height, badge_strip_color);
    canvas.fill(0, ruler_top, width, ruler_height, ruler_color);
    for (panels.items, titles.items) |panel, title| {
        canvas.fill(0, panel.top - header_height, width, header_height, header_color);
        canvas.text(4, panel.top - header_height + 2, title, header_text);
    }

    const level_panel = panels.items[0];
    const pitch_panel = panels.items[1];
    const spec_panel = panels.items[2];
    const lines_panel = panels.items[3];
    const ms_per_px = @as(f64, @floatFromInt(span)) / @as(f64, @floatFromInt(width));
    var scale_buffer: [32]u8 = undefined;
    const scale = std.fmt.bufPrint(&scale_buffer, "{d:.2} MS/PX", .{ms_per_px}) catch unreachable;
    canvas.text(width -| (textWidth(scale.len) + 4), level_panel.top - header_height + 2, scale, header_text);

    const ticks = tickSteps(from, span, width);
    // Grid under level & pitch fills, over spectrogram & lanes.
    drawGrid(canvas, mapping, ticks, panels.items[0..2]);
    drawLevel(canvas, frames, over, high_over, peaks, from, span, level_panel, options.threshold);
    drawPitch(canvas, frames, novelty, from, span, pitch_panel);
    try drawSpectrogram(ctx, &mono, canvas, from, span, spec_panel, max_freq);
    drawGrid(canvas, mapping, ticks, panels.items[2..]);
    const major_ticks = try drawRuler(ctx.arena, canvas, mapping, ticks, ruler_top);

    // Subtitle bars and edge ticks (only at panel edges so audio stays clear).
    for (bars) |bar| {
        const x0 = mapping.x(@max(bar.start, from));
        const x1 = @max(x0 + 1, mapping.x(@min(bar.end, to)));
        const top = lines_panel.top + bar.lane * lane_height + 1;
        canvas.fill(x0, top, x1 - x0, lane_height - 2, bar_colors[bar.index % 2]);
        var label_buffer: [24]u8 = undefined;
        const long = std.fmt.bufPrint(&label_buffer, "#{d}", .{bar.index + 1}) catch unreachable;
        const label = if (textWidth(long.len) + 6 <= x1 - x0) long else if (textWidth(long.len - 1) + 4 <= x1 - x0) long[1..] else "";
        canvas.text(x0 + 3, top + 1, label, text_color);
    }
    for ([2]bool{ false, true }) |starts| {
        for (bars) |bar| {
            const pts = if (starts) bar.start else bar.end;
            if (pts < from or pts > to) continue;
            const x = mapping.x(pts);
            const color = if (starts) start_color else end_color;
            for (panels.items[0..3]) |panel| {
                canvas.fill(x, panel.top, 2, boundary_tick, color);
                canvas.fill(x, panel.top + panel.height - boundary_tick, 2, boundary_tick, color);
            }
            canvas.fill(x, lines_panel.top, 1, lines_panel.height, color);
        }
    }

    // Speech / vocal / noise lane and dip ticks.
    if (panels.items.len > 4) {
        const lane = panels.items[4];
        var speech_idx: usize = 0;
        for (stretches) |stretch| {
            const x0 = mapping.x(@max(stretch.start, from));
            const x1 = @max(x0 + 1, mapping.x(@min(stretch.end, to)));
            const color = switch (stretch.kind) {
                .speech => speech_color,
                .vocal => vocal_color,
                .noise => noise_color,
            };
            canvas.fill(x0, lane.top + 2, x1 - x0, lane.height - 4, color);
            if (stretch.kind == .speech) {
                speech_idx += 1;
                var sbuf: [16]u8 = undefined;
                const slabel = std.fmt.bufPrint(&sbuf, "S{d}", .{speech_idx}) catch unreachable;
                if (textWidth(slabel.len) + 6 <= x1 - x0) canvas.text(x0 + 3, lane.top + 3, slabel, dark_text);
            }
            for (stretch.dips) |dip| {
                if (dip.at < from or dip.at > to) continue;
                const fraction = std.math.clamp(dip.score / dip_full_score, 0.25, 1.0);
                const tall: u32 = @intFromFloat(@round(fraction * @as(f32, @floatFromInt(lane.height))));
                canvas.fill(mapping.x(dip.at), lane.top + lane.height - tall, 2, tall, dip_color);
            }
        }
    }

    // Set-of-Mark badges and dashed vertical guide lines across audio panels.
    if (show_badges) {
        drawAnchors(canvas, anchors, panels.items);
    }

    // Cyan --mark lines drawn LAST so they stay visible on top of every panel,
    // including the yellow speech bar.
    for (marks) |pts| {
        if (pts < from or pts > to) continue;
        const x = mapping.x(pts);
        for (panels.items) |panel| canvas.fill(x, panel.top, 2, panel.height, mark_color);
    }

    media.png.writeFile(ctx.api.gpa, ctx.api.io, resolved, width, height, 3, canvas.pixels) catch |err|
        return ctx.fail("cannot write {s}: {s}", .{ resolved, @errorName(err) });

    const js = try ctx.out();
    try js.objectField("path");
    try js.write(resolved);
    try js.objectField("start");
    try ctx.writeTime(js, from);
    try js.objectField("end");
    try ctx.writeTime(js, to);
    try js.objectField("width");
    try js.write(width);
    try js.objectField("height");
    try js.write(height);
    try js.objectField("ms_per_px");
    try js.write(ms_per_px);
    try js.objectField("channel");
    try js.write(mono.channelName());
    try js.objectField("spatial");
    try js.write(mono.spatial);
    try js.objectField("max_freq");
    try js.write(max_freq);
    try js.objectField("panels");
    try js.write(panels.items);
    try js.objectField("ticks");
    try js.beginArray();
    for (major_ticks) |tm| {
        try js.beginObject();
        try js.objectField("x");
        try js.write(tm.x);
        try js.objectField("pts");
        try ctx.writeTime(js, tm.pts);
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("lines");
    try js.beginArray();
    for (bars) |bar| {
        try js.beginObject();
        try js.objectField("index");
        try js.write(bar.index + 1);
        try js.objectField("start");
        try ctx.writeTime(js, bar.start);
        try js.objectField("end");
        try ctx.writeTime(js, bar.end);
        try js.endObject();
    }
    try js.endArray();
    if (anchors.len > 0) {
        try js.objectField("anchors");
        try js.beginArray();
        for (anchors) |anchor| {
            try js.beginObject();
            try js.objectField("id");
            try js.write(anchor.id);
            try js.objectField("x");
            try js.write(anchor.x);
            switch (anchor.kind) {
                .dip => {
                    try js.objectField("kind");
                    try js.write("dip");
                    try anchor.dip.?.writeFields(ctx, js);
                },
                .vocal => try anchor.stretch.?.writeFields(ctx, js),
                .keyframe => {
                    try js.objectField("kind");
                    try js.write("keyframe");
                    try js.objectField("at");
                    try ctx.writeTime(js, anchor.at);
                },
            }
            try js.endObject();
        }
        try js.endArray();
    }
    if (show_speech) {
        try js.objectField("speech");
        try js.beginArray();
        var s_idx: usize = 0;
        for (stretches) |stretch| {
            try js.beginObject();
            if (stretch.kind == .speech) {
                s_idx += 1;
                var id_buf: [16]u8 = undefined;
                try js.objectField("id");
                try js.write(std.fmt.bufPrint(&id_buf, "S{d}", .{s_idx}) catch unreachable);
            }
            try stretch.writeFields(ctx, js);
            try js.endObject();
        }
        try js.endArray();
    }
}

/// Picks non-overlapping Set-of-Mark badges (prioritizing keyframes, vocal
/// bursts, and highest-scoring dips) and numbers each kind left-to-right.
fn selectAnchors(
    arena: Allocator,
    mapping: Mapping,
    stretches: []const analysis.Stretch,
    keyframes: []const i64,
    from: i64,
    to: i64,
    show_speech: bool,
) Allocator.Error![]Anchor {
    var candidates: std.ArrayList(Anchor) = .empty;
    for (keyframes) |pts| {
        if (pts < from or pts > to) continue;
        try candidates.append(arena, .{
            .id = "",
            .kind = .keyframe,
            .x = mapping.x(pts),
            .at = pts,
            .priority = 1000,
        });
    }
    if (show_speech) {
        for (stretches) |stretch| {
            if (stretch.kind == .vocal) {
                const mid = @divFloor(@max(stretch.start, from) + @min(stretch.end, to), 2);
                try candidates.append(arena, .{
                    .id = "",
                    .kind = .vocal,
                    .x = mapping.x(mid),
                    .at = mid,
                    .priority = 500 + stretch.snr,
                    .stretch = stretch,
                });
            } else if (stretch.kind == .speech) {
                for (stretch.dips) |dip| {
                    if (dip.at < from or dip.at > to) continue;
                    try candidates.append(arena, .{
                        .id = "",
                        .kind = .dip,
                        .x = mapping.x(dip.at),
                        .at = dip.at,
                        .priority = dip.score,
                        .dip = dip,
                    });
                }
            }
        }
    }
    if (candidates.items.len == 0) return &.{};

    std.mem.sort(Anchor, candidates.items, {}, struct {
        fn higher(_: void, a: Anchor, b: Anchor) bool {
            return a.priority > b.priority;
        }
    }.higher);

    // Each badge pill is up to ~44 px wide; keep 46 px minimum centre-to-centre spacing.
    const min_spacing: u32 = 46;
    var kept: std.ArrayList(Anchor) = .empty;
    for (candidates.items) |cand| {
        for (kept.items) |existing| {
            if (@max(existing.x, cand.x) - @min(existing.x, cand.x) < min_spacing) break;
        } else try kept.append(arena, cand);
    }

    // Sort chronologically so D1, D2… / U1… / K1… read strictly left-to-right.
    std.mem.sort(Anchor, kept.items, {}, struct {
        fn earlier(_: void, a: Anchor, b: Anchor) bool {
            return a.at < b.at;
        }
    }.earlier);

    var d_num: usize = 0;
    var u_num: usize = 0;
    var k_num: usize = 0;
    for (kept.items) |*anchor| {
        anchor.id = switch (anchor.kind) {
            .dip => blk: {
                d_num += 1;
                break :blk try std.fmt.allocPrint(arena, "D{d}", .{d_num});
            },
            .vocal => blk: {
                u_num += 1;
                break :blk try std.fmt.allocPrint(arena, "U{d}", .{u_num});
            },
            .keyframe => blk: {
                k_num += 1;
                break :blk try std.fmt.allocPrint(arena, "K{d}", .{k_num});
            },
        };
    }
    return kept.items;
}

fn drawAnchors(canvas: Canvas, anchors: []const Anchor, panels: []const Panel) void {
    for (anchors) |anchor| {
        const bg = switch (anchor.kind) {
            .dip => dip_badge_bg,
            .vocal => vocal_badge_bg,
            .keyframe => keyframe_color,
        };
        const fg = if (anchor.kind == .keyframe) dark_text else text_color;
        const pad: u32 = 4;
        const pill_w = textWidth(anchor.id.len) + pad * 2;
        const left = if (anchor.x >= pill_w / 2)
            @min(canvas.width -| pill_w, anchor.x - pill_w / 2)
        else
            0;
        canvas.fill(left, 2, pill_w, badge_strip_height - 4, bg);
        canvas.text(left + pad, 4, anchor.id, fg);
        // Subtle vertical guide from badge down through the audio panels.
        const guide_color = switch (anchor.kind) {
            .dip => dip_badge_bg,
            .vocal => vocal_badge_bg,
            .keyframe => keyframe_color,
        };
        canvas.fill(anchor.x, badge_strip_height - 2, 1, ruler_height + 2, guide_color);
        for (panels[0..3]) |panel| {
            var y = panel.top;
            while (y < panel.top + panel.height) : (y += 8) {
                canvas.blendColumn(anchor.x, y, @min(y + 4, panel.top + panel.height), guide_color, 130);
            }
        }
    }
}

/// The times of `--mark`. A bare number is milliseconds, as for every time
/// argument of the CLI.
fn markTimes(ctx: *api.Context) anyerror![]const i64 {
    const text = ctx.str("mark") orelse return &.{};
    var times: std.ArrayList(i64) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const expr = std.mem.trim(u8, part, " ");
        if (expr.len == 0) continue;
        const value = std.fmt.parseInt(i64, expr, 10) catch time: {
            var pts: sub_util.Pts = .init(ctx.api, expr);
            break :time pts.get(ctx.arena, null, false) catch |err| switch (err) {
                error.CommandError => return ctx.fail("argument --mark: {s}", .{pts.message}),
                error.CommandCanceled => return error.CommandCanceled,
                error.ResourceUnavailable => return error.ResourceUnavailable,
                error.OutOfMemory => return error.OutOfMemory,
            };
        };
        try times.append(ctx.arena, value);
    }
    return times.items;
}

/// Grid lines across `panels`: faint at the unlabelled ticks, brighter at
/// the labelled ones.
fn drawGrid(canvas: Canvas, mapping: Mapping, ticks: Ticks, panels: []const Panel) void {
    const end_tick = mapping.from +| mapping.span;
    var tick = ceilMultiple(mapping.from, ticks.minor);
    while (tick <= end_tick) : (tick +|= ticks.minor) {
        const x = mapping.x(tick);
        const alpha: u16 = if (@mod(tick, ticks.major) == 0) 90 else 36;
        for (panels) |panel| canvas.blendColumn(x, panel.top, panel.top + panel.height, .{ 255, 255, 255 }, alpha);
    }
}

fn intInRange(ctx: *api.Context, dest: []const u8, flag: []const u8, low: i64, high: i64) anyerror!u32 {
    const value = try sub_util.intArg(ctx, dest, flag) orelse 0;
    if (value < low or value > high) return ctx.fail("argument {s}: expected {d} to {d}", .{ flag, low, high });
    return @intCast(value);
}

/// The lines under the picture, in time order, each in the first lane free
/// at its start.
fn collectBars(ctx: *api.Context, from: i64, to: i64) anyerror![]Bar {
    var bars: std.ArrayList(Bar) = .empty;
    for (ctx.api.subs.events().slice(), 0..) |event, index| {
        if (event.is_comment or event.end <= from or event.start >= to) continue;
        try bars.append(ctx.arena, .{ .index = index, .start = event.start, .end = event.end, .lane = 0 });
    }
    std.mem.sort(Bar, bars.items, {}, struct {
        fn lessThan(_: void, a: Bar, b: Bar) bool {
            return if (a.start != b.start) a.start < b.start else a.index < b.index;
        }
    }.lessThan);
    var lane_ends: [max_lanes]i64 = @splat(std.math.minInt(i64));
    for (bars.items) |*bar| {
        var lane: u32 = max_lanes - 1;
        for (lane_ends, 0..) |end, candidate| {
            if (end <= bar.start) {
                lane = @intCast(candidate);
                break;
            }
        }
        bar.lane = lane;
        lane_ends[lane] = @max(lane_ends[lane], bar.end);
    }
    return bars.items;
}

/// Draws speech-band level over the noise floor, colour-coded by acoustic
/// state (voiced centre, unvoiced/sibilant centre, side/BGM), with syllable
/// peak dots along the top edge and dotted lines at `--threshold`.
fn drawLevel(
    canvas: Canvas,
    frames: analysis.Analysis,
    over: []const f32,
    high_over: []const f32,
    peaks: []const usize,
    from: i64,
    span: i64,
    panel: Panel,
    threshold: f32,
) void {
    // Reserve the top 8 px as a clean syllable-dot rail so dots never blend into 48 dB peaks.
    const rail_h: u32 = 8;
    const body_top = panel.top + rail_h;
    const body_h = panel.height - rail_h;
    const middle = body_top + body_h / 2;
    const half_height = body_h / 2 - 1;
    const threshold_extent = levelExtent(threshold, half_height);

    for (0..canvas.width) |x| {
        const column: u32 = @intCast(x);
        canvas.fill(column, middle, 1, 1, axis_color);
        if (over.len > 0) {
            const first = frameIndex(frames, from + @divFloor(span * @as(i64, @intCast(x)), canvas.width), over.len);
            const last = @max(first + 1, frameIndex(frames, from + @divFloor(span * @as(i64, @intCast(x + 1)), canvas.width), over.len));
            var loudest: f32 = 0;
            var high_loudest: f32 = 0;
            var best_idx: usize = first;
            for (first..last) |idx| {
                if (over[idx] >= loudest) {
                    loudest = over[idx];
                    best_idx = idx;
                }
                high_loudest = @max(high_loudest, high_over[idx]);
            }
            const frame = frames.frames[best_idx];
            const is_side = if (frame.center_ratio) |cr| cr < 0.0 else false;
            const is_voiced = frame.voicing >= media.speech.voiced_threshold;

            // Show unvoiced high-band sibilants (/s/, /sh/, /t/) in amber without
            // overriding genuinely voiced vowels.
            const sibilant_boost = !is_side and !is_voiced and high_loudest > loudest + 4.0 and high_loudest >= threshold;
            const shown_db = if (sibilant_boost) high_loudest * 0.75 else loudest;
            const color = if (is_side) side_bgm_color else if (!is_voiced) unvoiced_color else voiced_color;
            const extent = levelExtent(shown_db, half_height);
            if (extent > 0) canvas.fill(column, middle - extent, 1, 2 * extent + 1, color);
        }
        if (x % 4 < 2) {
            canvas.fill(column, middle - threshold_extent, 1, 1, threshold_color);
            canvas.fill(column, middle + threshold_extent, 1, 1, threshold_color);
        }
    }

    // Crisp syllable-nucleus peak markers on the dedicated top rail.
    const mapping: Mapping = .{ .from = from, .span = span, .width = canvas.width };
    for (peaks) |p| {
        const pts = frames.time(p);
        if (pts < from or pts > from + span) continue;
        if (frames.frames[p].center_ratio) |cr| {
            if (cr < -2.0) continue;
        }
        const x = mapping.x(pts);
        canvas.fill(x -| 2, panel.top + 2, 5, 5, syllable_dot_color);
    }
}

/// Draws log-scaled pitch F0 (75–450 Hz, colour-coded by pitch register) and
/// red timbre-shift spikes along the bottom edge to expose speaker switches.
fn drawPitch(
    canvas: Canvas,
    frames: analysis.Analysis,
    novelty: []const f32,
    from: i64,
    span: i64,
    panel: Panel,
) void {
    const log_min = std.math.log2(pitch_plot_min_hz);
    const log_span = std.math.log2(pitch_plot_max_hz) - log_min;
    const usable_h: f64 = @floatFromInt(panel.height -| 8);

    // Horizontal pitch guide lines at 100, 200, 300, 400 Hz.
    for ([_]struct { hz: f64, label: []const u8 }{
        .{ .hz = 100, .label = "100" },
        .{ .hz = 200, .label = "200" },
        .{ .hz = 400, .label = "400" },
    }) |ref| {
        const frac = (std.math.log2(ref.hz) - log_min) / log_span;
        const gy = panel.top + panel.height - 4 - @as(u32, @intFromFloat(@round(frac * usable_h)));
        canvas.blendRow(gy, 0, canvas.width, .{ 255, 255, 255 }, 35);
        const ly = std.math.clamp(gy -| 7, panel.top + 1, panel.top + panel.height -| 15);
        canvas.text(4, ly, ref.label, header_text);
    }

    if (frames.frames.len == 0) return;
    const max_spike_h: f64 = 24.0;
    for (0..canvas.width) |x| {
        const column: u32 = @intCast(x);
        const first = frameIndex(frames, from + @divFloor(span * @as(i64, @intCast(x)), canvas.width), frames.frames.len);
        const last = @max(first + 1, frameIndex(frames, from + @divFloor(span * @as(i64, @intCast(x + 1)), canvas.width), frames.frames.len));

        // Sharp timbre-shift novelty spikes along bottom edge (speaker switches).
        var max_nov: f32 = 0;
        for (novelty[first..last]) |nv| max_nov = @max(max_nov, nv);
        if (max_nov >= timbre_plot_floor) {
            const frac = std.math.clamp((@as(f64, max_nov) - timbre_plot_floor) / (timbre_plot_ceil - timbre_plot_floor), 0, 1);
            const h: u32 = @intFromFloat(@round(frac * max_spike_h));
            if (h > 0) canvas.fill(column, panel.top + panel.height - h, 1, h, timbre_spike_color);
        }

        // Pitch F0 dot (pick voiced centre-ish frame with highest voicing).
        var best_f0: f32 = 0;
        var best_v: f32 = 0;
        var side_only = true;
        for (frames.frames[first..last]) |frame| {
            if (frame.f0_hz >= pitch_plot_min_hz and frame.f0_hz <= pitch_plot_max_hz and frame.voicing > best_v) {
                best_v = frame.voicing;
                best_f0 = frame.f0_hz;
                side_only = if (frame.center_ratio) |cr| cr < -1.0 else false;
            }
        }
        if (best_f0 > 0) {
            const frac = std.math.clamp((std.math.log2(@as(f64, best_f0)) - log_min) / log_span, 0, 1);
            const py = panel.top + panel.height - 4 - @as(u32, @intFromFloat(@round(frac * usable_h)));
            const color = if (side_only) side_bgm_color else pitchColor(best_f0);
            canvas.fill(column -| 1, @max(panel.top, py -| 1), 3, 3, color);
        }
    }
}

fn pitchColor(f0_hz: f32) Rgb {
    if (f0_hz < 140) return .{ 75, 185, 255 }; // low male: cyan-blue
    if (f0_hz < 210) return .{ 85, 235, 130 }; // mid: green
    if (f0_hz < 300) return .{ 255, 220, 70 }; // female: yellow
    return .{ 255, 115, 190 }; // high/child: magenta
}

/// The frame nearest to `pts`.
fn frameIndex(frames: analysis.Analysis, pts: i64, count: usize) usize {
    const index = @divFloor(pts - frames.begin + @divTrunc(media.speech.hop_ms, 2), media.speech.hop_ms);
    return @intCast(std.math.clamp(index, 0, @as(i64, @intCast(count)) - 1));
}

/// Half-height in pixels of the level bar for `db` over the floor.
fn levelExtent(db: f32, half_height: u32) u32 {
    const fraction = std.math.clamp(@as(f64, db) / level_range_db, 0, 1);
    return @intFromFloat(@round(fraction * @as(f64, @floatFromInt(half_height))));
}

/// Draws the spectrogram over the floor of each of its rows, with 1 kHz lines.
fn drawSpectrogram(ctx: *api.Context, mono: *analysis.Mono, canvas: Canvas, from: i64, span: i64, panel: Panel, max_freq: i64) anyerror!void {
    const width = canvas.width;
    const half_window = spectrogram.window_size / 2;
    const first = mono.sampleAt(from);
    const per_px = @as(f64, @floatFromInt(mono.sampleAt(from +| span) -| first)) / @as(f64, @floatFromInt(width));
    const samples = try ctx.arena.alloc(f32, @as(usize, @intFromFloat(@ceil(per_px * @as(f64, @floatFromInt(width))))) + 2 * half_window + 2);
    try mono.read(first -| @as(i64, half_window), samples);

    var workspace = spectrogram.Workspace.init(ctx.api.gpa) catch |err|
        return ctx.fail("cannot analyse the audio: {s}", .{@errorName(err)});
    defer workspace.deinit();
    const max_bin: usize = @min(spectrogram.column_height - 1, @as(usize, @intCast(@divTrunc(max_freq * spectrogram.window_size, mono.sample_rate))));

    const cells = try ctx.arena.alloc(u8, @as(usize, width) * panel.height);
    for (0..width) |x| {
        const center = half_window + @as(usize, @intFromFloat(@floor((@as(f64, @floatFromInt(x)) + 0.5) * per_px)));
        const values = spectrogram.column(&workspace, samples[center - half_window .. center + half_window], 100) catch |err|
            return ctx.fail("cannot analyse the audio: {s}", .{@errorName(err)});
        for (0..panel.height) |row| {
            const from_top = panel.height - row;
            const bin_lo = (from_top - 1) * max_bin / panel.height;
            const bin_hi = @max(bin_lo + 1, from_top * max_bin / panel.height);
            var loudest: u8 = 0;
            for (bin_lo..bin_hi) |bin| loudest = @max(loudest, values[spectrogram.column_height - 1 - bin]);
            cells[row * width + x] = loudest;
        }
    }

    const range: f64 = spectrogram_range_db / spectrogram.dynamic_range_db * 255;
    for (0..panel.height) |row| {
        const cells_row = cells[row * width ..][0..width];
        const floor = quantile(cells_row, spectrogram_floor_quantile);
        for (cells_row, 0..) |value, x| {
            const over = @as(f64, @floatFromInt(@as(i16, value) - floor)) * 255 / range;
            const color = spectrogram.palette[@intFromFloat(std.math.clamp(over, 0, 255))];
            canvas.fill(@intCast(x), panel.top + @as(u32, @intCast(row)), 1, 1, .{ color.red, color.green, color.blue });
        }
    }

    // Horizontal frequency reference lines every 1 kHz.
    var khz: i64 = 1;
    while (khz * 1000 < max_freq) : (khz += 1) {
        const frac = @as(f64, @floatFromInt(khz * 1000)) / @as(f64, @floatFromInt(max_freq));
        const gy = panel.top + panel.height - @as(u32, @intFromFloat(@round(frac * @as(f64, @floatFromInt(panel.height)))));
        canvas.blendRow(gy, 0, width, .{ 255, 255, 255 }, 40);
        if (panel.height >= 80 and (max_freq <= 6000 or @mod(khz, 2) == 1)) {
            var fbuf: [8]u8 = undefined;
            const flabel = std.fmt.bufPrint(&fbuf, "{d}K", .{khz}) catch unreachable;
            canvas.text(4, gy -| 7, flabel, header_text);
        }
    }
}

/// The value below which `fraction` of `values` lie.
fn quantile(values: []const u8, fraction: f64) i16 {
    var histogram: [256]usize = @splat(0);
    for (values) |value| histogram[value] += 1;
    const wanted: usize = @intFromFloat(@as(f64, @floatFromInt(values.len)) * fraction);
    var seen: usize = 0;
    for (histogram, 0..) |count, value| {
        seen += count;
        if (seen > wanted) return @intCast(value);
    }
    return 255;
}

/// Time to pixel column.
const Mapping = struct {
    from: i64,
    span: i64,
    width: u32,

    fn x(self: Mapping, pts: i64) u32 {
        const position = @divFloor((pts - self.from) * self.width, self.span);
        return @intCast(std.math.clamp(position, 0, @as(i64, self.width) - 1));
    }
};

const Ticks = struct { major: i64, minor: i64 };

/// Labelled ticks as close as their labels allow, unlabelled ones between
/// them at least 6 px apart.
fn tickSteps(from: i64, span: i64, width: u32) Ticks {
    const steps = [_]i64{ 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 15_000, 30_000 };
    var major: i64 = steps[steps.len - 1];
    for (steps) |step| {
        var buffer: [32]u8 = undefined;
        const label = formatTick(&buffer, from + span, step);
        if (@divTrunc(step * width, span) >= textWidth(label.len) + 14) {
            major = step;
            break;
        }
    }
    var minor = major;
    for ([_]i64{ 10, 5, 2 }) |parts| {
        const candidate = @divTrunc(major, parts);
        if (@mod(major, parts) == 0 and @divTrunc(candidate * width, span) >= 6) {
            minor = candidate;
            break;
        }
    }
    return .{ .major = major, .minor = minor };
}

fn ceilMultiple(value: i64, step: i64) i64 {
    return -@divFloor(-value, step) * step;
}

fn drawRuler(arena: std.mem.Allocator, canvas: Canvas, mapping: Mapping, ticks: Ticks, top: u32) std.mem.Allocator.Error![]TickMark {
    var major_list: std.ArrayList(TickMark) = .empty;
    const to = mapping.from +| mapping.span;
    var tick = ceilMultiple(mapping.from, ticks.minor);
    while (tick <= to) : (tick +|= ticks.minor) {
        const x = mapping.x(tick);
        if (@mod(tick, ticks.major) != 0) {
            canvas.fill(x, top + ruler_height - 5, 1, 5, text_color);
            continue;
        }
        canvas.fill(x, top + ruler_height - 10, 1, 10, text_color);
        try major_list.append(arena, .{ .x = x, .pts = tick });
        var buffer: [32]u8 = undefined;
        const label = formatTick(&buffer, tick, ticks.major);
        if (x + 3 + textWidth(label.len) <= canvas.width) canvas.text(x + 3, top + 2, label, text_color);
    }
    return major_list.items;
}

/// `m:ss`, or `h:mm:ss`, with as many decimals as the step needs.
pub fn formatTick(buffer: []u8, pts: i64, step: i64) []const u8 {
    const sign = if (pts < 0) "-" else "";
    const value = @abs(pts);
    const hours = value / 3_600_000;
    const minutes = value / 60_000 % 60;
    const seconds = value / 1000 % 60;
    const millis = value % 1000;
    const head = if (hours > 0)
        std.fmt.bufPrint(buffer, "{s}{d}:{d:0>2}:{d:0>2}", .{ sign, hours, minutes, seconds }) catch unreachable
    else
        std.fmt.bufPrint(buffer, "{s}{d}:{d:0>2}", .{ sign, minutes, seconds }) catch unreachable;
    const rest = buffer[head.len..];
    const fraction = if (@mod(step, 1000) == 0)
        rest[0..0]
    else if (@mod(step, 100) == 0)
        std.fmt.bufPrint(rest, ".{d}", .{millis / 100}) catch unreachable
    else if (@mod(step, 10) == 0)
        std.fmt.bufPrint(rest, ".{d:0>2}", .{millis / 10}) catch unreachable
    else
        std.fmt.bufPrint(rest, ".{d:0>3}", .{millis}) catch unreachable;
    return buffer[0 .. head.len + fraction.len];
}

/// Text is drawn with a 5×7 pixel font at twice its size.
const font_scale = 2;
const advance = 6 * font_scale;

pub fn textWidth(len: usize) u32 {
    if (len == 0) return 0;
    return @intCast(len * advance - font_scale);
}

/// RGB pixels with clipped drawing.
pub const Canvas = struct {
    pixels: []u8,
    width: u32,
    height: u32,

    pub fn fill(self: Canvas, x: u32, y: u32, w: u32, h: u32, color: Rgb) void {
        const x_end = @min(self.width, x +| w);
        const y_end = @min(self.height, y +| h);
        var row = y;
        while (row < y_end) : (row += 1) {
            var column = x;
            while (column < x_end) : (column += 1) {
                const offset = (@as(usize, row) * self.width + column) * 3;
                @memcpy(self.pixels[offset..][0..3], &color);
            }
        }
    }

    /// Mixes `color` into rows `y0 ..< y1` of column `x` at `alpha`/255.
    pub fn blendColumn(self: Canvas, x: u32, y0: u32, y1: u32, color: Rgb, alpha: u16) void {
        if (x >= self.width) return;
        var row = y0;
        while (row < @min(y1, self.height)) : (row += 1) {
            const offset = (@as(usize, row) * self.width + x) * 3;
            for (self.pixels[offset..][0..3], color) |*channel, target| {
                channel.* = @intCast((@as(u16, channel.*) * (255 - alpha) + @as(u16, target) * alpha) / 255);
            }
        }
    }

    /// Mixes `color` into columns `x0 ..< x1` of row `y` at `alpha`/255.
    pub fn blendRow(self: Canvas, y: u32, x0: u32, x1: u32, color: Rgb, alpha: u16) void {
        if (y >= self.height) return;
        var col = x0;
        while (col < @min(x1, self.width)) : (col += 1) {
            const offset = (@as(usize, y) * self.width + col) * 3;
            for (self.pixels[offset..][0..3], color) |*channel, target| {
                channel.* = @intCast((@as(u16, channel.*) * (255 - alpha) + @as(u16, target) * alpha) / 255);
            }
        }
    }

    pub fn text(self: Canvas, x: u32, y: u32, string: []const u8, color: Rgb) void {
        for (string, 0..) |char, i| {
            const left = x + @as(u32, @intCast(i)) * advance;
            for (glyph(char), 0..) |bits, row| {
                for (0..5) |column| {
                    if ((bits >> @intCast(4 - column)) & 1 == 0) continue;
                    self.fill(
                        left + @as(u32, @intCast(column)) * font_scale,
                        y + @as(u32, @intCast(row)) * font_scale,
                        font_scale,
                        font_scale,
                        color,
                    );
                }
            }
        }
    }
};

/// Rows of a 5×7 glyph, the leftmost pixel in bit 4; lowercase draws as
/// uppercase, unknown characters as blanks.
fn glyph(char: u8) [7]u8 {
    return switch (std.ascii.toUpper(char)) {
        '0' => .{ 0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E },
        '1' => .{ 0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E },
        '2' => .{ 0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F },
        '3' => .{ 0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E },
        '4' => .{ 0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02 },
        '5' => .{ 0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E },
        '6' => .{ 0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E },
        '7' => .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08 },
        '8' => .{ 0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E },
        '9' => .{ 0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C },
        'A' => .{ 0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11 },
        'B' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E },
        'C' => .{ 0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E },
        'D' => .{ 0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C },
        'E' => .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F },
        'F' => .{ 0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10 },
        'G' => .{ 0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F },
        'H' => .{ 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11 },
        'I' => .{ 0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E },
        'J' => .{ 0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C },
        'K' => .{ 0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11 },
        'L' => .{ 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F },
        'M' => .{ 0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11 },
        'N' => .{ 0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11 },
        'O' => .{ 0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E },
        'P' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10 },
        'Q' => .{ 0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D },
        'R' => .{ 0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11 },
        'S' => .{ 0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E },
        'T' => .{ 0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04 },
        'U' => .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E },
        'V' => .{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04 },
        'W' => .{ 0x11, 0x11, 0x11, 0x15, 0x15, 0x15, 0x0A },
        'X' => .{ 0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11 },
        'Y' => .{ 0x11, 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04 },
        'Z' => .{ 0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F },
        ':' => .{ 0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00 },
        '.' => .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C },
        '-' => .{ 0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00 },
        '#' => .{ 0x0A, 0x0A, 0x1F, 0x0A, 0x1F, 0x0A, 0x0A },
        '/' => .{ 0x01, 0x01, 0x02, 0x04, 0x08, 0x10, 0x10 },
        '&' => .{ 0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D },
        '+' => .{ 0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00 },
        else => @splat(0),
    };
}

/// Every command of the module.
pub const commands = [_]*const api.Command{&render_audio};

test formatTick {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1:02", formatTick(&buffer, 62_000, 1000));
    try std.testing.expectEqualStrings("1:02.5", formatTick(&buffer, 62_500, 500));
    try std.testing.expectEqualStrings("0:01.05", formatTick(&buffer, 1050, 50));
    try std.testing.expectEqualStrings("1:02:03", formatTick(&buffer, 3_723_000, 1000));
    try std.testing.expectEqualStrings("-0:00.2", formatTick(&buffer, -200, 100));
}
