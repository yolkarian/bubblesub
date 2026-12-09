//! `set-theme` command (port of `bubblesub/cmd/set_palette.py`).
//!
//! The Python module is called `set_palette` but defines the `set-theme`
//! command; the theme names are the sorted `BaseTheme` subclass names.

const std = @import("std");
const api = @import("api");

/// `sorted(cls.name for cls in BaseTheme.__subclasses__())`, with the port's
/// `system` theme.
pub const theme_names = [_][]const u8{ "dark", "light", "system", "system-dark", "system-light" };

fn run(ctx: *api.Context) anyerror!void {
    const name = ctx.str("theme_name") orelse "";
    ctx.api.gui.setTheme(name) catch |err| switch (err) {
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return err,
    };
}

pub const set_theme: api.Command = .{
    .names = &.{"set-theme"},
    .category = .gui,
    .kind = .presentation,
    .help_text = "Changes the GUI color theme.",
    .args = &.{.{
        .dest = "theme_name",
        .choices = &theme_names,
        .help = "name of the theme to change to",
    }},
    .run = run,
};

pub const commands = [_]*const api.Command{&set_theme};
