//! `video-pan` command (port of `bubblesub/cmd/video_pan.py`).

const std = @import("std");
const api = @import("api");
const misc_util = @import("misc_util.zig");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.gui.isWidgetVisible(.video_container);
}

fn run(ctx: *api.Context) anyerror!void {
    const view = &ctx.api.video_view;
    const x = try misc_util.evalFormatted(ctx, "expr_x", view.panX());
    const y = try misc_util.evalFormatted(ctx, "expr_y", view.panY());
    view.setPan(.{ .x = x, .y = y });
}

pub const video_pan: api.Command = .{
    .names = &.{"video-pan"},
    .category = .video_view,
    .kind = .state,
    .help_text = "Pans the video to specific position.",
    .args = &.{
        .{
            .dest = "expr_x",
            .value_type = .expr,
            .help = "expr to calculate new pan x position",
        },
        .{
            .dest = "expr_y",
            .value_type = .expr,
            .help = "expr to calculate new pan y position",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&video_pan};
