//! Shared helpers of the subtitle editing commands (`sub_*.zig`,
//! `karaoke.zig`).
//!
//! The Python commands all start with the same two lines — resolve the
//! `SubtitlesSelection` argument and enter the undo/GUI-update scopes — and
//! report selection failures as errors carrying a message. Those bits live
//! here so that the command files read like the Python originals; everything
//! command specific stays in its module.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");
const util = @import("util");

const cmd_common = @import("common/root.zig");

pub const Event = fmt.ass.Event;
pub const EventList = fmt.ass.EventList;
pub const SubtitlesSelection = cmd_common.SubtitlesSelection;
pub const Pts = cmd_common.Pts;

/// Default of every `-t`/`--target`, `-o`/`--origin` argument
/// (`default="selected"`).
pub const default_target = "selected";

/// `self.args.<dest>` turned into a [`SubtitlesSelection`]; an absent argument
/// keeps argparse's `"selected"` default.
pub fn selection(ctx: *api.Context, dest: []const u8) SubtitlesSelection {
    return .{ .api = ctx.api, .target = ctx.str(dest) orelse default_target };
}

/// Turns a [`SubtitlesSelection.Error`] into the command-layer error the
/// Python code produced: an unknown target becomes a `CommandError` carrying
/// the Python message (Python raised `ValueError` from `run`, which the
/// runner reported the same way), a dismissed dialog stays canceled.
pub fn selectionError(
    ctx: *api.Context,
    sel: *const SubtitlesSelection,
    err: SubtitlesSelection.Error,
) anyerror {
    return switch (err) {
        error.UnknownSelectionTarget => ctx.fail("{s}", .{sel.message}),
        // Python raised `AssertionError` for `1..2..3`; the runner reported
        // it as a generic failure.
        error.MalformedIndexList => ctx.fail("malformed index list", .{}),
        error.CommandCanceled => error.CommandCanceled,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `await self.args.<dest>.get_indexes()`.
pub fn getIndexes(ctx: *api.Context, dest: []const u8) anyerror![]usize {
    var sel = selection(ctx, dest);
    return sel.getIndexes(ctx.arena) catch |err| selectionError(ctx, &sel, err);
}

/// `await self.args.<dest>.get_subtitles()`.
pub fn getSubtitles(ctx: *api.Context, dest: []const u8) anyerror![]*Event {
    var sel = selection(ctx, dest);
    return sel.getSubtitles(ctx.arena) catch |err| selectionError(ctx, &sel, err);
}

/// `self.args.<dest>.makes_sense`.
pub fn makesSense(ctx: *api.Context, dest: []const u8) bool {
    const sel = selection(ctx, dest);
    return sel.makesSense();
}

/// `is_enabled` of the commands whose target is called `target`.
pub fn targetEnabled(ctx: *api.Context) bool {
    return makesSense(ctx, "target");
}

/// `is_enabled` of the commands whose target is called `origin`.
pub fn originEnabled(ctx: *api.Context) bool {
    return makesSense(ctx, "origin");
}

/// `bool(self.api.subs.events)` (`sub-sort`).
pub fn eventsEnabled(ctx: *api.Context) bool {
    return ctx.api.subs.events().len() > 0;
}

/// Starts the GUI update throttle (`with api.gui.throttle_updates():`).
/// Pair it with `defer ctx.api.gui.endUpdate();`.
pub fn throttle(ctx: *api.Context) void {
    ctx.api.gui.beginUpdate();
}

/// `int(self.args.<dest>)` for an optional numeric argument; `null` when the
/// option was not given.
pub fn intArg(ctx: *api.Context, dest: []const u8, flag: []const u8) anyerror!?i64 {
    const text = ctx.str(dest) orelse return null;
    return fmt.ass.util.pyInt(text, 10) catch {
        return ctx.fail("argument {s}: invalid int value: '{s}'", .{ flag, text });
    };
}

/// Evaluates an optional [`Pts`] argument with the Python error mapping:
/// the evaluation failure keeps the `Pts` message, cancellation and missing
/// video pass through.
pub fn ptsValue(
    ctx: *api.Context,
    dest: []const u8,
    origin: ?i64,
    align_to_near_frame: bool,
) anyerror!?i64 {
    var pts = Pts.fromContext(ctx, dest) orelse return null;
    return pts.get(ctx.arena, origin, align_to_near_frame) catch |err| switch (err) {
        error.CommandError => return ctx.fail("{s}", .{pts.message}),
        error.CommandCanceled => return error.CommandCanceled,
        error.ResourceUnavailable => return error.ResourceUnavailable,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// One `{name}` substitution of [`formatTemplate`].
pub const Param = struct {
    name: []const u8,
    value: []const u8,
};

/// `template.format(**params)` for the subset used by `sub-set`: plain
/// `{name}` fields and `{{`/`}}` escapes. An unknown field is reported like
/// Python's `KeyError` string form (`'name'`).
pub fn formatTemplate(
    ctx: *api.Context,
    template: []const u8,
    params: []const Param,
) anyerror![]u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    errdefer aw.deinit();

    var index: usize = 0;
    while (index < template.len) {
        const char = template[index];
        index += 1;
        if (char != '{' and char != '}') {
            try aw.writer.writeByte(char);
            continue;
        }
        if (index < template.len and template[index] == char) {
            try aw.writer.writeByte(char);
            index += 1;
            continue;
        }
        if (char == '}') {
            // Python: "Single '}' encountered in format string".
            return ctx.fail("Single '}}' encountered in format string", .{});
        }
        const end = std.mem.findScalar(u8, template[index..], '}') orelse
            // Python: "expected '}' before end of string".
            return ctx.fail("expected '}}' before end of string", .{});
        const field = template[index .. index + end];
        index += end + 1;
        var found = false;
        for (params) |param| {
            if (std.mem.eql(u8, param.name, field)) {
                try aw.writer.writeAll(param.value);
                found = true;
                break;
            }
        }
        if (!found) return ctx.fail("'{s}'", .{field});
    }
    return aw.toOwnedSlice();
}

/// Parses a clipboard ASS section (`AssEventList.from_ass_string`) and keeps
/// the events, which are then moved into the editor's list. On a corrupt
/// clipboard the Python exception text is reported as a `CommandError`.
pub fn parseClipboardEvents(ctx: *api.Context, text: []const u8) anyerror![]*Event {
    var diag: fmt.ass.Diagnostic = .{};
    const list = EventList.fromAssString(ctx.api.gpa, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptAss => {
            var aw: std.Io.Writer.Allocating = .init(ctx.arena);
            diag.formatFull(&aw.writer) catch return error.OutOfMemory;
            const message = aw.written();
            return ctx.fail("{s}", .{message});
        },
    };
    defer list.destroy();

    // Detach the events: `take` leaves them alive for the caller.
    const events = try ctx.api.gpa.alloc(*Event, list.len());
    list.take(0, list.len(), events);
    return events;
}

/// Serializes events into the ASS clipboard text
/// (`AssEventList(data=list(map(copy, subs))).to_ass_string()`); the result is
/// owned by `ctx.arena`.
pub fn eventsToAssString(ctx: *api.Context, events: []const *Event) anyerror![]u8 {
    const list = try EventList.create(ctx.api.gpa);
    defer list.destroy();

    const copies = try ctx.api.gpa.alloc(*Event, events.len);
    defer ctx.api.gpa.free(copies);
    var made: usize = 0;
    errdefer for (copies[0..made]) |copy| copy.destroy();
    for (events, 0..) |event, i| {
        copies[i] = try event.clone(ctx.api.gpa);
        made += 1;
    }
    try list.insertDetached(0, copies);

    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    errdefer aw.deinit();
    list.writeTo(&aw.writer) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `ms_to_str(...)` into arena memory.
pub fn msToStr(gpa: Allocator, milliseconds: i64) Allocator.Error![]u8 {
    return util.msToStrAlloc(gpa, milliseconds);
}

/// `make_ranges(indexes, reverse)`, owned by `gpa`.
pub fn makeRanges(gpa: Allocator, indexes: []const usize, reverse: bool) Allocator.Error![]util.Range {
    return util.makeRanges(gpa, indexes, reverse);
}

/// `min(end, start + duration)` with Python's float arithmetic: durations
/// parsed from karaoke tags are floats, so the sum is a float and the event
/// field keeps the truncated value.
pub fn truncMs(value: f64) i64 {
    if (std.math.isNan(value)) return 0;
    const truncated = @trunc(value);
    if (truncated >= 9.2233720368547758e18) return std.math.maxInt(i64);
    if (truncated <= -9.2233720368547758e18) return std.math.minInt(i64);
    return @intFromFloat(truncated);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("sub_test.zig");
}
