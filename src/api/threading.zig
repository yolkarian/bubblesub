//! Threading API (port of `bubblesub/api/threading.py`).
//!
//! `ThreadingApi.schedule` runs one function on a fresh background thread and
//! hands its result back to the main thread through the dispatcher (Python's
//! `OneShotWorker` running in a `QThreadPool`). Errors raised by the
//! background function are logged and the completion callback never runs,
//! exactly like the `exception_guard` context manager of the original.
//!
//! `QueueWorker` is the long-lived variant used by the continuous renderers
//! (spectrogram, video band): a FIFO task queue drained by one thread, with
//! `clearTasks` dropping whatever is still pending.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const util = @import("util");
const LogApi = @import("log.zig").LogApi;

/// Errors a task may raise; anything is allowed (Python catches `Exception`).
pub const TaskError = anyerror;

/// Result type of a scheduled function, with the error union unwrapped.
fn SuccessPayload(comptime F: type) type {
    const info = @typeInfo(F);
    if (info != .@"fn") @compileError("schedule expects a function, got " ++ @typeName(F));
    const ret = info.@"fn".return_type orelse @compileError("schedule expects a function with a known return type");
    return switch (@typeInfo(ret)) {
        .error_union => |eu| eu.payload,
        else => ret,
    };
}

/// One background invocation of `work`, whose payload is handed to `done` on
/// the main thread (`OneShotWorker`).
fn OneShot(comptime work: anytype, comptime done: anytype, comptime Ctx: type) type {
    const WorkFn = @TypeOf(work);
    const Payload = SuccessPayload(WorkFn);
    const Return = @typeInfo(WorkFn).@"fn".return_type.?;

    return struct {
        const Self = @This();

        gpa: Allocator,
        args: std.meta.ArgsTuple(WorkFn),
        done_ctx: Ctx,
        dispatcher: util.Dispatcher,
        log: *LogApi,
        result: Payload = undefined,

        fn threadMain(self: *Self) void {
            switch (@typeInfo(Return)) {
                .error_union => {
                    if (@call(.auto, work, self.args)) |value| {
                        self.result = value;
                    } else |err| {
                        self.log.err("unhandled exception in a background task: {s}", .{@errorName(err)});
                        self.gpa.destroy(self);
                        return;
                    }
                },
                else => self.result = @call(.auto, work, self.args),
            }
            self.dispatcher.post(.{ .ctx = self, .run = Self.runOnMain });
        }

        fn runOnMain(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            const gpa = self.gpa;
            if (Payload == void) {
                const ctx = self.done_ctx;
                gpa.destroy(self);
                done(ctx);
            } else {
                const value = self.result;
                const ctx = self.done_ctx;
                gpa.destroy(self);
                done(ctx, value);
            }
        }
    };
}

