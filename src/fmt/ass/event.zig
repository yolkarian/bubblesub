//! ASS events (port of `ass_event.py`, `ass_event_list.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const list = @import("list.zig");
const tabular = @import("tabular.zig");
const util = @import("util.zig");

/// ASS event (subtitle, comment etc.).
///
/// The text fields (`style_name`, `actor`, `text`, `note`, `effect`) are owned
/// by the event and reallocated by their setters. Events are heap allocated and
/// owned by an `EventList`, which maintains `parent` and `index`; `parent`
/// is the back-pointer used to notify the list about modifications.
pub const Event = struct {
    const Self = @This();

    gpa: Allocator,
    start: i64 = 0,
    end: i64 = 0,
    style_name: []const u8 = "",
    actor: []const u8 = "",
    text: []const u8 = "",
    note: []const u8 = "",
    effect: []const u8 = "",
    layer: i32 = 0,
    margin_left: i32 = 0,
    margin_right: i32 = 0,
    margin_vertical: i32 = 0,
    is_comment: bool = false,

    parent: ?*EventList = null,
    index: usize = 0,

    /// Number of active `beginUpdate` calls, and whether anything changed
    /// since the outermost one.
    update_depth: u32 = 0,
    dirty: bool = false,

    /// Field values used to construct an event.
    pub const Fields = struct {
        start: i64 = 0,
        end: i64 = 0,
        style_name: []const u8 = "",
        actor: []const u8 = "",
        text: []const u8 = "",
        note: []const u8 = "",
        effect: []const u8 = "",
        layer: i32 = 0,
        margin_left: i32 = 0,
        margin_right: i32 = 0,
        margin_vertical: i32 = 0,
        is_comment: bool = false,
    };

    /// Creates a detached event, copying the strings and normalizing newlines
    /// in `text` and `note` (`\n` becomes `\N`).
    pub fn create(gpa: Allocator, fields: Fields) Allocator.Error!*Self {
        const self = try gpa.create(Self);
        self.* = .{
            .gpa = gpa,
            .start = fields.start,
            .end = fields.end,
            .layer = fields.layer,
            .margin_left = fields.margin_left,
            .margin_right = fields.margin_right,
            .margin_vertical = fields.margin_vertical,
            .is_comment = fields.is_comment,
        };
        errdefer gpa.destroy(self);
        self.style_name = try gpa.dupe(u8, fields.style_name);
        errdefer gpa.free(self.style_name);
        self.actor = try gpa.dupe(u8, fields.actor);
        errdefer gpa.free(self.actor);
        self.text = try normalizeNewlines(gpa, fields.text);
        errdefer gpa.free(self.text);
        self.note = try normalizeNewlines(gpa, fields.note);
        errdefer gpa.free(self.note);
        self.effect = try gpa.dupe(u8, fields.effect);
        return self;
    }

    /// Frees the event and its strings. Only events not owned by a list (or
    /// already detached from it) may be destroyed.
    pub fn destroy(self: *Self) void {
        const gpa = self.gpa;
        gpa.free(self.style_name);
        gpa.free(self.actor);
        gpa.free(self.text);
        gpa.free(self.note);
        gpa.free(self.effect);
        self.parent = null;
        self.index = 0;
        gpa.destroy(self);
    }

    /// Creates a detached copy (Python's `copy(event)`).
    pub fn clone(self: *const Self, gpa: Allocator) Allocator.Error!*Self {
        return Self.create(gpa, .{
            .start = self.start,
            .end = self.end,
            .style_name = self.style_name,
            .actor = self.actor,
            .text = self.text,
            .note = self.note,
            .effect = self.effect,
            .layer = self.layer,
            .margin_left = self.margin_left,
            .margin_right = self.margin_right,
            .margin_vertical = self.margin_vertical,
            .is_comment = self.is_comment,
        });
    }

    /// Field-wise equality, ignoring the parent list, the index and pending
    /// batched updates.
    pub fn eql(a: *const Self, b: *const Self) bool {
        return a.start == b.start and
            a.end == b.end and
            std.mem.eql(u8, a.style_name, b.style_name) and
            std.mem.eql(u8, a.actor, b.actor) and
            std.mem.eql(u8, a.text, b.text) and
            std.mem.eql(u8, a.note, b.note) and
            std.mem.eql(u8, a.effect, b.effect) and
            a.layer == b.layer and
            a.margin_left == b.margin_left and
            a.margin_right == b.margin_right and
            a.margin_vertical == b.margin_vertical and
            a.is_comment == b.is_comment;
    }

    /// Duration in milliseconds.
    pub fn duration(self: *const Self) i64 {
        return self.end - self.start;
    }

    /// Index within the parent list, starting at 1 (Python's `number`).
    pub fn number(self: *const Self) usize {
        return self.index + 1;
    }

    pub fn prev(self: *const Self) ?*Event {
        const parent = self.parent orelse return null;
        if (self.index == 0 or self.index >= parent.len()) return null;
        return parent.get(self.index - 1);
    }

    pub fn next(self: *const Self) ?*Event {
        const parent = self.parent orelse return null;
        if (self.index + 1 >= parent.len()) return null;
        return parent.get(self.index + 1);
    }

    // -- setters ----------------------------------------------------------

    pub fn setStart(self: *Self, value: i64) void {
        if (self.start == value) return;
        self.start = value;
        self.afterChange();
    }

    pub fn setEnd(self: *Self, value: i64) void {
        if (self.end == value) return;
        self.end = value;
        self.afterChange();
    }

    pub fn setLayer(self: *Self, value: i32) void {
        if (self.layer == value) return;
        self.layer = value;
        self.afterChange();
    }

    pub fn setMarginLeft(self: *Self, value: i32) void {
        if (self.margin_left == value) return;
        self.margin_left = value;
        self.afterChange();
    }

    pub fn setMarginRight(self: *Self, value: i32) void {
        if (self.margin_right == value) return;
        self.margin_right = value;
        self.afterChange();
    }

    pub fn setMarginVertical(self: *Self, value: i32) void {
        if (self.margin_vertical == value) return;
        self.margin_vertical = value;
        self.afterChange();
    }

    pub fn setComment(self: *Self, value: bool) void {
        if (self.is_comment == value) return;
        self.is_comment = value;
        self.afterChange();
    }

    pub fn setText(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setNormalized(&self.text, value);
    }

    pub fn setNote(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setNormalized(&self.note, value);
    }

    pub fn setActor(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setString(&self.actor, value);
    }

    pub fn setStyleName(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setString(&self.style_name, value);
    }

    pub fn setEffect(self: *Self, value: []const u8) Allocator.Error!void {
        try self.setString(&self.effect, value);
    }

    fn setNormalized(self: *Self, field: *[]const u8, value: []const u8) Allocator.Error!void {
        const normalized = try normalizeNewlines(self.gpa, value);
        if (std.mem.eql(u8, field.*, normalized)) {
            self.gpa.free(normalized);
            return;
        }
        self.gpa.free(field.*);
        field.* = normalized;
        self.afterChange();
    }

    fn setString(self: *Self, field: *[]const u8, value: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, field.*, value)) return;
        const owned = try self.gpa.dupe(u8, value);
        self.gpa.free(field.*);
        field.* = owned;
        self.afterChange();
    }

    // -- change batching --------------------------------------------------

    /// Starts batching: property changes are applied immediately, but
    /// listeners are notified only by the outermost `endUpdate`.
    pub fn beginUpdate(self: *Self) void {
        self.update_depth += 1;
    }

    /// Ends batching; notifies listeners once if anything changed.
    pub fn endUpdate(self: *Self) void {
        if (self.update_depth == 0) return;
        self.update_depth -= 1;
        if (self.update_depth != 0) return;
        if (self.dirty) {
            self.dirty = false;
            self.emitChanged();
        }
    }

    fn afterChange(self: *Self) void {
        if (self.update_depth != 0) {
            self.dirty = true;
            return;
        }
        self.emitChanged();
    }

    fn emitChanged(self: *Self) void {
        if (self.parent) |parent| parent.notifyModified(self);
    }
};

