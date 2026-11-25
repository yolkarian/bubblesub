//! Read-only commands for scripts and agents: what the GUI shows at a
//! glance — the subtitle grid, the styles, the script info, the media and
//! the session state — as structured results (`ctx.out()`).
//!
//! Lines are numbered from 1, like the grid rows and every subtitle
//! selection; times follow the run's time format (milliseconds unless
//! `--time clock`).

const std = @import("std");

const api = @import("api");

const json = @import("common/json.zig");
const sub_util = @import("sub_util.zig");

/// `state`.
pub const state: api.Command = .{
    .names = &.{"state"},
    .category = .query,
    .kind = .query,
    .help_text = "Reports the session, the file, the selection, playback and media at a glance.",
    .examples = &.{
        .{ .cmdline = "state", .help = "check the revision and whether there are unsaved changes" },
    },
    .run = runState,
};

fn runState(ctx: *api.Context) anyerror!void {
    const a = ctx.api;
    const js = try ctx.out();
    try js.objectField("session");
    try js.write(.{ .name = a.session.name, .mode = a.session.mode.name(), .pid = a.session.pid });
    try js.objectField("file");
    try js.write(a.subs.path);
    try js.objectField("rev");
    try js.write(a.subs.revision);
    try js.objectField("dirty");
    try js.write(a.undo.needsSave());
    try js.objectField("events");
    try js.write(a.subs.events().len());
    try js.objectField("styles");
    try js.write(a.subs.styles().len());
    try js.objectField("selection");
    try json.writeIndexes(js, a.subs.selectedIndexes());
    try js.objectField("undo");
    try js.write(.{ .can_undo = a.undo.hasUndo(), .can_redo = a.undo.hasRedo() });

    try js.objectField("playback");
    try js.beginObject();
    try js.objectField("state");
    try js.write(a.playback.getState().name());
    try js.objectField("pts");
    try ctx.writeTime(js, a.playback.currentPts());
    try js.objectField("paused");
    try js.write(a.playback.isPaused());
    try js.objectField("speed");
    try js.write(a.playback.playbackSpeed());
    try js.objectField("volume");
    try js.write(a.playback.getVolume());
    try js.objectField("muted");
    try js.write(a.playback.isMuted());
    try js.endObject();

    try js.objectField("media");
    try js.beginObject();
    try js.objectField("video");
    try writeCurrentStream(js, a.video.currentStream());
    try js.objectField("audio");
    try writeCurrentStream(js, a.audio.currentStream());
    try js.endObject();
}

fn writeCurrentStream(js: *std.json.Stringify, current: anytype) !void {
    const stream = current catch return js.write(null);
    try js.write(.{ .path = stream.path, .state = streamState(stream) });
}

fn streamState(stream: anytype) []const u8 {
    if (stream.isReady()) return "ready";
    if (stream.hasFailed()) return "failed";
    return "loading";
}

/// `sub-list [-t all] [--limit 200] [--offset 0] [--fields …]`.
pub const sub_list: api.Command = .{
    .names = &.{"sub-list"},
    .category = .query,
    .kind = .query,
    .help_text = "Lists subtitles with their times, style and text.",
    .help_text_extra = "Long files are paged: the result has the total count and the next offset. " ++
        "Fields: " ++ json.event_field_names ++ ", or all.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = "all",
            .help = "subtitles to list",
        },
        .{
            .dest = "limit",
            .value_type = .int,
            .flags = &.{"--limit"},
            .default = "200",
            .help = "most subtitles in the answer (0: no limit)",
        },
        .{
            .dest = "offset",
            .value_type = .int,
            .flags = &.{"--offset"},
            .default = "0",
            .help = "number of matching subtitles to skip",
        },
        .{
            .dest = "fields",
            .flags = &.{"--fields"},
            .default = "",
            .help = "comma-separated fields to include (default: index, start, end, style, actor, comment, text)",
        },
    },
    .examples = &.{
        .{ .cmdline = "sub-list --limit 50", .help = "the first 50 lines" },
        .{ .cmdline = "sub-list -t selected --fields all", .help = "every field of the selected lines" },
        .{ .cmdline = "sub-list --fields index,start,end,cps", .help = "timing and reading speed of every line" },
    },
    .run = runList,
};

fn runList(ctx: *api.Context) anyerror!void {
    const fields_text = ctx.str("fields") orelse "";
    const fields = if (fields_text.len == 0) json.default_event_fields else json.parseEventFields(fields_text) catch
        return ctx.fail("unknown field in --fields; use: {s}, all", .{json.event_field_names});
    const limit = try nonNegative(ctx, "limit", "--limit") orelse 200;
    const offset = try nonNegative(ctx, "offset", "--offset") orelse 0;

    const indexes = try sub_util.getIndexes(ctx, "target");
    const start = @min(offset, indexes.len);
    const end = if (limit == 0) indexes.len else @min(indexes.len, start + limit);

    const js = try ctx.out();
    try js.objectField("total");
    try js.write(indexes.len);
    try js.objectField("offset");
    try js.write(start);
    try js.objectField("count");
    try js.write(end - start);
    try js.objectField("next_offset");
    try js.write(if (end < indexes.len) @as(?usize, end) else null);
    try js.objectField("events");
    try js.beginArray();
    const events = ctx.api.subs.events();
    for (indexes[start..end]) |index| {
        try json.writeEvent(ctx.arena, js, ctx.time_format, events.get(index), index, fields);
    }
    try js.endArray();
}

