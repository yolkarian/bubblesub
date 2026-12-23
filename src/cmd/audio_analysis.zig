//! Audio for scripts and agents that cannot listen: the loudness over time
//! (`audio-levels`), the stretches of speech and unvoiced vocal sounds
//! (`audio-speech`) and how the subtitles line up with them
//! (`sub-check-timing`). `render-audio` (`render_audio.zig`) draws the same
//! frames as a picture with matching Set-of-Mark anchors, so a timing read off
//! the picture and one taken from the numbers can check each other.
//!
//! Every command maps times to samples the way the audio panel does: with a
//! video loaded, the audio is aligned to its first frame. By default
//! (`--channel auto`), a surround track is analysed through its centre channel
//! compared against the surround channels, a stereo track through mid vs side,
//! and a mono track as-is.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass_tags = @import("ass_tags");
const media = @import("media");

const render_video = @import("render_video.zig");
const sub_util = @import("sub_util.zig");

const speech = media.speech;
const video_cuts_mod = media.video_cuts;

pub const range_args = [_]api.ArgSpec{
    .{ .dest = "start", .value_type = .time, .flags = &.{ "-s", "--start", "--from" }, .default = "av.s", .help = "start of the range (default: the start of the audio view)" },
    .{ .dest = "end", .value_type = .time, .flags = &.{ "-e", "--end", "--to" }, .default = "av.e", .help = "end of the range, +N relative to start (default: the end of the audio view)" },
};

pub const channel_arg = api.ArgSpec{
    .dest = "channel",
    .value_type = .string,
    .flags = &.{"--channel"},
    .default = "auto",
    .choices = &.{ "auto", "center", "mix" },
    .help = "channels to read: auto (centre/mid with spatial BGM rejection), center (centre only, no spatial gate), or mix (mean of all channels)",
};

/// The settings of the speech detection, shared by every command that finds
/// speech.
pub const detection_args = [_]api.ArgSpec{
    channel_arg,
    .{ .dest = "threshold", .value_type = .int, .flags = &.{"--threshold"}, .default = "6", .help = "dB above the noise floor where speech starts (lower finds quieter speech)" },
    .{ .dest = "min_gap", .value_type = .time, .flags = &.{"--min-gap"}, .default = "150ms", .help = "shorter pauses join the speech around them" },
    .{ .dest = "min_speech", .value_type = .time, .flags = &.{"--min-speech"}, .default = "100ms", .help = "shorter stretches are left out" },
};

pub const ChannelMode = enum { auto, center, mix };

pub fn channelMode(ctx: *api.Context) anyerror!ChannelMode {
    const raw = ctx.str("channel") orelse "auto";
    if (std.mem.eql(u8, raw, "auto")) return .auto;
    if (std.mem.eql(u8, raw, "center")) return .center;
    if (std.mem.eql(u8, raw, "mix")) return .mix;
    return ctx.fail("argument --channel: expected auto, center or mix, got '{s}'", .{raw});
}

pub fn readyAudio(ctx: *api.Context) anyerror!*api.AudioStream {
    const stream = ctx.api.audio.currentStream() catch
        return ctx.unavailable("no audio is loaded (load-audio -p FILE)", .{});
    if (stream.hasFailed()) return ctx.unavailable("the audio failed to load: {s}", .{stream.lastMessage()});
    if (!stream.isReady()) return ctx.unavailable("the audio is still loading (bubblesub-cli wait media-ready)", .{});
    return stream;
}

