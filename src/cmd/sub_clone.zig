//! `sub-clone` (port of `bubblesub/cmd/sub_clone.py`).

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

/// `sub-clone [-t|--target=selected]` (alias `sub-duplicate`).
pub const sub_clone: api.Command = .{
    .names = &.{ "sub-clone", "sub-duplicate" },
    .category = .edit,
    .kind = .edit,
    .help_text = "Duplicates given subtitles.",
    .help_text_extra = "Duplicated subtitles are interleaved with the source subtitles.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to clone",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runClone,
};

fn runClone(ctx: *api.Context) anyerror!void {
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    sub_util.throttle(ctx);
    defer ctx.api.gui.endUpdate();

    const indexes = try sub_util.getIndexes(ctx, "target");
    if (indexes.len == 0) return ctx.unavailable("nothing to clone", .{});

    // `for idx in reversed(indexes)` — the copies are interleaved with the
    // sources, so processing the indexes backwards keeps the earlier ones
    // valid.
    var copies: std.ArrayListUnmanaged(*sub_util.Event) = .empty;
    defer copies.deinit(ctx.api.gpa);

    var i = indexes.len;
    while (i > 0) {
        i -= 1;
        const index = indexes[i];
        const copy = try ctx.api.subs.events().get(index).clone(ctx.api.gpa);
        errdefer copy.destroy();
        try ctx.api.subs.events().insertDetached(index + 1, &.{copy});
        try copies.append(ctx.api.gpa, copy);
    }

    const selection = try ctx.arena.alloc(usize, copies.items.len);
    for (copies.items, 0..) |copy, idx| selection[idx] = copy.index;
    try ctx.api.subs.setSelectedIndexes(selection);
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_clone};

test {
    std.testing.refAllDecls(@This());
}
