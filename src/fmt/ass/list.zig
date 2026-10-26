//! Generic observable, serializable table (port of
//! `observable_sequence_mixin.py` + `ass_base_tabular_section.py`).
//!
//! The Python original combines a `MutableSequence` that broadcasts change
//! events with a tabular-section serializer that knows how to turn items into
//! ASS lines. `ItemList` is that combination; `EventList`, `StyleList` and
//! `StringTable` are instantiations with item-specific `Hooks`.
//!
//! Items are always heap allocated and owned by exactly one list: inserting an
//! item records the list in the item (`parent`) so that mutating the item can
//! notify the list, exactly like the Python prototype. Because of that
//! back-pointer a list must live at a stable address: it may not be copied
//! once items have been inserted. `AssFile` therefore keeps its lists on the
//! heap.

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const tabular = @import("tabular.zig");
const util = @import("util.zig");

const Signal = @import("signal.zig").Signal;

/// Range of items affected by an insertion or removal.
pub const Range = struct { index: usize, count: usize };

/// Errors an item list can produce on top of allocation failure.
pub const ListError = error{
    /// The item already belongs to another list (or this one).
    ItemOwned,
    /// The item does not come from this list (returned by `getIndex`).
    NotInList,
};

/// Item-specific behaviour of a list instantiation.
pub fn ItemList(comptime T: type, comptime Hooks: type) type {
    return struct {
        const Self = @This();

        pub const Item = T;
        pub const Error = Allocator.Error || ListError || errors.Error;
        /// Errors of the parsing entry points (they never return `ListError`).
        pub const ParseError = Allocator.Error || errors.Error;

        gpa: Allocator,
        /// Section name as written in the `[…]` heading.
        name: []const u8 = Hooks.default_name,
        name_owned: bool = false,
        items: std.ArrayList(*T) = .empty,

        items_about_to_be_inserted: Signal(Range) = .{},
        items_inserted: Signal(Range) = .{},
        items_about_to_be_removed: Signal(Range) = .{},
        items_removed: Signal(Range) = .{},
        item_modified: Signal(usize) = .{},
        changed: Signal(void) = .{},

        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa };
        }

        /// Allocates the list itself, for owners that need a stable address.
        pub fn create(gpa: Allocator) Allocator.Error!*Self {
            const self = try gpa.create(Self);
            self.* = .{ .gpa = gpa };
            return self;
        }

        /// Destroys the items, the section name and the signals.
        pub fn deinit(self: *Self) void {
            for (self.items.items) |item| Hooks.destroy(item);
            self.items.deinit(self.gpa);
            self.items_about_to_be_inserted.deinit(self.gpa);
            self.items_inserted.deinit(self.gpa);
            self.items_about_to_be_removed.deinit(self.gpa);
            self.items_removed.deinit(self.gpa);
            self.item_modified.deinit(self.gpa);
            self.changed.deinit(self.gpa);
            if (self.name_owned) self.gpa.free(self.name);
            self.* = undefined;
        }

        /// Destroys a heap allocated list created with `create`.
        pub fn destroy(self: *Self) void {
            const gpa = self.gpa;
            self.deinit();
            gpa.destroy(self);
        }

        pub fn len(self: *const Self) usize {
            return self.items.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.items.items.len == 0;
        }

        /// The item at `index`; the caller must have checked the bounds.
        pub fn get(self: *const Self, index: usize) *T {
            return self.items.items[index];
        }

        /// All items in document order.
        pub fn slice(self: *const Self) []const *T {
            return self.items.items;
        }

        /// Index of an item, or `null` if it belongs to another list.
        pub fn getIndex(self: *const Self, item: *const T) ?usize {
            for (self.items.items, 0..) |candidate, i| {
                if (candidate == item) return i;
            }
            return null;
        }

        /// First item whose name matches, or `null`. Only available for item
        /// types that provide a `nameOf` hook (styles).
        pub fn getByName(self: *const Self, name: []const u8) ?*T {
            if (comptime !@hasDecl(Hooks, "nameOf")) @compileError(@typeName(T) ++ " has no names");
            return self.getByNameImpl(name);
        }

        fn getByNameImpl(self: *const Self, name: []const u8) ?*T {
            for (self.items.items) |item| {
                if (std.mem.eql(u8, Hooks.nameOf(item), name)) return item;
            }
            return null;
        }

        /// Index of the first item whose name matches, or `null`. Only
        /// available for item types that provide a `nameOf` hook (styles).
        pub fn getIndexByName(self: *const Self, name: []const u8) ?usize {
            if (comptime !@hasDecl(Hooks, "nameOf")) @compileError(@typeName(T) ++ " has no names");
            return self.getIndexByNameImpl(name);
        }

        fn getIndexByNameImpl(self: *const Self, name: []const u8) ?usize {
            for (self.items.items, 0..) |item, i| {
                if (std.mem.eql(u8, Hooks.nameOf(item), name)) return i;
            }
            return null;
        }

        /// Replaces the section name (the old one is freed if owned).
        pub fn setName(self: *Self, value: []const u8) Allocator.Error!void {
            const owned = try self.gpa.dupe(u8, value);
            if (self.name_owned) self.gpa.free(self.name);
            self.name = owned;
            self.name_owned = true;
        }

        /// Takes ownership of `item` and appends it.
        pub fn append(self: *Self, item: *T) Error!void {
            try self.insert(self.items.items.len, &.{item});
        }

        /// Takes ownership of the detached `new_items` and inserts them at
        /// `index` (clamped to the list length, like Python's `list.insert`).
        pub fn insert(self: *Self, index: usize, new_items: []const *T) Error!void {
            for (new_items) |item| {
                if (Hooks.isLinked(item)) return error.ItemOwned;
            }
            try self.insertDetached(index, new_items);
        }

        /// `insert` for items known to be detached; only allocation can fail.
        pub fn insertDetached(self: *Self, index: usize, new_items: []const *T) Allocator.Error!void {
            const at = @min(index, self.items.items.len);
            const range: Range = .{ .index = at, .count = new_items.len };
            self.items_about_to_be_inserted.emit(range);
            try self.items.insertSlice(self.gpa, at, new_items);
            for (new_items) |item| Hooks.link(item, self);
            self.reindex();
            self.items_inserted.emit(range);
            self.changed.emit({});
        }

        /// Appends a detached item; only allocation can fail.
        pub fn appendDetached(self: *Self, item: *T) Allocator.Error!void {
            try self.insertDetached(self.items.items.len, &.{item});
        }

        /// Appends many detached items (Python's `extend`).
        pub fn extend(self: *Self, new_items: []const *T) Error!void {
            try self.insert(self.items.items.len, new_items);
        }

        /// `extend` for items known to be detached; only allocation can fail.
        pub fn extendDetached(self: *Self, new_items: []const *T) Allocator.Error!void {
            try self.insertDetached(self.items.items.len, new_items);
        }

        /// Removes `count` items starting at `index`, destroying them.
        pub fn remove(self: *Self, index: usize, count: usize) void {
            const start = @min(index, self.items.items.len);
            const n = @min(count, self.items.items.len - start);
            const range: Range = .{ .index = start, .count = n };
            self.items_about_to_be_removed.emit(range);
            for (self.items.items[start..][0..n]) |item| {
                Hooks.unlink(item);
                Hooks.destroy(item);
            }
            self.items.replaceRangeAssumeCapacity(start, n, &.{});
            self.reindex();
            self.items_removed.emit(range);
            self.changed.emit({});
        }

        /// Detaches `count` items starting at `index` without destroying them
        /// (used for moves between lists). `out` must hold `count` pointers.
        pub fn take(self: *Self, index: usize, count: usize, out: []*T) void {
            std.debug.assert(out.len >= count);
            const start = @min(index, self.items.items.len);
            const n = @min(count, self.items.items.len - start);
            const range: Range = .{ .index = start, .count = n };
            self.items_about_to_be_removed.emit(range);
            @memcpy(out[0..n], self.items.items[start..][0..n]);
            for (out[0..n]) |item| Hooks.unlink(item);
            self.items.replaceRangeAssumeCapacity(start, n, &.{});
            self.reindex();
            self.items_removed.emit(range);
            self.changed.emit({});
        }

        /// Removes every item, destroying them.
        pub fn clear(self: *Self) void {
            if (self.items.items.len == 0) return;
            self.remove(0, self.items.items.len);
        }

        /// Python's `list[:] = new_items`: broadcasts the removal of the old
        /// items (which are destroyed) and the insertion of the new ones.
        pub fn replaceAll(self: *Self, new_items: []const *T) Error!void {
            for (new_items) |item| {
                if (Hooks.isLinked(item)) return error.ItemOwned;
            }
            try self.replaceAllDetached(new_items);
        }

        /// `replaceAll` for items known to be detached; only allocation can
        /// fail.
        pub fn replaceAllDetached(self: *Self, new_items: []const *T) Allocator.Error!void {
            const old_range: Range = .{ .index = 0, .count = self.items.items.len };
            const new_range: Range = .{ .index = 0, .count = new_items.len };
            self.items_about_to_be_removed.emit(old_range);
            self.items_about_to_be_inserted.emit(new_range);
            for (self.items.items) |item| {
                Hooks.unlink(item);
                Hooks.destroy(item);
            }
            self.items.clearRetainingCapacity();
            try self.items.appendSlice(self.gpa, new_items);
            for (new_items) |item| Hooks.link(item, self);
            self.reindex();
            self.items_removed.emit(old_range);
            self.items_inserted.emit(new_range);
            self.changed.emit({});
        }

        /// Called by items after a property changed.
        pub fn notifyModified(self: *Self, item: *const T) void {
            const index = self.getIndex(item) orelse return;
            self.item_modified.emit(index);
            self.changed.emit({});
        }

        fn reindex(self: *Self) void {
            for (self.items.items, 0..) |item, i| Hooks.setIndex(item, i);
        }

        // -- serialization --------------------------------------------------

        /// Writes the whole section, heading included, with a trailing
        /// newline (Python's `to_ass_string`).
        pub fn writeTo(self: *Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("[{s}]\n", .{self.name});
            try self.writeBody(w);
        }

        /// Writes the section body: the `Format:` line (if there is at least
        /// one item) and one line per item.
        pub fn writeBody(self: *Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.items.items.len == 0) return;
            try Hooks.produceHeader(w, self);
            try w.writeByte('\n');
            for (self.items.items) |item| {
                try Hooks.produceRow(w, item);
                try w.writeByte('\n');
            }
        }

        /// Returns the section text in a freshly allocated string holding
        /// `to_ass_string()` (trailing newline included).
        pub fn toAssString(self: *Self, gpa: Allocator) Allocator.Error![]u8 {
            var aw: std.Io.Writer.Allocating = .init(gpa);
            errdefer aw.deinit();
            self.writeTo(&aw.writer) catch return error.OutOfMemory;
            return aw.toOwnedSlice();
        }

        // -- parsing --------------------------------------------------------

        /// Populates the list from the lines of a section, the heading line
        /// included. Existing items are removed.
        pub fn consumeAssLines(self: *Self, lines: []const tabular.Line, diag: ?*errors.Diagnostic) ParseError!void {
            if (lines.len == 0) return errors.failNoLine(diag, "expected a header", .{});
            const heading = lines[0];
            const name = tabular.headingName(heading.text) orelse
                return errors.failLine(diag, heading.num, heading.text, "badly formatted header", .{});
            try self.setName(name);
            try self.consumeAssBodyLines(lines[1..], diag);
        }

        /// Populates the list from the body lines of a section.
        pub fn consumeAssBodyLines(self: *Self, lines: []const tabular.Line, diag: ?*errors.Diagnostic) ParseError!void {
            if (lines.len == 0) return errors.failNoLine(diag, "expected a table header", .{});

            var header = try tabular.parseHeader(self.gpa, lines[0], diag);
            defer header.deinit(self.gpa);
            var buffers = try tabular.RowBuffers.init(self.gpa, &header);
            defer buffers.deinit(self.gpa);

            self.clear();

            for (lines[1..]) |line| {
                const row = try tabular.parseRow(&header, line, &buffers, diag);
                var msg: errors.Message = .{};
                // `consumeRow` takes ownership of the newly created item and
                // never fails with `ItemOwned` (items are created detached).
                Hooks.consumeRow(self, row, &msg) catch |err| {
                    return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => errors.failLine(diag, line.num, line.text, "{s}", .{msg.text}),
                    };
                };
            }
        }

        /// Creates a heap allocated list from the text of a section (heading
        /// included), like `from_ass_string()`.
        ///
        /// The list is heap allocated because items point back at it; a list
        /// returned by value would leave those pointers dangling.
        pub fn fromAssString(gpa: Allocator, source: []const u8, diag: ?*errors.Diagnostic) ParseError!*Self {
            const result = try Self.create(gpa);
            errdefer result.destroy();
            try result.fromAssStringInto(source, diag);
            return result;
        }

        /// Populates `self` from the text of a section (heading included).
        /// `source` is split on `\n`; blank lines and lines starting with `;`
        /// are ignored.
        pub fn fromAssStringInto(self: *Self, source: []const u8, diag: ?*errors.Diagnostic) ParseError!void {
            var line_list: std.ArrayList(tabular.Line) = .empty;
            defer line_list.deinit(self.gpa);
            try collectLines(self.gpa, source, &line_list);
            try self.consumeAssLines(line_list.items, diag);
        }

        /// Item-wise equality of two lists (including the section name).
        pub fn eql(a: *const Self, b: *const Self) bool {
            if (!std.mem.eql(u8, a.name, b.name)) return false;
            if (a.items.items.len != b.items.items.len) return false;
            for (a.items.items, b.items.items) |lhs, rhs| {
                if (!Hooks.eql(lhs, rhs)) return false;
            }
            return true;
        }

        /// Renders the list in a caller provided buffer (must be large
        /// enough); the returned slice points into `buffer`.
        pub fn toAssStringBuf(self: *Self, buffer: []u8) []const u8 {
            var w = std.Io.Writer.fixed(buffer);
            self.writeTo(&w) catch {};
            return w.buffered();
        }
    };
}

