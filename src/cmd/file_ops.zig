//! File, stream and audio-delay commands (port of
//! `bubblesub/cmd/file_ops.py`).
//!
//! Dialogs are delegated to `api.gui` (`openFile`/`saveFile` and the
//! confirmation prompt); everything else — loading, saving, stream cycling and
//! listing — is plain API work, so the whole file is testable without a GUI.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");
const common = @import("common/root.zig");

// ---------------------------------------------------------------------------
// new
// ---------------------------------------------------------------------------

fn newRun(ctx: *api.Context) anyerror!void {
    if (try ctx.api.gui.confirmUnsavedChanges()) try ctx.api.subs.unload();
}

pub const new: api.Command = .{
    .names = &.{"new"},
    .category = .file,
    .kind = .edit,
    .help_text = "Opens a new file.",
    .help_text_extra = "Prompts user to save the current file if there are unsaved changes.",
    .run = newRun,
};

// ---------------------------------------------------------------------------
// open
// ---------------------------------------------------------------------------

/// Resolves a [`common.FancyPath`] load path with the Python error mapping.
fn loadPath(
    ctx: *api.Context,
    dest: []const u8,
    file_filter: ?api.FileFilter,
) anyerror![]u8 {
    var path: common.FancyPath = .{
        .api = ctx.api,
        .value = ctx.str(dest) orelse "",
    };
    return path.getLoadPath(ctx.arena, file_filter) catch |err| switch (err) {
        error.CommandUnavailable => ctx.fail("{s}", .{path.message}),
        error.CommandCanceled => error.CommandCanceled,
        error.GuiUnavailable => error.CommandUnavailable,
        else => error.OutOfMemory,
    };
}

fn openRun(ctx: *api.Context) anyerror!void {
    if (!try ctx.api.gui.confirmUnsavedChanges()) return;

    const path = try loadPath(ctx, "path", .SUBS_FILE_FILTER);

    ctx.api.subs.loadAss(path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(
            "cannot load subtitles from {s}: {s}",
            .{ path, subsDiagnostic(ctx) },
        ),
    };
    ctx.api.log.info("opened {s}", .{path});
}

/// The message of the last failed subtitles load (Python's
/// `CorruptAssError` text).
fn subsDiagnostic(ctx: *api.Context) []const u8 {
    return ctx.api.subs.diagnostic.message;
}

pub const open: api.Command = .{
    .names = &.{"open"},
    .category = .file,
    .kind = .edit,
    .help_text = "Opens an existing subtitles file.",
    .help_text_extra = "Prompts user to save the current file if there are unsaved changes. " ++
        "Prompts user to choose where to load the file from if the path " ++
        "wasn't specified in the command arguments.",
    .args = &.{.{
        .dest = "path",
        .value_type = .path,
        .flags = &.{ "-p", "--path" },
        .default = "",
        .help = "path to load the subtitles from",
    }},
    .run = openRun,
};

// ---------------------------------------------------------------------------
// reopen / reload
// ---------------------------------------------------------------------------

fn reopenEnabled(ctx: *api.Context) bool {
    return ctx.api.subs.path != null;
}

fn reopenRun(ctx: *api.Context) anyerror!void {
    if (!try ctx.api.gui.confirmUnsavedChanges()) return;

    // `load_ass` replaces `subs.path`, freeing the slice we are reading.
    const path = try ctx.arena.dupe(u8, ctx.api.subs.path orelse
        return error.CommandUnavailable);
    try ctx.api.subs.loadAss(path);
    ctx.api.log.info("reloaded {s}", .{path});
}

pub const reopen: api.Command = .{
    .names = &.{ "reopen", "reload" },
    .category = .file,
    .kind = .edit,
    .help_text = "Reloads the currently loaded subtitles file from disk.",
    .help_text_extra = "Prompts user to save the current file if there are unsaved changes. " ++
        "Resets undo stack.",
    .args = &.{.{
        .dest = "path",
        .value_type = .path,
        .flags = &.{ "-p", "--path" },
        .default = "",
        .help = "path to load the subtitles from",
    }},
    .isEnabled = reopenEnabled,
    .run = reopenRun,
};

// ---------------------------------------------------------------------------
// save / save-as
// ---------------------------------------------------------------------------

