//! `sub-delete` (port of `bubblesub/cmd/sub_delete.py`).

const std = @import("std");

const api = @import("api");
const util = @import("util");

const sub_util = @import("sub_util.zig");

/// `sub-delete [-t|--target=selected]`.
pub const sub_delete: api.Command = .{
    .names = &.{"sub-delete"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Deletes given subtitles.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to delete",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runDelete,
};

fn runDelete(ctx: *api.Context) anyerror!void {
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    const indexes = try sub_util.getIndexes(ctx, "target");
    if (indexes.len == 0) return ctx.unavailable("nothing to delete", .{});

    const ranges = try util.makeRanges(ctx.arena, indexes, true);
    for (ranges) |range| {
        ctx.api.subs.events().remove(range.start, range.count);
    }
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_delete};

test {
    std.testing.refAllDecls(@This());
}
