//! `reload-cmds` command (port of `bubblesub/cmd/reload_cmds.py`).

const std = @import("std");
const api = @import("api");

fn run(ctx: *api.Context) anyerror!void {
    try ctx.api.cmd.reloadCommands();
}

pub const reload_cmds: api.Command = .{
    .names = &.{"reload-cmds"},
    .category = .app,
    .kind = .app,
    .help_text = "Rescans filesystem for commands.",
    .run = run,
};

pub const commands = [_]*const api.Command{&reload_cmds};