/// Splits `source` into stripped, non-empty, non-comment lines with 1-based
/// numbering, like `AssBaseSection.from_ass_string` does.
pub fn collectLines(gpa: Allocator, source: []const u8, out: *std.ArrayList(tabular.Line)) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, source, '\n');
    var num: usize = 1;
    while (it.next()) |raw| : (num += 1) {
        var line = raw;
        if (line.len != 0 and line[0] == '\r') {
            line = line[1..];
        }
        line = util.strip(line);
        if (line.len == 0) continue;
        if (line[0] == ';') continue;
        try out.append(gpa, .{ .num = num, .text = line });
    }
}

const testing = std.testing;

const TestItem = struct {
    gpa: Allocator,
    parent: ?*TestList = null,
    index: usize = 0,
    value: i32,
    owned: bool = false,
    owned_value: []const u8 = "",

    fn create(gpa: Allocator, value: i32) Allocator.Error!*TestItem {
        const self = try gpa.create(TestItem);
        self.* = .{ .gpa = gpa, .value = value, .owned = true };
        return self;
    }

    fn destroy(self: *TestItem) void {
        if (!self.owned) return;
        self.gpa.free(self.owned_value);
        self.gpa.destroy(self);
    }

    fn eql(a: *const TestItem, b: *const TestItem) bool {
        return a.value == b.value;
    }

    fn setValue(self: *TestItem, value: i32) void {
        if (self.value == value) return;
        self.value = value;
        if (self.parent) |parent| parent.notifyModified(self);
    }

    fn hooks() type {
        return struct {
            pub const default_name = "Test";

            fn isLinked(item: *const TestItem) bool {
                return item.parent != null;
            }

            fn link(item: *TestItem, list: anytype) void {
                item.parent = list;
            }

            fn unlink(item: *TestItem) void {
                item.parent = null;
                item.index = 0;
            }

            fn setIndex(item: *TestItem, index: usize) void {
                item.index = index;
            }

            fn destroy(item: *TestItem) void {
                item.destroy();
            }

            fn eql(a: *const TestItem, b: *const TestItem) bool {
                return TestItem.eql(a, b);
            }

            pub fn produceHeader(w: *std.Io.Writer, test_list: *TestList) std.Io.Writer.Error!void {
                _ = test_list;
                try w.writeAll("Format: value");
            }

            fn produceRow(w: *std.Io.Writer, item: *const TestItem) std.Io.Writer.Error!void {
                try w.print("Item: {d}", .{item.value});
            }

            fn consumeRow(self: anytype, row: tabular.Row, msg: *errors.Message) !void {
                const raw = row.get("value") orelse {
                    msg.set("missing field \"value\"", .{});
                    return error.BadData;
                };
                const value = util.pyInt(raw, 10) catch {
                    util.setPyIntError(msg, raw, 10);
                    return error.BadData;
                };
                _ = try self.append(try TestItem.create(self.gpa, @intCast(value & 0xFFFF)));
            }
        };
    }
};

