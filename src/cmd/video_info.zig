//! Frame timing of the current video for scripts: the frame and keyframe
//! times that the GUI shows as ticks and uses to snap lines (`video-frames`,
//! `video-keyframes`).

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

const range_args = [_]api.ArgSpec{
    .{ .dest = "from", .value_type = .time, .flags = &.{"--from"}, .help = "start of the range (default: the start of the video)" },
    .{ .dest = "to", .value_type = .time, .flags = &.{"--to"}, .help = "end of the range, included (default: the end of the video)" },
};

fn readyVideo(ctx: *api.Context) anyerror!*api.VideoStream {
    const stream = ctx.api.video.currentStream() catch
        return ctx.unavailable("no video is loaded (load-video -p FILE)", .{});
    if (stream.hasFailed()) return ctx.unavailable("the video failed to load: {s}", .{stream.lastMessage()});
    if (!stream.isReady()) return ctx.unavailable("the video is still loading (bubblesub-cli wait media-ready)", .{});
    return stream;
}

const Range = struct { from: i64, to: i64, limit: usize };

fn readRange(ctx: *api.Context, default_limit: i64) anyerror!Range {
    const from = try sub_util.ptsValue(ctx, "from", null, false) orelse std.math.minInt(i64);
    const to = try sub_util.ptsValue(ctx, "to", null, false) orelse std.math.maxInt(i64);
    const limit = try sub_util.intArg(ctx, "limit", "--limit") orelse default_limit;
    if (limit < 0) return ctx.fail("argument --limit: must not be negative", .{});
    return .{ .from = from, .to = to, .limit = if (limit == 0) std.math.maxInt(usize) else @intCast(limit) };
}

/// `video-keyframes [--from T] [--to T] [--limit 1000]`.
pub const video_keyframes: api.Command = .{
    .names = &.{"video-keyframes"},
    .category = .media,
    .kind = .query,
    .help_text = "Lists the keyframes of the current video.",
    .help_text_extra = "Scene changes usually fall on keyframes, so lines often start or end there.",
    .args = &(range_args ++ [_]api.ArgSpec{
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "1000", .help = "most keyframes in the answer (0: no limit)" },
    }),
    .run = runKeyframes,
};

fn runKeyframes(ctx: *api.Context) anyerror!void {
    const stream = try readyVideo(ctx);
    const range = try readRange(ctx, 1000);
    const timecodes = try stream.timecodes();
    const keyframes = try stream.keyframes();

    const js = try ctx.out();
    try js.objectField("keyframes");
    try js.beginArray();
    var total: usize = 0;
    for (keyframes) |frame| {
        if (frame >= timecodes.len) continue;
        const pts = timecodes[frame];
        if (pts < range.from or pts > range.to) continue;
        total += 1;
        if (total > range.limit) continue;
        try js.beginObject();
        try js.objectField("frame");
        try js.write(frame);
        try js.objectField("pts");
        try ctx.writeTime(js, pts);
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("count");
    try js.write(total);
    try js.objectField("truncated");
    try js.write(total > range.limit);
}

/// `video-frames [--from T] [--to T] [--limit 500]`.
pub const video_frames: api.Command = .{
    .names = &.{"video-frames"},
    .category = .media,
    .kind = .query,
    .help_text = "Lists the frames of the current video with their times.",
    .help_text_extra = "Frame numbers count from 0, like the frame expressions (12f) of the time arguments.",
    .args = &(range_args ++ [_]api.ArgSpec{
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "500", .help = "most frames in the answer (0: no limit)" },
    }),
    .examples = &.{
        .{ .cmdline = "video-frames --from 61000 --to 62000", .help = "the frames of one second" },
    },
    .run = runFrames,
};

fn runFrames(ctx: *api.Context) anyerror!void {
    const stream = try readyVideo(ctx);
    const range = try readRange(ctx, 500);
    const timecodes = try stream.timecodes();
    const keyframes = try stream.keyframes();

    const js = try ctx.out();
    if (stream.frameRate()) |rate| {
        try js.objectField("fps");
        try js.write(@round(rate.toFloat() * 1000.0) / 1000.0);
    } else |_| {}
    try js.objectField("frames");
    try js.beginArray();
    var total: usize = 0;
    var next_keyframe: usize = 0;
    for (timecodes, 0..) |pts, frame| {
        while (next_keyframe < keyframes.len and keyframes[next_keyframe] < frame) next_keyframe += 1;
        if (pts < range.from or pts > range.to) continue;
        total += 1;
        if (total > range.limit) continue;
        try js.beginObject();
        try js.objectField("frame");
        try js.write(frame);
        try js.objectField("pts");
        try ctx.writeTime(js, pts);
        try js.objectField("keyframe");
        try js.write(next_keyframe < keyframes.len and keyframes[next_keyframe] == frame);
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("count");
    try js.write(total);
    try js.objectField("truncated");
    try js.write(total > range.limit);
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &video_keyframes, &video_frames };

test {
    std.testing.refAllDecls(@This());
}
