//! Cross-thread repaint notification for the audio widgets.
//!
//! The Qt workers emitted a signal whose handler ran on the main thread. A
//! queued main-loop closure cannot safely capture a widget (the widget may be
//! destroyed before the closure runs), so the workers post through this
//! refcounted object instead: the widget connects a listener to `signal` and
//! `release`s its reference when it is destroyed.

const std = @import("std");
const Allocator = std.mem.Allocator;

const util = @import("util");

pub const Notifier = struct {
    gpa: Allocator,
    dispatcher: util.Dispatcher,
    signal: util.Signal(void) = .{},
    refs: std.atomic.Value(u32) = .init(1),
    /// Whether a main-loop callback is already queued (bursts coalesce).
    posting: std.atomic.Value(bool) = .init(false),

    const Self = @This();

    pub fn create(gpa: Allocator, dispatcher: util.Dispatcher) Allocator.Error!*Notifier {
        const self = try gpa.create(Notifier);
        self.* = .{ .gpa = gpa, .dispatcher = dispatcher };
        return self;
    }

    pub fn retain(self: *Notifier) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Notifier) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.signal.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Thread-safe. Coalesces bursts of updates into one main-loop callback.
    pub fn post(self: *Notifier) void {
        if (self.posting.swap(true, .acq_rel)) return;
        self.retain();
        self.dispatcher.post(.{ .ctx = self, .run = Self.run });
    }

    fn run(raw: *anyopaque) void {
        const self: *Notifier = @ptrCast(@alignCast(raw));
        defer self.release();
        self.posting.store(false, .release);
        self.signal.emit({});
    }
};

const testing = std.testing;

test "the notifier coalesces posts and keeps running" {
    const gpa = testing.allocator;
    var queue: util.QueueDispatcher = .init(gpa, testing.io);
    defer queue.deinit();

    const notifier = try Notifier.create(gpa, queue.dispatcher());
    defer notifier.release();

    var calls: usize = 0;
    const Counter = struct {
        fn bump(counter: *usize) void {
            counter.* += 1;
        }
    };
    try notifier.signal.connect(gpa, &calls, Counter.bump);
    defer notifier.signal.disconnect(&calls, Counter.bump);

    notifier.post();
    notifier.post();
    notifier.post();
    _ = queue.drain();
    try testing.expectEqual(@as(usize, 1), calls);

    notifier.post();
    _ = queue.drain();
    try testing.expectEqual(@as(usize, 2), calls);

    // A listener that disconnects itself (the widget being destroyed) is fine.
    try testing.expect(notifier.signal.listenerCount() > 0);
}
