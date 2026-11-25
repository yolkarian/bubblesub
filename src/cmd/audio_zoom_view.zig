//! `audio-zoom-view` command (port of
//! `bubblesub/cmd/audio_zoom_view.py`).

const std = @import("std");
const api = @import("api");
const fmt = @import("fmt");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.gui.isWidgetVisible(.spectrogram);
}

fn run(ctx: *api.Context) anyerror!void {
    const text = ctx.str("delta") orelse "";
    const delta = fmt.ass.util.pyFloat(text) catch
        return ctx.fail("argument -d/--delta: invalid float value: '{s}'", .{text});

    const view = &ctx.api.audio_view;
    const mouse_x: f64 = 0.5;
    const cur_factor: f64 =
        @as(f64, @floatFromInt(view.viewSize())) /
        @as(f64, @floatFromInt(@max(1, view.size())));
    const new_factor = cur_factor * delta;
    view.zoomView(new_factor, mouse_x);
}

pub const audio_zoom_view: api.Command = .{
    .names = &.{ "audio-zoom-view", "spectrogram-zoom-view" },
    .category = .audio_view,
    .kind = .state,
    .help_text = "Zooms the spectrogram in or out by the specified factor.",
    .args = &.{.{
        .dest = "delta",
        .value_type = .float,
        .flags = &.{ "-d", "--delta" },
        .required = true,
        .help = "factor to zoom the viewport by",
    }},
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&audio_zoom_view};
