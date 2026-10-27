//! Subtitle selection argument (port of
//! `bubblesub/cmd/common/sub_selection.py`).
//!
//! `SubtitlesSelection` turns the `--target` argument of the editing commands
//! into a list of subtitle indexes: `all`, `none`, `selected`, `first`,
//! `last`, `one-above`, `one-below`, `ask-number`, `ask-time` and the index
//! syntax `1`, `1,2`, `2..4` (with its quirks: a single `0` is skipped, ranges
//! may be reversed, indexes outside the file are dropped).
//!
//! `makesSense` backs the `is_enabled` of every command taking a target, so
//! menu items grey out exactly when the Python ones did.
//!
//! ```zig
//! var selection: SubtitlesSelection = .{ .api = ctx.api, .target = ctx.str("target") orelse "selected" };
//! const indexes = try selection.getIndexes(ctx.arena);
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass_tags = @import("ass_tags");
const fmt = @import("fmt");
const Api = api.Api;
const Event = fmt.ass.Event;

pub const SubtitlesSelection = struct {
    api: *Api,
    /// The raw argument text (`self.target`).
    target: []const u8,
    /// Message of the last failure (allocated from the calling `gpa`).
    message: []const u8 = "",

    /// Errors: an unknown target (`ValueError` in Python), a dismissed dialog
    /// (`CommandCanceled`), an unsupported index list (`AssertionError`), or
    /// an allocation failure.
    pub const Error = error{
        UnknownSelectionTarget,
        MalformedIndexList,
        CommandCanceled,
        OutOfMemory,
    };

    /// `SubtitlesSelection(api, target)`.
    pub fn init(api_: *Api, target: []const u8) SubtitlesSelection {
        return .{ .api = api_, .target = target };
    }

    /// `type=lambda value: SubtitlesSelection(api, value)` for an argument;
    /// `null` when the option was not given.
    pub fn fromContext(ctx: *const api.Context, dest: []const u8) ?SubtitlesSelection {
        const text = ctx.str(dest) orelse return null;
        return .{ .api = ctx.api, .target = text };
    }

    fn unknownTarget(self: *SubtitlesSelection, gpa: Allocator) Error {
        self.message = gpa.print("unknown selection target: \"{s}\"", .{self.target}) catch "";
        return error.UnknownSelectionTarget;
    }

    /// `makes_sense`: whether the target can select anything right now.
    ///
    /// Python raises `ValueError` for an unknown target; a boolean is all the
    /// `is_enabled` hook can return, so an unknown target is simply not
    /// available (the command then reports "command not available right now"
    /// instead of a traceback).
    pub fn makesSense(self: *const SubtitlesSelection) bool {
        const target = self.target;
        if (std.mem.eql(u8, target, "all") or std.mem.eql(u8, target, "none")) return true;

        if (std.mem.eql(u8, target, "one-below") or
            std.mem.eql(u8, target, "one-above") or
            std.mem.eql(u8, target, "first") or
            std.mem.eql(u8, target, "last") or
            std.mem.eql(u8, target, "ask-time") or
            std.mem.eql(u8, target, "ask-number"))
        {
            return self.api.subs.events().len() > 0;
        }

        if (std.mem.eql(u8, target, "selected")) return self.api.subs.hasSelection();

        var arena_state = std.heap.ArenaAllocator.init(self.api.gpa);
        defer arena_state.deinit();
        const indexes = matchIndexes(arena_state.allocator(), target) catch return false;
        const raw = switch (indexes) {
            .not_indexes => return false,
            // Python raises `AssertionError` here; "not available" keeps the
            // command from running.
            .malformed => return false,
            .ok => |raw| raw,
        };
        return anyValid(raw, self.api.subs.events().len());
    }

    /// `get_all_indexes`: every index the target denotes. The index syntax is
    /// filtered against the current file (`_filter_indexes`), like Python.
    pub fn getAllIndexes(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        if (std.mem.eql(u8, self.target, "all")) return self.all(gpa);
        if (std.mem.eql(u8, self.target, "none")) return gpa.alloc(usize, 0);
        if (std.mem.eql(u8, self.target, "one-above")) return self.oneAbove(gpa);
        if (std.mem.eql(u8, self.target, "one-below")) return self.oneBelow(gpa);
        if (std.mem.eql(u8, self.target, "selected")) return self.selected(gpa);
        if (std.mem.eql(u8, self.target, "first")) return self.first(gpa);
        if (std.mem.eql(u8, self.target, "last")) return self.last(gpa);
        if (std.mem.eql(u8, self.target, "ask-number")) return self.askNumber(gpa);
        if (std.mem.eql(u8, self.target, "ask-time")) return self.askTime(gpa);

        const raw = switch (try matchIndexes(gpa, self.target)) {
            .not_indexes => return self.unknownTarget(gpa),
            .malformed => return error.MalformedIndexList,
            .ok => |raw| raw,
        };
        defer gpa.free(raw);
        return filterIndexes(gpa, raw, self.api.subs.events().len());
    }

    /// `get_indexes`: the selection, dropping indexes that no longer exist.
    pub fn getIndexes(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const indexes = try self.getAllIndexes(gpa);
        defer gpa.free(indexes);
        const count = self.api.subs.events().len();
        var kept: usize = 0;
        for (indexes) |index| {
            if (index < count) {
                indexes[kept] = index;
                kept += 1;
            }
        }
        return gpa.dupe(usize, indexes[0..kept]);
    }

    /// `get_subtitles`: the selected events, in selection order.
    pub fn getSubtitles(self: *SubtitlesSelection, gpa: Allocator) Error![]*Event {
        const indexes = try self.getIndexes(gpa);
        defer gpa.free(indexes);
        const events = self.api.subs.events();
        const result = try gpa.alloc(*Event, indexes.len);
        for (indexes, 0..) |index, i| result[i] = events.get(index);
        return result;
    }

    // -- targets -----------------------------------------------------------

    fn all(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const count = self.api.subs.events().len();
        const result = try gpa.alloc(usize, count);
        for (result, 0..) |*index, i| index.* = i;
        return result;
    }

    fn selected(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        return gpa.dupe(usize, self.api.subs.selectedIndexes());
    }

    fn first(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        if (self.api.subs.events().len() == 0) return gpa.alloc(usize, 0);
        const result = try gpa.alloc(usize, 1);
        result[0] = 0;
        return result;
    }

    fn last(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const count = self.api.subs.events().len();
        if (count == 0) return gpa.alloc(usize, 0);
        const result = try gpa.alloc(usize, 1);
        result[0] = count - 1;
        return result;
    }

    /// `_get_one_above`: the line above the selection, or the last line that
    /// starts at or before the playhead.
    fn oneAbove(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const result = try gpa.alloc(usize, 1);
        const selection = self.api.subs.selectedIndexes();
        if (selection.len > 0) {
            result[0] = if (selection[0] == 0) 0 else selection[0] - 1;
            return result;
        }

        const events = self.api.subs.events();
        const count = events.len();
        if (count == 0) {
            result[0] = 0;
            return result;
        }

        // `first(sub for sub in sorted(events, key=start, reverse=True) if
        // sub.start <= current_pts)`: the latest-starting line at or before
        // the playhead; the reverse sort is stable, so among equal starts the
        // later list index comes first.
        const current = self.api.playback.currentPts();
        var best: ?usize = null;
        var best_start: i64 = std.math.minInt(i64);
        for (0..count) |i| {
            const event = events.get(i);
            if (event.start > current) continue;
            if (best == null or event.start >= best_start) {
                best = i;
                best_start = event.start;
            }
        }
        result[0] = best orelse count - 1;
        return result;
    }

    /// `_get_one_below`: the line below the selection, or the first line that
    /// starts at or after the playhead.
    fn oneBelow(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const result = try gpa.alloc(usize, 1);
        const events = self.api.subs.events();
        const count = events.len();
        const selection = self.api.subs.selectedIndexes();
        if (selection.len > 0) {
            const next = selection[selection.len - 1] + 1;
            const limit = if (count == 0) 0 else count - 1;
            result[0] = @min(next, limit);
            return result;
        }
        if (count == 0) {
            result[0] = 0;
            return result;
        }

        const current = self.api.playback.currentPts();
        for (0..count) |i| {
            if (events.get(i).start >= current) {
                result[0] = i;
                return result;
            }
        }
        result[0] = 0;
        return result;
    }

    /// `_get_ask_number`: numeric input dialog, 1-based.
    fn askNumber(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const count = self.api.subs.events().len();
        if (count == 0) return gpa.alloc(usize, 0);

        const initial: i64 = if (self.api.subs.hasSelection())
            @intCast(self.api.subs.selectedIndexes()[0] + 1)
        else
            0;
        const answer = self.api.gui.askNumber(
            "",
            "Line number to jump to:",
            1,
            @intCast(count),
            initial,
        ) orelse return error.CommandCanceled;

        const result = try gpa.alloc(usize, 1);
        result[0] = if (answer <= 0) 0 else @intCast(answer - 1);
        return result;
    }

    /// `_get_ask_time`: time jump dialog, then the line whose centre is
    /// closest to the chosen PTS.
    fn askTime(self: *SubtitlesSelection, gpa: Allocator) Error![]usize {
        const events = self.api.subs.events();
        const count = events.len();
        if (count == 0) return gpa.alloc(usize, 0);

        const initial: i64 = if (self.api.subs.hasSelection()) blk: {
            const selection = self.api.subs.selectedIndexes();
            break :blk events.get(selection[0]).start;
        } else 0;

        const answer = self.api.gui.askTime(.{
            .value = initial,
            .relative_checked = false,
            .show_radio = false,
        }) orelse return error.CommandCanceled;

        var best_distance: f64 = std.math.inf(f64);
        var best_index: ?usize = null;
        for (0..count) |i| {
            const event = events.get(i);
            const center = @as(f64, @floatFromInt(event.start + event.end)) / 2.0;
            const distance = @abs(@as(f64, @floatFromInt(answer.value)) - center);
            if (distance < best_distance) {
                best_distance = distance;
                best_index = i;
            }
        }
        const result = try gpa.alloc(usize, 1);
        result[0] = best_index orelse return gpa.realloc(result, 0);
        return result;
    }
};

