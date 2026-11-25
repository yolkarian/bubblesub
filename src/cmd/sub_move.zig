//! `sub-move` (port of `bubblesub/cmd/sub_move.py`).
//!
//! Moves the selected lines one position up or down, to a given line
//! (`--to-line`), or asks for the target line through
//! `api.gui.askMovePosition`. The moved lines are replaced by
//! copies (`copy(sub)`), exactly like the Python code, so every moved line
//! ends up at the end of the undo step's event list.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const sub_util = @import("sub_util.zig");

/// `sub-move [-t|--target=selected] (--above|--below|--to-line|--gui)`.
pub const sub_move: api.Command = .{
    .names = &.{"sub-move"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Moves given subtitles around.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to move",
        },
        .{
            .dest = "method",
            .flags = &.{"--above"},
            .action = .store_const,
            .const_value = "above",
            .help = "move subtitles up",
            .group = 0,
        },
        .{
            .dest = "method",
            .flags = &.{"--below"},
            .action = .store_const,
            .const_value = "below",
            .help = "move subtitles down",
            .group = 0,
        },
        .{
            .dest = "to_line",
            .value_type = .int,
            .flags = &.{"--to-line"},
            .help = "move subtitles so that the first one becomes this line",
            .group = 0,
        },
        .{
            .dest = "method",
            .flags = &.{"--gui"},
            .action = .store_const,
            .const_value = "gui",
            .help = "prompt user for placement position with a GUI dialog",
            .group = 0,
        },
    },
    .groups = &.{.{ .required = true }},
    .isEnabled = sub_util.targetEnabled,
    .run = runMove,
};

fn runMove(ctx: *api.Context) anyerror!void {
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    const indexes = try sub_util.getIndexes(ctx, "target");
    if (indexes.len == 0) return ctx.unavailable("nothing to move", .{});

    var moved: std.ArrayListUnmanaged(*sub_util.Event) = .empty;
    defer moved.deinit(ctx.api.gpa);

    if (try sub_util.intArg(ctx, "to_line", "--to-line")) |line| {
        const total = ctx.api.subs.events().len();
        if (line < 1 or line > total) return ctx.fail("argument --to-line: expected 1 to {d}, got {d}", .{ total, line });
        return moveTo(ctx, indexes, @intCast(line - 1), &moved);
    }

    const method = ctx.str("method") orelse "above";
    if (std.mem.eql(u8, method, "above")) {
        try moveAbove(ctx, indexes, &moved);
    } else if (std.mem.eql(u8, method, "below")) {
        try moveBelow(ctx, indexes, &moved);
    } else if (std.mem.eql(u8, method, "gui")) {
        const base_index = ctx.api.gui.askMovePosition(indexes) orelse
            return error.CommandCanceled;
        try moveTo(ctx, indexes, base_index, &moved);
    } else {
        unreachable;
    }

    const selection = try ctx.arena.alloc(usize, moved.items.len);
    for (moved.items, 0..) |event, i| selection[i] = event.index;
    try ctx.api.subs.setSelectedIndexes(selection);
}

/// Copies the events at `index .. index + count` and inserts them at
/// `target`, then removes the originals that are still in the list.
/// `chunk` is appended to `out` in list order.
///
/// The clones are destroyed if the insertion fails (the originals are only
/// dropped afterwards). `out` is grown before the insertion, so that step has
/// nothing left that can fail.
fn copyChunk(
    ctx: *api.Context,
    index: usize,
    count: usize,
    target: usize,
    out: ?*std.ArrayListUnmanaged(*sub_util.Event),
) anyerror![]*sub_util.Event {
    const events = ctx.api.subs.events();
    if (out) |list| try list.ensureUnusedCapacity(ctx.api.gpa, count);
    const chunk = try ctx.api.gpa.alloc(*sub_util.Event, count);
    defer ctx.api.gpa.free(chunk);
    var made: usize = 0;
    errdefer for (chunk[0..made]) |event| event.destroy();
    for (0..count) |i| {
        chunk[i] = try events.get(index + i).clone(ctx.api.gpa);
        made += 1;
    }
    try events.insertDetached(target, chunk);
    if (out) |list| list.appendSliceAssumeCapacity(chunk);
    return chunk;
}

