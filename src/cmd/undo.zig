//! `undo` / `redo` commands (port of `bubblesub/cmd/undo.py`).

const std = @import("std");
const api = @import("api");

fn undoEnabled(ctx: *api.Context) bool {
    return ctx.api.undo.hasUndo();
}

fn undoRun(ctx: *api.Context) anyerror!void {
    ctx.api.undo.undo() catch |err| switch (err) {
        error.NoMoreUndo => return ctx.fail("{s}", .{api.undo.no_more_undo_message}),
        else => return err,
    };
}

fn redoEnabled(ctx: *api.Context) bool {
    return ctx.api.undo.hasRedo();
}

fn redoRun(ctx: *api.Context) anyerror!void {
    ctx.api.undo.redo() catch |err| switch (err) {
        error.NoMoreRedo => return ctx.fail("{s}", .{api.undo.no_more_redo_message}),
        else => return err,
    };
}

pub const undo: api.Command = .{
    .names = &.{"undo"},
    .category = .undo,
    .kind = .edit,
    .help_text = "Undoes last edit operation.",
    .isEnabled = undoEnabled,
    .run = undoRun,
};

pub const redo: api.Command = .{
    .names = &.{"redo"},
    .category = .undo,
    .kind = .edit,
    .help_text = "Redoes last edit operation.",
    .isEnabled = redoEnabled,
    .run = redoRun,
};

pub const commands = [_]*const api.Command{ &undo, &redo };
