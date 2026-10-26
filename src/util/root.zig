//! General purpose helpers shared by every other module
//! (port of `bubblesub/util.py`, `bubblesub/errors.py` and friends).

pub const Signal = @import("signal.zig").Signal;
pub const Dispatcher = @import("dispatcher.zig").Dispatcher;
pub const QueueDispatcher = @import("dispatcher.zig").QueueDispatcher;

test {
    _ = @import("signal.zig");
    _ = @import("dispatcher.zig");
}
