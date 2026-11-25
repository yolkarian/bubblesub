//! `pause` command (port of `bubblesub/cmd/pause.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.playback.isReady();
}

fn run(ctx: *api.Context) anyerror!void {
    const operation = common.BooleanOperation.init(ctx.str("operation") orelse "");
    const paused = operation.apply(ctx.api.playback.isPaused()) catch
        return ctx.fail("unknown operation: \"{s}\"", .{operation.operation});
    ctx.api.playback.setPaused(paused);
}

pub const pause: api.Command = .{
    .names = &.{"pause"},
    .category = .playback,
    .kind = .state,
    .help_text = "Pauses or unpauses the video playback.",
    .args = &.{
        .{
            .dest = "operation",
            .choices = &common.BooleanOperation.ALL,
            .help = "whether to pause the video",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&pause};
