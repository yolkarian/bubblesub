//! `audio-scroll-view` command (port of
//! `bubblesub/cmd/audio_scroll_view.py`).

const std = @import("std");
const api = @import("api");
const fmt = @import("fmt");
const util = @import("util");

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.gui.isWidgetVisible(.spectrogram);
}

/// `self.args.delta` (argparse `type=float`).
fn deltaArg(ctx: *api.Context) anyerror!f64 {
    const text = ctx.str("delta") orelse "";
    return fmt.ass.util.pyFloat(text) catch
        return ctx.fail("argument -d/--delta: invalid float value: '{s}'", .{text});
}

fn run(ctx: *api.Context) anyerror!void {
    const delta = try deltaArg(ctx);
    const view = &ctx.api.audio_view;
    const distance: i64 = @intFromFloat(@trunc(
        delta * @as(f64, @floatFromInt(view.viewSize())),
    ));
    view.moveView(distance);
}

pub const audio_scroll_view: api.Command = .{
    .names = &.{ "audio-scroll-view", "spectrogram-scroll-view" },
    .category = .audio_view,
    .kind = .state,
    .help_text = "Scrolls the spectrogram horizontally by its width's percentage.",
    .args = &.{.{
        .dest = "delta",
        .value_type = .float,
        .flags = &.{ "-d", "--delta" },
        .required = true,
        .help = "factor to shift the viewport by",
    }},
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&audio_scroll_view};
