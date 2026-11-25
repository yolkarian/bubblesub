//! General purpose helpers shared by every other module
//! (port of `bubblesub/util.py`, `bubblesub/errors.py` and friends).

const std = @import("std");

pub const Signal = @import("signal.zig").Signal;
pub const Dispatcher = @import("dispatcher.zig").Dispatcher;
pub const QueueDispatcher = @import("dispatcher.zig").QueueDispatcher;
pub const main_loop = @import("main_loop.zig");

pub const time = @import("time.zig");
pub const expr = @import("expr.zig");
pub const ranges = @import("ranges.zig");
pub const text = @import("text.zig");
pub const errors = @import("errors.zig");
pub const regex = @import("regex.zig");
pub const unicode = @import("unicode.zig");

pub const msToTimes = time.msToTimes;
pub const Times = time.Times;
pub const msToStr = time.msToStr;
pub const msToStrAlloc = time.msToStrAlloc;
pub const strToMs = time.strToMs;
pub const StrToMsError = time.StrToMsError;

pub const evalExpr = expr.evalExpr;
pub const EvalError = expr.EvalError;

pub const Range = ranges.Range;
pub const makeRanges = ranges.makeRanges;

pub const sanitizeFileName = text.sanitizeFileName;
pub const ucfirst = text.ucfirst;

pub const ResourceUnavailable = errors.ResourceUnavailable;

test {
    std.testing.refAllDecls(@This());
    _ = @import("signal.zig");
    _ = @import("dispatcher.zig");
    _ = @import("main_loop.zig");
    _ = @import("time.zig");
    _ = @import("expr.zig");
    _ = @import("ranges.zig");
    _ = @import("text.zig");
    _ = @import("regex.zig");
    _ = @import("unicode.zig");
}