/// `_move_above`: each selected range moves one line up.
fn moveAbove(
    ctx: *api.Context,
    indexes: []const usize,
    out: *std.ArrayListUnmanaged(*sub_util.Event),
) anyerror!void {
    if (indexes[0] == 0) return ctx.unavailable("cannot move further up", .{});

    const ranges = try util.makeRanges(ctx.arena, indexes, false);
    for (ranges) |range| {
        _ = try copyChunk(ctx, range.start, range.count, range.start - 1, out);
        ctx.api.subs.events().remove(range.start + range.count, range.count);
    }
}

/// `_move_below`: each selected range moves one line down.
fn moveBelow(
    ctx: *api.Context,
    indexes: []const usize,
    out: *std.ArrayListUnmanaged(*sub_util.Event),
) anyerror!void {
    const count = ctx.api.subs.events().len();
    if (indexes[indexes.len - 1] + 1 == count) {
        return ctx.unavailable("cannot move further down", .{});
    }

    const ranges = try util.makeRanges(ctx.arena, indexes, true);
    for (ranges) |range| {
        _ = try copyChunk(ctx, range.start, range.count, range.start + range.count + 1, out);
        ctx.api.subs.events().remove(range.start, range.count);
    }
}

/// `_move_to`: remove every selected range from the bottom up and insert the
/// collected copies (in file order) at the requested line.
fn moveTo(
    ctx: *api.Context,
    indexes: []const usize,
    base_index: usize,
    out: *std.ArrayListUnmanaged(*sub_util.Event),
) anyerror!void {
    const ranges = try util.makeRanges(ctx.arena, indexes, true);
    // The position counts in the list without the moved lines: the last
    // line of the file is as far down as they can go.
    const events = ctx.api.subs.events();
    const remaining = events.len() - indexes.len;
    return moveRangesTo(ctx.api.gpa, events, ranges, @min(base_index, remaining), out);
}

/// The body of [`moveTo`] on a plain list, so the out-of-memory path is
/// testable with a failing allocator.
///
/// The copies are detached while the originals are destroyed, so they have to
/// be released if the final insertion runs out of memory. `out` is grown before
/// the insertion, so nothing after it can fail.
pub fn moveRangesTo(
    gpa: Allocator,
    events: *sub_util.EventList,
    ranges: []const util.Range,
    base_index: usize,
    out: *std.ArrayListUnmanaged(*sub_util.Event),
) Allocator.Error!void {
    var collected: std.ArrayListUnmanaged(*sub_util.Event) = .empty;
    defer collected.deinit(gpa);
    // Set once the list owns the copies; until then an error must destroy
    // them.
    var linked = false;
    errdefer if (!linked) for (collected.items) |event| event.destroy();

    for (ranges) |range| {
        const chunk = try gpa.alloc(*sub_util.Event, range.count);
        defer gpa.free(chunk);
        var made: usize = 0;
        errdefer if (!linked) for (chunk[0..made]) |event| event.destroy();
        for (0..range.count) |i| {
            chunk[i] = try events.get(range.start + i).clone(gpa);
            made += 1;
        }
        std.mem.reverse(*sub_util.Event, chunk);
        try collected.appendSlice(gpa, chunk);
        events.remove(range.start, range.count);
    }

    std.mem.reverse(*sub_util.Event, collected.items);
    try out.ensureUnusedCapacity(gpa, collected.items.len);
    try events.insertDetached(base_index, collected.items);
    linked = true;
    out.appendSliceAssumeCapacity(collected.items);
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_move};

test {
    std.testing.refAllDecls(@This());
}
