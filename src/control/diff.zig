//! What a command changed, computed from the serialized document before and
//! after it ran (the same text the undo stack stores).
//!
//! Working on the text rather than on list signals makes the result exact no
//! matter how the command edited the file — plugins and undo included — and
//! it maps cleanly to indexes: an ASS event is one line of the `[Events]`
//! section, so aligning the two event-line lists gives the inserted, removed
//! and modified events.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Changes = struct {
    /// 1-based indexes of new events, in the document after the change.
    events_inserted: []const usize = &.{},
    /// 1-based indexes of changed events, in the document after the change.
    events_modified: []const usize = &.{},
    /// 1-based indexes of deleted events, in the document before the change.
    events_removed: []const usize = &.{},
    /// For every entry of `events_modified`: its 1-based index before.
    events_modified_before: []const usize = &.{},
    styles_added: []const []const u8 = &.{},
    styles_removed: []const []const u8 = &.{},
    styles_modified: []const []const u8 = &.{},
    /// Script info keys that were added, removed or changed.
    info: []const []const u8 = &.{},

    pub fn eventsChanged(self: *const Changes) bool {
        return self.events_inserted.len + self.events_modified.len + self.events_removed.len > 0;
    }

    pub fn isEmpty(self: *const Changes) bool {
        return !self.eventsChanged() and self.styles_added.len == 0 and
            self.styles_removed.len == 0 and self.styles_modified.len == 0 and self.info.len == 0;
    }
};

/// Above this many cells the event alignment falls back to pairing lines in
/// order; a full sort or a reload changes everything anyway.
const max_alignment_cells: usize = 1_000_000;

/// Compares two serialized documents. Everything is allocated in `arena`.
pub fn compute(arena: Allocator, before: []const u8, after: []const u8) Allocator.Error!Changes {
    if (std.mem.eql(u8, before, after)) return .{};
    const old = try Sections.parse(arena, before);
    const new = try Sections.parse(arena, after);

    var changes: Changes = .{};
    try diffEvents(arena, old.events.items, new.events.items, &changes);
    try diffStyles(arena, old.styles.items, new.styles.items, &changes);
    changes.info = try diffInfo(arena, old.info.items, new.info.items);
    return changes;
}

const KeyedLine = struct { key: []const u8, line: []const u8 };

/// The lines of the three sections the CLI reports on.
const Sections = struct {
    events: std.ArrayList([]const u8) = .empty,
    styles: std.ArrayList(KeyedLine) = .empty,
    info: std.ArrayList(KeyedLine) = .empty,

    fn parse(arena: Allocator, text: []const u8) Allocator.Error!Sections {
        var result: Sections = .{};
        const Section = enum { other, info, styles, events };
        var section: Section = .other;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len > 0 and line[0] == '[') {
                const name = std.mem.trim(u8, line, "[] \t");
                section = if (std.ascii.eqlIgnoreCase(name, "Script Info"))
                    .info
                else if (std.ascii.eqlIgnoreCase(name, "V4+ Styles") or std.ascii.eqlIgnoreCase(name, "V4 Styles"))
                    .styles
                else if (std.ascii.eqlIgnoreCase(name, "Events"))
                    .events
                else
                    .other;
                continue;
            }
            switch (section) {
                .other => {},
                .events => if (std.mem.startsWith(u8, line, "Dialogue:") or std.mem.startsWith(u8, line, "Comment:")) {
                    try result.events.append(arena, line);
                },
                .styles => if (std.mem.startsWith(u8, line, "Style:")) {
                    const body = std.mem.trimStart(u8, line["Style:".len..], " ");
                    const end = std.mem.findScalar(u8, body, ',') orelse body.len;
                    try result.styles.append(arena, .{ .key = body[0..end], .line = line });
                },
                .info => {
                    if (line.len == 0 or line[0] == ';') continue;
                    const colon = std.mem.findScalar(u8, line, ':') orelse continue;
                    try result.info.append(arena, .{ .key = line[0..colon], .line = line });
                },
            }
        }
        return result;
    }
};

