//! `sub-stretch` (port of `bubblesub/cmd/sub_stretch.py`).
//!
//! Linearly rescales the timestamps of the given lines so that the first one
//! starts at `--start` and the last one starts at `--end`. Both reference
//! points are dialogue *starts* (aligning by start makes more sense than by
//! end here); every timestamp — ends included — is mapped through the same
//! affine function, then optionally snapped to the closest video frame.

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

/// `sub-stretch [-t|--target=selected] [--no-align] -s|--start -e|--end`.
pub const sub_stretch: api.Command = .{
    .names = &.{"sub-stretch"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Stretches given subtitles to fit between new timestamp range.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to stretch",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign subtitles to video frames",
        },
        .{
            .dest = "start",
            .value_type = .time,
            .flags = &.{ "-s", "--start" },
            .required = true,
            .help = "starting subtitle new start timestamp",
        },
        .{
            .dest = "end",
            .value_type = .time,
            .flags = &.{ "-e", "--end" },
            .required = true,
            .help = "ending subtitle new start timestamp",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runStretch,
};

fn runStretch(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to update", .{});

    const align_frames = !ctx.flag("no_align");
    const start = (try sub_util.ptsValue(ctx, "start", null, align_frames)).?;
    const end = (try sub_util.ptsValue(ctx, "end", null, align_frames)).?;

    // Use the beginnings of the dialogues as the reference points for both
    // sides of the range.
    const old_start = subs[0].start;
    const old_end = subs[subs.len - 1].start;

    ctx.api.log.info("{d}", .{old_start});
    ctx.api.log.info("{d}", .{old_end});

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    for (subs) |sub| {
        sub.beginUpdate();
        sub.setStart(try adjust(ctx, sub.start, start, end, old_start, old_end, align_frames));
        sub.setEnd(try adjust(ctx, sub.end, start, end, old_start, old_end, align_frames));
        sub.endUpdate();
    }
}

/// The nested `adjust` closure: `int(start + (pts - old_start) * (end - start)
/// / (old_end - old_start))`, optionally frame aligned.
fn adjust(
    ctx: *api.Context,
    pts: i64,
    start: i64,
    end: i64,
    old_start: i64,
    old_end: i64,
    align_frames: bool,
) anyerror!i64 {
    // Python's `(pts - old_start) * (end - start) / (old_end - old_start)` is
    // an exact int product divided by an exact int: the result is the
    // correctly rounded double of the ratio. Real timestamps keep the product
    // far below 2^53, so converting it to double is exact and the division
    // rounds identically.
    const numerator = @as(f64, @floatFromInt(@as(i128, pts - old_start) * @as(i128, end - start)));
    const denominator = @as(f64, @floatFromInt(@as(i128, old_end - old_start)));
    if (denominator == 0) {
        // Python raised `ZeroDivisionError`, which the runner reported as a
        // command failure.
        return ctx.fail("division by zero", .{});
    }
    const ratio = numerator / denominator;
    var value: i64 = @intFromFloat(@trunc(@as(f64, @floatFromInt(start)) + ratio));

    if (align_frames and ctx.api.video.hasCurrentStream()) {
        const stream = ctx.api.video.currentStream() catch return error.ResourceUnavailable;
        value = stream.alignPtsToNearFrame(value) catch return error.ResourceUnavailable;
    }
    return value;
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_stretch};

test {
    std.testing.refAllDecls(@This());
}
