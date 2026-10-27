//! `sub-insert` (port of `bubblesub/cmd/sub_insert.py`).
//!
//! Inserts one empty subtitle before or after the origin line: before, it ends
//! where the origin starts; after, it starts where the origin ends. When a
//! neighbouring line is too close the new line is clamped to it, so the
//! default duration never overlaps the neighbours. With a video loaded the
//! timestamps are snapped to the closest frame unless `--no-align` is given.

const std = @import("std");

const api = @import("api");
const fmt = @import("fmt");

const sub_util = @import("sub_util.zig");

/// `sub-insert [-o|--origin=selected] [--no-align] (--before|--after)`.
pub const sub_insert: api.Command = .{
    .names = &.{"sub-insert"},
    .help_text = "Inserts one empty subtitle.",
    .args = &.{
        .{
            .dest = "origin",
            .flags = &.{ "-o", "--origin" },
            .default = sub_util.default_target,
            .help = "where to insert the subtitle",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign the subtitle to video frames",
        },
        .{
            .dest = "dir",
            .flags = &.{"--before"},
            .action = .store_const,
            .const_value = "before",
            .help = "insert before origin",
            .group = 0,
        },
        .{
            .dest = "dir",
            .flags = &.{"--after"},
            .action = .store_const,
            .const_value = "after",
            .help = "insert after origin",
            .group = 0,
        },
    },
    .groups = &.{.{ .required = true }},
    .run = runInsert,
};

fn runInsert(ctx: *api.Context) anyerror!void {
    const indexes = try sub_util.getIndexes(ctx, "origin");
    const dir = ctx.str("dir") orelse "before";

    const plan = if (std.mem.eql(u8, dir, "before"))
        insertBefore(ctx, indexes)
    else if (std.mem.eql(u8, dir, "after"))
        insertAfter(ctx, indexes)
    else
        unreachable;

    var start = plan.start;
    var end = plan.end;
    if (!ctx.flag("no_align") and ctx.api.video.hasCurrentStream()) {
        const stream = ctx.api.video.currentStream() catch return error.ResourceUnavailable;
        start = stream.alignPtsToNearFrame(start) catch return error.ResourceUnavailable;
        end = stream.alignPtsToNearFrame(end) catch return error.ResourceUnavailable;
    }

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    const event = try sub_util.Event.create(ctx.api.gpa, .{
        .start = start,
        .end = end,
        .style_name = ctx.api.subs.defaultStyleName(),
    });
    errdefer event.destroy();
    try ctx.api.subs.events().insertDetached(plan.index, &.{event});
    try ctx.api.subs.setSelectedIndexes(&.{event.index});
}

const Plan = struct { index: usize, start: i64, end: i64 };

/// `_insert_before`: the new line ends where the origin starts; it may not
/// overlap the previous line.
fn insertBefore(ctx: *api.Context, indexes: []const usize) Plan {
    const events = ctx.api.subs.events();
    const duration = ctx.api.cfg.opt.getInt("subs.default_duration");

    var index: usize = 0;
    var cur_sub: ?*sub_util.Event = null;
    var prev_sub: ?*sub_util.Event = null;
    if (indexes.len != 0) {
        index = indexes[0];
        cur_sub = events.get(index);
        prev_sub = cur_sub.?.prev();
    } else {
        index = 0;
        if (events.len() > 0) cur_sub = events.get(0);
        prev_sub = null;
    }

    const end: i64 = if (cur_sub) |sub| sub.start else duration;
    var start = end - duration;
    if (prev_sub) |sub| {
        if (start < sub.end) start = @min(sub.end, end);
    }
    return .{ .index = index, .start = start, .end = end };
}

/// `_insert_after`: the new line starts where the origin ends; it may not
/// overlap the next line.
fn insertAfter(ctx: *api.Context, indexes: []const usize) Plan {
    const events = ctx.api.subs.events();
    const duration = ctx.api.cfg.opt.getInt("subs.default_duration");

    var index: usize = 0;
    var cur_sub: ?*sub_util.Event = null;
    var next_sub: ?*sub_util.Event = null;
    if (indexes.len != 0) {
        index = indexes[indexes.len - 1];
        cur_sub = events.get(index);
        next_sub = cur_sub.?.next();
        index += 1;
    } else {
        index = 0;
        cur_sub = null;
        if (events.len() > 0) next_sub = events.get(0);
    }

    const start: i64 = if (cur_sub) |sub| sub.end else 0;
    var end = start + duration;
    if (next_sub) |sub| {
        if (end > sub.start) end = @max(sub.start, start);
    }
    return .{ .index = index, .start = start, .end = end };
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_insert};

test {
    std.testing.refAllDecls(@This());
}