/// Replaces `\n` with `\N` (Python's `str.replace("\n", "\\N")`).
pub fn normalizeNewlines(gpa: Allocator, value: []const u8) Allocator.Error![]u8 {
    var count: usize = 0;
    for (value) |c| {
        if (c == '\n') count += 1;
    }
    if (count == 0) return gpa.dupe(u8, value);
    const out = try gpa.alloc(u8, value.len + count);
    var i: usize = 0;
    for (value) |c| {
        if (c == '\n') {
            out[i] = '\\';
            out[i + 1] = 'N';
            i += 2;
        } else {
            out[i] = c;
            i += 1;
        }
    }
    return out;
}

/// `Format:` line of the events section.
pub const header_line = "Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text";

/// ASS events container.
pub const EventList = list.ItemList(Event, EventHooks);

/// Table hooks for `EventList`.
pub const EventHooks = struct {
    pub const default_name = "Events";

    pub fn isLinked(item: *const Event) bool {
        return item.parent != null;
    }

    pub fn link(item: *Event, parent: *EventList) void {
        item.parent = parent;
    }

    pub fn unlink(item: *Event) void {
        item.parent = null;
        item.index = 0;
    }

    pub fn setIndex(item: *Event, index: usize) void {
        item.index = index;
    }

    pub fn destroy(item: *Event) void {
        item.destroy();
    }

    pub fn eql(a: *const Event, b: *const Event) bool {
        return Event.eql(a, b);
    }

    pub fn produceHeader(w: *std.Io.Writer, events_list: *EventList) std.Io.Writer.Error!void {
        _ = events_list;
        try w.writeAll(header_line);
    }

    pub fn produceRow(w: *std.Io.Writer, item: *const Event) std.Io.Writer.Error!void {
        try w.writeAll(if (item.is_comment) "Comment: " else "Dialogue: ");
        try w.print("{d},", .{item.layer});
        try util.msToAssTimestamp(w, item.start);
        try w.writeByte(',');
        try util.msToAssTimestamp(w, item.end);
        try w.writeByte(',');
        try tabular.writeCommaEscaped(w, item.style_name);
        try w.writeByte(',');
        try tabular.writeCommaEscaped(w, item.actor);
        try w.print(",{d},{d},{d},", .{ item.margin_left, item.margin_right, item.margin_vertical });
        try tabular.writeCommaEscaped(w, item.effect);
        try w.writeByte(',');

        // `Text` is the last column, so it may contain commas verbatim.
        try w.print("{{TIME:{d},{d}}}", .{ item.start, item.end });
        try w.writeAll(item.text);
        if (item.note.len != 0) {
            try w.writeAll("{NOTE:");
            try util.writeEscapedAssTag(w, item.note);
            try w.writeByte('}');
        }
    }

    pub fn consumeRow(events: *EventList, row: tabular.Row, msg: *errors.Message) !void {
        const gpa = events.gpa;
        const item_type = row.item_type;
        if (!std.mem.eql(u8, item_type, "Comment") and !std.mem.eql(u8, item_type, "Dialogue")) {
            msg.set("unknown event type: \"{s}\"", .{item_type});
            return error.BadData;
        }

        var text = try gpa.dupe(u8, try row.require(msg, "Text"));
        errdefer gpa.free(text);
        var note: []const u8 = "";

        // `{NOTE:…}` is stripped from the text and unescaped into `note`.
        if (findNoteTag(text)) |tag| {
            note = try util.unescapeAssTag(gpa, tag.body);
            errdefer gpa.free(note);
            const remainder = try std.mem.concat(gpa, u8, &.{ text[0..tag.start], text[tag.end..] });
            gpa.free(text);
            text = remainder;
        }

        // ASS timestamps only have centisecond precision.
        const raw_start = try row.require(msg, "Start");
        var start = util.assTimestampToMs(raw_start) catch {
            msg.set("invalid timestamp: '{s}'", .{raw_start});
            return error.BadData;
        };
        const raw_end = try row.require(msg, "End");
        var end = util.assTimestampToMs(raw_end) catch {
            msg.set("invalid timestamp: '{s}'", .{raw_end});
            return error.BadData;
        };

        // Refine the times down to millisecond precision using the novelty
        // `{TIME:…}` tag, but only if the times match the regular ASS times.
        // This is so that subtitle times modified outside of bubblesub with
        // editors that do not write the novelty tag are not overwritten.
        if (findTimeTag(text)) |tag| {
            // Python compares bignums; saturating subtraction keeps the same
            // decision without wrapping.
            const start_delta = tag.start_ms -| start;
            if (tag.start_ms >= start and start_delta < 10) start = tag.start_ms;
            const end_delta = tag.end_ms -| end;
            if (tag.end_ms >= end and end_delta < 10) end = tag.end_ms;
            const remainder = try std.mem.concat(gpa, u8, &.{ text[0..tag.start], text[tag.end..] });
            gpa.free(text);
            text = remainder;
        }

        const event = try Event.create(gpa, .{
            .start = start,
            .end = end,
            .style_name = try row.require(msg, "Style"),
            .actor = try row.require(msg, "Name"),
            .text = text,
            .note = note,
            .effect = try row.require(msg, "Effect"),
            .layer = try parseInt(msg, i32, try row.require(msg, "Layer")),
            .margin_left = try parseInt(msg, i32, try row.require(msg, "MarginL")),
            .margin_right = try parseInt(msg, i32, try row.require(msg, "MarginR")),
            .margin_vertical = try parseInt(msg, i32, try row.require(msg, "MarginV")),
            .is_comment = std.mem.eql(u8, item_type, "Comment"),
        });
        errdefer event.destroy();

        // `create` copied the buffers.
        gpa.free(text);
        gpa.free(note);
        try events.append(event);
    }
};