pub const TestList = ItemList(TestItem, TestItem.hooks());

const Recorder = struct {
    ranges: std.ArrayList(Range) = .empty,
    modified: std.ArrayList(usize) = .empty,
    changes: usize = 0,

    fn onRange(self: *Recorder, range: Range) void {
        self.ranges.append(testing.allocator, range) catch unreachable;
    }

    fn onModified(self: *Recorder, index: usize) void {
        self.modified.append(testing.allocator, index) catch unreachable;
    }

    fn onChanged(self: *Recorder) void {
        self.changes += 1;
    }

    fn deinit(self: *Recorder) void {
        self.ranges.deinit(testing.allocator);
        self.modified.deinit(testing.allocator);
    }
};

test "insert appends and sets parents" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();

    const a = try TestItem.create(testing.allocator, 1);
    const b = try TestItem.create(testing.allocator, 2);
    try list.append(a);
    try list.insert(0, &.{b});

    try testing.expectEqual(@as(usize, 2), list.len());
    try testing.expect(list.get(0) == b);
    try testing.expect(a.parent == &list);
    try testing.expectEqual(@as(usize, 0), b.index);
    try testing.expectEqual(@as(usize, 1), a.index);
}

test "insert refuses items owned by another list" {
    var list1 = TestList.init(testing.allocator);
    defer list1.deinit();
    var list2 = TestList.init(testing.allocator);
    defer list2.deinit();

    const a = try TestItem.create(testing.allocator, 1);
    try list1.append(a);
    try testing.expectError(error.ItemOwned, list2.append(a));
    try testing.expectError(error.ItemOwned, list1.append(a));
    try testing.expectEqual(@as(usize, 1), list1.len());
    try testing.expectEqual(@as(usize, 0), list2.len());
    try testing.expect(a.parent == &list1);
}

