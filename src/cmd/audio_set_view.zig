//! `audio-set-view` command (port of `bubblesub/cmd/audio_set_view.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

/// Evaluates an optional `Pts` argument with the Python error mapping.
fn ptsArg(
    ctx: *api.Context,
    dest: []const u8,
    origin: i64,
    align_to_near_frame: bool,
) anyerror!?i64 {
    var pts = common.Pts.fromContext(ctx, dest) orelse return null;
    return pts.get(ctx.arena, origin, align_to_near_frame) catch |err| switch (err) {
        error.CommandError => ctx.fail("{s}", .{pts.message}),
        error.CommandCanceled => error.CommandCanceled,
        error.ResourceUnavailable => error.ResourceUnavailable,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn run(ctx: *api.Context) anyerror!void {
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    const view = &ctx.api.audio_view;

    var start = view.view_start;
    var end = view.view_end;

    const near_frame = !ctx.flag("no_align");
    if (try ptsArg(ctx, "start", start, near_frame)) |value| start = value;
    if (try ptsArg(ctx, "end", end, near_frame)) |value| end = value;

    // `self.api.audio.view(start, end)` in Python, which calls the API object
    // (a `TypeError` there); the intended operation is setting the viewport.
    view.view(start, end);
}

pub const audio_set_view: api.Command = .{
    .names = &.{ "audio-set-view", "spectrogram-set-view" },
    .category = .audio_view,
    .kind = .state,
    .help_text = "Sets the spectrogram viewport.",
    .args = &.{
        .{
            .dest = "start",
            .value_type = .time,
            .flags = &.{ "-s", "--start" },
            .help = "new start of the viewport",
        },
        .{
            .dest = "end",
            .value_type = .time,
            .flags = &.{ "-e", "--end" },
            .help = "new end of the viewport",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign viewport to video frames",
        },
    },
    .run = run,
};

pub const commands = [_]*const api.Command{&audio_set_view};
