//! `sub-sort` (port of `bubblesub/cmd/sub_sort.py`).
//!
//! Sorts every selected run of consecutive lines in place, replacing the items
//! with sorted copies (Python's `copy(event)`), which keeps the original event
//! objects in the undo snapshots intact.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const sub_util = @import("sub_util.zig");

/// Sorting key (`SortStyle`).
pub const SortStyle = enum {
    start,
    end,
    actor,
    style,
    layer,

    /// `str(style)` / the argparse choice.
    pub fn name(self: SortStyle) []const u8 {
        return switch (self) {
            .start => "start",
            .end => "end",
            .actor => "actor",
            .style => "style",
            .layer => "layer",
        };
    }

    pub fn fromName(text: []const u8) ?SortStyle {
        inline for (@typeInfo(SortStyle).@"enum".field_names) |field_name| {
            const value: SortStyle = @field(SortStyle, field_name);
            if (std.mem.eql(u8, text, value.name())) return value;
        }
        return null;
    }

    /// Compares two events by this key, exactly like Python's
    /// `sorted(key=getattr(event, attr_name))` (`style` sorts by
    /// `style_name`).
    pub fn lessThan(self: SortStyle, lhs: *const sub_util.Event, rhs: *const sub_util.Event) bool {
        return switch (self) {
            .start => lhs.start < rhs.start,
            .end => lhs.end < rhs.end,
            .actor => std.mem.lessThan(u8, lhs.actor, rhs.actor),
            .style => std.mem.lessThan(u8, lhs.style_name, rhs.style_name),
            .layer => lhs.layer < rhs.layer,
        };
    }
};

/// `sub-sort [-t|--target=selected] [-s|--style=start]`.
pub const sub_sort: api.Command = .{
    .names = &.{"sub-sort"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Sorts all subtitles by their start time.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to process",
        },
        .{
            .dest = "style",
            .flags = &.{ "-s", "--style" },
            .default = "start",
            .choices = &.{ "start", "end", "actor", "style", "layer" },
            .help = "how to sort the subtitles",
        },
    },
    .isEnabled = sub_util.eventsEnabled,
    .run = runSort,
};

fn runSort(ctx: *api.Context) anyerror!void {
    const style = SortStyle.fromName(ctx.str("style") orelse "start") orelse .start;

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    sub_util.throttle(ctx);
    defer ctx.api.gui.endUpdate();

    const indexes = try sub_util.getIndexes(ctx, "target");
    const ranges = try util.makeRanges(ctx.arena, indexes, false);

    for (ranges) |range| {
        try sortRange(ctx.api.gpa, ctx.api.subs.events(), style, range.start, range.count);
    }
}

/// Replaces `events[start .. start + count]` with sorted copies of themselves
/// (`events[idx:idx + count] = [copy(e) for e in sorted(...)]`).
///
/// Every allocation happens before the list changes: the copies are cloned
/// first (a failure destroys them and leaves the file untouched) and only then
/// are they inserted behind the originals, which are dropped in an allocation
/// free step. A plain `remove` + `insertDetached` would destroy the originals
/// before the copies could be committed and lose the whole range on OOM.
pub fn sortRange(
    gpa: Allocator,
    events: *sub_util.EventList,
    style: SortStyle,
    start: usize,
    count: usize,
) Allocator.Error!void {
    const items = try gpa.alloc(*sub_util.Event, count);
    defer gpa.free(items);
    for (items, 0..) |*item, i| item.* = events.get(start + i);

    std.mem.sort(*sub_util.Event, items, style, itemLessThan);

    const copies = try gpa.alloc(*sub_util.Event, count);
    defer gpa.free(copies);
    var made: usize = 0;
    errdefer for (copies[0..made]) |event| event.destroy();
    for (items, 0..) |item, i| {
        copies[i] = try item.clone(gpa);
        made += 1;
    }
    // The copies go right behind the originals; the removal that follows
    // cannot fail, so the range is replaced atomically.
    try events.insertDetached(start + count, copies);
    events.remove(start, count);
}

fn itemLessThan(style: SortStyle, lhs: *const sub_util.Event, rhs: *const sub_util.Event) bool {
    return style.lessThan(lhs, rhs);
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_sort};

test {
    std.testing.refAllDecls(@This());
}