test "insert clamps index and emits ordered signals" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    var about: Recorder = .{};
    defer about.deinit();
    var inserted: Recorder = .{};
    defer inserted.deinit();
    var rec: Recorder = .{};
    defer rec.deinit();
    try list.items_about_to_be_inserted.connect(testing.allocator, &about, Recorder.onRange);
    try list.items_inserted.connect(testing.allocator, &inserted, Recorder.onRange);
    try list.changed.connect(testing.allocator, &rec, Recorder.onChanged);

    const a = try TestItem.create(testing.allocator, 1);
    try list.insert(100, &.{a});
    try testing.expectEqual(@as(usize, 1), about.ranges.items.len);
    try testing.expectEqual(@as(usize, 1), inserted.ranges.items.len);
    try testing.expectEqual(@as(usize, 0), about.ranges.items[0].index);
    try testing.expectEqual(@as(usize, 1), about.ranges.items[0].count);
    try testing.expectEqual(@as(usize, 0), inserted.ranges.items[0].index);
    try testing.expectEqual(@as(usize, 1), inserted.ranges.items[0].count);
    try testing.expectEqual(@as(usize, 1), rec.changes);
}

test "remove destroys and reindexes" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    var rec: Recorder = .{};
    defer rec.deinit();
    try list.items_about_to_be_removed.connect(testing.allocator, &rec, Recorder.onRange);
    try list.items_removed.connect(testing.allocator, &rec, Recorder.onRange);

    const a = try TestItem.create(testing.allocator, 1);
    const b = try TestItem.create(testing.allocator, 2);
    const c = try TestItem.create(testing.allocator, 3);
    try list.extend(&.{ a, b, c });
    list.remove(b.index, 1);

    try testing.expectEqual(@as(usize, 2), list.len());
    try testing.expectEqual(@as(usize, 0), a.index);
    try testing.expectEqual(@as(usize, 1), c.index);
    try testing.expectEqual(@as(usize, 2), rec.ranges.items.len);
    try testing.expectEqual(@as(usize, 1), rec.ranges.items[0].index);
    try testing.expectEqual(@as(usize, 1), rec.ranges.items[1].index);
}

