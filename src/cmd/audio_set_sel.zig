//! `audio-set-sel` command (port of `bubblesub/cmd/audio_set_sel.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.gui.isWidgetVisible(.spectrogram);
}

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

    var start = view.selection_start;
    var end = view.selection_end;

    const near_frame = !ctx.flag("no_align");
    if (try ptsArg(ctx, "start", start, near_frame)) |value| start = value;
    if (try ptsArg(ctx, "end", end, near_frame)) |value| end = value;

    view.select(start, end);
}

pub const audio_set_sel: api.Command = .{
    .names = &.{
        "audio-set-sel",
        "audio-set-selection",
        "spectrogram-set-sel",
        "spectrogram-set-selection",
    },
    .category = .audio_view,
    .kind = .state,
    .help_text = "Sets the spectrogram selection.",
    .args = &.{
        .{
            .dest = "start",
            .value_type = .time,
            .flags = &.{ "-s", "--start" },
            .help = "new start of the selection",
        },
        .{
            .dest = "end",
            .value_type = .time,
            .flags = &.{ "-e", "--end" },
            .help = "new end of the selection",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign selection to video frames",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&audio_set_sel};
