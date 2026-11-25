//! `save-audio-sample` command (port of
//! `bubblesub/cmd/save_audio_sample.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");
const common = @import("common/root.zig");

/// `"Waveform Audio File (*.wav)"`.
pub const wav_filter: api.FileFilter = .{
    .name = "Waveform Audio File",
    .patterns = &.{"*.wav"},
};

fn isEnabled(ctx: *api.Context) bool {
    if (!ctx.api.audio.hasCurrentStream()) return false;
    const stream = ctx.api.audio.currentStream() catch return false;
    return stream.isReady();
}

/// `self.api.audio.current_stream.path.name`: the file name of the stream.
fn streamName(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    return gpa.dupe(u8, std.fs.path.basename(path));
}

fn run(ctx: *api.Context) anyerror!void {
    const audio = &ctx.api.audio;
    const stream = audio.currentStream() catch return error.ResourceUnavailable;

    var start_pts = common.Pts.fromContext(ctx, "start") orelse
        return ctx.fail("missing argument: start", .{});
    const start = start_pts.get(ctx.arena, null, false) catch |err| switch (err) {
        error.CommandError => return ctx.fail("{s}", .{start_pts.message}),
        error.CommandCanceled => return error.CommandCanceled,
        error.ResourceUnavailable => return error.ResourceUnavailable,
        error.OutOfMemory => return error.OutOfMemory,
    };

    var end_pts = common.Pts.fromContext(ctx, "end") orelse
        return ctx.fail("missing argument: end", .{});
    const end = end_pts.get(ctx.arena, null, false) catch |err| switch (err) {
        error.CommandError => return ctx.fail("{s}", .{end_pts.message}),
        error.CommandCanceled => return error.CommandCanceled,
        error.ResourceUnavailable => return error.ResourceUnavailable,
        error.OutOfMemory => return error.OutOfMemory,
    };

    const name = try streamName(ctx.arena, stream.path);
    const start_str = try util.msToStrAlloc(ctx.arena, start);
    const end_str = try util.msToStrAlloc(ctx.arena, end);
    const default_name = try std.fmt.allocPrint(
        ctx.arena,
        "audio-{s}-{s}..{s}.wav",
        .{ name, start_str, end_str },
    );

    var path: common.FancyPath = .{
        .api = ctx.api,
        .value = ctx.str("path") orelse "",
    };
    const resolved = path.getSavePath(
        ctx.arena,
        wav_filter,
        null,
        default_name,
    ) catch |err| switch (err) {
        error.CommandCanceled => return error.CommandCanceled,
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return error.OutOfMemory,
    };

    stream.saveWav(resolved, start, end) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("cannot save the audio sample: {s}", .{@errorName(err)}),
    };
    ctx.api.log.info("saved audio sample to {s}", .{resolved});

    const js = try ctx.out();
    try js.objectField("path");
    try js.write(resolved);
    try js.objectField("start");
    try ctx.writeTime(js, start);
    try js.objectField("end");
    try ctx.writeTime(js, end);
}

pub const save_audio_sample: api.Command = .{
    .names = &.{"save-audio-sample"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Saves given subtitles to a WAV file.",
    .help_text_extra = "Prompts user to choose where to save the file to if the path wasn't " ++
        "specified in the command arguments.",
    .args = &.{
        .{
            .dest = "start",
            .value_type = .time,
            .flags = &.{ "-s", "--start" },
            .default = "a.s",
            .help = "start of the audio sample",
        },
        .{
            .dest = "end",
            .value_type = .time,
            .flags = &.{ "-e", "--end" },
            .default = "a.e",
            .help = "end of the audio sample",
        },
        .{
            .dest = "path",
            .value_type = .path,
            .flags = &.{ "-p", "--path" },
            .default = "",
            .help = "path to save the sample to",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&save_audio_sample};