/// A matched `{…}` tag within an event text: `text[start..end]` is the tag.
const TagMatch = struct {
    start: usize,
    end: usize,
    body: []const u8 = "",
    start_ms: i64 = 0,
    end_ms: i64 = 0,
};

/// Python's `re.search(r"{NOTE:(?P<note>[^}]*)}", text)`.
fn findNoteTag(text: []const u8) ?TagMatch {
    const at = std.mem.indexOf(u8, text, "{NOTE:") orelse return null;
    const body_start = at + "{NOTE:".len;
    const close = std.mem.indexOfScalarPos(u8, text, body_start, '}') orelse return null;
    return .{ .start = at, .end = close + 1, .body = text[body_start..close] };
}

/// Python's `re.search(r"{TIME:(?P<start>-?\d+),(?P<end>-?\d+)}", text)`.
fn findTimeTag(text: []const u8) ?TagMatch {
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, text, search_from, "{TIME:")) |at| {
        var i = at + "{TIME:".len;
        const start_ms = scanSignedInt(text, &i) orelse {
            search_from = i;
            continue;
        };
        if (i >= text.len or text[i] != ',') {
            search_from = i;
            continue;
        }
        i += 1;
        const end_ms = scanSignedInt(text, &i) orelse {
            search_from = i;
            continue;
        };
        if (i >= text.len or text[i] != '}') {
            search_from = i;
            continue;
        }
        return .{
            .start = at,
            .end = i + 1,
            .body = text[at .. i + 1],
            .start_ms = start_ms,
            .end_ms = end_ms,
        };
    }
    return null;
}

