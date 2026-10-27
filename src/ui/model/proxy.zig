//! Observable list → `GListModel` adapter (port of
//! `bubblesub/ui/model/proxy.py:ObservableListTableAdapter`).
//!
//! The Qt original wrapped an `ObservableSequenceMixin` into a
//! `QAbstractTableModel`: one row per list item, with the list's
//! insertion/removal/modification events re-emitted as model signals. The GTK
//! equivalent is a `GListModel` whose items are row objects; this module
//! implements that model over a `fmt.ass.ItemList`.
//!
//! The list is the source of truth. The adapter keeps a `GListStore` of rows
//! in sync with it and forwards list events to the store's `items-changed`.
//! Row objects are *stable* — a modification only changes what the row
//! reports, it never replaces the row object — because GTK keys the view's
//! selection by item pointer. Only real insertions and removals touch the
//! store's item list, and each of them costs one `splice` call, so loading a
//! file (which replaces the whole list) emits a single `items-changed`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const fmt = @import("fmt");
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const testing = std.testing;

/// One row of an adapted list: the payload attached to the plain `GObject`
/// the `GListStore` holds. `item` points into the adapted list and `index` is
/// kept up to date by the model.
///
/// The rows are ordinary `G_TYPE_OBJECT`s with the payload attached through
/// `g_object_set_data_full` rather than a custom `GObject` subclass: nothing
/// about a row needs properties or signals, and a registered subtype would
/// have to match the class/instance layout of the GObject it subclasses.
pub const Row = struct {
    item: ?*anyopaque,
    index: usize,
};

/// Key of the [`Row`] payload on the row object.
const row_key = "bubblesub-grid-row";

/// The row payload of `object`, or null for a foreign object.
pub fn rowOf(object: *c.GObject) ?*Row {
    const data = c.g_object_get_data(object, row_key);
    if (data == null) return null;
    return @ptrCast(@alignCast(data));
}

/// The item a row displays, typed (`itemType` of the adapter's list).
pub fn rowItem(comptime T: type, object: *c.GObject) *T {
    return @ptrCast(@alignCast(rowOf(object).?.item.?));
}

fn rowFree(data: ?*anyopaque) callconv(.c) void {
    const row: *Row = @ptrCast(@alignCast(data.?));
    std.heap.c_allocator.destroy(row);
}

/// Creates a detached row for `item` at `index` (one GObject reference).
fn createRow(item: ?*anyopaque, index: usize) ?*c.GObject {
    const object = c.g_object_new_with_properties(c.G_TYPE_OBJECT, 0, null, null);
    if (object == null) return null;
    const row: *Row = std.heap.c_allocator.create(Row) catch {
        c.g_object_unref(object);
        return null;
    };
    row.* = .{ .item = item, .index = index };
    c.g_object_set_data_full(object, row_key, @ptrCast(row), rowFree);
    return @ptrCast(object);
}

