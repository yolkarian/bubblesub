//! `sub-sort` (port of `bubblesub/cmd/sub_sort.py`).
//!
//! Sorts every selected run of consecutive lines in place, replacing the items
//! with sorted copies (Python's `copy(event)`), which keeps the original event
//! objects in the undo snapshots intact.

const std = @import("std");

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
    .help_text = "Sorts all subtitles by their start time.",
    .args = &.{
        .{
            .dest = "target",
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
        const events = ctx.api.subs.events();
        const items = try ctx.arena.alloc(*sub_util.Event, range.count);
        for (items, 0..) |*item, i| item.* = events.get(range.start + i);

        std.mem.sort(*sub_util.Event, items, style, itemLessThan);

        const copies = try ctx.arena.alloc(*sub_util.Event, range.count);
        var made: usize = 0;
        errdefer for (copies[0..made]) |event| event.destroy();
        for (items, 0..) |item, i| {
            copies[i] = try item.clone(ctx.api.gpa);
            made += 1;
        }
        // `events[idx:idx + count] = [...]`: the list takes ownership of the
        // copies and destroys the original items.
        events.remove(range.start, range.count);
        try events.insertDetached(range.start, copies);
    }
}

fn itemLessThan(style: SortStyle, lhs: *const sub_util.Event, rhs: *const sub_util.Event) bool {
    return style.lessThan(lhs, rhs);
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_sort};

test {
    std.testing.refAllDecls(@This());
}