fn diffEvents(arena: Allocator, old: []const []const u8, new: []const []const u8, changes: *Changes) Allocator.Error!void {
    var prefix: usize = 0;
    while (prefix < old.len and prefix < new.len and std.mem.eql(u8, old[prefix], new[prefix])) prefix += 1;
    var suffix: usize = 0;
    while (suffix < old.len - prefix and suffix < new.len - prefix and
        std.mem.eql(u8, old[old.len - 1 - suffix], new[new.len - 1 - suffix])) suffix += 1;

    const a = old[prefix .. old.len - suffix];
    const b = new[prefix .. new.len - suffix];
    if (a.len == 0 and b.len == 0) return;

    var inserted: std.ArrayList(usize) = .empty;
    var removed: std.ArrayList(usize) = .empty;
    var modified: std.ArrayList(usize) = .empty;
    var modified_before: std.ArrayList(usize) = .empty;

    // An edit script over `a`/`b`: runs of removed and inserted lines between
    // matches. A removed line facing an inserted one in the same run is a
    // modification.
    const Op = enum { keep, remove, insert };
    var ops: std.ArrayList(Op) = .empty;
    if (a.len * b.len <= max_alignment_cells) {
        // Longest common subsequence, suffix form: lcs[i][j] for a[i..], b[j..].
        const width = b.len + 1;
        const lcs = try arena.alloc(u32, (a.len + 1) * width);
        @memset(lcs, 0);
        var i = a.len;
        while (i > 0) {
            i -= 1;
            var j = b.len;
            while (j > 0) {
                j -= 1;
                lcs[i * width + j] = if (std.mem.eql(u8, a[i], b[j]))
                    lcs[(i + 1) * width + j + 1] + 1
                else
                    @max(lcs[(i + 1) * width + j], lcs[i * width + j + 1]);
            }
        }
        i = 0;
        var j: usize = 0;
        while (i < a.len or j < b.len) {
            if (i < a.len and j < b.len and std.mem.eql(u8, a[i], b[j])) {
                try ops.append(arena, .keep);
                i += 1;
                j += 1;
            } else if (j == b.len or (i < a.len and lcs[(i + 1) * width + j] >= lcs[i * width + j + 1])) {
                try ops.append(arena, .remove);
                i += 1;
            } else {
                try ops.append(arena, .insert);
                j += 1;
            }
        }
    } else {
        const paired = @min(a.len, b.len);
        for (0..paired) |_| {
            try ops.append(arena, .remove);
            try ops.append(arena, .insert);
        }
        for (paired..a.len) |_| try ops.append(arena, .remove);
        for (paired..b.len) |_| try ops.append(arena, .insert);
    }

    // Walk the script run by run; `oi`/`ni` are positions in `a`/`b`.
    var oi: usize = 0;
    var ni: usize = 0;
    var k: usize = 0;
    while (k < ops.items.len) {
        if (ops.items[k] == .keep) {
            oi += 1;
            ni += 1;
            k += 1;
            continue;
        }
        var run_removed: usize = 0;
        var run_inserted: usize = 0;
        while (k < ops.items.len and ops.items[k] != .keep) : (k += 1) {
            if (ops.items[k] == .remove) run_removed += 1 else run_inserted += 1;
        }
        const pairs = @min(run_removed, run_inserted);
        for (0..pairs) |p| {
            try modified.append(arena, prefix + ni + p + 1);
            try modified_before.append(arena, prefix + oi + p + 1);
        }
        for (pairs..run_removed) |p| try removed.append(arena, prefix + oi + p + 1);
        for (pairs..run_inserted) |p| try inserted.append(arena, prefix + ni + p + 1);
        oi += run_removed;
        ni += run_inserted;
    }

    changes.events_inserted = inserted.items;
    changes.events_removed = removed.items;
    changes.events_modified = modified.items;
    changes.events_modified_before = modified_before.items;
}

fn findKey(lines: []const KeyedLine, key: []const u8) ?[]const u8 {
    for (lines) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry.line;
    }
    return null;
}

fn diffStyles(arena: Allocator, old: []const KeyedLine, new: []const KeyedLine, changes: *Changes) Allocator.Error!void {
    var added: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var modified: std.ArrayList([]const u8) = .empty;
    for (new) |entry| {
        if (findKey(old, entry.key)) |line| {
            if (!std.mem.eql(u8, line, entry.line)) try modified.append(arena, entry.key);
        } else try added.append(arena, entry.key);
    }
    for (old) |entry| {
        if (findKey(new, entry.key) == null) try removed.append(arena, entry.key);
    }
    changes.styles_added = added.items;
    changes.styles_removed = removed.items;
    changes.styles_modified = modified.items;
}

