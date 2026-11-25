//! `seek` command (port of `bubblesub/cmd/seek.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.playback.isReady();
}

fn run(ctx: *api.Context) anyerror!void {
    var pos: common.Pts = .{
        .api = ctx.api,
        .expr = ctx.str("pos") orelse "",
    };
    const pts = pos.get(ctx.arena, ctx.api.playback.currentPts(), true) catch |err| switch (err) {
        error.CommandError => return ctx.fail("{s}", .{pos.message}),
        error.CommandCanceled => return error.CommandCanceled,
        error.ResourceUnavailable => return error.ResourceUnavailable,
        error.OutOfMemory => return error.OutOfMemory,
    };

    ctx.api.playback.seek(pts, ctx.flag("precise"));

    // Python's `if self.args.pause is not None` is always true: `-P` is a
    // `store_true` declared first, so the shared `pause` default is `False`
    // and a plain `seek` unpauses as well.
    ctx.api.playback.setPaused(ctx.flag("pause"));
}

pub const seek: api.Command = .{
    .names = &.{"seek"},
    .category = .playback,
    .kind = .state,
    .help_text = "Changes the video playback position to desired place.",
    .args = &.{
        .{
            .dest = "pos",
            .value_type = .time,
            .flags = &.{ "-p", "--pos" },
            .required = true,
            .help = "where to seek",
        },
        .{
            .dest = "precise",
            .flags = &.{"--precise"},
            .action = .store_true,
            .help = "whether to use precise seeking at the expense of performance",
        },
        .{
            .dest = "pause",
            .flags = &.{ "-P", "--pause" },
            .action = .store_true,
            .help = "pause after seeking",
        },
        .{
            .dest = "pause",
            .flags = &.{ "-U", "--unpause" },
            .action = .store_false,
            .help = "unpause after seeking",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&seek};
