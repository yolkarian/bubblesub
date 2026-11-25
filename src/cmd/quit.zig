//! `quit` command (port of `bubblesub/cmd/quit.py`).
//!
//! The unsaved-changes confirmation happens here rather than in the main
//! window, so that a CLI caller's `--unsaved` policy applies to it; the quit
//! request then tells the window not to ask again.

const std = @import("std");
const api = @import("api");

fn run(ctx: *api.Context) anyerror!void {
    if (!try ctx.api.gui.confirmUnsavedChanges()) return error.CommandCanceled;
    ctx.api.gui.quit(.{ .confirmed = true });
}

pub const quit: api.Command = .{
    .names = &.{"quit"},
    .help_text = "Quits the application.",
    .help_text_extra = "Prompts user to save the current file if there are unsaved changes.",
    .category = .app,
    .kind = .app,
    .run = run,
};

pub const commands = [_]*const api.Command{&quit};