test "take detaches without destroying" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    const a = try TestItem.create(testing.allocator, 1);
    const b = try TestItem.create(testing.allocator, 2);
    try list.extend(&.{ a, b });

    var out: [2]*TestItem = undefined;
    list.take(0, 2, &out);
    try testing.expectEqual(@as(usize, 0), list.len());
    try testing.expect(out[0] == a and out[1] == b);
    try testing.expect(a.parent == null);

    var other = TestList.init(testing.allocator);
    defer other.deinit();
    try other.extend(&out);
    try testing.expect(a.parent == &other);
    try testing.expectEqual(@as(usize, 0), a.index);
}

test "replaceAll announces removals and insertions" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    var removed: Recorder = .{};
    defer removed.deinit();
    var insertions: Recorder = .{};
    defer insertions.deinit();
    try list.items_about_to_be_removed.connect(testing.allocator, &removed, Recorder.onRange);
    try list.items_about_to_be_inserted.connect(testing.allocator, &insertions, Recorder.onRange);

    const a = try TestItem.create(testing.allocator, 1);
    try list.append(a);
    const b = try TestItem.create(testing.allocator, 2);
    try list.replaceAll(&.{b});
    try testing.expectEqual(@as(usize, 1), list.len());
    try testing.expect(list.get(0) == b);
    try testing.expectEqual(@as(usize, 1), removed.ranges.items.len);
    try testing.expectEqual(@as(usize, 1), removed.ranges.items[0].count);
    try testing.expectEqual(@as(usize, 2), insertions.ranges.items.len);
    try testing.expectEqual(@as(usize, 1), insertions.ranges.items[1].count);
}