fn saveRun(ctx: *api.Context) anyerror!void {
    // `save_ass` replaces `subs.path`, freeing the slice we are reading, so
    // the path is kept in the run arena.
    var path: ?[]const u8 = if (ctx.api.subs.path) |existing|
        try ctx.arena.dupe(u8, existing)
    else
        null;

    if (path == null) {
        if (ctx.api.gui.impl == null) return error.CommandCanceled;
        const dir = try ctx.api.gui.getDialogDir(ctx.arena);
        path = ctx.api.gui.saveFile(
            ctx.arena,
            "Save File",
            .SUBS_FILE_FILTER,
            dir,
            null,
        ) orelse return error.CommandCanceled;
    }

    try ctx.api.subs.saveAss(path.?, true);
    ctx.api.log.info("saved subtitles to {s}", .{path.?});
}

pub const save: api.Command = .{
    .names = &.{"save"},
    .category = .file,
    .kind = .state,
    .help_text = "Saves the current subtitles to an ASS file.",
    .help_text_extra = "If the currently loaded subtitles weren't ever saved, prompts user " ++
        "to choose where to save the file to.",
    .run = saveRun,
};

fn saveAsRun(ctx: *api.Context) anyerror!void {
    const dir = try ctx.api.gui.getDialogDir(ctx.arena);
    const default_name: ?[]const u8 = if (ctx.api.subs.path) |path|
        std.fs.path.basename(path)
    else
        null;

    var path: common.FancyPath = .{
        .api = ctx.api,
        .value = ctx.str("path") orelse "",
    };
    const resolved = path.getSavePath(
        ctx.arena,
        .SUBS_FILE_FILTER,
        dir,
        default_name,
    ) catch |err| switch (err) {
        error.CommandCanceled => return error.CommandCanceled,
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return error.OutOfMemory,
    };

    try ctx.api.subs.saveAss(resolved, true);
    ctx.api.log.info("saved subtitles to {s}", .{resolved});
}

pub const save_as: api.Command = .{
    .names = &.{"save-as"},
    .category = .file,
    .kind = .state,
    .help_text = "Saves the current subtitles to an ASS file.",
    .help_text_extra = "Prompts user to choose where to save the file to if the path wasn't " ++
        "specified in the command arguments.",
    .args = &.{.{
        .dest = "path",
        .value_type = .path,
        .flags = &.{ "-p", "--path" },
        .default = "",
        .help = "optional path to save the subtitles to",
    }},
    .run = saveAsRun,
};

// ---------------------------------------------------------------------------
// load-video
// ---------------------------------------------------------------------------

fn loadVideoRun(ctx: *api.Context) anyerror!void {
    const path = try loadPath(ctx, "path", .VIDEO_FILE_FILTER);

    // `show_prompt("Do you want to use this video file as the audio source?")`
    // happens before anything loads, so the user is not distracted by a video
    // loading in the background. `--audio` / `--no-audio` answer it upfront.
    const with_audio = if (ctx.str("audio")) |answer|
        std.mem.eql(u8, answer, "yes")
    else
        promptYesNo(ctx, "Do you want to use this video file as the audio source?");

    _ = ctx.api.video.loadStream(path, true) catch |err|
        return ctx.fail("cannot load video file {s}: {s}", .{ path, @errorName(err) });
    try ctx.api.subs.rememberVideoPathIfNeeded(path);
    if (with_audio) {
        _ = ctx.api.audio.loadStream(path, true) catch |err|
            return ctx.fail("cannot load audio file {s}: {s}", .{ path, @errorName(err) });
        try ctx.api.subs.rememberAudioPathIfNeeded(path);
    }
}

/// `show_prompt(msg, parent)`: a question box answered with "Yes" or "No".
/// Without a GUI the answer is "No", like `async_dialog_exec` returning `-1`.
fn promptYesNo(ctx: *api.Context, msg: []const u8) bool {
    if (ctx.api.gui.impl == null) return false;
    const answer = ctx.api.gui.messageBox(
        "Question",
        msg,
        &.{ .yes, .no },
        .no,
    ) orelse return false;
    return answer == .yes;
}

