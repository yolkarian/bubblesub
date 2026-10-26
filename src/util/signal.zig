//! Synchronous observer lists, the counterpart of the Qt signals used by the
//! original program.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// List of listeners notified with a `Payload` on every `emit`.
///
/// Listeners run synchronously in connection order on the emitting thread.
/// They may connect or disconnect listeners (including themselves) while
/// the signal is being emitted: listeners connected during an emission are
/// first called on the next emission, disconnected ones are skipped.
pub fn Signal(comptime Payload: type) type {
    return struct {
        const Self = @This();

        pub const Listener = struct {
            ctx: *anyopaque,
            call: *const fn (ctx: *anyopaque, payload: Payload) void,
        };

        listeners: std.ArrayList(?Listener) = .empty,
        depth: u32 = 0,
        dirty: bool = false,

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.listeners.deinit(gpa);
            self.* = undefined;
        }

        /// Calls `func(ctx, payload)` (or `func(ctx)` for a `void` payload)
        /// on every emission. `ctx` must be a mutable single-item pointer.
        pub fn connect(self: *Self, gpa: Allocator, ctx: anytype, comptime func: anytype) Allocator.Error!void {
            const T = Thunk(@TypeOf(ctx), func);
            try self.listeners.append(gpa, .{ .ctx = ctx, .call = T.call });
        }

        /// Removes the listener registered with the same `ctx` and `func`.
        pub fn disconnect(self: *Self, ctx: anytype, comptime func: anytype) void {
            const T = Thunk(@TypeOf(ctx), func);
            for (self.listeners.items) |*slot| {
                const l = slot.* orelse continue;
                if (l.ctx == @as(*anyopaque, ctx) and l.call == &T.call) self.remove(slot);
            }
        }

        /// Removes every listener registered with `ctx`.
        pub fn disconnectAll(self: *Self, ctx: *anyopaque) void {
            for (self.listeners.items) |*slot| {
                const l = slot.* orelse continue;
                if (l.ctx == ctx) self.remove(slot);
            }
        }

        pub fn emit(self: *Self, payload: Payload) void {
            self.depth += 1;
            defer {
                self.depth -= 1;
                if (self.depth == 0 and self.dirty) self.compact();
            }
            const count = self.listeners.items.len;
            for (0..count) |i| {
                if (self.listeners.items[i]) |l| l.call(l.ctx, payload);
            }
        }

        pub fn listenerCount(self: *const Self) usize {
            var n: usize = 0;
            for (self.listeners.items) |slot| {
                if (slot != null) n += 1;
            }
            return n;
        }

        fn remove(self: *Self, slot: *?Listener) void {
            slot.* = null;
            if (self.depth == 0) self.compact() else self.dirty = true;
        }

        fn compact(self: *Self) void {
            var out: usize = 0;
            for (self.listeners.items) |slot| {
                if (slot == null) continue;
                self.listeners.items[out] = slot;
                out += 1;
            }
            self.listeners.shrinkRetainingCapacity(out);
            self.dirty = false;
        }

        fn Thunk(comptime Ctx: type, comptime func: anytype) type {
            const info = @typeInfo(Ctx);
            if (info != .pointer or info.pointer.size != .one or info.pointer.attrs.@"const")
                @compileError("signal context must be a mutable single-item pointer, got " ++ @typeName(Ctx));
            return struct {
                fn call(ctx: *anyopaque, payload: Payload) void {
                    const typed: Ctx = @ptrCast(@alignCast(ctx));
                    if (Payload == void) func(typed) else func(typed, payload);
                }
            };
        }
    };
}

const testing = std.testing;

const Recorder = struct {
    seen: std.ArrayList(i32) = .empty,
    signal: ?*Signal(i32) = null,

    fn onValue(self: *Recorder, value: i32) void {
        self.seen.append(testing.allocator, value) catch unreachable;
    }

    fn onValueOnce(self: *Recorder, value: i32) void {
        self.onValue(value);
        self.signal.?.disconnect(self, onValueOnce);
    }
};

test "listeners are called in connection order" {
    var sig: Signal(i32) = .{};
    defer sig.deinit(testing.allocator);
    var a: Recorder = .{};
    defer a.seen.deinit(testing.allocator);
    var b: Recorder = .{};
    defer b.seen.deinit(testing.allocator);
    try sig.connect(testing.allocator, &a, Recorder.onValue);
    try sig.connect(testing.allocator, &b, Recorder.onValue);
    sig.emit(1);
    sig.disconnect(&a, Recorder.onValue);
    sig.emit(2);
    try testing.expectEqualSlices(i32, &.{1}, a.seen.items);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, b.seen.items);
}

test "listener may disconnect itself during emission" {
    var sig: Signal(i32) = .{};
    defer sig.deinit(testing.allocator);
    var a: Recorder = .{ .signal = &sig };
    defer a.seen.deinit(testing.allocator);
    var b: Recorder = .{};
    defer b.seen.deinit(testing.allocator);
    try sig.connect(testing.allocator, &a, Recorder.onValueOnce);
    try sig.connect(testing.allocator, &b, Recorder.onValue);
    sig.emit(1);
    sig.emit(2);
    try testing.expectEqualSlices(i32, &.{1}, a.seen.items);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, b.seen.items);
    try testing.expectEqual(@as(usize, 1), sig.listenerCount());
}

test "void payload" {
    const Counter = struct {
        n: u32 = 0,
        fn bump(self: *@This()) void {
            self.n += 1;
        }
    };
    var sig: Signal(void) = .{};
    defer sig.deinit(testing.allocator);
    var c: Counter = .{};
    try sig.connect(testing.allocator, &c, Counter.bump);
    sig.emit({});
    sig.emit({});
    sig.disconnectAll(&c);
    sig.emit({});
    try testing.expectEqual(@as(u32, 2), c.n);
}