/// Scans `-?\d+` at `*index`, saturating on overflow like a bignum comparison
/// would behave for our purposes.
fn scanSignedInt(text: []const u8, index: *usize) ?i64 {
    var i = index.*;
    const negative = i < text.len and text[i] == '-';
    if (negative) i += 1;
    const digits_start = i;
    var magnitude: u64 = 0;
    var overflow = false;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
        const digit: u64 = text[i] - '0';
        if (!overflow) {
            magnitude = std.math.mul(u64, magnitude, 10) catch blk: {
                overflow = true;
                break :blk std.math.maxInt(u64);
            };
            magnitude = std.math.add(u64, magnitude, digit) catch blk: {
                overflow = true;
                break :blk std.math.maxInt(u64);
            };
        }
    }
    if (i == digits_start) return null;
    index.* = i;
    const limit: u64 = if (negative) @as(u64, std.math.maxInt(i64)) + 1 else std.math.maxInt(i64);
    const clamped = @min(magnitude, limit);
    const signed: i64 = if (negative)
        -(std.math.cast(i64, clamped) orelse std.math.minInt(i64))
    else
        std.math.cast(i64, clamped) orelse std.math.maxInt(i64);
    return signed;
}

/// Python's `int(text)` truncated/saturated to `T`, with Python's error
/// message recorded on failure.
fn parseInt(msg: *errors.Message, comptime T: type, text: []const u8) error{BadData}!T {
    const value = util.pyInt(text, 10) catch {
        util.setPyIntError(msg, text, 10);
        return error.BadData;
    };
    return std.math.cast(T, value) orelse
        if (value < 0) std.math.minInt(T) else std.math.maxInt(T);
}

