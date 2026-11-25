//! `video-zoom` command (port of `bubblesub/cmd/video_zoom.py`).

const std = @import("std");
const api = @import("api");
const misc_util = @import("misc_util.zig");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.gui.isWidgetVisible(.video_container);
}

fn run(ctx: *api.Context) anyerror!void {
    const value = try misc_util.evalFormatted(ctx, "expression", ctx.api.video_view.zoom);
    ctx.api.video_view.setZoom(value);
}

pub const video_zoom: api.Command = .{
    .names = &.{"video-zoom"},
    .category = .video_view,
    .kind = .state,
    .help_text = "Zooms the video in or out by the specified factor.",
    .args = &.{.{
        .dest = "expression",
        .value_type = .expr,
        .help = "expression to calculate new zoom",
    }},
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&video_zoom};
