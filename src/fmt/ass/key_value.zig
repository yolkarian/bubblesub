//! Ordered string→string mapping with change notifications (port of
//! `observable_mapping_mixin.py` + `ass_key_value_mapping.py` +
//! `ass_script_info.py`).
//!
//! Python's `dict` preserves insertion order, and `AssKeyValueMapping.to_ass_string`
//! emits entries in that order, so the Zig port uses an ordered map that keeps
//! the original position when a value is overwritten (assigning to an existing
//! key in Python does not move it).

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const list = @import("list.zig");
const tabular = @import("tabular.zig");
const util = @import("util.zig");

const Signal = @import("signal.zig").Signal;

/// One key/value pair. Both strings are owned by the mapping.
pub const Entry = struct { key: []u8, value: []u8 };

/// Section name used by `ScriptInfo`.
pub const script_info_name = "Script Info";

pub const KeyValueList = struct {
    const Self = @This();

    pub const Error = Allocator.Error || errors.Error;

    gpa: Allocator,
    name: []const u8 = "",
    name_owned: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    changed: Signal(void) = .{},

    pub fn init(gpa: Allocator, name: []const u8) Self {
        return .{ .gpa = gpa, .name = name };
    }

    /// Creates a `Script Info` section.
    pub fn initScriptInfo(gpa: Allocator) Allocator.Error!Self {
        const self: Self = .{ .gpa = gpa };
        try self.setName(script_info_name);
        return self;
    }

    pub fn deinit(self: *Self) void {
        for (self.entries.items) |entry| {
            self.gpa.free(entry.key);
            self.gpa.free(entry.value);
        }
        self.entries.deinit(self.gpa);
        if (self.name_owned) self.gpa.free(self.name);
        self.changed.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn setName(self: *Self, value: []const u8) Allocator.Error!void {
        const owned = try self.gpa.dupe(u8, value);
        if (self.name_owned) self.gpa.free(self.name);
        self.name = owned;
        self.name_owned = true;
    }

    pub fn count(self: *const Self) usize {
        return self.entries.items.len;
    }

    pub fn isEmpty(self: *const Self) bool {
        return self.entries.items.len == 0;
    }

    /// Value stored under `key`, or `null` (Python raises `KeyError`; use
    /// `require` where a missing key is a programming error).
    pub fn get(self: *const Self, key: []const u8) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    /// Like `get`, but asserts that the key exists.
    pub fn require(self: *const Self, key: []const u8) []const u8 {
        return self.get(key) orelse @panic("missing script info key");
    }

    pub fn getEntry(self: *const Self, key: []const u8) ?*const Entry {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry;
        }
        return null;
    }

    /// Sets `key` to `value`, copying both. Emits `changed` only when the
    /// value differs from the current one (Python compares with `!=`).
    pub fn set(self: *Self, key: []const u8, value: []const u8) Allocator.Error!void {
        if (self.getEntry(key)) |entry| {
            if (std.mem.eql(u8, entry.value, value)) return;
            const owned = try self.gpa.dupe(u8, value);
            self.gpa.free(entry.value);
            @constCast(entry).value = owned;
            self.changed.emit({});
            return;
        }
        const owned_key = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(owned_key);
        const owned_value = try self.gpa.dupe(u8, value);
        errdefer self.gpa.free(owned_value);
        try self.entries.append(self.gpa, .{ .key = owned_key, .value = owned_value });
        self.changed.emit({});
    }

    /// Sets `key` to `value` without notifying listeners (used by
    /// `AssFile.replaceContents`, which emits a single change).
    pub fn setQuiet(self: *Self, key: []const u8, value: []const u8) Allocator.Error!void {
        if (self.getEntry(key)) |entry| {
            if (std.mem.eql(u8, entry.value, value)) return;
            const owned = try self.gpa.dupe(u8, value);
            self.gpa.free(entry.value);
            @constCast(entry).value = owned;
            return;
        }
        const owned_key = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(owned_key);
        const owned_value = try self.gpa.dupe(u8, value);
        errdefer self.gpa.free(owned_value);
        try self.entries.append(self.gpa, .{ .key = owned_key, .value = owned_value });
    }

    /// Removes `key` if present, emitting `changed` (Python's `__delitem__`
    /// and `dict.pop` with a default).
    pub fn remove(self: *Self, key: []const u8) void {
        if (self.removeQuiet(key)) self.changed.emit({});
    }

    /// Removes `key` without emitting `changed`; returns whether it existed.
    pub fn removeQuiet(self: *Self, key: []const u8) bool {
        for (self.entries.items, 0..) |entry, i| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            self.gpa.free(entry.key);
            self.gpa.free(entry.value);
            _ = self.entries.orderedRemove(i);
            return true;
        }
        return false;
    }

    /// Removes every entry, emitting `changed` even if there was nothing
    /// (Python's `clear`).
    pub fn clear(self: *Self) void {
        self.clearQuiet();
        self.changed.emit({});
    }

    /// Removes every entry without emitting `changed`.
    pub fn clearQuiet(self: *Self) void {
        while (self.entries.pop()) |entry| {
            self.gpa.free(entry.key);
            self.gpa.free(entry.value);
        }
    }

    /// Iterates over the entries in document order.
    pub fn items(self: *const Self) []const Entry {
        return self.entries.items;
    }

    /// Python's `dict.update`: assigns every entry, then emits `changed` once
    /// (even when nothing actually changed).
    pub fn update(self: *Self, other: *const Self) Allocator.Error!void {
        for (other.entries.items) |entry| {
            try self.setQuiet(entry.key, entry.value);
        }
        self.changed.emit({});
    }

    pub fn writeTo(self: *Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("[{s}]\n", .{self.name});
        for (self.entries.items) |entry| {
            try w.print("{s}: {s}\n", .{ entry.key, entry.value });
        }
    }

    pub fn toAssString(self: *Self, gpa: Allocator) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        self.writeTo(&aw.writer) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    /// Populates the mapping from the lines of a section, the heading
    /// included.
    pub fn consumeAssLines(self: *Self, lines: []const tabular.Line, diag: ?*errors.Diagnostic) Error!void {
        if (lines.len == 0) return errors.failNoLine(diag, "expected a header", .{});
        const heading = lines[0];
        const name = tabular.headingName(heading.text) orelse
            return errors.failLine(diag, heading.num, heading.text, "badly formatted header", .{});
        try self.setName(name);

        self.clearQuiet();
        for (lines[1..]) |line| {
            const colon = std.mem.indexOfScalar(u8, line.text, ':') orelse
                return errors.failLine(diag, line.num, line.text, "expected a colon", .{});
            const key = line.text[0..colon];
            const value = util.stripStart(line.text[colon + 1 ..]);
            try self.setQuiet(key, value);
        }
        self.changed.emit({});
    }

    /// Creates a mapping from the text of a section (heading included).
    pub fn fromAssString(gpa: Allocator, source: []const u8, diag: ?*errors.Diagnostic) Error!Self {
        var result: Self = .{ .gpa = gpa };
        errdefer result.deinit();
        var line_list: std.ArrayList(tabular.Line) = .empty;
        defer line_list.deinit(gpa);
        try list.collectLines(gpa, source, &line_list);
        try result.consumeAssLines(line_list.items, diag);
        return result;
    }

    pub fn eql(a: *const Self, b: *const Self) bool {
        if (!std.mem.eql(u8, a.name, b.name)) return false;
        if (a.entries.items.len != b.entries.items.len) return false;
        for (a.entries.items, b.entries.items) |lhs, rhs| {
            if (!std.mem.eql(u8, lhs.key, rhs.key)) return false;
            if (!std.mem.eql(u8, lhs.value, rhs.value)) return false;
        }
        return true;
    }

    /// Copies every entry of `src` into `self` (which keeps its name).
    pub fn copyEntriesFrom(self: *Self, src: *const Self) Allocator.Error!void {
        for (src.entries.items) |entry| {
            try self.setQuiet(entry.key, entry.value);
        }
    }
};

