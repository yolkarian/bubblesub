//! `sub-shift` amount prompt (port of `SubtitlesShiftCommand._get_delta` in
//! `bubblesub/cmd/sub_shift.py`).
//!
//! `time_jump_dialog(absolute_label="Time to move to:",
//! relative_label="Time to add:", relative_checked=True)`: the time field with
//! the relative/absolute choice, answered through the shared modal prompt of
//! `dialogs/common.zig`. The relative flag tells `cmd/sub_shift.zig` whether to
//! subtract the first selected line's start.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");

const App = @import("../app.zig").App;
const common = @import("common.zig");

/// The dialog labels, in the order of the Python call.
pub const relative_label = "Time to add:";
pub const absolute_label = "Time to move to:";

/// `time_jump_dialog(...)`; null when cancelled (`CommandCanceled`).
pub fn askShift(app: *App, gpa: Allocator) ?api.ShiftRequest {
    _ = gpa;
    const result = common.timeJumpDialog(
        app.gpa,
        app.windowPtr(),
        .{
            .value = 0,
            .relative_checked = true,
            .show_radio = true,
        },
        relative_label,
        absolute_label,
    ) orelse return null;
    return .{ .value = result.value, .is_relative = result.is_relative };
}

const testing = std.testing;

test "the shift labels match the python dialog" {
    try testing.expectEqualStrings("Time to add:", relative_label);
    try testing.expectEqualStrings("Time to move to:", absolute_label);
}
