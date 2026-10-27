//! `sub-set` (port of `bubblesub/cmd/sub_set.py`).
//!
//! Every option of the command is optional; the text-like ones (`--text`,
//! `--note`, `--actor`, `--style`) go through [`sub_util.formatTemplate`] and
//! understand the `{text}`, `{note}`, `{actor}` and `{style}` placeholders,
//! which expand to the values the line had before the update.

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

/// `sub-set [-t|--target=selected] [--text] [--note] [--actor] [--style]
/// [--comment] [--no-comment] [--layer] [-s|--start] [-e|--end] [--no-align]`.
pub const sub_set: api.Command = .{
    .names = &.{"sub-set"},
    .help_text = "Updates given subtitles parameters.",
    .args = &.{
        .{
            .dest = "target",
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to change",
        },
        .{ .dest = "text", .flags = &.{"--text"}, .help = "new subtitles text" },
        .{ .dest = "note", .flags = &.{"--note"}, .help = "new subtitles note" },
        .{ .dest = "actor", .flags = &.{"--actor"}, .help = "new subtitles actor" },
        .{ .dest = "style", .flags = &.{"--style"}, .help = "new subtitles style" },
        .{
            .dest = "comment",
            .flags = &.{"--comment"},
            .action = .store_true,
            .help = "mark subtitles as a comment",
        },
        .{
            .dest = "no_comment",
            .flags = &.{"--no-comment"},
            .action = .store_true,
            .help = "mark subtitles as a non-comment",
        },
        .{ .dest = "layer", .flags = &.{"--layer"}, .help = "new subtitles layer" },
        .{
            .dest = "start",
            .flags = &.{ "-s", "--start" },
            .help = "new subtitles start",
        },
        .{
            .dest = "end",
            .flags = &.{ "-e", "--end" },
            .help = "new subtitles end",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign subtitles to video frames",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runSet,
};

fn runSet(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to update", .{});

    const align_frames = !ctx.flag("no_align");
    const layer = try sub_util.intArg(ctx, "layer", "--layer");

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    for (subs) |sub| {
        // Python's `params` dict keeps the *old* strings (str is immutable
        // there), so the placeholders always expand to the pre-update values
        // even when `--text` is applied before `--style`. Duplicate them:
        // the setters reallocate the event's fields in place.
        const params = [_]sub_util.Param{
            .{ .name = "text", .value = try ctx.arena.dupe(u8, sub.text) },
            .{ .name = "note", .value = try ctx.arena.dupe(u8, sub.note) },
            .{ .name = "actor", .value = try ctx.arena.dupe(u8, sub.actor) },
            .{ .name = "style", .value = try ctx.arena.dupe(u8, sub.style_name) },
        };

        sub.beginUpdate();

        if (try sub_util.ptsValue(ctx, "start", sub.start, align_frames)) |value| {
            sub.setStart(value);
        }
        if (try sub_util.ptsValue(ctx, "end", sub.end, align_frames)) |value| {
            sub.setEnd(value);
        }

        if (ctx.str("text")) |template| {
            try sub.setText(try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("note")) |template| {
            try sub.setNote(try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("actor")) |template| {
            try sub.setActor(try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("style")) |template| {
            try sub.setStyleName(try sub_util.formatTemplate(ctx, template, &params));
        }

        if (ctx.flag("comment")) sub.setComment(true);
        if (ctx.flag("no_comment")) sub.setComment(false);
        if (layer) |value| sub.setLayer(@intCast(value));

        sub.endUpdate();
    }
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_set};

test {
    std.testing.refAllDecls(@This());
}