/// API for scheduling background tasks.
pub const ThreadingApi = struct {
    gpa: Allocator,
    io: Io,
    log: *LogApi,
    dispatcher: util.Dispatcher,
    /// Every thread spawned by `schedule`, so `deinit` can wait for them
    /// (the Python thread pool dies with the application; tests must not
    /// leave threads behind).
    mutex: Io.Mutex = .init,
    running: std.ArrayList(std.Thread) = .empty,

    pub fn init(self: *ThreadingApi, gpa: Allocator, io: Io, log: *LogApi, dispatcher: util.Dispatcher) void {
        self.* = .{ .gpa = gpa, .io = io, .log = log, .dispatcher = dispatcher };
    }

    /// Joins every background task still running. Tasks that posted their
    /// result but whose main-thread closure has not run yet stay queued in
    /// the dispatcher; they own their state and are safe to run later.
    pub fn deinit(self: *ThreadingApi) void {
        self.mutex.lockUncancelable(self.io);
        const threads = self.running.toOwnedSlice(self.gpa) catch &.{};
        self.mutex.unlock(self.io);

        for (threads) |thread| thread.join();
        self.gpa.free(threads);
        self.running.deinit(self.gpa);
        self.* = undefined;
    }

    /// Runs `work(work_args...)` on a new thread and calls
    /// `done(done_ctx, result)` on the main thread through the dispatcher.
    /// A `work` that returns `void` calls `done(done_ctx)`.
    /// `done_ctx` must be a mutable single-item pointer with a stable address.
    ///
    /// Returns `false` when the task could not be started (out of memory or
    /// no thread available); the error is logged and `done` will never run,
    /// so the caller can release whatever it prepared for the callback.
    pub fn schedule(
        self: *ThreadingApi,
        comptime work: anytype,
        work_args: std.meta.ArgsTuple(@TypeOf(work)),
        comptime done: anytype,
        done_ctx: anytype,
    ) bool {
        const Ctx = @TypeOf(done_ctx);
        const ctx_info = @typeInfo(Ctx);
        if (ctx_info != .pointer or ctx_info.pointer.size != .one or ctx_info.pointer.attrs.@"const")
            @compileError("schedule: done_ctx must be a mutable single-item pointer, got " ++ @typeName(Ctx));

        const OneShotType = OneShot(work, done, Ctx);
        const job = self.gpa.create(OneShotType) catch {
            self.log.err("cannot schedule a background task: out of memory", .{});
            return false;
        };
        job.* = .{
            .gpa = self.gpa,
            .args = work_args,
            .done_ctx = done_ctx,
            .dispatcher = self.dispatcher,
            .log = self.log,
        };

        const thread = std.Thread.spawn(.{ .allocator = self.gpa }, OneShotType.threadMain, .{job}) catch |err| {
            self.log.err("cannot spawn a background thread: {s}", .{@errorName(err)});
            self.gpa.destroy(job);
            return false;
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running.append(self.gpa, thread) catch {
            // The thread already runs; nothing to join.
            thread.detach();
        };
        return true;
    }
};

/// Long-lived worker draining a FIFO task queue on its own thread
/// (port of `QueueWorker`).
///
/// `Task` is the queued payload (a value or a pointer), `Context` the state
/// handed to the `process` callback, which runs on the worker thread.
pub fn QueueWorker(comptime Task: type, comptime Context: type) type {
    return struct {
        const Self = @This();

        pub const ProcessFn = *const fn (ctx: Context, task: Task) TaskError!void;
        pub const HookFn = *const fn (ctx: Context) void;
        /// Called for every task dropped without being processed (`clearTasks`,
        /// `stop`). Runs on the thread that drops, so it must be thread safe
        /// and must not block: the video band worker releases the stream
        /// reference its tasks own here.
        pub const DropFn = *const fn (ctx: Context, task: Task) void;

        gpa: Allocator,
        io: Io,
        log: *LogApi,
        ctx: Context,
        process: ProcessFn,
        /// Called on the worker thread before the loop starts.
        on_started: ?HookFn = null,
        /// Called on the worker thread after the loop ends.
        on_finished: ?HookFn = null,
        /// Called for dropped tasks (see `DropFn`).
        drop: ?DropFn = null,

        mutex: Io.Mutex = .init,
        cond: Io.Condition = .init,
        queue: std.ArrayList(Task) = .empty,
        running: bool = false,
        thread: ?std.Thread = null,

        pub fn init(
            self: *Self,
            gpa: Allocator,
            io: Io,
            log: *LogApi,
            ctx: Context,
            process: ProcessFn,
        ) void {
            self.* = .{ .gpa = gpa, .io = io, .log = log, .ctx = ctx, .process = process };
        }

        /// Starts the worker thread (idempotent).
        pub fn start(self: *Self) std.Thread.SpawnError!void {
            if (self.thread != null) return;
            self.running = true;
            self.thread = try std.Thread.spawn(.{ .allocator = self.gpa }, Self.run, .{self});
        }

        /// Drops every pending task and joins the worker thread.
        pub fn stop(self: *Self) void {
            self.clearTasks();

            self.mutex.lockUncancelable(self.io);
            self.running = false;
            self.cond.signal(self.io);
            self.mutex.unlock(self.io);

            if (self.thread) |thread| {
                thread.join();
                self.thread = null;
            }
        }

        /// Frees the queue; the worker must have been stopped.
        pub fn deinit(self: *Self) void {
            self.stop();
            self.queue.deinit(self.gpa);
            self.* = undefined;
        }

        /// Appends a task to the queue. Returns false when the task could not
        /// be queued (out of memory), in which case the caller keeps its
        /// resources.
        pub fn schedule(self: *Self, task: Task) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.queue.append(self.gpa, task) catch {
                self.log.err("cannot queue a background task: out of memory", .{});
                return false;
            };
            self.cond.signal(self.io);
            return true;
        }

        /// Removes all remaining tasks without processing them (Python's
        /// `clearTasks`; does not fire the finished signal). Every dropped task
        /// is handed to `drop` so its resources are released.
        pub fn clearTasks(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            const dropped = self.queue.toOwnedSlice(self.gpa) catch blk: {
                self.queue.clearRetainingCapacity();
                break :blk &.{};
            };
            self.queue = .empty;
            self.mutex.unlock(self.io);
            defer self.gpa.free(dropped);

            if (self.drop) |hook| {
                for (dropped) |task| hook(self.ctx, task);
            }
        }

        /// Number of queued (not yet started) tasks.
        pub fn pendingCount(self: *Self) usize {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.queue.items.len;
        }

        fn run(self: *Self) void {
            if (self.on_started) |hook| hook(self.ctx);

            while (true) {
                self.mutex.lockUncancelable(self.io);
                while (self.queue.items.len == 0 and self.running) {
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                if (!self.running) {
                    self.mutex.unlock(self.io);
                    break;
                }
                const task = self.queue.orderedRemove(0);
                self.mutex.unlock(self.io);

                self.process(self.ctx, task) catch |err| {
                    self.log.err("unhandled exception in a background task: {s}", .{@errorName(err)});
                };
            }

            if (self.on_finished) |hook| hook(self.ctx);
        }
    };
}

const testing = std.testing;
const QueueDispatcher = util.QueueDispatcher;

/// Drains the dispatcher until `counter` changed (its `count`/`calls` field is
/// updated on the main thread) or a timeout expires; returns whether it did.
fn waitFor(counter: anytype, queue: *QueueDispatcher) !bool {
    const start = Io.Timestamp.now(testing.io, .awake);
    while (true) {
        if (countOf(counter) > 0) return true;
        _ = queue.drain();
        if (countOf(counter) > 0) return true;
        if (start.durationTo(Io.Timestamp.now(testing.io, .awake)).toSeconds() > 10) return false;
        Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
}

fn countOf(counter: anytype) usize {
    const T = @TypeOf(counter.*);
    if (@hasField(T, "calls")) return counter.calls;
    if (@hasField(T, "count")) return counter.count;
    @compileError("no counter field in " ++ @typeName(T));
}

test "schedule delivers the result on the main thread" {
    const cfg_mod = @import("cfg");
    var config = try cfg_mod.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());
    defer log_api.deinit();

    var threading: ThreadingApi = undefined;
    threading.init(testing.allocator, testing.io, &log_api, queue.dispatcher());
    defer threading.deinit();

    const Receiver = struct {
        value: i32 = 0,
        calls: usize = 0,

        fn onDone(self: *@This(), result: i32) void {
            self.value = result;
            self.calls += 1;
        }

        fn compute(a: i32, b: i32) i32 {
            return a + b;
        }
    };

    var receiver: Receiver = .{};
    try testing.expect(threading.schedule(Receiver.compute, .{ 20, 22 }, Receiver.onDone, &receiver));

    // The result only appears once the dispatcher delivers it.
    try testing.expectEqual(@as(usize, 0), receiver.calls);
    try testing.expect(try waitFor(&receiver, &queue));
    try testing.expectEqual(@as(usize, 1), receiver.calls);
    try testing.expectEqual(@as(i32, 42), receiver.value);
}

test "schedule swallows and logs errors from the work function" {
    const cfg_mod = @import("cfg");
    var config = try cfg_mod.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());
    defer log_api.deinit();

    var threading: ThreadingApi = undefined;
    threading.init(testing.allocator, testing.io, &log_api, queue.dispatcher());
    defer threading.deinit();

    const Collector = struct {
        count: usize = 0,
        fn onEntry(self: *@This(), entry: @import("log.zig").LogEntry) void {
            _ = entry;
            self.count += 1;
        }
    };
    var collector: Collector = .{};
    try log_api.logged.connect(testing.allocator, &collector, Collector.onEntry);

    const Receiver = struct {
        called: bool = false,
        fn onDone(self: *@This()) void {
            self.called = true;
        }
    };
    var receiver: Receiver = .{};

    const Worker = struct {
        fn run() !void {
            return error.Boom;
        }
    };
    try testing.expect(threading.schedule(Worker.run, .{}, Receiver.onDone, &receiver));
    try testing.expect(try waitFor(&collector, &queue));
    try testing.expect(!receiver.called);
    // "error" level is enabled by default: one log entry for the failure.
    try testing.expectEqual(@as(usize, 1), collector.count);
}