/// `_filter_indexes`: drop the indexes outside `0..count`.
fn filterIndexes(gpa: Allocator, indexes: []const i64, count: usize) Allocator.Error![]usize {
    var result: std.ArrayList(usize) = .empty;
    errdefer result.deinit(gpa);
    try result.ensureTotalCapacity(gpa, indexes.len);
    for (indexes) |index| {
        if (index >= 0 and index < @as(i64, @intCast(count))) {
            result.appendAssumeCapacity(@intCast(index));
        }
    }
    return result.toOwnedSlice(gpa);
}

fn anyValid(indexes: []const i64, count: usize) bool {
    for (indexes) |index| {
        if (index >= 0 and index < @as(i64, @intCast(count))) return true;
    }
    return false;
}

/// `_match_indexes` result: the text is not index syntax at all, it is index
/// syntax Python cannot interpret (`raise AssertionError`), or the indexes.
const MatchedIndexes = union(enum) {
    not_indexes,
    malformed,
    ok: []i64,
};

/// `_match_indexes`: 0-based indexes of a target such as `1,2,5..7`.
///
/// The Python regex is `^(\d+)((?:\.\.\.?|,)\d+)*$` (`regex` module, Unicode
/// digits), then the captured token runs are split on `,`: every chunk is
/// either a single index (dropping `0`) or a `low..high` range (`low`/`high`
/// are 1-based and swapped when reversed).
fn matchIndexes(gpa: Allocator, target: []const u8) Allocator.Error!MatchedIndexes {
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(gpa);

    var i: usize = 0;
    while (true) {
        const end = digitsEnd(target, i);
        if (end == i) return .not_indexes;
        try tokens.append(gpa, target[i..end]);
        i = end;
        if (i == target.len) break;

        if (std.mem.startsWith(u8, target[i..], "...")) {
            try tokens.append(gpa, target[i .. i + 3]);
            i += 3;
        } else if (std.mem.startsWith(u8, target[i..], "..")) {
            try tokens.append(gpa, target[i .. i + 2]);
            i += 2;
        } else if (target[i] == ',') {
            try tokens.append(gpa, target[i .. i + 1]);
            i += 1;
        } else {
            return .not_indexes;
        }
    }

    var result: std.ArrayList(i64) = .empty;
    errdefer result.deinit(gpa);

    var chunk: std.ArrayList([]const u8) = .empty;
    defer chunk.deinit(gpa);

    var chunk_start: usize = 0;
    while (true) {
        var chunk_end = chunk_start;
        while (chunk_end < tokens.items.len and !std.mem.eql(u8, tokens.items[chunk_end], ",")) chunk_end += 1;

        chunk.clearRetainingCapacity();
        try chunk.appendSlice(gpa, tokens.items[chunk_start..chunk_end]);

        switch (chunk.items.len) {
            1 => {
                const value = parseIndex(chunk.items[0]) orelse return .malformed;
                const index = value - 1;
                if (index != -1) try result.append(gpa, index);
            },
            3 => {
                const low_value = parseIndex(chunk.items[0]) orelse return .malformed;
                const high_value = parseIndex(chunk.items[2]) orelse return .malformed;
                var low = low_value - 1;
                var high = high_value - 1;
                if (low > high) {
                    const swap = low;
                    low = high;
                    high = swap;
                }
                var value = low;
                while (value <= high) : (value += 1) try result.append(gpa, value);
            },
            else => return .malformed,
        }

        if (chunk_end == tokens.items.len) break;
        chunk_start = chunk_end + 1;
    }

    return .{ .ok = try result.toOwnedSlice(gpa) };
}

/// End of a `\d+` run (Unicode decimal digits) starting at `pos`.
fn digitsEnd(text: []const u8, pos: usize) usize {
    var view = std.unicode.Utf8View.init(text[pos..]) catch return pos;
    var it = view.iterator();
    var end = pos;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch break;
        if (digitValue(cp) == null) break;
        end += slice.len;
    }
    return end;
}

fn digitValue(cp: u21) ?u8 {
    const table = &ass_tags.unicode_tables.decimal_digits;
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const entry = table[mid];
        if (cp < entry.first) {
            hi = mid;
        } else if (cp > entry.last) {
            lo = mid + 1;
        } else {
            return @intCast(@as(u32, entry.value) + (cp - entry.first));
        }
    }
    return null;
}

/// `int(text)` for a run of Unicode decimal digits.
fn parseIndex(text: []const u8) ?i64 {
    var view = std.unicode.Utf8View.init(text) catch return null;
    var it = view.iterator();
    var value: i64 = 0;
    var seen = false;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch return null;
        const digit = digitValue(cp) orelse return null;
        value = std.math.mul(i64, value, 10) catch return null;
        value = std.math.add(i64, value, digit) catch return null;
        seen = true;
    }
    return if (seen) value else null;
}