const testing = std.testing;

test "event defaults and normalization" {
    const gpa = testing.allocator;
    const event = try Event.create(gpa, .{});
    defer event.destroy();
    try testing.expectEqualStrings("", event.text);
    try testing.expectEqualStrings("", event.note);
    try testing.expectEqual(@as(i64, 0), event.duration());
    try testing.expectEqual(@as(usize, 1), event.number());

    try event.setText("line 1\nline 2");
    try testing.expectEqualStrings("line 1\\Nline 2", event.text);
    try event.setNote("note 1\nnote 2");
    try testing.expectEqualStrings("note 1\\Nnote 2", event.note);
}

test "event setters notify the parent list" {
    var events = EventList.init(testing.allocator);
    defer events.deinit();

    const Rec = struct {
        seen: std.ArrayList(usize) = .empty,
        fn onModified(self: *@This(), index: usize) void {
            self.seen.append(testing.allocator, index) catch unreachable;
        }
        fn deinit(self: *@This()) void {
            self.seen.deinit(testing.allocator);
        }
    };
    var rec: Rec = .{};
    defer rec.deinit();
    try events.item_modified.connect(testing.allocator, &rec, Rec.onModified);

    const event = try Event.create(testing.allocator, .{});
    try events.append(event);
    try event.setText("x");
    try event.setText("x");
    try testing.expectEqualSlices(usize, &.{0}, rec.seen.items);
}

test "batched updates notify once" {
    var events = EventList.init(testing.allocator);
    defer events.deinit();
    const Rec = struct {
        n: usize = 0,
        fn onChanged(self: *@This()) void {
            self.n += 1;
        }
    };
    var rec: Rec = .{};
    try events.changed.connect(testing.allocator, &rec, Rec.onChanged);

    const event = try Event.create(testing.allocator, .{});
    try events.append(event);
    rec.n = 0;

    event.beginUpdate();
    event.setStart(1);
    event.setEnd(2);
    try event.setText("x");
    event.beginUpdate();
    event.setLayer(3);
    event.endUpdate();
    try testing.expectEqual(@as(usize, 0), rec.n);
    event.endUpdate();
    try testing.expectEqual(@as(usize, 1), rec.n);

    event.setStart(5);
    try testing.expectEqual(@as(usize, 2), rec.n);
}

