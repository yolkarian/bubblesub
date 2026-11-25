//! `sub-select` (port of `bubblesub/cmd/sub_select.py`).
//!
//! Sets the subtitle grid selection from the one positional argument, which
//! accepts every [`SubtitlesSelection`](common/sub_selection.zig) target.

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

/// `sub-select target`.
pub const sub_select: api.Command = .{
    .names = &.{"sub-select"},
    .category = .select,
    .kind = .state,
    .help_text = "Selects given subtitles.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .metavar = "target",
            .help = "subtitles to select",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runSelect,
};

fn runSelect(ctx: *api.Context) anyerror!void {
    const indexes = try sub_util.getIndexes(ctx, "target");
    try ctx.api.subs.setSelectedIndexes(indexes);
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_select};

test {
    std.testing.refAllDecls(@This());
}
