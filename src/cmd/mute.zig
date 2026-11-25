//! `mute` command (port of `bubblesub/cmd/mute.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

fn run(ctx: *api.Context) anyerror!void {
    const operation = common.BooleanOperation.init(ctx.str("operation") orelse "");
    const muted = operation.apply(ctx.api.playback.isMuted()) catch
        return ctx.fail("unknown operation: \"{s}\"", .{operation.operation});
    ctx.api.playback.setMuted(muted);
}

pub const mute: api.Command = .{
    .names = &.{"mute"},
    .category = .playback,
    .kind = .state,
    .help_text = "Mutes or unmutes the video audio.",
    .args = &.{
        .{
            .dest = "operation",
            .choices = &common.BooleanOperation.ALL,
            .help = "whether to mute the audio",
        },
    },
    .run = run,
};

pub const commands = [_]*const api.Command{&mute};
