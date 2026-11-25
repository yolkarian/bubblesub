//! `noop` command (port of `bubblesub/cmd/noop.py`).

const std = @import("std");
const api = @import("api");

fn run(ctx: *api.Context) anyerror!void {
    _ = ctx;
}

fn isEnabled(ctx: *api.Context) bool {
    _ = ctx;
    return true;
}

pub const noop: api.Command = .{
    .names = &.{"noop"},
    .category = .app,
    .kind = .query,
    .help_text = "Does nothing.",
    .silent = true,
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&noop};