test "event equality and clone" {
    const gpa = testing.allocator;
    const a = try Event.create(gpa, .{ .start = 1, .end = 5, .text = "test" });
    defer a.destroy();
    const b = try Event.create(gpa, .{ .start = 1, .end = 5, .text = "test" });
    defer b.destroy();
    try testing.expect(Event.eql(a, b));
    try b.setText("changed");
    try testing.expect(!Event.eql(a, b));

    const copy = try a.clone(gpa);
    defer copy.destroy();
    try testing.expect(Event.eql(a, copy));
    try testing.expect(copy.parent == null);
}

test "prev next and duration" {
    var events = EventList.init(testing.allocator);
    defer events.deinit();
    const e1 = try Event.create(testing.allocator, .{ .start = 1, .end = 5 });
    const e2 = try Event.create(testing.allocator, .{ .start = 10, .end = 15 });
    const e3 = try Event.create(testing.allocator, .{ .start = 20, .end = 30 });
    try events.extend(&.{ e1, e2, e3 });

    try testing.expect(e1.prev() == null);
    try testing.expect(e1.next() == e2);
    try testing.expect(e2.prev() == e1);
    try testing.expect(e2.next() == e3);
    try testing.expect(e3.prev() == e2);
    try testing.expect(e3.next() == null);
    try testing.expectEqual(@as(i64, 4), e1.duration());
    try testing.expectEqual(@as(usize, 2), e2.number());

    const detached = try Event.create(testing.allocator, .{});
    defer detached.destroy();
    try testing.expect(detached.prev() == null);
    try testing.expect(detached.next() == null);
}

test "event row production" {
    var events = EventList.init(testing.allocator);
    defer events.deinit();
    try events.append(try Event.create(testing.allocator, .{
        .layer = 2,
        .start = 3000,
        .end = 4000,
        .style_name = "Fancy",
        .actor = "Bob",
        .margin_left = 10,
        .margin_right = 20,
        .margin_vertical = 30,
        .effect = "fx",
        .text = "Second line",
        .is_comment = true,
    }));

    const text = try events.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "[Events]\n" ++ header_line ++ "\n" ++
            "Comment: 2,0:00:03.00,0:00:04.00,Fancy,Bob,10,20,30,fx,{TIME:3000,4000}Second line\n",
        text,
    );
}

test "time tag refinement" {
    const refined = findTimeTag("{TIME:13941,15619}refined").?;
    try testing.expectEqual(@as(i64, 13941), refined.start_ms);
    try testing.expectEqual(@as(i64, 15619), refined.end_ms);
    try testing.expectEqualStrings("{TIME:13941,15619}", refined.body);
    try testing.expectEqualStrings("refined", "{TIME:13941,15619}refined"[refined.end..]);

    try testing.expect(findTimeTag("{TIME:5,7}") != null);
    try testing.expect(findTimeTag("{TIME:-5,-7}") != null);
    try testing.expect(findTimeTag("{TIME:5}") == null);
    try testing.expect(findTimeTag("{TIME:5,7") == null);
    try testing.expect(findTimeTag("{TIME:a,7}") == null);

    // A malformed first tag must not hide a valid later one (regex search).
    const later = findTimeTag("{TIME:x} {TIME:5,7}").?;
    try testing.expectEqual(@as(i64, 5), later.start_ms);
    try testing.expectEqual(@as(usize, 9), later.start);
}

test "note tag search" {
    const tag = findNoteTag("Ako!{NOTE:\u{30a2}\u{30b3}}").?;
    try testing.expectEqualStrings("\u{30a2}\u{30b3}", tag.body);
    try testing.expectEqualStrings("Ako!", "Ako!{NOTE:\u{30a2}\u{30b3}}"[0..tag.start]);
    try testing.expect(findNoteTag("{NOTE:unterminated") == null);
    try testing.expectEqualStrings("a", findNoteTag("{NOTE:a}tail").?.body);
}
