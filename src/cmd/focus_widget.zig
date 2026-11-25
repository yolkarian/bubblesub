//! `focus-widget` command (port of `bubblesub/cmd/focus_widget.py`).

const std = @import("std");
const api = @import("api");

fn isEnabled(ctx: *api.Context) bool {
    const name = ctx.str("target") orelse return false;
    const widget = api.TargetWidget.fromName(name) orelse return false;
    return ctx.api.gui.isWidgetVisible(widget);
}

fn run(ctx: *api.Context) anyerror!void {
    const name = ctx.str("target") orelse "";
    const widget = api.TargetWidget.fromName(name) orelse
        return ctx.fail("invalid choice: '{s}'", .{name});
    // `main_window.findChild(QWidget, name)` yields nothing without a window,
    // which the Python code turns into `CommandUnavailable`.
    if (ctx.api.gui.impl == null) return error.CommandUnavailable;
    ctx.api.gui.focusWidget(widget, ctx.flag("select"));
}

/// `choices=list(TargetWidget)`.
const widget_names = blk: {
    var names: [api.TargetWidget.all.len][]const u8 = undefined;
    for (api.TargetWidget.all, 0..) |widget, i| names[i] = widget.name();
    break :blk names;
};

pub const focus_widget: api.Command = .{
    .names = &.{"focus-widget"},
    .category = .gui,
    .kind = .presentation,
    .help_text = "Focuses given widget.",
    .args = &.{
        .{
            .dest = "target",
            .choices = &widget_names,
            .help = "which widget to focus",
        },
        .{
            .dest = "select",
            .flags = &.{ "-s", "--select" },
            .action = .store_true,
            .help = "whether to select the text",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&focus_widget};
