//! `show-view` command (port of `bubblesub/cmd/show_view.py`).

const std = @import("std");
const api = @import("api");

fn run(ctx: *api.Context) anyerror!void {
    const name = ctx.str("view") orelse "";
    const view = api.View.fromName(name) orelse
        return ctx.fail("invalid choice: '{s}'", .{name});
    if (ctx.api.gui.impl == null) return error.CommandUnavailable;
    ctx.api.gui.setView(view);
}

/// `choices=list(View)`.
const view_names = blk: {
    const fields = @typeInfo(api.View).@"enum".field_names;
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |field, i| names[i] = @field(api.View, field).name();
    break :blk names;
};

pub const show_view: api.Command = .{
    .names = &.{"show-view"},
    .category = .gui,
    .kind = .presentation,
    .help_text = "Switches to a different view layout.",
    .args = &.{.{
        .dest = "view",
        .choices = &view_names,
        .help = "which view to show",
    }},
    .run = run,
};

pub const commands = [_]*const api.Command{&show_view};
