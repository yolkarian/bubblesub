//! Hand-off of work to the thread that owns the program state.
//!
//! All program state (subtitles, configuration, GUI) lives on the main
//! thread. Background workers (media indexing, spectrogram rendering, …)
//! compute their results off-thread and post them back through a
//! `Dispatcher`; the GUI implements it on top of the GLib main loop.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Dispatcher = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const Task = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque) void,
    };

    pub const VTable = struct {
        /// Queues `task` to run on the main thread. Must be thread-safe.
        post: *const fn (ctx: *anyopaque, task: Task) void,
    };

    pub fn post(d: Dispatcher, task: Task) void {
        d.vtable.post(d.ctx, task);
    }

    /// Runs `func` with `args` on the main thread. The arguments are copied
    /// into a heap closure that is freed right before `func` runs.
    pub fn call(
        d: Dispatcher,
        gpa: Allocator,
        comptime func: anytype,
        args: std.meta.ArgsTuple(@TypeOf(func)),
    ) Allocator.Error!void {
        const Args = @TypeOf(args);
        const Closure = struct {
            gpa: Allocator,
            args: Args,

            fn run(ptr: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                const captured = self.args;
                self.gpa.destroy(self);
                _ = @call(.auto, func, captured);
            }
        };
        const closure = try gpa.create(Closure);
        closure.* = .{ .gpa = gpa, .args = args };
        d.post(.{ .ctx = closure, .run = Closure.run });
    }
};

/// Dispatcher that queues tasks until `drain` is called. Used by tests and
/// by headless tooling that has no main loop.
pub const QueueDispatcher = struct {
    gpa: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    tasks: std.ArrayList(Dispatcher.Task) = .empty,

    pub fn init(gpa: Allocator, io: std.Io) QueueDispatcher {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *QueueDispatcher) void {
        self.tasks.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn dispatcher(self: *QueueDispatcher) Dispatcher {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Runs queued tasks, including tasks posted while draining, until the
    /// queue is empty. Returns the number of tasks run.
    pub fn drain(self: *QueueDispatcher) usize {
        var count: usize = 0;
        while (self.pop()) |task| {
            task.run(task.ctx);
            count += 1;
        }
        return count;
    }

    fn pop(self: *QueueDispatcher) ?Dispatcher.Task {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.tasks.items.len == 0) return null;
        return self.tasks.orderedRemove(0);
    }

    const vtable: Dispatcher.VTable = .{ .post = post };

    fn post(ctx: *anyopaque, task: Dispatcher.Task) void {
        const self: *QueueDispatcher = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.tasks.append(self.gpa, task) catch @panic("out of memory queueing a main-thread task");
    }
};

const testing = std.testing;

test "call copies arguments and runs on drain" {
    var q: QueueDispatcher = .init(testing.allocator, testing.io);
    defer q.deinit();
    const Sink = struct {
        fn add(total: *u32, value: u32) void {
            total.* += value;
        }
    };
    var total: u32 = 0;
    try q.dispatcher().call(testing.allocator, Sink.add, .{ &total, 3 });
    try q.dispatcher().call(testing.allocator, Sink.add, .{ &total, 4 });
    try testing.expectEqual(@as(u32, 0), total);
    try testing.expectEqual(@as(usize, 2), q.drain());
    try testing.expectEqual(@as(u32, 7), total);
}

test "tasks posted from another thread" {
    var q: QueueDispatcher = .init(testing.allocator, testing.io);
    defer q.deinit();
    const Worker = struct {
        fn work(d: Dispatcher, total: *u32) void {
            d.call(testing.allocator, add, .{ total, 5 }) catch unreachable;
        }
        fn add(total: *u32, value: u32) void {
            total.* += value;
        }
    };
    var total: u32 = 0;
    const thread = try std.Thread.spawn(.{}, Worker.work, .{ q.dispatcher(), &total });
    thread.join();
    _ = q.drain();
    try testing.expectEqual(@as(u32, 5), total);
}
