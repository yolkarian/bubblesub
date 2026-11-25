//! `sub-split` (port of `bubblesub/cmd/sub_split.py`).
//!
//! Splits every selected line that contains the split position in two: the
//! first half keeps the text, the second one is a copy shortened at its start.
//! The lines are processed back to front so the indexes of the earlier ones
//! stay valid, and the two halves end up selected.

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

/// `sub-split [-t|--target=selected] [--no-align] [-p|--position]`.
pub const sub_split: api.Command = .{
    .names = &.{"sub-split"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Splits given subtitles at specified time.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to split",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't align split position to video frames",
        },
        .{
            .dest = "position",
            .value_type = .time,
            .flags = &.{ "-p", "--position" },
            .help = "position to split the subtitles at",
        },
    },
    .examples = &.{
        .{ .cmdline = "sub-split -t 4 -p 12300", .help = "split line 4 at 0:12.300" },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runSplit,
};

fn runSplit(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to split", .{});

    const split_pos = (try sub_util.ptsValue(ctx, "position", null, !ctx.flag("no_align"))) orelse
        // Python evaluated `self.args.position.get(...)` — with `position`
        // absent the parser left `None` and the command failed with an
        // `AttributeError`; there is nothing sensible to split at without a
        // position.
        return ctx.fail("no split position given", .{});

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    sub_util.throttle(ctx);
    defer ctx.api.gui.endUpdate();

    var i = subs.len;
    while (i > 0) {
        i -= 1;
        const sub = subs[i];
        if (split_pos < sub.start or split_pos > sub.end) continue;

        const index = sub.index;
        const copy = try sub.clone(ctx.api.gpa);
        errdefer copy.destroy();
        try ctx.api.subs.events().insertDetached(index + 1, &.{copy});
        ctx.api.subs.events().get(index).setEnd(split_pos);
        ctx.api.subs.events().get(index + 1).setStart(split_pos);
        try ctx.api.subs.setSelectedIndexes(&.{ index, index + 1 });
    }
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_split};

test {
    std.testing.refAllDecls(@This());
}