const testing = std.testing;

test "key value basics" {
    var kv = KeyValueList.init(testing.allocator, "Test Section");
    defer kv.deinit();

    try kv.set("Key 1", "Value 1");
    try kv.set("Key 2", "Value 2");
    try kv.set("Key 1", "Changed");
    try testing.expectEqual(@as(usize, 2), kv.count());
    try testing.expectEqualStrings("Changed", kv.get("Key 1").?);
    try testing.expectEqual(@as(?[]const u8, null), kv.get("nope"));

    const text = try kv.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[Test Section]\nKey 1: Changed\nKey 2: Value 2\n", text);
}

test "change emission" {
    const Counter = struct {
        n: usize = 0,
        fn bump(self: *@This()) void {
            self.n += 1;
        }
    };
    var kv = KeyValueList.init(testing.allocator, "x");
    defer kv.deinit();
    var counter: Counter = .{};
    try kv.changed.connect(testing.allocator, &counter, Counter.bump);

    try kv.set("key", "value");
    try testing.expectEqual(@as(usize, 1), counter.n);
    try kv.set("key", "value");
    try testing.expectEqual(@as(usize, 1), counter.n);
    try kv.set("key", "changed");
    try testing.expectEqual(@as(usize, 2), counter.n);
    kv.remove("missing");
    try testing.expectEqual(@as(usize, 2), counter.n);
    kv.remove("key");
    try testing.expectEqual(@as(usize, 3), counter.n);
    kv.clear();
    try testing.expectEqual(@as(usize, 4), counter.n);
}

