//! `sub-move --gui` position prompt (port of
//! `SubtitlesMoveCommand._show_dialog` in `bubblesub/cmd/sub_move.py`).
//!
//! `QInputDialog` in integer mode: label "Line number to move subtitles
//! to:", range 1..len(events), starting at the first selected line (1-based).
//! The answer is converted to a 0-based index like the Python code does.

const std = @import("std");

const api = @import("api");

const App = @import("../app.zig").App;
const common = @import("common.zig");

/// The prompt text of `_show_dialog`.
pub const prompt_label = "Line number to move subtitles to:";

/// The window title (Qt's `QInputDialog` had none; the port names the window
/// after the command).
pub const window_title = "Move subtitles";

/// The 0-based target line, or null when the dialog was cancelled
/// (`CommandCanceled`). `indexes` are the 0-based indexes of the moved lines.
pub fn askMovePosition(app: *App, indexes: []const usize) ?usize {
    const total = app.api.subs.events().len();
    if (total == 0) return null;
    const value: i64 = if (indexes.len > 0) @intCast(indexes[0] + 1) else 1;
    const answer = common.askNumber(
        app.gpa,
        app.windowPtr(),
        window_title,
        prompt_label,
        1,
        @intCast(total),
        value,
    ) orelse return null;
    return @intCast(answer - 1);
}

const testing = std.testing;

test "the move prompt matches the python dialog" {
    try testing.expectEqualStrings("Line number to move subtitles to:", prompt_label);
}

test "the answer is converted to a zero based index" {
    // `return dialog.intValue() - 1`.
    const answer: i64 = 1;
    try testing.expectEqual(@as(usize, 0), @as(usize, @intCast(answer - 1)));
}