pub const load_video: api.Command = .{
    .names = &.{"load-video"},
    .category = .media,
    .kind = .state,
    .help_text = "Loads a video file for video playback.",
    .help_text_extra = "Prompts user to choose where to load the file from if the path " ++
        "wasn't specified in the command arguments, and whether to use it as the audio " ++
        "source unless --audio or --no-audio is given.",
    .args = &.{
        .{
            .dest = "path",
            .value_type = .path,
            .flags = &.{ "-p", "--path" },
            .default = "",
            .help = "path to load the video from",
        },
        .{
            .dest = "audio",
            .flags = &.{"--audio"},
            .action = .store_const,
            .const_value = "yes",
            .group = 0,
            .help = "also use the video file as the audio source",
        },
        .{
            .dest = "audio",
            .flags = &.{"--no-audio"},
            .action = .store_const,
            .const_value = "no",
            .group = 0,
            .help = "do not use the video file as the audio source",
        },
    },
    .groups = &.{.{}},
    .examples = &.{
        .{ .cmdline = "load-video -p ep01.mkv --audio", .help = "video and audio from one file" },
    },
    .run = loadVideoRun,
};

// ---------------------------------------------------------------------------
// video streams: cycle / switch / list
// ---------------------------------------------------------------------------

fn cycleVideoRun(ctx: *api.Context) anyerror!void {
    ctx.api.video.cycleStreams();
}

pub const cycle_video: api.Command = .{
    .names = &.{"cycle-video"},
    .category = .media,
    .kind = .state,
    .help_text = "Switches to the next loaded video stream.",
    .run = cycleVideoRun,
};

/// `self.args.index` for `switch-video` / `switch-audio`.
fn streamIndex(ctx: *api.Context) anyerror!usize {
    const text = ctx.str("index") orelse "";
    const value = std.fmt.parseInt(i64, text, 10) catch
        return ctx.fail("argument index: invalid int value: '{s}'", .{text});
    if (value < 0) return ctx.fail("index out of range", .{});
    return @intCast(value);
}

fn switchVideoRun(ctx: *api.Context) anyerror!void {
    const index = @as(usize, @intCast(try streamIndex(ctx)));
    const streams = ctx.api.video.streams();
    if (index >= streams.len) return ctx.fail("index out of range", .{});
    try ctx.api.video.switchStream(streams[index].uid);
}

pub const switch_video: api.Command = .{
    .names = &.{"switch-video"},
    .category = .media,
    .kind = .state,
    .help_text = "Switches to the chosen loaded video stream.",
    .args = &.{.{
        .dest = "index",
        .value_type = .int,
        .help = "index of the stream to switch to",
    }},
    .run = switchVideoRun,
};

fn listVideoRun(ctx: *api.Context) anyerror!void {
    const log = &ctx.api.log;
    const stream_list = ctx.api.video.streams();
    if (stream_list.len == 0) {
        log.warn("no loaded video streams", .{});
        return;
    }

    const current: ?*api.VideoStream = if (ctx.api.video.hasCurrentStream())
        ctx.api.video.currentStream() catch null
    else
        null;

    const js = try ctx.out();
    try js.objectField("streams");
    try js.beginArray();
    for (stream_list, 0..) |stream, index| {
        const marker: []const u8 = if (stream == current) "X" else " ";
        log.info("{s} {d}. {d} {s} ", .{ marker, index, stream.uid, stream.path });
        try js.write(.{ .index = index, .uid = stream.uid, .path = stream.path, .current = stream == current });
    }
    try js.endArray();
}

pub const list_video: api.Command = .{
    .names = &.{"list-video"},
    .category = .media,
    .kind = .query,
    .help_text = "Lists loaded video streams in the console.",
    .run = listVideoRun,
};

// ---------------------------------------------------------------------------
// load-audio
// ---------------------------------------------------------------------------

fn loadAudioRun(ctx: *api.Context) anyerror!void {
    const path = try loadPath(ctx, "path", .AUDIO_FILE_FILTER);

    _ = ctx.api.audio.loadStream(path, true) catch |err|
        return ctx.fail("cannot load audio file {s}: {s}", .{ path, @errorName(err) });
    try ctx.api.subs.rememberAudioPathIfNeeded(path);
}

pub const load_audio: api.Command = .{
    .names = &.{"load-audio"},
    .category = .media,
    .kind = .state,
    .help_text = "Loads an audio file for audio playback.",
    .help_text_extra = "Prompts user to choose where to load the file from if the path " ++
        "wasn't specified in the command arguments.",
    .args = &.{.{
        .dest = "path",
        .value_type = .path,
        .flags = &.{ "-p", "--path" },
        .default = "",
        .help = "path to load the audio from",
    }},
    .run = loadAudioRun,
};

// ---------------------------------------------------------------------------
// audio streams: cycle / switch / list
// ---------------------------------------------------------------------------

fn cycleAudioRun(ctx: *api.Context) anyerror!void {
    ctx.api.audio.cycleStreams();
}

