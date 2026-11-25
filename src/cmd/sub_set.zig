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
/// [--effect] [--comment] [--no-comment] [--layer] [--margin-left]
/// [--margin-right] [--margin-vertical] [-s|--start] [-e|--end | --duration]
/// [--no-align] [--literal]`.
pub const sub_set: api.Command = .{
    .names = &.{"sub-set"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Updates given subtitles parameters.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to change",
        },
        .{ .dest = "text", .flags = &.{"--text"}, .help = "new subtitles text" },
        .{ .dest = "note", .flags = &.{"--note"}, .help = "new subtitles note" },
        .{ .dest = "actor", .flags = &.{"--actor"}, .help = "new subtitles actor" },
        .{ .dest = "style", .flags = &.{"--style"}, .help = "new subtitles style" },
        .{ .dest = "effect", .flags = &.{"--effect"}, .help = "new subtitles effect" },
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
        .{ .dest = "layer", .value_type = .int, .flags = &.{"--layer"}, .help = "new subtitles layer" },
        .{ .dest = "margin_left", .value_type = .int, .flags = &.{"--margin-left"}, .help = "new left margin (0: the style's)" },
        .{ .dest = "margin_right", .value_type = .int, .flags = &.{"--margin-right"}, .help = "new right margin (0: the style's)" },
        .{ .dest = "margin_vertical", .value_type = .int, .flags = &.{"--margin-vertical"}, .help = "new vertical margin (0: the style's)" },
        .{
            .dest = "start",
            .value_type = .time,
            .flags = &.{ "-s", "--start" },
            .help = "new subtitles start",
        },
        .{
            .dest = "end",
            .value_type = .time,
            .flags = &.{ "-e", "--end" },
            .group = 0,
            .help = "new subtitles end",
        },
        .{
            .dest = "duration",
            .value_type = .time,
            .flags = &.{"--duration"},
            .group = 0,
            .help = "new subtitles duration, counted from the (new) start",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign subtitles to video frames",
        },
        .{
            .dest = "literal",
            .flags = &.{"--literal"},
            .action = .store_true,
            .help = "take the text, note, actor and style as they are (no {text}-style fields)",
        },
    },
    .groups = &.{.{}},
    .help_text_extra = "The text, note, actor and style values may refer to the old values as {text}, {note}, " ++
        "{actor} and {style} (write {{ and }} for braces); --literal takes them as they are, " ++
        "which is simpler for ASS tags such as {\\i1}.",
    .examples = &.{
        .{ .cmdline = "sub-set -t 3 --text 'Hello there'", .help = "replace the text of line 3" },
        .{ .cmdline = "sub-set -t 3 --literal --text '{\\i1}Hello{\\i0}'", .help = "text with ASS override tags" },
        .{ .cmdline = "sub-set -t 2..4 --text '{text}\\N(laughs)'", .help = "append to the current text" },
        .{ .cmdline = "sub-set -t 5 -s 61500 --duration 2000", .help = "retime line 5 to 1:01.500 for two seconds" },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runSet,
};

fn runSet(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to update", .{});

    const align_frames = !ctx.flag("no_align");
    const literal = ctx.flag("literal");
    const layer = try sub_util.intArg(ctx, "layer", "--layer");
    const margin_left = try sub_util.intArg(ctx, "margin_left", "--margin-left");
    const margin_right = try sub_util.intArg(ctx, "margin_right", "--margin-right");
    const margin_vertical = try sub_util.intArg(ctx, "margin_vertical", "--margin-vertical");
    const duration = try sub_util.ptsValue(ctx, "duration", 0, false);
    if (duration) |value| {
        if (value < 0) return ctx.fail("argument --duration: must not be negative", .{});
    }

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
        if (duration) |value| {
            sub.setEnd(try sub_util.alignToNearFrame(ctx, sub.start + value, align_frames));
        }

        if (ctx.str("text")) |template| {
            try sub.setText(if (literal) template else try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("note")) |template| {
            try sub.setNote(if (literal) template else try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("actor")) |template| {
            try sub.setActor(if (literal) template else try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("style")) |template| {
            try sub.setStyleName(if (literal) template else try sub_util.formatTemplate(ctx, template, &params));
        }
        if (ctx.str("effect")) |effect| try sub.setEffect(effect);

        if (ctx.flag("comment")) sub.setComment(true);
        if (ctx.flag("no_comment")) sub.setComment(false);
        if (layer) |value| sub.setLayer(@intCast(value));
        if (margin_left) |value| sub.setMarginLeft(@intCast(value));
        if (margin_right) |value| sub.setMarginRight(@intCast(value));
        if (margin_vertical) |value| sub.setMarginVertical(@intCast(value));

        sub.endUpdate();
    }
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_set};

test {
    std.testing.refAllDecls(@This());
}