test "queue worker processes tasks in order and can be cleared" {
    const cfg_mod = @import("cfg");
    var config = try cfg_mod.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());
    defer log_api.deinit();

    const State = struct {
        mutex: Io.Mutex = .init,
        io: Io,
        seen: std.ArrayList(u32) = .empty,
        gpa: Allocator,
        done: Io.Condition = .init,

        fn process(self: *@This(), task: u32) TaskError!void {
            self.mutex.lockUncancelable(self.io);
            try self.seen.append(self.gpa, task);
            const finished = self.seen.items.len >= 3;
            self.mutex.unlock(self.io);
            if (finished) self.done.signal(self.io);
        }

        fn count(self: *@This()) usize {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.seen.items.len;
        }
    };

    var state: State = .{ .io = testing.io, .gpa = testing.allocator };
    defer state.seen.deinit(testing.allocator);

    var worker: QueueWorker(u32, *State) = undefined;
    worker.init(testing.allocator, testing.io, &log_api, &state, State.process);
    defer worker.deinit();

    try worker.start();
    try testing.expect(worker.schedule(1));
    try testing.expect(worker.schedule(2));
    try testing.expect(worker.schedule(3));

    const start = Io.Timestamp.now(testing.io, .awake);
    while (state.count() < 3) {
        if (start.durationTo(Io.Timestamp.now(testing.io, .awake)).toSeconds() > 10) break;
        Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, state.seen.items);

    // Clearing drops what has not been picked up yet.
    try testing.expect(worker.schedule(4));
    worker.clearTasks();
    try testing.expectEqual(@as(usize, 0), worker.pendingCount());
    worker.stop();
    try testing.expectEqual(@as(usize, 3), state.count());
}