pub const cycle_audio: api.Command = .{
    .names = &.{"cycle-audio"},
    .category = .media,
    .kind = .state,
    .help_text = "Switches to the next loaded audio stream.",
    .run = cycleAudioRun,
};

fn switchAudioRun(ctx: *api.Context) anyerror!void {
    const index = @as(usize, @intCast(try streamIndex(ctx)));
    const streams = ctx.api.audio.streams();
    if (index >= streams.len) return ctx.fail("index out of range", .{});
    try ctx.api.audio.switchStream(streams[index].uid);
}

pub const switch_audio: api.Command = .{
    .names = &.{"switch-audio"},
    .category = .media,
    .kind = .state,
    .help_text = "Switches to the chosen loaded audio stream.",
    .args = &.{.{
        .dest = "index",
        .value_type = .int,
        .help = "index of the stream to switch to",
    }},
    .run = switchAudioRun,
};

fn listAudioRun(ctx: *api.Context) anyerror!void {
    const log = &ctx.api.log;
    const stream_list = ctx.api.audio.streams();
    if (stream_list.len == 0) {
        log.warn("no loaded audio streams", .{});
        return;
    }

    const current: ?*api.AudioStream = if (ctx.api.audio.hasCurrentStream())
        ctx.api.audio.currentStream() catch null
    else
        null;

    const js = try ctx.out();
    try js.objectField("streams");
    try js.beginArray();
    for (stream_list, 0..) |stream, index| {
        const marker: []const u8 = if (stream == current) "X" else " ";
        log.info("{s} {d}. {d} {s} (delay: {d} ms)", .{
            marker,
            index,
            stream.uid,
            stream.path,
            stream.delay(),
        });
        try js.write(.{ .index = index, .uid = stream.uid, .path = stream.path, .current = stream == current, .delay = stream.delay() });
    }
    try js.endArray();
}

pub const list_audio: api.Command = .{
    .names = &.{"list-audio"},
    .category = .media,
    .kind = .query,
    .help_text = "Lists loaded audio streams in the console.",
    .run = listAudioRun,
};

// ---------------------------------------------------------------------------
// unload-video / unload-audio / set-audio-delay
// ---------------------------------------------------------------------------

fn unloadVideoRun(ctx: *api.Context) anyerror!void {
    ctx.api.video.unloadCurrentStream();
}

pub const unload_video: api.Command = .{
    .names = &.{"unload-video"},
    .category = .media,
    .kind = .state,
    .help_text = "Unloads currently loaded video file.",
    .run = unloadVideoRun,
};

fn unloadAudioRun(ctx: *api.Context) anyerror!void {
    ctx.api.audio.unloadCurrentStream();
}

pub const unload_audio: api.Command = .{
    .names = &.{"unload-audio"},
    .category = .media,
    .kind = .state,
    .help_text = "Unloads currently loaded audio file.",
    .run = unloadAudioRun,
};

fn setAudioDelayEnabled(ctx: *api.Context) bool {
    return ctx.api.audio.hasCurrentStream();
}

fn setAudioDelayRun(ctx: *api.Context) anyerror!void {
    const text = ctx.str("delay") orelse "";
    const delay = std.fmt.parseInt(i64, text, 10) catch
        return ctx.fail("argument delay: invalid int value: '{s}'", .{text});
    const stream = ctx.api.audio.currentStream() catch return error.ResourceUnavailable;
    stream.setDelay(delay);
}

pub const set_audio_delay: api.Command = .{
    .names = &.{"set-audio-delay"},
    .category = .media,
    .kind = .state,
    .help_text = "Sets a delay to the currently loaded audio stream.",
    .help_text_extra = "Positive delay values will cause the audio to play later, " ++
        "while negative ones will cause it to play earlier.",
    .args = &.{.{
        .dest = "delay",
        .value_type = .int,
        .help = "amount to dealy the stream",
    }},
    .isEnabled = setAudioDelayEnabled,
    .run = setAudioDelayRun,
};

pub const commands = [_]*const api.Command{
    &new,
    &open,
    &reopen,
    &save,
    &save_as,
    &load_video,
    &cycle_video,
    &switch_video,
    &list_video,
    &load_audio,
    &cycle_audio,
    &switch_audio,
    &list_audio,
    &unload_video,
    &unload_audio,
    &set_audio_delay,
};

test {
    std.testing.refAllDecls(@This());
}