fn readRange(ctx: *api.Context) anyerror![2]i64 {
    const from = try sub_util.ptsValue(ctx, "start", null, false) orelse 0;
    const to = try sub_util.ptsValue(ctx, "end", from, false) orelse 0;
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

/// Video keyframes in `[from, to]`, empty when no video is loaded.
pub fn videoKeyframes(ctx: *api.Context, from: i64, to: i64) anyerror![]const i64 {
    const stream = ctx.api.video.currentStream() catch return &.{};
    if (!stream.isReady()) return &.{};
    const timecodes = stream.timecodes() catch return &.{};
    const keyframes = stream.keyframes() catch return &.{};
    var out: std.ArrayList(i64) = .empty;
    for (keyframes) |frame| {
        if (frame >= timecodes.len) continue;
        const pts = timecodes[frame];
        if (pts >= from and pts <= to) try out.append(ctx.arena, pts);
    }
    return out.items;
}

/// The audio as one primary channel of `f32` samples, plus optional spatial
/// speech-band power for centre/mid vs surround/side comparison.
pub const Mono = struct {
    ctx: *api.Context,
    stream: *api.AudioStream,
    sample_rate: u32,
    channels: usize,
    center: ?u32,
    lfe: ?u32,
    mode: ChannelMode,
    /// True when `readSpatial` computes centre/mid vs surround/side ratio.
    spatial: bool,
    /// Samples before the first video frame (see `media.spectrogram.firstSample`).
    offset: i64,
    /// Interleaved samples of one decode.
    scratch: []f32,

    const scratch_frames = 1 << 16;
    const max_side_channels = 16;

    pub fn init(ctx: *api.Context, stream: *api.AudioStream, mode: ChannelMode) anyerror!Mono {
        const sample_rate = try stream.sampleRate();
        const channels: usize = @max(1, try stream.channelCount());
        const center = if (mode == .mix) null else try stream.centerChannel();
        const lfe = try stream.lfeChannel();
        const spatial = mode == .auto and (center != null or channels == 2);
        const offset: i64 = if (videoFirstTimecode(ctx.api)) |first| @divFloor(first * sample_rate, 1000) else 0;
        return .{
            .ctx = ctx,
            .stream = stream,
            .sample_rate = sample_rate,
            .channels = channels,
            .center = center,
            .lfe = lfe,
            .mode = mode,
            .spatial = spatial,
            .offset = offset,
            .scratch = try ctx.arena.alloc(f32, scratch_frames * channels),
        };
    }

    /// The sample at `pts` milliseconds.
    pub fn sampleAt(self: *const Mono, pts: i64) i64 {
        return @divFloor(pts * self.sample_rate, 1000) - self.offset;
    }

    /// What channel(s) the primary samples are made of.
    pub fn channelName(self: *const Mono) []const u8 {
        if (self.center != null) return "center";
        if (self.spatial and self.channels == 2) return "mid";
        return "mix";
    }

    /// Samples `first ..< first + out.len`; outside the audio they are 0.
    pub fn read(self: *Mono, first: i64, out: []f32) anyerror!void {
        try self.readInternal(first, out, null, null);
    }

    /// Reads primary samples along with per-sample speech-band power of the
    /// primary (centre/mid) and reference (surround/side) channels.
    pub fn readSpatial(self: *Mono, first: i64, out: []f32, primary_pow: []f32, side_pow: []f32) anyerror!void {
        try self.readInternal(first, out, primary_pow, side_pow);
    }

    fn readInternal(self: *Mono, first: i64, out: []f32, primary_pow: ?[]f32, side_pow: ?[]f32) anyerror!void {
        const want_spatial = self.spatial and primary_pow != null and side_pow != null;
        var bp_primary = speech.Bandpass.init(self.sample_rate);
        var bp_side: [max_side_channels]speech.Bandpass = undefined;
        var side_indices: [max_side_channels]usize = undefined;
        var side_count: usize = 0;
        if (want_spatial) {
            if (self.center) |center_ch| {
                for (0..self.channels) |ch| {
                    if (ch == center_ch) continue;
                    if (self.lfe != null and ch == self.lfe.?) continue;
                    if (side_count < max_side_channels) {
                        side_indices[side_count] = ch;
                        bp_side[side_count] = speech.Bandpass.init(self.sample_rate);
                        side_count += 1;
                    }
                }
            } else if (self.channels == 2) {
                bp_side[0] = speech.Bandpass.init(self.sample_rate);
                side_count = 1;
            }
        }

        var done: usize = 0;
        if (first < 0) {
            done = @min(out.len, @as(usize, @intCast(-first)));
            @memset(out[0..done], 0);
            if (primary_pow) |p| @memset(p[0..done], 0);
            if (side_pow) |s| @memset(s[0..done], 0);
        }
        while (done < out.len) {
            const position = first + @as(i64, @intCast(done));
            const wanted = @min(out.len - done, scratch_frames);
            const got = self.stream.getSamples(position, wanted, self.scratch) catch |err|
                return self.ctx.fail("cannot decode the audio: {s}", .{@errorName(err)});
            const frames = self.scratch[0 .. got * self.channels];
            const dst = out[done .. done + got];
            if (want_spatial and side_count > 0) {
                const p_dst = primary_pow.?[done .. done + got];
                const s_dst = side_pow.?[done .. done + got];
                if (self.center) |channel| {
                    const inv_side: f32 = 1.0 / @as(f32, @floatFromInt(side_count));
                    for (dst, p_dst, s_dst, 0..) |*slot, *pp, *sp, i| {
                        const base = i * self.channels;
                        const c = frames[base + channel];
                        slot.* = c;
                        const cf = bp_primary.step(c);
                        pp.* = cf * cf;
                        var sum: f32 = 0;
                        for (0..side_count) |k| {
                            const sf = bp_side[k].step(frames[base + side_indices[k]]);
                            sum += sf * sf;
                        }
                        sp.* = sum * inv_side;
                    }
                } else {
                    // Stereo: mid = (L+R)/2, side = (L-R)/2.
                    for (dst, p_dst, s_dst, 0..) |*slot, *pp, *sp, i| {
                        const l = frames[i * 2];
                        const r = frames[i * 2 + 1];
                        const mid = 0.5 * (l + r);
                        const side = 0.5 * (l - r);
                        slot.* = mid;
                        const mf = bp_primary.step(mid);
                        const sf = bp_side[0].step(side);
                        pp.* = mf * mf;
                        sp.* = sf * sf;
                    }
                }
            } else if (self.center) |channel| {
                for (dst, 0..) |*slot, i| slot.* = frames[i * self.channels + channel];
            } else {
                const scale = 1.0 / @as(f32, @floatFromInt(self.channels));
                for (dst, 0..) |*slot, i| {
                    var sum: f32 = 0;
                    for (frames[i * self.channels ..][0..self.channels]) |sample| sum += sample;
                    slot.* = sum * scale;
                }
            }
            done += got;
            if (got < wanted) {
                @memset(out[done..], 0);
                if (primary_pow) |p| @memset(p[done..], 0);
                if (side_pow) |s| @memset(s[done..], 0);
                return;
            }
        }
    }
};

/// The detection settings of a run (`detection_args`).
pub fn detectionOptions(ctx: *api.Context) anyerror!speech.Options {
    const threshold = try sub_util.intArg(ctx, "threshold", "--threshold") orelse 6;
    if (threshold < 1 or threshold > 40) return ctx.fail("argument --threshold: expected 1 to 40", .{});
    const min_gap = try sub_util.ptsValue(ctx, "min_gap", 0, false) orelse 150;
    const min_speech = try sub_util.ptsValue(ctx, "min_speech", 0, false) orelse 100;
    if (min_gap < 0) return ctx.fail("argument --min-gap: must not be negative", .{});
    if (min_speech < 0) return ctx.fail("argument --min-speech: must not be negative", .{});
    return .{ .threshold = @floatFromInt(threshold), .min_gap_ms = min_gap, .min_speech_ms = min_speech };
}

/// A pause inside speech (`speech.Dip`) in milliseconds, with acoustic split cues.
pub const Dip = struct {
    at: i64,
    width_ms: i64,
    depth: f32,
    floor_snr: f32,
    f0_before: f32,
    f0_after: f32,
    delta_f0_st: f32,
    timbre_delta: f32,
    score: f32,
    peaks_before: u32,
    peaks_after: u32,

    pub fn write(self: Dip, ctx: *api.Context, js: *std.json.Stringify) !void {
        try js.beginObject();
        try self.writeFields(ctx, js);
        try js.endObject();
    }

    pub fn writeFields(self: Dip, ctx: *api.Context, js: *std.json.Stringify) !void {
        try js.objectField("at");
        try ctx.writeTime(js, self.at);
        try js.objectField("width_ms");
        try js.write(self.width_ms);
        try js.objectField("depth");
        try js.write(round(self.depth, 10));
        try js.objectField("floor_snr");
        try js.write(round(self.floor_snr, 10));
        try js.objectField("f0_before");
        if (self.f0_before > 0) try js.write(round(self.f0_before, 1)) else try js.write(null);
        try js.objectField("f0_after");
        if (self.f0_after > 0) try js.write(round(self.f0_after, 1)) else try js.write(null);
        try js.objectField("delta_f0_st");
        try js.write(round(self.delta_f0_st, 10));
        try js.objectField("timbre_delta");
        try js.write(round(self.timbre_delta, 100));
        try js.objectField("score");
        try js.write(round(self.score, 10));
        try js.objectField("peaks_before");
        try js.write(self.peaks_before);
        try js.objectField("peaks_after");
        try js.write(self.peaks_after);
    }
};

/// A stretch of speech, unvoiced vocalization or noise in milliseconds.
pub const Stretch = struct {
    start: i64,
    end: i64,
    kind: speech.Kind,
    voiced: f32,
    snr: f32,
    level: f32,
    f0_hz: f32 = 0,
    center_ratio: ?f32 = null,
    centroid_hz: f32 = 0,
    syllables: u32 = 0,
    /// The pauses inside speech, in order.
    dips: []const Dip = &.{},

    pub fn write(self: Stretch, ctx: *api.Context, js: *std.json.Stringify) !void {
        try js.beginObject();
        try self.writeFields(ctx, js);
        try js.endObject();
    }

    pub fn writeFields(self: Stretch, ctx: *api.Context, js: *std.json.Stringify) !void {
        try js.objectField("start");
        try ctx.writeTime(js, self.start);
        try js.objectField("end");
        try ctx.writeTime(js, self.end);
        try js.objectField("kind");
        try js.write(self.kind.name());
        try js.objectField("voiced");
        try js.write(round(self.voiced, 100));
        try js.objectField("snr");
        try js.write(round(self.snr, 10));
        try js.objectField("level");
        try js.write(round(self.level, 10));
        try js.objectField("f0_hz");
        if (self.f0_hz > 0) try js.write(round(self.f0_hz, 1)) else try js.write(null);
        if (self.center_ratio) |cr| {
            try js.objectField("center_ratio");
            try js.write(round(cr, 10));
        }
        try js.objectField("centroid_hz");
        try js.write(round(self.centroid_hz, 1));
        try js.objectField("syllables");
        try js.write(self.syllables);
        if (self.kind == .speech) {
            try js.objectField("dips");
            try js.beginArray();
            for (self.dips) |dip| try dip.write(ctx, js);
            try js.endArray();
        }
    }

    /// The dips within `reach` ms of `pts`, in order.
    fn dipsNear(self: Stretch, pts: i64, reach: i64) []const Dip {
        var first: usize = 0;
        while (first < self.dips.len and self.dips[first].at < pts - reach) first += 1;
        var end = first;
        while (end < self.dips.len and self.dips[end].at <= pts + reach) end += 1;
        return self.dips[first..end];
    }
};

/// Floor estimation needs this much audio around the range.
const context_ms = 3000;
/// Frames analysed per decode.
const block_frames = 500;

/// The 10 ms frames of the audio around a range.
pub const Analysis = struct {
    /// Time of the first frame's centre.
    begin: i64,
    frames: []const speech.Frame,
    spatial: bool,

    /// The time of frame `index`'s centre.
    pub fn time(self: Analysis, index: usize) i64 {
        return self.begin + @as(i64, @intCast(index)) * speech.hop_ms;
    }
};

/// Analyses `from ..< to` and the seconds around it the noise floor needs.
pub fn analyze(ctx: *api.Context, mono: *Mono, from: i64, to: i64) anyerror!Analysis {
    const begin = @max(from -| context_ms, try mono.stream.minTime());
    const finish = @min(to +| context_ms, try mono.stream.maxTime());
    if (finish <= begin) return .{ .begin = begin, .frames = &.{}, .spatial = mono.spatial };
    const count: usize = @intCast(@divTrunc(finish - begin, speech.hop_ms));

    var analyzer = speech.Analyzer.init(ctx.api.gpa, mono.sample_rate) catch |err|
        return ctx.fail("cannot analyse the audio: {s}", .{@errorName(err)});
    defer analyzer.deinit();
    const half: i64 = @intCast(analyzer.size / 2);
    const quarter: usize = @max(1, analyzer.size / 4);
    const block_span = mono.sampleAt(begin + block_frames * speech.hop_ms) - mono.sampleAt(begin);
    const buf_len: usize = @intCast(block_span + 2 * half + 2);
    const buffer = try ctx.arena.alloc(f32, buf_len);
    const primary_pow: []f32 = if (mono.spatial) try ctx.arena.alloc(f32, buf_len) else &.{};
    const side_pow: []f32 = if (mono.spatial) try ctx.arena.alloc(f32, buf_len) else &.{};

    const frames = try ctx.arena.alloc(speech.Frame, count);
    var first: usize = 0;
    while (first < count) : (first += block_frames) {
        const end = @min(count, first + block_frames);
        const start_sample = mono.sampleAt(begin + @as(i64, @intCast(first)) * speech.hop_ms) - half;
        const end_sample = mono.sampleAt(begin + @as(i64, @intCast(end - 1)) * speech.hop_ms) + half;
        const len: usize = @intCast(end_sample - start_sample);
        const samples = buffer[0..len];
        if (mono.spatial) {
            try mono.readSpatial(start_sample, samples, primary_pow[0..len], side_pow[0..len]);
        } else {
            try mono.read(start_sample, samples);
        }
        for (frames[first..end], first..) |*frame, i| {
            const center = mono.sampleAt(begin + @as(i64, @intCast(i)) * speech.hop_ms) - start_sample;
            frame.* = analyzer.frameAt(samples, center);
            if (mono.spatial) {
                const c_idx: usize = @intCast(std.math.clamp(center, 0, @as(i64, @intCast(len)) - 1));
                const lo = c_idx -| quarter;
                const hi = @min(len, c_idx + quarter);
                var p_sum: f64 = 0;
                var s_sum: f64 = 0;
                for (primary_pow[lo..hi], side_pow[lo..hi]) |pv, sv| {
                    p_sum += pv;
                    s_sum += sv;
                }
                const n: f64 = @floatFromInt(@max(1, hi - lo));
                const p_db = 10.0 * std.math.log10(@max(p_sum / n, 1e-10));
                const s_db = 10.0 * std.math.log10(@max(s_sum / n, 1e-10));
                frame.center_ratio = @floatCast(p_db - s_db);
            }
        }
    }
    return .{ .begin = begin, .frames = frames, .spatial = mono.spatial };
}

/// The stretches of speech, vocalization and noise that overlap `from ..< to`,
/// in order, with their own boundaries (a stretch may begin before `from`).
pub fn findSpeech(ctx: *api.Context, analysis: Analysis, from: i64, to: i64, options: speech.Options) anyerror![]const Stretch {
    const segments = try speech.detect(ctx.arena, analysis.frames, options);
    const over = try speech.levelOverFloor(ctx.arena, analysis.frames);
    const peaks = try speech.syllablePeaks(ctx.arena, over, options.threshold);
    return stretchesFrom(ctx, analysis, segments, over, peaks, from, to);
}

/// Converts precomputed `segments`, `over` and `peaks` into `Stretch` items
/// overlapping `from ..< to` (avoids recomputing `over` and `peaks` when the
/// caller also renders them).
pub fn stretchesFrom(
    ctx: *api.Context,
    analysis: Analysis,
    segments: []const speech.Segment,
    over: []const f32,
    peaks: []const usize,
    from: i64,
    to: i64,
) anyerror![]const Stretch {
    var out: std.ArrayList(Stretch) = .empty;
    // Frame `i` covers the 10 ms around its centre.
    const half_hop = @divTrunc(speech.hop_ms, 2);
    for (segments) |segment| {
        const start = analysis.time(segment.first) - half_hop;
        const end = analysis.time(segment.end) - half_hop;
        if (end <= from or start >= to) continue;
        var dips: []const Dip = &.{};
        if (segment.kind == .speech) {
            const found = try speech.dips(ctx.arena, analysis.frames, over, segment.first, segment.end);
            const converted = try ctx.arena.alloc(Dip, found.len);
            for (converted, found) |*dip, pause| {
                var before: u32 = 0;
                var after: u32 = 0;
                for (peaks) |p| {
                    if (p < segment.first or p >= segment.end) continue;
                    if (p < pause.frame) before += 1 else if (p > pause.frame) after += 1;
                }
                dip.* = .{
                    .at = analysis.time(pause.frame),
                    .width_ms = pause.width_ms,
                    .depth = pause.depth,
                    .floor_snr = pause.floor_snr,
                    .f0_before = pause.f0_before,
                    .f0_after = pause.f0_after,
                    .delta_f0_st = pause.delta_f0_st,
                    .timbre_delta = pause.timbre_delta,
                    .score = pause.score,
                    .peaks_before = before,
                    .peaks_after = after,
                };
            }
            dips = converted;
        }
        try out.append(ctx.arena, .{
            .start = start,
            .end = end,
            .kind = segment.kind,
            .voiced = segment.voiced,
            .snr = segment.snr,
            .level = segment.level,
            .f0_hz = segment.f0_hz,
            .center_ratio = segment.center_ratio,
            .centroid_hz = segment.centroid_hz,
            .syllables = segment.syllables,
            .dips = dips,
        });
    }
    return out.items;
}

pub fn round(value: f32, scale: f64) f64 {
    return @round(@as(f64, value) * scale) / scale;
}

/// `audio-levels [-s av.s] [-e av.e] [--step 100] [--limit 2000] [--channel auto]`.
pub const audio_levels: api.Command = .{
    .names = &.{"audio-levels"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Measures the loudness of the audio over time.",
    .help_text_extra = "Each step reports the RMS and the peak level in dBFS (0 is full scale, -100 is " ++
        "silence) of the centre channel of a surround track (or mid/mix depending on --channel).",
    .args = &(range_args ++ [_]api.ArgSpec{
        channel_arg,
        .{ .dest = "step", .value_type = .time, .flags = &.{"--step"}, .default = "100ms", .help = "length of one measurement" },
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "2000", .help = "most measurements in the answer (0: no limit)" },
    }),
    .examples = &.{
        .{ .cmdline = "audio-levels -s 's12.s-500ms' -e 's12.e+500ms' --step 50", .help = "the loudness around line 12" },
    },
    .run = runLevels,
};

fn runLevels(ctx: *api.Context) anyerror!void {
    const stream = try readyAudio(ctx);
    const range = try readRange(ctx);
    const mode = try channelMode(ctx);
    const step = try sub_util.ptsValue(ctx, "step", 0, false) orelse 100;
    if (step < 10) return ctx.fail("argument --step: use at least 10 ms", .{});
    const limit = try limitArg(ctx, 2000);

    var mono = try Mono.init(ctx, stream, mode);
    const buffer = try ctx.arena.alloc(f32, @intCast(mono.sampleAt(step) - mono.sampleAt(0) + 1));

    const js = try ctx.out();
    try js.objectField("channel");
    try js.write(mono.channelName());
    try js.objectField("step");
    try ctx.writeTime(js, step);
    try js.objectField("levels");
    try js.beginArray();
    var count: usize = 0;
    var pts = range[0];
    while (pts < range[1]) : (pts += step) {
        count += 1;
        if (count > limit) continue;
        const first = mono.sampleAt(pts);
        const samples = buffer[0..@intCast(mono.sampleAt(pts + step) - first)];
        try mono.read(first, samples);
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

fn limitArg(ctx: *api.Context, default: i64) anyerror!usize {
    const value = try sub_util.intArg(ctx, "limit", "--limit") orelse default;
    if (value < 0) return ctx.fail("argument --limit: must not be negative", .{});
    return if (value == 0) std.math.maxInt(usize) else @intCast(value);
}

/// dBFS rounded to 0.1, -100 for silence.
fn decibels(amplitude: f64) f64 {
    if (amplitude <= 1e-5) return -100;
    return @round(20.0 * std.math.log10(amplitude) * 10.0) / 10.0;
}

/// `audio-speech [-s av.s] [-e av.e] [--noise] [--limit 500] [detection]`.
pub const audio_speech: api.Command = .{
    .names = &.{"audio-speech"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Finds the stretches of speech and unvoiced vocal sounds in the audio.",
    .help_text_extra = "Speech is where the speech band (300-3400 Hz) rises --threshold dB over the noise " ++
        "floor of the surrounding seconds, rises and falls like syllables or holds a voiced sound, is " ++
        "voiced enough and (on surround or stereo tracks with --channel auto) is not buried in side/BGM " ++
        "channels. Unvoiced centre-dominant vocal bursts (gasps, screams, whispers) are listed as kind " ++
        "\"vocal\". Each stretch reports voiced fraction, snr, level, median pitch (f0_hz), centre " ++
        "dominance (center_ratio dB), spectral centroid, estimated syllables and, for speech, its dips " ++
        "(width_ms, depth, floor_snr, f0_before/f0_after, delta_f0_st, timbre_delta, composite split " ++
        "score and peaks_before/peaks_after). Lowering --threshold is strictly monotone (never drops " ++
        "previously found speech). render-audio draws the same frames with matching anchor IDs.",
    .args = &(range_args ++ [_]api.ArgSpec{
        .{ .dest = "noise", .flags = &.{"--noise"}, .action = .store_true, .help = "also list unvoiced non-vocal noise stretches" },
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "500", .help = "most stretches in the answer (0: no limit)" },
    } ++ detection_args),
    .examples = &.{
        .{ .cmdline = "audio-speech -s 1:00 -e 2:00", .help = "the speech and vocal bursts of the second minute" },
        .{ .cmdline = "audio-speech -s 's12.s-2s' -e 's12.e+2s' --noise", .help = "everything loud around line 12" },
    },
    .run = runSpeech,
};

fn runSpeech(ctx: *api.Context) anyerror!void {
    const stream = try readyAudio(ctx);
    const range = try readRange(ctx);
    const mode = try channelMode(ctx);
    const options = try detectionOptions(ctx);
    const limit = try limitArg(ctx, 500);
    const with_noise = ctx.flag("noise");

    var mono = try Mono.init(ctx, stream, mode);
    const stretches = try findSpeech(ctx, try analyze(ctx, &mono, range[0], range[1]), range[0], range[1], options);

    const js = try ctx.out();
    try js.objectField("from");
    try ctx.writeTime(js, range[0]);
    try js.objectField("to");
    try ctx.writeTime(js, range[1]);
    try js.objectField("channel");
    try js.write(mono.channelName());
    try js.objectField("spatial");
    try js.write(mono.spatial);
    try js.objectField("stretches");
    try js.beginArray();
    var count: usize = 0;
    for (stretches) |stretch| {
        if (stretch.kind == .noise and !with_noise) continue;
        count += 1;
        if (count <= limit) try stretch.write(ctx, js);
    }
    try js.endArray();
    try js.objectField("count");
    try js.write(count);
    try js.objectField("truncated");
    try js.write(count > limit);
}

/// `sub-check-timing [-t all] [--tolerance 150ms] [--slack 1s] [--all]
/// [--limit 200] [detection]`.
pub const sub_check_timing: api.Command = .{
    .names = &.{"sub-check-timing"},
    .category = .query,
    .kind = .query,
    .help_text = "Checks the times of subtitles against the speech in the audio.",
    .help_text_extra = "Compares every line with the speech audio-speech finds under it. Issues: " ++
        "no_speech (nothing voiced under the line; nearby_vocal lists unvoiced vocal bursts such as " ++
        "gasps or screams), start_late and end_early (at a boundary not shared with a neighbour, the line cuts off speech by more than --tolerance), " ++
        "start_early and end_late (the line shows more than --slack before or after the speech). A " ++
        "boundary inside speech that runs on into a neighbouring line is not judged (start_shared, " ++
        "end_shared); start_dips and end_dips list the rich dips within a second of it (width_ms, " ++
        "delta_f0_st, timbre_delta, score, peaks_before/peaks_after) to tell sentence or speaker breaks " ++
        "apart from short consonant closures. Each listed line also reports cps (characters per second) " ++
        "and audio_peaks (estimated syllables under the line). With --video, also checks boundaries " ++
        "against visual shot cuts of the loaded video (end_bleeds_past_cut, start_crosses_cut, " ++
        "start_after_cut, end_short_of_cut) as a final video filter. uncovered lists speech of 500 ms or " ++
        "more under no line. Comment lines are skipped.",
    .args = &([_]api.ArgSpec{
        .{ .dest = "target", .value_type = .selection, .flags = &.{ "-t", "--target" }, .default = "all", .help = "subtitles to check" },
        .{ .dest = "tolerance", .value_type = .time, .flags = &.{"--tolerance"}, .default = "150ms", .help = "speech a line may cut off" },
        .{ .dest = "slack", .value_type = .time, .flags = &.{"--slack"}, .default = "1000ms", .help = "silence a line may show before or after its speech" },
        .{ .dest = "all", .flags = &.{"--all"}, .action = .store_true, .help = "also list the lines without issues or shared boundaries" },
        .{ .dest = "video", .flags = &.{"--video"}, .action = .store_true, .help = "also check subtitle boundaries against visual shot cuts of the loaded video" },
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "200", .help = "most lines in the answer (0: no limit)" },
    } ++ detection_args),
    .examples = &.{
        .{ .cmdline = "sub-check-timing", .help = "every line whose times do not fit the speech or share it with a neighbour" },
        .{ .cmdline = "sub-check-timing -t 10..20 --all", .help = "how lines 10 to 20 fit the speech" },
        .{ .cmdline = "sub-check-timing --video", .help = "also flag lines bleeding past or sitting near visual shot cuts" },
    },
    .run = runCheckTiming,
};

const CutHint = struct {
    id_num: usize,
    cut: video_cuts_mod.Cut,
    /// `cut.pts - boundary_pts` (negative = cut happened before boundary).
    delta_ms: i64,
};

/// The verdict on one line.
const Verdict = struct {
    index: usize,
    start: i64,
    end: i64,
    cps: f64 = 0,
    audio_peaks: u32 = 0,
    speech_start: ?i64 = null,
    speech_end: ?i64 = null,
    coverage: f64 = 0,
    start_shared: bool = false,
    end_shared: bool = false,
    start_dips: []const Dip = &.{},
    end_dips: []const Dip = &.{},
    nearby_vocal: []const Stretch = &.{},
    cut_near_start: ?CutHint = null,
    cut_near_end: ?CutHint = null,
    cuts_inside: []const CutHint = &.{},
    issues: std.EnumSet(Issue) = .empty,
};

/// How far from a shared boundary dips are listed.
const dip_reach_ms = 1000;
/// How far around a line unvoiced vocal bursts are surfaced.
const vocal_reach_ms = 500;
/// Reach of visual shot-cut checks when `--video` is passed.
const cut_start_reach_ms: i64 = 500;
const cut_end_reach_ms: i64 = 800;

const Issue = enum {
    no_speech,
    start_late,
    start_early,
    end_early,
    end_late,
    end_bleeds_past_cut,
    start_crosses_cut,
    start_after_cut,
    end_short_of_cut,
};

/// Uncovered speech shorter than this (a breath, a laugh) is not reported.
const min_uncovered_ms = 500;

fn runCheckTiming(ctx: *api.Context) anyerror!void {
    const stream = try readyAudio(ctx);
    const mode = try channelMode(ctx);
    const options = try detectionOptions(ctx);
    const tolerance = try sub_util.ptsValue(ctx, "tolerance", 0, false) orelse 150;
    const slack = try sub_util.ptsValue(ctx, "slack", 0, false) orelse 1000;
    if (tolerance < 0) return ctx.fail("argument --tolerance: must not be negative", .{});
    if (slack < 0) return ctx.fail("argument --slack: must not be negative", .{});
    const limit = try limitArg(ctx, 200);
    const list_all = ctx.flag("all");
    const with_video = ctx.flag("video");
    const video_stream = if (with_video) try render_video.readyVideo(ctx) else null;

    const events = ctx.api.subs.events().slice();
    var checked: std.ArrayList(usize) = .empty;
    var from: i64 = std.math.maxInt(i64);
    var to: i64 = std.math.minInt(i64);
    for (try sub_util.getIndexes(ctx, "target")) |index| {
        const event = events[index];
        if (event.is_comment or event.end <= event.start) continue;
        try checked.append(ctx.arena, index);
        from = @min(from, event.start);
        to = @max(to, event.end);
    }

    var mono = try Mono.init(ctx, stream, mode);
    var stretches: []const Stretch = &.{};
    var peak_times: []const i64 = &.{};
    var cuts: []const video_cuts_mod.Cut = &.{};
    if (checked.items.len > 0) {
        const analysis = try analyze(ctx, &mono, from -| 1000, to +| 1000);
        const segments = try speech.detect(ctx.arena, analysis.frames, options);
        const over = try speech.levelOverFloor(ctx.arena, analysis.frames);
        const peaks = try speech.syllablePeaks(ctx.arena, over, options.threshold);
        stretches = try stretchesFrom(ctx, analysis, segments, over, peaks, from -| 1000, to +| 1000);
        const times = try ctx.arena.alloc(i64, peaks.len);
        for (times, peaks) |*slot, p| slot.* = analysis.time(p);
        peak_times = times;
        if (video_stream) |vs| {
            cuts = try vs.detectShotCuts(ctx.arena, from -| 1000, to +| 1000, .{});
        }
    }

    var with_issues: usize = 0;
    var shared: usize = 0;
    var listed: usize = 0;
    const js = try ctx.out();
    try js.objectField("channel");
    try js.write(mono.channelName());
    try js.objectField("spatial");
    try js.write(mono.spatial);
    if (with_video) {
        try js.objectField("video_cuts");
        try js.beginArray();
        for (cuts, 0..) |cut, i| try render_video.writeCut(ctx, js, i + 1, cut);
        try js.endArray();
    }
    try js.objectField("lines");
    try js.beginArray();
    for (checked.items) |index| {
        const verdict = try judge(ctx.arena, events, index, stretches, peak_times, cuts, tolerance, slack);
        const has_issues = verdict.issues.count() > 0;
        const is_shared = verdict.start_shared or verdict.end_shared;
        if (has_issues) with_issues += 1;
        if (is_shared) shared += 1;
        if (!has_issues and !is_shared and !list_all) continue;
        listed += 1;
        if (listed <= limit) try writeVerdict(ctx, js, verdict);
    }
    try js.endArray();

    try js.objectField("uncovered");
    try js.beginArray();
    if (checked.items.len > 0) {
        for (stretches) |stretch| {
            if (stretch.kind != .speech or stretch.end - stretch.start < min_uncovered_ms) continue;
            if (stretch.end <= from or stretch.start >= to) continue;
            if (underAnyLine(events, stretch)) continue;
            try stretch.write(ctx, js);
        }
    }
    try js.endArray();
    try js.objectField("checked");
    try js.write(checked.items.len);
    try js.objectField("with_issues");
    try js.write(with_issues);
    try js.objectField("shared");
    try js.write(shared);
    try js.objectField("truncated");
    try js.write(listed > limit);
}

fn nearestCut(cuts: []const video_cuts_mod.Cut, target: i64, reach_ms: i64) ?CutHint {
    var best: ?CutHint = null;
    for (cuts, 0..) |cut, i| {
        const delta = cut.pts - target;
        if (@abs(delta) > reach_ms) continue;
        if (best == null or @abs(delta) < @abs(best.?.delta_ms)) {
            best = .{ .id_num = i + 1, .cut = cut, .delta_ms = delta };
        }
    }
    return best;
}

fn judge(
    arena: Allocator,
    events: []const *sub_util.Event,
    index: usize,
    stretches: []const Stretch,
    peak_times: []const i64,
    cuts: []const video_cuts_mod.Cut,
    tolerance: i64,
    slack: i64,
) Allocator.Error!Verdict {
    const line = events[index];
    const chars = ass_tags.text.characterCount(arena, line.text) catch 0;
    const dur = line.end - line.start;
    const cps = if (dur > 0) @as(f64, @floatFromInt(chars)) / (@as(f64, @floatFromInt(dur)) / 1000.0) else 0;
    var audio_peaks: u32 = 0;
    for (peak_times) |pts| {
        if (pts >= line.start and pts <= line.end) audio_peaks += 1;
    }

    var inside_cuts: std.ArrayList(CutHint) = .empty;
    for (cuts, 0..) |cut, ci| {
        if (cut.pts > line.start + 400 and cut.pts < line.end - 400) {
            try inside_cuts.append(arena, .{ .id_num = ci + 1, .cut = cut, .delta_ms = cut.pts - line.end });
        }
    }

    var verdict: Verdict = .{
        .index = index,
        .start = line.start,
        .end = line.end,
        .cps = @round(cps * 10.0) / 10.0,
        .audio_peaks = audio_peaks,
        .cut_near_start = nearestCut(cuts, line.start, cut_start_reach_ms),
        .cut_near_end = nearestCut(cuts, line.end, cut_end_reach_ms),
        .cuts_inside = inside_cuts.items,
    };
    if (verdict.cut_near_start) |cs| {
        if (cs.delta_ms > 0 and cs.delta_ms <= 500) {
            verdict.issues.insert(.start_crosses_cut);
        } else if (cs.delta_ms <= -40 and cs.delta_ms >= -500) {
            verdict.issues.insert(.start_after_cut);
        }
    }
    if (verdict.cut_near_end) |ce| {
        if (ce.delta_ms < 0 and ce.delta_ms >= -500) {
            verdict.issues.insert(.end_bleeds_past_cut);
        } else if (ce.delta_ms >= 150 and ce.delta_ms <= 800) {
            verdict.issues.insert(.end_short_of_cut);
        }
    }
    var covered: i64 = 0;
    var first: ?Stretch = null;
    var last: ?Stretch = null;
    var vocals: std.ArrayList(Stretch) = .empty;
    for (stretches) |stretch| {
        if (stretch.kind == .vocal and stretch.end > line.start - vocal_reach_ms and stretch.start < line.end + vocal_reach_ms) {
            try vocals.append(arena, stretch);
        }
        if (stretch.kind != .speech or stretch.end <= line.start or stretch.start >= line.end) continue;
        covered += @min(stretch.end, line.end) - @max(stretch.start, line.start);
        if (first == null) first = stretch;
        last = stretch;
    }
    verdict.nearby_vocal = vocals.items;
    verdict.coverage = @as(f64, @floatFromInt(covered)) / @as(f64, @floatFromInt(dur));
    const opening = first orelse {
        verdict.issues.insert(.no_speech);
        return verdict;
    };
    const closing = last.?;
    verdict.speech_start = opening.start;
    verdict.speech_end = closing.end;

    // Catch long trailing bleeds where speech already ended before a visual
    // shot cut inside the line, even when `line.end` is >500 ms past the cut.
    if (!verdict.issues.contains(.end_bleeds_past_cut)) {
        for (cuts, 0..) |cut, ci| {
            if (cut.pts > line.start + 400 and cut.pts < line.end and closing.end <= cut.pts + 200) {
                verdict.cut_near_end = .{ .id_num = ci + 1, .cut = cut, .delta_ms = cut.pts - line.end };
                verdict.issues.insert(.end_bleeds_past_cut);
                break;
            }
        }
    }

    // Speech that starts before the line and runs through a previous line
    // belongs to both: its start says nothing about this line.
    for (events, 0..) |other, other_index| {
        if (other_index == index or other.is_comment) continue;
        if (opening.start < line.start and other.start < line.start and other.end > opening.start) verdict.start_shared = true;
        if (closing.end > line.end and other.end > line.end and other.start < closing.end) verdict.end_shared = true;
    }
    if (verdict.start_shared) {
        verdict.start_dips = opening.dipsNear(line.start, dip_reach_ms);
    } else {
        if (line.start - opening.start > tolerance) verdict.issues.insert(.start_late);
        if (opening.start - line.start > slack) verdict.issues.insert(.start_early);
    }
    if (verdict.end_shared) {
        verdict.end_dips = closing.dipsNear(line.end, dip_reach_ms);
    } else {
        if (closing.end - line.end > tolerance) verdict.issues.insert(.end_early);
        if (line.end - closing.end > slack) verdict.issues.insert(.end_late);
    }
    return verdict;
}

fn underAnyLine(events: []const *sub_util.Event, stretch: Stretch) bool {
    for (events) |event| {
        if (!event.is_comment and event.start < stretch.end and event.end > stretch.start) return true;
    }
    return false;
}

fn writeVerdict(ctx: *api.Context, js: *std.json.Stringify, verdict: Verdict) !void {
    try js.beginObject();
    try js.objectField("index");
    try js.write(verdict.index + 1);
    try js.objectField("start");
    try ctx.writeTime(js, verdict.start);
    try js.objectField("end");
    try ctx.writeTime(js, verdict.end);
    try js.objectField("cps");
    try js.write(verdict.cps);
    try js.objectField("audio_peaks");
    try js.write(verdict.audio_peaks);
    try js.objectField("speech_start");
    if (verdict.speech_start) |value| try ctx.writeTime(js, value) else try js.write(null);
    try js.objectField("speech_end");
    if (verdict.speech_end) |value| try ctx.writeTime(js, value) else try js.write(null);
    try js.objectField("coverage");
    try js.write(@round(verdict.coverage * 100) / 100);
    try js.objectField("start_shared");
    try js.write(verdict.start_shared);
    try js.objectField("end_shared");
    try js.write(verdict.end_shared);
    for ([_][]const u8{ "start_dips", "end_dips" }, [_][]const Dip{ verdict.start_dips, verdict.end_dips }) |name, dips| {
        try js.objectField(name);
        try js.beginArray();
        for (dips) |dip| try dip.write(ctx, js);
        try js.endArray();
    }
    if (verdict.nearby_vocal.len > 0) {
        try js.objectField("nearby_vocal");
        try js.beginArray();
        for (verdict.nearby_vocal) |v| try v.write(ctx, js);
        try js.endArray();
    }
    if (verdict.cut_near_start) |cs| {
        try js.objectField("cut_near_start");
        try writeCutHint(ctx, js, cs);
    }
    if (verdict.cut_near_end) |ce| {
        try js.objectField("cut_near_end");
        try writeCutHint(ctx, js, ce);
    }
    if (verdict.cuts_inside.len > 0) {
        try js.objectField("cuts_inside");
        try js.beginArray();
        for (verdict.cuts_inside) |ci| try writeCutHint(ctx, js, ci);
        try js.endArray();
    }
    try js.objectField("issues");
    try js.beginArray();
    var issues = verdict.issues.iterator();
    while (issues.next()) |issue| try js.write(@tagName(issue));
    try js.endArray();
    try js.endObject();
}

fn writeCutHint(ctx: *api.Context, js: *std.json.Stringify, hint: CutHint) !void {
    var id_buf: [16]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "C{d}", .{hint.id_num}) catch unreachable;
    try js.beginObject();
    try js.objectField("id");
    try js.write(id);
    try js.objectField("pts");
    try ctx.writeTime(js, hint.cut.pts);
    try js.objectField("two_frames_before");
    try ctx.writeTime(js, hint.cut.two_frames_before);
    try js.objectField("delta_ms");
    try js.write(hint.delta_ms);
    try js.endObject();
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &audio_levels, &audio_speech, &sub_check_timing };

test decibels {
    try std.testing.expectEqual(@as(f64, 0), decibels(1.0));
    try std.testing.expectEqual(@as(f64, -6), decibels(0.5));
    try std.testing.expectEqual(@as(f64, -100), decibels(0));
}