fn diffInfo(arena: Allocator, old: []const KeyedLine, new: []const KeyedLine) Allocator.Error![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    for (new) |entry| {
        const line = findKey(old, entry.key);
        if (line == null or !std.mem.eql(u8, line.?, entry.line)) try keys.append(arena, entry.key);
    }
    for (old) |entry| {
        if (findKey(new, entry.key) == null) try keys.append(arena, entry.key);
    }
    return keys.items;
}

const testing = std.testing;

fn document(comptime events: []const []const u8) []const u8 {
    comptime var text: []const u8 = "[Script Info]\nScriptType: v4.00+\n\n[V4+ Styles]\n" ++
        "Format: Name,Fontname\nStyle: Default,Arial\n\n[Events]\nFormat: Layer,Text\n";
    inline for (events) |line| text = text ++ line ++ "\n";
    return text;
}

fn expectIndexes(expected: []const usize, actual: []const usize) !void {
    try testing.expectEqualSlices(usize, expected, actual);
}

test "identical documents have no changes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = document(&.{ "Dialogue: a", "Dialogue: b" });
    const changes = try compute(arena_state.allocator(), text, text);
    try testing.expect(changes.isEmpty());
}

test "one modified event" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const changes = try compute(
        arena_state.allocator(),
        document(&.{ "Dialogue: a", "Dialogue: b", "Dialogue: c" }),
        document(&.{ "Dialogue: a", "Dialogue: B", "Dialogue: c" }),
    );
    try expectIndexes(&.{2}, changes.events_modified);
    try expectIndexes(&.{2}, changes.events_modified_before);
    try expectIndexes(&.{}, changes.events_inserted);
    try expectIndexes(&.{}, changes.events_removed);
}

test "insertions and removals keep their own coordinates" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inserted = try compute(
        arena,
        document(&.{ "Dialogue: a", "Dialogue: c" }),
        document(&.{ "Dialogue: a", "Dialogue: b", "Dialogue: c", "Dialogue: d" }),
    );
    try expectIndexes(&.{ 2, 4 }, inserted.events_inserted);
    try expectIndexes(&.{}, inserted.events_modified);

    const removed = try compute(
        arena,
        document(&.{ "Dialogue: a", "Dialogue: b", "Dialogue: c" }),
        document(&.{"Dialogue: c"}),
    );
    try expectIndexes(&.{ 1, 2 }, removed.events_removed);
    try expectIndexes(&.{}, removed.events_inserted);
}

test "a split is one modified and one inserted event" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const changes = try compute(
        arena_state.allocator(),
        document(&.{ "Dialogue: x", "Dialogue: long", "Dialogue: y" }),
        document(&.{ "Dialogue: x", "Dialogue: lo", "Dialogue: ng", "Dialogue: y" }),
    );
    try expectIndexes(&.{2}, changes.events_modified);
    try expectIndexes(&.{3}, changes.events_inserted);
}

test "styles and script info" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const before =
        "[Script Info]\nTitle: x\nPlayResX: 640\n\n[V4+ Styles]\nStyle: Default,Arial\nStyle: Signs,Arial\n\n[Events]\n";
    const after =
        "[Script Info]\nTitle: y\nPlayResX: 640\nWrapStyle: 1\n\n[V4+ Styles]\nStyle: Default,Comic\nStyle: Top,Arial\n\n[Events]\n";
    const changes = try compute(arena_state.allocator(), before, after);
    try testing.expectEqual(@as(usize, 1), changes.styles_added.len);
    try testing.expectEqualStrings("Top", changes.styles_added[0]);
    try testing.expectEqualStrings("Signs", changes.styles_removed[0]);
    try testing.expectEqualStrings("Default", changes.styles_modified[0]);
    try testing.expectEqual(@as(usize, 2), changes.info.len);
    try testing.expectEqualStrings("Title", changes.info[0]);
    try testing.expectEqualStrings("WrapStyle", changes.info[1]);
    try testing.expect(!changes.eventsChanged());
}
