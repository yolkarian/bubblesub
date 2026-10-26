//! Generic string table section (port of `ass_string_table.py`).
//!
//! Any tabular section that bubblesub does not model explicitly (`[Aegisub
//! Project Garbage]`, `[Favorite Meals]`, …) round-trips verbatim: every row
//! keeps its item type and its columns in file order.

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const list = @import("list.zig");
const tabular = @import("tabular.zig");

/// One column of a string table row. Names and values are owned.
pub const Field = struct { name: []u8, value: []u8 };

/// One row: the text before the colon plus its columns.
pub const RowItem = struct {
    const Self = @This();

    gpa: Allocator,
    item_type: []u8,
    fields: std.ArrayList(Field) = .empty,

    parent: ?*StringTable = null,
    index: usize = 0,

    pub fn create(gpa: Allocator, item_type: []const u8) Allocator.Error!*Self {
        const self = try gpa.create(Self);
        self.* = .{ .gpa = gpa, .item_type = try gpa.dupe(u8, item_type) };
        return self;
    }

    pub fn destroy(self: *Self) void {
        const gpa = self.gpa;
        gpa.free(self.item_type);
        for (self.fields.items) |field| {
            gpa.free(field.name);
            gpa.free(field.value);
        }
        self.fields.deinit(gpa);
        self.parent = null;
        self.index = 0;
        gpa.destroy(self);
    }

    /// Appends a column, copying both strings.
    pub fn appendField(self: *Self, name: []const u8, value: []const u8) Allocator.Error!void {
        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);
        const owned_value = try self.gpa.dupe(u8, value);
        errdefer self.gpa.free(owned_value);
        try self.fields.append(self.gpa, .{ .name = owned_name, .value = owned_value });
    }

    /// Looks a column up by name.
    pub fn get(self: *const Self, name: []const u8) ?[]const u8 {
        for (self.fields.items) |field| {
            if (std.mem.eql(u8, field.name, name)) return field.value;
        }
        return null;
    }

    pub fn clone(self: *const Self, gpa: Allocator) Allocator.Error!*Self {
        const copy = try Self.create(gpa, self.item_type);
        errdefer copy.destroy();
        for (self.fields.items) |field| try copy.appendField(field.name, field.value);
        return copy;
    }

    pub fn eql(a: *const Self, b: *const Self) bool {
        if (!std.mem.eql(u8, a.item_type, b.item_type)) return false;
        if (a.fields.items.len != b.fields.items.len) return false;
        for (a.fields.items, b.fields.items) |lhs, rhs| {
            if (!std.mem.eql(u8, lhs.name, rhs.name)) return false;
            if (!std.mem.eql(u8, lhs.value, rhs.value)) return false;
        }
        return true;
    }
};

/// Simple tabular string ASS section.
pub const StringTable = list.ItemList(RowItem, StringTableHooks);

/// Table hooks for `StringTable`.
pub const StringTableHooks = struct {
    pub const default_name = "";

    pub fn isLinked(item: *const RowItem) bool {
        return item.parent != null;
    }

    pub fn link(item: *RowItem, parent: *StringTable) void {
        item.parent = parent;
    }

    pub fn unlink(item: *RowItem) void {
        item.parent = null;
        item.index = 0;
    }

    pub fn setIndex(item: *RowItem, index: usize) void {
        item.index = index;
    }

    pub fn destroy(item: *RowItem) void {
        item.destroy();
    }

    pub fn eql(a: *const RowItem, b: *const RowItem) bool {
        return RowItem.eql(a, b);
    }

    // The header depends on the first row, so it is produced per item below.
    pub fn produceHeader(w: *std.Io.Writer, table: *StringTable) std.Io.Writer.Error!void {
        try w.writeAll("Format: ");
        const first = table.get(0);
        for (first.fields.items, 0..) |field, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll(field.name);
        }
    }

    pub fn produceRow(w: *std.Io.Writer, item: *const RowItem) std.Io.Writer.Error!void {
        try w.print("{s}: ", .{item.item_type});
        for (item.fields.items, 0..) |field, i| {
            if (i != 0) try w.writeByte(',');
            // Every column except the last has its commas escaped.
            if (i + 1 == item.fields.items.len) {
                try w.writeAll(field.value);
            } else {
                try tabular.writeCommaEscaped(w, field.value);
            }
        }
    }

    pub fn consumeRow(table: *StringTable, row: tabular.Row, msg: *errors.Message) !void {
        _ = msg;
        const item = try RowItem.create(table.gpa, row.item_type);
        errdefer item.destroy();
        for (row.fields) |field| try item.appendField(field.name, field.value);
        try table.append(item);
    }
};

const testing = std.testing;

test "string table round trip" {
    const table = try StringTable.fromAssString(testing.allocator,
        \\[Test Section]
        \\;comment
        \\Format: abc,def
        \\;comment 2
        \\Item: value1,value2
        \\Item: value3,value4,trailing
        \\
    , null);
    defer table.destroy();

    try testing.expectEqualStrings("Test Section", table.name);
    try testing.expectEqual(@as(usize, 2), table.len());
    try testing.expectEqualStrings("Item", table.get(0).item_type);
    try testing.expectEqualStrings("value1", table.get(0).get("abc").?);
    try testing.expectEqualStrings("value2", table.get(0).get("def").?);
    try testing.expectEqualStrings("value3", table.get(1).get("abc").?);
    try testing.expectEqualStrings("value4,trailing", table.get(1).get("def").?);

    const text = try table.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "[Test Section]\nFormat: abc,def\nItem: value1,value2\nItem: value3,value4,trailing\n",
        text,
    );
}

test "string table escapes commas in all but the last column" {
    var table = StringTable.init(testing.allocator);
    defer table.deinit();
    try table.setName("Test Section");

    const item = try RowItem.create(testing.allocator, "Item");
    try item.appendField("abc", "term1,term2");
    try item.appendField("def", "term3,term4");
    try table.append(item);

    const text = try table.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[Test Section]\nFormat: abc,def\nItem: term1;term2,term3,term4\n", text);
}

test "empty string table" {
    var table = StringTable.init(testing.allocator);
    defer table.deinit();
    try table.setName("Test Section");
    const text = try table.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[Test Section]\n", text);
}

test "invalid string tables" {
    var diag: errors.Diagnostic = .{};
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "", .message = "expected a header" },
        .{ .source = "xxx", .message = "badly formatted header" },
        .{ .source = "[section]\nno value", .message = "expected a colon" },
        .{ .source = "[section]", .message = "expected a table header" },
        .{
            .source = "[section]\nSomething else: derp",
            .message = "expected the table header to be named \"Format\"",
        },
        .{ .source = "[section]\nFormat:abc,def\nno value", .message = "expected a colon" },
        .{ .source = "[section]\nFormat:abc,def,ghj\nItem: value", .message = "expected 3 values" },
    };
    for (cases) |case| {
        try testing.expectError(error.CorruptAss, StringTable.fromAssString(testing.allocator, case.source, &diag));
        try testing.expect(std.mem.indexOf(u8, diag.message, case.message) != null);
    }
}

test "duplicate columns keep first position and last value" {
    const table = try StringTable.fromAssString(testing.allocator, "[T]\nFormat: a,a,b\nR: 1,2,3\n", null);
    defer table.destroy();
    const text = try table.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[T]\nFormat: a,b\nR: 2,3\n", text);
}