test "modification notifies the parent list" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    var rec: Recorder = .{};
    defer rec.deinit();
    try list.item_modified.connect(testing.allocator, &rec, Recorder.onModified);
    try list.changed.connect(testing.allocator, &rec, Recorder.onChanged);

    const a = try TestItem.create(testing.allocator, 1);
    try list.append(a);
    rec.changes = 0;
    a.setValue(5);
    try testing.expectEqualSlices(usize, &.{0}, rec.modified.items);
    try testing.expectEqual(@as(usize, 1), rec.changes);
}

test "section round trip" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    try list.extend(&.{
        try TestItem.create(testing.allocator, 7),
        try TestItem.create(testing.allocator, 8),
    });

    const text = try list.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[Test]\nFormat: value\nItem: 7\nItem: 8\n", text);

    const parsed = try TestList.fromAssString(testing.allocator, text, null);
    defer parsed.destroy();
    try testing.expectEqual(@as(usize, 2), parsed.len());
    try testing.expectEqual(@as(i32, 7), parsed.get(0).value);
    try testing.expect(parsed.get(0).parent == parsed);
}

test "section errors" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();

    var diag: errors.Diagnostic = .{};
    try testing.expectError(error.CorruptAss, list.fromAssStringInto("", &diag));
    try testing.expectEqual(@as(usize, 0), diag.line_num);
    try testing.expectEqualStrings("expected a header", diag.message);

    try testing.expectError(error.CorruptAss, list.fromAssStringInto("xxx", &diag));
    try testing.expectEqual(@as(usize, 1), diag.line_num);
    try testing.expectEqualStrings("badly formatted header", diag.message);

    try testing.expectError(error.CorruptAss, list.fromAssStringInto("[a]", &diag));
    try testing.expectEqualStrings("expected a table header", diag.message);

    try testing.expectError(
        error.CorruptAss,
        list.fromAssStringInto("[a]\nFormat: value\nItem: bad", &diag),
    );
    try testing.expectEqual(@as(usize, 3), diag.line_num);
    try testing.expectEqualStrings("invalid literal for int() with base 10: 'bad'", diag.message);
}

test "empty section text" {
    var list = TestList.init(testing.allocator);
    defer list.deinit();
    const text = try list.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[Test]\n", text);
}

test "list equality" {
    var a = TestList.init(testing.allocator);
    defer a.deinit();
    var b = TestList.init(testing.allocator);
    defer b.deinit();
    try testing.expect(TestList.eql(&a, &b));

    try a.append(try TestItem.create(testing.allocator, 1));
    try testing.expect(!TestList.eql(&a, &b));
    try b.append(try TestItem.create(testing.allocator, 1));
    try testing.expect(TestList.eql(&a, &b));
}
