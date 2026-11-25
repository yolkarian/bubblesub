//! Subtitle clipboard commands (port of `bubblesub/cmd/sub_clipboard.py`).
//!
//! `sub-copy` writes to the system clipboard through `api.gui.setClipboard`,
//! `sub-paste` reads it back as an ASS `[Events]` section (so copied lines keep
//! their styles, layers, notes and millisecond times) and `sub-paste-into`
//! pastes plain text, notes or `HH:MM:SS.mmm - HH:MM:SS.mmm` time ranges into
//! the selected lines.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const sub_util = @import("sub_util.zig");

/// `sub-copy [-t|--target=selected] [-s|--subject=all]`.
pub const sub_copy: api.Command = .{
    .names = &.{"sub-copy"},
    .category = .select,
    .kind = .state,
    .help_text = "Copies given subtitles to clipboard.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to paste into",
        },
        .{
            .dest = "subject",
            .flags = &.{ "-s", "--subject" },
            .default = "all",
            .choices = &.{ "text", "notes", "times", "all" },
            .help = "subject to copy",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runCopy,
};

fn runCopy(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to copy", .{});

    const subject = ctx.str("subject") orelse "all";
    var text: []const u8 = undefined;
    if (std.mem.eql(u8, subject, "text")) {
        text = try joinEventField(ctx, subs, .text);
    } else if (std.mem.eql(u8, subject, "notes")) {
        text = try joinEventField(ctx, subs, .note);
    } else if (std.mem.eql(u8, subject, "times")) {
        text = try joinTimes(ctx, subs);
    } else if (std.mem.eql(u8, subject, "all")) {
        text = try sub_util.eventsToAssString(ctx, subs);
    } else {
        // argparse restricts `--subject` to the four choices.
        unreachable;
    }

    ctx.api.gui.setClipboard(text);
}

const Field = enum { text, note };

/// `"\n".join(sub.<field> for sub in subs)`.
fn joinEventField(ctx: *api.Context, subs: []const *sub_util.Event, field: Field) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    errdefer aw.deinit();
    for (subs, 0..) |sub, i| {
        if (i != 0) try aw.writer.writeByte('\n');
        try aw.writer.writeAll(switch (field) {
            .text => sub.text,
            .note => sub.note,
        });
    }
    return aw.toOwnedSlice();
}

/// `"\n".join(f"{ms_to_str(sub.start)} - {ms_to_str(sub.end)}" ...)`.
fn joinTimes(ctx: *api.Context, subs: []const *sub_util.Event) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    errdefer aw.deinit();
    for (subs, 0..) |sub, i| {
        if (i != 0) try aw.writer.writeByte('\n');
        try util.msToStr(&aw.writer, sub.start);
        try aw.writer.writeAll(" - ");
        try util.msToStr(&aw.writer, sub.end);
    }
    return aw.toOwnedSlice();
}

