//! `set-playback-speed` command (port of
//! `bubblesub/cmd/set_playback_speed.py`).

const std = @import("std");
const api = @import("api");
const misc_util = @import("misc_util.zig");

fn run(ctx: *api.Context) anyerror!void {
    const value = try misc_util.evalFormatted(ctx, "expression", ctx.api.playback.playbackSpeed());
    ctx.api.playback.setPlaybackSpeed(value);
}

pub const set_playback_speed: api.Command = .{
    .names = &.{"set-playback-speed"},
    .category = .playback,
    .kind = .state,
    .help_text = "Adjusts the video playback speed.",
    .args = &.{.{
        .dest = "expression",
        .value_type = .expr,
        .help = "expression to calculate new playback speed",
    }},
    .run = run,
};

pub const commands = [_]*const api.Command{&set_playback_speed};
