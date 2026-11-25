//! `set-volume` command (port of `bubblesub/cmd/set_volume.py`).

const std = @import("std");
const api = @import("api");
const misc_util = @import("misc_util.zig");

fn run(ctx: *api.Context) anyerror!void {
    const value = try misc_util.evalFormatted(ctx, "expression", ctx.api.playback.getVolume());
    ctx.api.playback.setVolume(value);
}

pub const set_volume: api.Command = .{
    .names = &.{"set-volume"},
    .category = .playback,
    .kind = .state,
    .help_text = "Adjusts the video volume.",
    .args = &.{.{
        .dest = "expression",
        .value_type = .expr,
        .help = "expression to calculate new volume",
    }},
    .run = run,
};

pub const commands = [_]*const api.Command{&set_volume};