/// `sub-paste [-o|--origin=selected] (--before|--after)`.
pub const sub_paste: api.Command = .{
    .names = &.{"sub-paste"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Pastes subtitles from clipboard.",
    .args = &.{
        .{
            .dest = "origin",
            .value_type = .selection,
            .flags = &.{ "-o", "--origin" },
            .default = sub_util.default_target,
            .help = "where to paste the subtitles",
        },
        .{
            .dest = "dir",
            .flags = &.{"--before"},
            .action = .store_const,
            .const_value = "before",
            .help = "paste before origin",
            .group = 0,
        },
        .{
            .dest = "dir",
            .flags = &.{"--after"},
            .action = .store_const,
            .const_value = "after",
            .help = "paste after origin",
            .group = 0,
        },
    },
    .groups = &.{.{ .required = true }},
    .isEnabled = pasteEnabled,
    .run = runPaste,
};

/// `is_enabled`: the origin can be resolved, or there is nothing to paste into
/// anyway (in which case the lines go to the top of the file).
fn pasteEnabled(ctx: *api.Context) bool {
    return sub_util.makesSense(ctx, "origin") or ctx.api.subs.events().len() == 0;
}

fn runPaste(ctx: *api.Context) anyerror!void {
    const indexes = try sub_util.getIndexes(ctx, "origin");

    const dir = ctx.str("dir") orelse "before";
    const index: usize = if (std.mem.eql(u8, dir, "before"))
        if (indexes.len != 0) indexes[0] else 0
    else if (std.mem.eql(u8, dir, "after"))
        if (indexes.len != 0) indexes[indexes.len - 1] + 1 else 0
    else
        unreachable;

    try pasteFromClipboard(ctx, index);
}

fn pasteFromClipboard(ctx: *api.Context, index: usize) anyerror!void {
    const text = ctx.api.gui.getClipboard(ctx.arena) orelse "";
    if (text.len == 0) return ctx.unavailable("clipboard is empty, aborting", .{});

    const events = try sub_util.parseClipboardEvents(ctx, text);
    defer ctx.api.gpa.free(events);

    var capture = ctx.api.undo.capture();
    try insertPasted(ctx.api.subs.events(), index, events);

    const selection = try ctx.arena.alloc(usize, events.len);
    const at = @min(index, ctx.api.subs.events().len());
    for (selection, 0..) |*value, i| value.* = at + i;
    try ctx.api.subs.setSelectedIndexes(selection);
    _ = capture.end();
}

/// Inserts the detached `events` at `index`. They are destroyed if the list
/// runs out of memory: the clipboard copy has no other owner (`sub-paste` would
/// leak every pasted line).
///
/// Takes the slice by value so the caller's `defer gpa.free(events)` can run
/// before the events are linked (the caller must not free them twice).
pub fn insertPasted(
    list: *sub_util.EventList,
    index: usize,
    events: []const *sub_util.Event,
) Allocator.Error!void {
    errdefer for (events) |event| event.destroy();
    try list.insertDetached(index, events);
}

/// `sub-paste-into [-t|--target=selected] -s|--subject={text,notes,times}`.
pub const sub_paste_into: api.Command = .{
    .names = &.{"sub-paste-into"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Pastes text or times into the given subtitles.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to paste the subject into",
        },
        .{
            .dest = "subject",
            .flags = &.{ "-s", "--subject" },
            .required = true,
            .choices = &.{ "text", "notes", "times" },
            .help = "subject to copy",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runPasteInto,
};

fn runPasteInto(ctx: *api.Context) anyerror!void {
    const text = ctx.api.gui.getClipboard(ctx.arena) orelse "";
    if (text.len == 0) {
        ctx.api.log.err("clipboard is empty, aborting", .{});
        return;
    }

    const stripped = std.mem.trimEnd(u8, text, "\n");
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, stripped, '\n');
    while (it.next()) |line| try lines.append(ctx.arena, line);

    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to paste into", .{});

    if (lines.items.len != subs.len) {
        return ctx.fail("size mismatch (selected {d} lines, got {d} lines in clipboard)", .{
            subs.len,
            lines.items.len,
        });
    }

    const subject = ctx.str("subject") orelse "text";
    var capture = ctx.api.undo.capture();
    if (std.mem.eql(u8, subject, "text")) {
        for (lines.items, subs) |line, sub| try sub.setText(line);
    } else if (std.mem.eql(u8, subject, "notes")) {
        for (lines.items, subs) |line, sub| try sub.setNote(line);
    } else if (std.mem.eql(u8, subject, "times")) {
        const times = try ctx.arena.alloc([2]i64, lines.items.len);
        for (lines.items, 0..) |line, i| {
            const split = std.mem.cutScalar(u8, line, '-') orelse
                return ctx.fail("invalid time format: {s}", .{line});
            const start = util.strToMs(split[0]) catch
                return ctx.fail("invalid time format: {s}", .{line});
            const end = util.strToMs(split[1]) catch
                return ctx.fail("invalid time format: {s}", .{line});
            times[i] = .{ start, end };
        }
        for (times, subs) |time, sub| {
            sub.setStart(time[0]);
            sub.setEnd(time[1]);
        }
    } else {
        unreachable;
    }
    _ = capture.end();
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{ &sub_copy, &sub_paste, &sub_paste_into };

test {
    std.testing.refAllDecls(@This());
}