/// `GListModel` over an `fmt.ass.ItemList` (the port of
/// `ObservableListTableAdapter`).
///
/// The adapted list outlives the adapter. `init` returns the model with one
/// reference owned by the caller (`g_object_unref` releases it after
/// `deinit`).
pub fn Adapter(comptime Item: type, comptime Hooks: type) type {
    return struct {
        const Self = @This();

        pub const List = fmt.ass.list.ItemList(Item, Hooks);

        gpa: Allocator,
        list: *List,
        store: *c.GListStore,
        /// Row object per list index, parallel to the store.
        rows: std.ArrayList(*c.GObject) = .empty,
        /// Set while the adapter mutates the store in response to a list
        /// event, so nested events do not re-enter the synchronizer.
        syncing: bool = false,

        /// Builds the initial rows and starts following the list.
        pub fn init(self: *Self, gpa: Allocator, list: *List) Allocator.Error!*c.GListModel {
            self.* = .{
                .gpa = gpa,
                .list = list,
                .store = c.g_list_store_new(c.G_TYPE_OBJECT).?,
            };
            errdefer c.g_object_unref(@ptrCast(self.store));

            try self.rows.ensureTotalCapacity(gpa, list.len());
            for (0..list.len()) |index| {
                const row = createRow(list.get(index), index) orelse {
                    self.rows.deinit(gpa);
                    return error.OutOfMemory;
                };
                self.rows.appendAssumeCapacity(row);
            }
            self.spliceStore(0, 0, self.rows.items.len) catch unreachable;

            try self.attach();
            return @ptrCast(self.store);
        }

        /// Unsubscribes and frees the rows. The store object itself is
        /// released by the caller.
        pub fn deinit(self: *Self) void {
            self.detach();
            for (self.rows.items) |row| c.g_object_unref(@ptrCast(row));
            self.rows.deinit(self.gpa);
            self.* = undefined;
        }

        /// The `GListModel` interface pointer.
        pub fn model(self: *Self) *c.GListModel {
            return @ptrCast(self.store);
        }

        /// Number of rows.
        pub fn len(self: *const Self) usize {
            return self.rows.items.len;
        }

        /// The row object at `index`, or null when out of range.
        pub fn rowAt(self: *const Self, index: usize) ?*c.GObject {
            if (index >= self.rows.items.len) return null;
            return self.rows.items[index];
        }

        /// The item pointer of the row at `index`, or null.
        pub fn itemAt(self: *const Self, index: usize) ?*Item {
            if (index >= self.rows.items.len) return null;
            const row = rowOf(self.rows.items[index]) orelse return null;
            return @ptrCast(@alignCast(row.item.?));
        }

        // -- list subscriptions -------------------------------------------

        fn attach(self: *Self) Allocator.Error!void {
            try self.list.items_inserted.connect(self.gpa, self, Self.onItemsInserted);
            errdefer self.list.items_inserted.disconnect(self, Self.onItemsInserted);
            try self.list.items_removed.connect(self.gpa, self, Self.onItemsRemoved);
            errdefer self.list.items_removed.disconnect(self, Self.onItemsRemoved);
            try self.list.item_modified.connect(self.gpa, self, Self.onItemModified);
        }

        fn detach(self: *Self) void {
            self.list.items_inserted.disconnect(self, Self.onItemsInserted);
            self.list.items_removed.disconnect(self, Self.onItemsRemoved);
            self.list.item_modified.disconnect(self, Self.onItemModified);
        }

        /// One `g_list_store_splice` replacing `n_removals` rows at
        /// `position` with `n_additions` of `self.rows`.
        fn spliceStore(self: *Self, position: usize, n_removals: usize, n_additions: usize) Allocator.Error!void {
            var stack: [32]?*c.GObject = undefined;
            var heap: ?[]?*c.GObject = null;
            defer if (heap) |slice| self.gpa.free(slice);
            const additions: []?*c.GObject = if (n_additions <= stack.len)
                stack[0..n_additions]
            else blk: {
                heap = try self.gpa.alloc(?*c.GObject, n_additions);
                break :blk heap.?;
            };
            for (additions, 0..) |*slot, i| slot.* = @ptrCast(self.rows.items[position + i]);
            c.g_list_store_splice(
                self.store,
                @intCast(position),
                @intCast(n_removals),
                if (additions.len == 0) null else @ptrCast(additions.ptr),
                @intCast(additions.len),
            );
        }

        // -- list events ---------------------------------------------------

        fn onItemsInserted(self: *Self, range: fmt.ass.Range) void {
            if (self.syncing) return;
            self.syncing = true;
            defer self.syncing = false;

            const start = @min(range.index, self.rows.items.len);
            const count = @min(range.count, self.list.len() -| start);
            if (count == 0) return;

            var created: std.ArrayList(*c.GObject) = .empty;
            defer created.deinit(self.gpa);
            created.ensureTotalCapacity(self.gpa, count) catch return;
            for (0..count) |offset| {
                const row = createRow(self.list.get(start + offset), start + offset) orelse break;
                created.appendAssumeCapacity(row);
            }
            if (created.items.len != count) {
                for (created.items) |row| c.g_object_unref(@ptrCast(row));
                return;
            }
            // The new rows go where the events were inserted, not at the end.
            self.rows.insertSlice(self.gpa, start, created.items) catch {
                for (created.items) |row| c.g_object_unref(@ptrCast(row));
                return;
            };
            self.reindexFrom(start + count);
            self.spliceStore(start, 0, count) catch {};
        }

        fn onItemsRemoved(self: *Self, range: fmt.ass.Range) void {
            if (self.syncing) return;
            self.syncing = true;
            defer self.syncing = false;

            const start = @min(range.index, self.rows.items.len);
            const count = @min(range.count, self.rows.items.len - start);
            if (count == 0) return;

            // Copy the removed rows out first: `replaceRangeAssumeCapacity`
            // shifts the tail of the list over the removed slots, so a slice
            // of `self.rows` would afterwards point at the *surviving* rows
            // and releasing them would corrupt the store.
            var stack: [32]*c.GObject = undefined;
            var heap: ?[]*c.GObject = null;
            defer if (heap) |slice| self.gpa.free(slice);
            const removed: []*c.GObject = if (count <= stack.len)
                stack[0..count]
            else blk: {
                heap = self.gpa.alloc(*c.GObject, count) catch return;
                break :blk heap.?;
            };
            @memcpy(removed, self.rows.items[start..][0..count]);

            self.rows.replaceRangeAssumeCapacity(start, count, &.{});
            self.reindexFrom(start);
            // The store must not reference rows that are about to be freed:
            // splice first, release afterwards.
            self.spliceStore(start, count, 0) catch {};
            for (removed) |row| c.g_object_unref(@ptrCast(row));
        }

        fn onItemModified(self: *Self, index: usize) void {
            _ = self;
            _ = index;
            // Rows are read lazily by the cell factories; the grid repaints
            // the visible cells when it hears about the change through
            // `api.subs.events().item_modified`, so nothing to do here.
        }

        fn reindexFrom(self: *Self, start: usize) void {
            for (self.rows.items[start..], start..) |object, index| {
                rowOf(object).?.index = index;
            }
        }
    };
}

test "rows carry their payload through g_object data" {
    const object = createRow(@ptrFromInt(0x1000), 7).?;
    defer c.g_object_unref(object);
    const row = rowOf(object).?;
    try testing.expectEqual(@as(usize, 7), row.index);
    try testing.expectEqual(@as(?*anyopaque, @ptrFromInt(0x1000)), row.item);

    // Foreign objects report no row instead of reading garbage.
    const plain = c.g_object_new_with_properties(c.G_TYPE_OBJECT, 0, null, null);
    defer c.g_object_unref(plain);
    try testing.expect(rowOf(@ptrCast(plain)) == null);
}
