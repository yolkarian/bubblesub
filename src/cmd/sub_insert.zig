//! `sub-insert` (port of `bubblesub/cmd/sub_insert.py`).
//!
//! Inserts one subtitle before or after the origin line: before, it ends
//! where the origin starts; after, it starts where the origin ends. When a
//! neighbouring line is too close the new line is clamped to it, so the
//! default duration never overlaps the neighbours. `--at` places it at a
//! given time instead, in time order. With a video loaded the timestamps are
//! snapped to the closest frame unless `--no-align` is given. The new line is
//! empty unless `--text`, `--note`, `--style` or `--actor` fill it in.

const std = @import("std");

const api = @import("api");
const fmt = @import("fmt");

const sub_util = @import("sub_util.zig");

/// `sub-insert [-o|--origin=selected] [--no-align] (--before|--after|--at)
/// [--duration] [--text] [--note] [--style] [--actor]`.
pub const sub_insert: api.Command = .{
    .names = &.{"sub-insert"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Inserts one empty subtitle.",
    .args = &.{
        .{
            .dest = "origin",
            .value_type = .selection,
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
        .{
            .dest = "at",
            .value_type = .time,
            .flags = &.{"--at"},
            .help = "insert a subtitle starting at this time, in time order (ignores origin)",
            .group = 0,
        },
        .{
            .dest = "duration",
            .value_type = .time,
            .flags = &.{"--duration"},
            .help = "duration of the new subtitle (default: the subs.default_duration option)",
        },
        .{ .dest = "text", .flags = &.{"--text"}, .help = "text of the new subtitle" },
        .{ .dest = "note", .flags = &.{"--note"}, .help = "note of the new subtitle" },
        .{ .dest = "style", .flags = &.{"--style"}, .help = "style of the new subtitle (default: the default style)" },
        .{ .dest = "actor", .flags = &.{"--actor"}, .help = "actor of the new subtitle" },
    },
    .groups = &.{.{ .required = true }},
    .examples = &.{
        .{ .cmdline = "sub-insert --after", .help = "an empty line after the selection, as in the GUI" },
        .{ .cmdline = "sub-insert --at 83500 --duration 2000 --text 'Hello'", .help = "a new line at 1:23.500 for two seconds" },
        .{
            .cmdline = "sub-insert --at 1:25.0 --duration 1.8s --text 'Goodbye' --note 'unclear: goodbye or good night?'",
            .help = "a line with a note for whoever checks it",
        },
    },
    .run = runInsert,
};

fn runInsert(ctx: *api.Context) anyerror!void {
    const duration = (try sub_util.ptsValue(ctx, "duration", 0, false)) orelse
        ctx.api.cfg.opt.getInt("subs.default_duration");
    if (duration < 0) return ctx.fail("argument --duration: must not be negative", .{});

    const plan = if (try sub_util.ptsValue(ctx, "at", null, false)) |at|
        insertAt(ctx, at, duration)
    else blk: {
        const indexes = try sub_util.getIndexes(ctx, "origin");
        const dir = ctx.str("dir") orelse "before";
        break :blk if (std.mem.eql(u8, dir, "before"))
            insertBefore(ctx, indexes, duration)
        else if (std.mem.eql(u8, dir, "after"))
            insertAfter(ctx, indexes, duration)
        else
            unreachable;
    };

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
        .style_name = ctx.str("style") orelse ctx.api.subs.defaultStyleName(),
        .text = ctx.str("text") orelse "",
        .actor = ctx.str("actor") orelse "",
        .note = ctx.str("note") orelse "",
    });
    errdefer event.destroy();
    try ctx.api.subs.events().insertDetached(plan.index, &.{event});
    try ctx.api.subs.setSelectedIndexes(&.{event.index});
}

const Plan = struct { index: usize, start: i64, end: i64 };

/// `--at`: the new line starts at `at`, after every line that starts at or
/// before it.
fn insertAt(ctx: *api.Context, at: i64, duration: i64) Plan {
    const events = ctx.api.subs.events();
    var index: usize = 0;
    while (index < events.len() and events.get(index).start <= at) index += 1;
    return .{ .index = index, .start = at, .end = at + duration };
}

/// `_insert_before`: the new line ends where the origin starts; it may not
/// overlap the previous line.
fn insertBefore(ctx: *api.Context, indexes: []const usize, duration: i64) Plan {
    const events = ctx.api.subs.events();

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
fn insertAfter(ctx: *api.Context, indexes: []const usize, duration: i64) Plan {
    const events = ctx.api.subs.events();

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
