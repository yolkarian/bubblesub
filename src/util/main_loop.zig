//! GLib main loop plumbing shared by the GTK frontend and the headless
//! session (`bubblesub --headless`): the `Dispatcher` that runs tasks on the
//! main loop, and Unix signal and file descriptor watches.
//!
//! Only GLib is involved, so the headless session gets the exact same
//! dispatching as the GUI without initializing GTK (and without a display).

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("c_glib");
const Dispatcher = @import("dispatcher.zig").Dispatcher;

pub const TRUE: c.gboolean = 1;
pub const FALSE: c.gboolean = 0;
/// `G_SOURCE_REMOVE`: returned from a source callback to unregister it.
pub const SOURCE_REMOVE: c.gboolean = 0;
/// `G_SOURCE_CONTINUE`.
pub const SOURCE_CONTINUE: c.gboolean = 1;

/// `g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, …)` with a heap allocated
/// closure: the main-loop implementation of `util.Dispatcher`. It is thread
/// safe, so background workers may post from any thread.
pub const IdleDispatcher = struct {
    gpa: Allocator,

    const Closure = struct {
        gpa: Allocator,
        task: Dispatcher.Task,
    };

    pub fn init(gpa: Allocator) IdleDispatcher {
        return .{ .gpa = gpa };
    }

    pub fn dispatcher(self: *IdleDispatcher) Dispatcher {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Dispatcher.VTable = .{ .post = post };

    fn post(ctx: *anyopaque, task: Dispatcher.Task) void {
        const self: *IdleDispatcher = @ptrCast(@alignCast(ctx));
        const closure = self.gpa.create(Closure) catch @panic("out of memory queueing a main-loop task");
        closure.* = .{ .gpa = self.gpa, .task = task };
        _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, idleCallback, closure, closureDestroy);
    }

    fn idleCallback(data: ?*anyopaque) callconv(.c) c.gboolean {
        const closure: *Closure = @ptrCast(@alignCast(data));
        const task = closure.task;
        // GLib frees the closure through `closureDestroy` when it finalizes
        // the source, right after this `SOURCE_REMOVE`; freeing it here as
        // well would be a double free.
        task.run(task.ctx);
        return SOURCE_REMOVE;
    }

    fn closureDestroy(data: ?*anyopaque) callconv(.c) void {
        const closure: *Closure = @ptrCast(@alignCast(data));
        closure.gpa.destroy(closure);
    }
};

/// Source callback for [`addSignalHandler`].
pub const SignalHandler = *const fn (data: ?*anyopaque) callconv(.c) c.gboolean;

/// Runs `handler` on the main loop when `signum` arrives
/// (`g_unix_signal_add`); returns the source id.
pub fn addSignalHandler(signum: c_int, handler: SignalHandler, data: ?*anyopaque) c.guint {
    return c.g_unix_signal_add(signum, handler, data);
}

/// Conditions of a file descriptor watch (`GIOCondition`).
pub const IoCondition = struct {
    pub const in: c_uint = c.G_IO_IN;
    pub const out: c_uint = c.G_IO_OUT;
    pub const err: c_uint = c.G_IO_ERR;
    pub const hup: c_uint = c.G_IO_HUP;
    pub const nval: c_uint = c.G_IO_NVAL;
};

/// Source callback for [`addFdWatch`]: return [`SOURCE_REMOVE`] to stop
/// watching.
pub const FdHandler = *const fn (fd: c_int, condition: c.GIOCondition, data: ?*anyopaque) callconv(.c) c.gboolean;

/// Calls `handler` on the main loop whenever `fd` meets `condition`
/// (`g_unix_fd_add`); returns the source id.
pub fn addFdWatch(fd: c_int, condition: c_uint, handler: FdHandler, data: ?*anyopaque) c.guint {
    return c.g_unix_fd_add(fd, condition, handler, data);
}

/// Calls `handler` every `interval_ms` until it returns [`SOURCE_REMOVE`]
/// (`g_timeout_add`); returns the source id.
pub fn addTimeout(interval_ms: c_uint, handler: SignalHandler, data: ?*anyopaque) c.guint {
    return c.g_timeout_add(interval_ms, handler, data);
}

/// Removes a source added by one of the functions above.
pub fn removeSource(id: c.guint) void {
    _ = c.g_source_remove(id);
}

/// A `GMainLoop` on the default context: the headless session's event loop.
pub const MainLoop = struct {
    loop: *c.GMainLoop,

    pub fn create() MainLoop {
        return .{ .loop = c.g_main_loop_new(null, FALSE).? };
    }

    pub fn destroy(self: *MainLoop) void {
        c.g_main_loop_unref(self.loop);
        self.* = undefined;
    }

    /// Runs until [`quit`].
    pub fn run(self: *MainLoop) void {
        c.g_main_loop_run(self.loop);
    }

    pub fn quit(self: *MainLoop) void {
        c.g_main_loop_quit(self.loop);
    }
};

/// Runs the callbacks already queued on the default context (bounded, so a
/// source that keeps rescheduling itself cannot hang the caller). Used at
/// shutdown: queued closures own heap memory that is only released when they
/// run.
pub fn drainPending(budget: usize) void {
    var left = budget;
    while (left > 0 and c.g_main_context_iteration(null, FALSE) != 0) : (left -= 1) {}
}

test "idle dispatcher runs tasks on the main context" {
    var dispatcher_state = IdleDispatcher.init(std.testing.allocator);
    const d = dispatcher_state.dispatcher();
    const Counter = struct {
        fn bump(count: *usize) void {
            count.* += 1;
        }
    };
    var count: usize = 0;
    try d.call(std.testing.allocator, Counter.bump, .{&count});
    try d.call(std.testing.allocator, Counter.bump, .{&count});
    drainPending(100);
    try std.testing.expectEqual(@as(usize, 2), count);
}
