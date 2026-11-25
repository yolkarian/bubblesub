//! `show-widget` command (port of `bubblesub/cmd/show_widget.py`).

const std = @import("std");
const api = @import("api");
const common = @import("common/root.zig");

/// `class VisibilityMode(BooleanOperation)` with `show`/`hide`/`toggle`.
pub const visibility_mode: common.BooleanOperation.Values = .{
    .yes = &.{"show"},
    .no = &.{"hide"},
    .toggle = &.{"toggle"},
};

/// `VisibilityMode.choices()`.
const mode_choices = blk: {
    var buffer: [visibility_mode.count()][]const u8 = undefined;
    const choices = visibility_mode.choices(&buffer);
    break :blk choices.*;
};

fn run(ctx: *api.Context) anyerror!void {
    const name = ctx.str("target") orelse "";
    const widget = api.TargetWidget.fromName(name) orelse
        return ctx.fail("invalid choice: '{s}'", .{name});
    if (ctx.api.gui.impl == null) return error.CommandUnavailable;

    const mode = ctx.str("mode") orelse "toggle";
    const operation = common.BooleanOperation.withValues(mode, visibility_mode);
    // Validate the spelling exactly like `operation.apply` would, then hand the
    // mode itself to the GUI (which applies it to the widget's visibility).
    _ = operation.apply(ctx.api.gui.isWidgetVisible(widget)) catch
        return ctx.fail("unknown operation: \"{s}\"", .{operation.operation});
    ctx.api.gui.showWidget(widget, api.ShowMode.fromName(mode) orelse .toggle);
}

/// `choices=list(TargetWidget)`.
const widget_names = blk: {
    var names: [api.TargetWidget.all.len][]const u8 = undefined;
    for (api.TargetWidget.all, 0..) |widget, i| names[i] = widget.name();
    break :blk names;
};

pub const show_widget: api.Command = .{
    .names = &.{"show-widget"},
    .category = .gui,
    .kind = .presentation,
    .help_text = "Shows or hides given widget.",
    .args = &.{
        .{
            .dest = "target",
            .choices = &widget_names,
            .help = "target widget",
        },
        .{
            .dest = "mode",
            .flags = &.{ "-m", "--mode" },
            .choices = &mode_choices,
            .default = "toggle",
            .help = "whether to show or hide the widget",
        },
    },
    .run = run,
};

pub const commands = [_]*const api.Command{&show_widget};
