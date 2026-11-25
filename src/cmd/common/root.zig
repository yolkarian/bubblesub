//! Common command helpers (port of `bubblesub/cmd/common/__init__.py`).
//!
//! Every type here parses the raw string argument lazily, when the command
//! runs, exactly like the Python wrappers did: `ctx.str(dest)` hands over the
//! text and the command calls `Pts.get` / `FancyPath.getLoadPath` /
//! `SubtitlesSelection.getIndexes` itself.

const std = @import("std");

/// `bool.zig` under a non-shadowing name (the module name `bool` would
/// collide with the primitive type).
pub const bool_op = @import("bool.zig");
pub const path = @import("path.zig");
pub const pts = @import("pts.zig");
pub const sub_selection = @import("sub_selection.zig");
pub const json = @import("json.zig");

pub const BooleanOperation = bool_op.BooleanOperation;
pub const FancyPath = path.FancyPath;
pub const Pts = pts.Pts;
pub const Time = pts.Time;
pub const TimeUnit = pts.TimeUnit;
pub const SubtitlesSelection = sub_selection.SubtitlesSelection;

test {
    std.testing.refAllDecls(@This());
    _ = @import("bool.zig");
    _ = @import("path.zig");
    _ = @import("pts.zig");
    _ = @import("sub_selection.zig");
    _ = @import("json.zig");
    _ = @import("test_util.zig");
    _ = @import("pts_test.zig");
    _ = @import("sub_selection_test.zig");
    _ = @import("bool_path_test.zig");
}
