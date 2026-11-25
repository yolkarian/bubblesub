//! `play-region` command (port of `bubblesub/cmd/play_region.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.playback.isReady();
}

fn evalPts(ctx: *api.Context, dest: []const u8) anyerror!?i64 {
    var pts = common.Pts.fromContext(ctx, dest) orelse return null;
    return pts.get(ctx.arena, null, false) catch |err| switch (err) {
        error.CommandError => ctx.fail("{s}", .{pts.message}),
        error.CommandCanceled => error.CommandCanceled,
        error.ResourceUnavailable => error.ResourceUnavailable,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn run(ctx: *api.Context) anyerror!void {
    const start = (try evalPts(ctx, "start")) orelse
        return ctx.fail("missing argument: start", .{});
    const end = try evalPts(ctx, "end");
    ctx.api.playback.play(start, end);
}

pub const play_region: api.Command = .{
    .names = &.{"play-region"},
    .category = .playback,
    .kind = .state,
    .help_text = "Seeks to region start and plays audio/video until region end.",
    .args = &.{
        .{
            .dest = "start",
            .value_type = .time,
            .flags = &.{ "-s", "--start" },
            .default = "cf",
            .help = "start of region to play",
        },
        .{
            .dest = "end",
            .value_type = .time,
            .flags = &.{ "-e", "--end" },
            .help = "end of region to play",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&play_region};