test "from ass string" {
    var kv = try KeyValueList.fromAssString(testing.allocator,
        \\[Test Section]
        \\;comment
        \\Key 1: Value 1
        \\;comment 2
        \\Key 2: Value 2
        \\
    , null);
    defer kv.deinit();
    try testing.expectEqualStrings("Test Section", kv.name);
    try testing.expectEqualStrings("Value 1", kv.get("Key 1").?);
    try testing.expectEqualStrings("Value 2", kv.get("Key 2").?);
}

test "leading whitespace is stripped from values only" {
    var kv = try KeyValueList.fromAssString(testing.allocator, "[s]\nSpaced:    padded\nEmpty:\n", null);
    defer kv.deinit();
    try testing.expectEqualStrings("padded", kv.get("Spaced").?);
    try testing.expectEqualStrings("", kv.get("Empty").?);

    const text = try kv.toAssString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[s]\nSpaced: padded\nEmpty: \n", text);
}

test "invalid key value sections" {
    var diag: errors.Diagnostic = .{};
    try testing.expectError(
        error.CorruptAss,
        KeyValueList.fromAssString(testing.allocator, "", &diag),
    );
    try testing.expectEqualStrings("expected a header", diag.message);
    try testing.expectError(
        error.CorruptAss,
        KeyValueList.fromAssString(testing.allocator, "xxx", &diag),
    );
    try testing.expectEqualStrings("badly formatted header", diag.message);
    try testing.expectError(
        error.CorruptAss,
        KeyValueList.fromAssString(testing.allocator, "[section]\nno value", &diag),
    );
    try testing.expectEqualStrings("expected a colon", diag.message);
    try testing.expectEqual(@as(usize, 2), diag.line_num);
}

test "mapping equality" {
    var a = KeyValueList.init(testing.allocator, "test");
    defer a.deinit();
    var b = KeyValueList.init(testing.allocator, "test");
    defer b.deinit();
    try testing.expect(KeyValueList.eql(&a, &b));
    try a.set("key", "value");
    try testing.expect(!KeyValueList.eql(&a, &b));
    try b.set("key", "value");
    try testing.expect(KeyValueList.eql(&a, &b));
    try b.set("key", "changed");
    try testing.expect(!KeyValueList.eql(&a, &b));
    b.remove("key");
    try b.set("key", "value");
    try testing.expect(KeyValueList.eql(&a, &b));
}
