//! `quit` command (port of `bubblesub/cmd/quit.py`).

const std = @import("std");
const api = @import("api");

fn run(ctx: *api.Context) anyerror!void {
    ctx.api.gui.quit();
}

pub const quit: api.Command = .{
    .names = &.{"quit"},
    .help_text = "Quits the application.",
    .help_text_extra = "Prompts user to save the current file if there are unsaved changes.",
    .run = run,
};

pub const commands = [_]*const api.Command{&quit};