fn nonNegative(ctx: *api.Context, dest: []const u8, flag: []const u8) anyerror!?usize {
    const value = try sub_util.intArg(ctx, dest, flag) orelse return null;
    if (value < 0) return ctx.fail("argument {s}: must not be negative", .{flag});
    return @intCast(value);
}

/// `style-list`.
pub const style_list: api.Command = .{
    .names = &.{"style-list"},
    .category = .query,
    .kind = .query,
    .help_text = "Lists the styles with all their properties.",
    .run = runStyleList,
};

fn runStyleList(ctx: *api.Context) anyerror!void {
    const js = try ctx.out();
    try js.objectField("styles");
    try js.beginArray();
    for (ctx.api.subs.styles().slice()) |style| try json.writeStyle(js, style);
    try js.endArray();
}

/// `info-list`.
pub const info_list: api.Command = .{
    .names = &.{"info-list"},
    .category = .query,
    .kind = .query,
    .help_text = "Lists the script info entries (resolution, title, and so on).",
    .run = runInfoList,
};

fn runInfoList(ctx: *api.Context) anyerror!void {
    const js = try ctx.out();
    try js.objectField("info");
    try js.beginObject();
    for (ctx.api.subs.scriptInfo().items()) |entry| {
        try js.objectField(entry.key);
        try js.write(entry.value);
    }
    try js.endObject();
}

/// `media-info`.
pub const media_info: api.Command = .{
    .names = &.{"media-info"},
    .category = .query,
    .kind = .query,
    .help_text = "Lists the loaded video and audio streams with their properties.",
    .help_text_extra = "Streams load in the background: a stream is listed as loading until it is ready. " ++
        "The index of a stream is the one switch-video and switch-audio take (counted from 0).",
    .run = runMediaInfo,
};

fn runMediaInfo(ctx: *api.Context) anyerror!void {
    const a = ctx.api;
    const js = try ctx.out();

    try js.objectField("video");
    try js.beginArray();
    const current_video: ?*api.VideoStream = a.video.currentStream() catch null;
    for (a.video.streams(), 0..) |stream, i| {
        try js.beginObject();
        try writeStreamHeader(js, i, stream.path, stream == current_video, streamState(stream));
        if (stream.isReady()) {
            if (stream.width()) |w| {
                try js.objectField("width");
                try js.write(w);
            } else |_| {}
            if (stream.height()) |h| {
                try js.objectField("height");
                try js.write(h);
            } else |_| {}
            if (stream.frameRate()) |rate| {
                try js.objectField("fps");
                try js.write(@round(rate.toFloat() * 1000.0) / 1000.0);
            } else |_| {}
            if (stream.timecodes()) |frames| {
                try js.objectField("frames");
                try js.write(frames.len);
            } else |_| {}
            if (stream.keyframes()) |keyframes| {
                try js.objectField("keyframes");
                try js.write(keyframes.len);
            } else |_| {}
            if (stream.minPts()) |pts| {
                try js.objectField("start");
                try ctx.writeTime(js, pts);
            } else |_| {}
            if (stream.maxPts()) |pts| {
                try js.objectField("end");
                try ctx.writeTime(js, pts);
            } else |_| {}
        } else if (stream.hasFailed()) {
            try js.objectField("message");
            try js.write(stream.lastMessage());
        }
        try js.endObject();
    }
    try js.endArray();

    try js.objectField("audio");
    try js.beginArray();
    const current_audio: ?*api.AudioStream = a.audio.currentStream() catch null;
    for (a.audio.streams(), 0..) |stream, i| {
        try js.beginObject();
        try writeStreamHeader(js, i, stream.path, stream == current_audio, streamState(stream));
        try js.objectField("delay");
        try js.write(stream.delay());
        if (stream.isReady()) {
            if (stream.sampleRate()) |rate| {
                try js.objectField("sample_rate");
                try js.write(rate);
            } else |_| {}
            if (stream.channelCount()) |channels| {
                try js.objectField("channels");
                try js.write(channels);
            } else |_| {}
            if (stream.minTime()) |pts| {
                try js.objectField("start");
                try ctx.writeTime(js, pts);
            } else |_| {}
            if (stream.maxTime()) |pts| {
                try js.objectField("end");
                try ctx.writeTime(js, pts);
            } else |_| {}
        } else if (stream.hasFailed()) {
            try js.objectField("message");
            try js.write(stream.lastMessage());
        }
        try js.endObject();
    }
    try js.endArray();
}

fn writeStreamHeader(js: *std.json.Stringify, index: usize, path: []const u8, current: bool, stream_state: []const u8) !void {
    try js.objectField("index");
    try js.write(index);
    try js.objectField("path");
    try js.write(path);
    try js.objectField("current");
    try js.write(current);
    try js.objectField("state");
    try js.write(stream_state);
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &state, &sub_list, &style_list, &info_list, &media_info };

test {
    std.testing.refAllDecls(@This());
}
