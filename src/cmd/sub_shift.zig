//! `sub-shift` (port of `bubblesub/cmd/sub_shift.py`).
//!
//! The amount comes from `--by` (a relative time expression), `--to` (where
//! the first line should start) or, without either, the time jump dialog
//! (`api.gui.askShift`): a relative amount is added to every timestamp, an
//! absolute one first has the start of the first line subtracted. The amount
//! becomes a `Pts` expression (`f"{delta:+d}ms"`), so the shift goes through
//! the same arithmetic (and frame alignment) as the other timestamp
//! arguments.

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");
const Pts = sub_util.Pts;

/// `sub-shift [-t|--target=selected] [--by | --to] [--no-align]`.
pub const sub_shift: api.Command = .{
    .names = &.{"sub-shift"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Shifts given subtitles.",
    .help_text_extra = "Without --by or --to, prompts user to provide amount to shift by.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to shift",
        },
        .{
            .dest = "by",
            .value_type = .time,
            .flags = &.{"--by"},
            .group = 0,
            .help = "amount to shift by: 500 or +500ms later, --by=-1.5s earlier (a negative value with a unit follows =), +2f two frames",
        },
        .{
            .dest = "to",
            .value_type = .time,
            .flags = &.{"--to"},
            .group = 0,
            .help = "new start of the first subtitle; the others keep their distance to it",
        },
        .{
            .dest = "no_align",
            .flags = &.{"--no-align"},
            .action = .store_true,
            .help = "don't realign subtitles to video frames",
        },
    },
    .groups = &.{.{}},
    .examples = &.{
        .{ .cmdline = "sub-shift -t all --by -250", .help = "everything a quarter second earlier" },
        .{ .cmdline = "sub-shift -t 10..9999 --to 1:02.000", .help = "move lines 10 onward so that line 10 starts at 1:02" },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runShift,
};

fn runShift(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to update", .{});

    const align_frames = !ctx.flag("no_align");
    var delta = try getDelta(ctx, subs);

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    for (subs) |sub| {
        sub.beginUpdate();
        try shiftOne(ctx, &delta, sub, true, align_frames);
        try shiftOne(ctx, &delta, sub, false, align_frames);
        sub.endUpdate();
    }
}

/// `delta.get(origin=…, align_to_near_frame=…)` with the `Pts` error mapping.
fn shiftOne(
    ctx: *api.Context,
    delta: *Pts,
    sub: *sub_util.Event,
    is_start: bool,
    align_frames: bool,
) anyerror!void {
    const origin = if (is_start) sub.start else sub.end;
    const value = delta.get(ctx.arena, origin, align_frames) catch |err| switch (err) {
        error.CommandError => return ctx.fail("{s}", .{delta.message}),
        error.CommandCanceled => return error.CommandCanceled,
        error.ResourceUnavailable => return error.ResourceUnavailable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (is_start) sub.setStart(value) else sub.setEnd(value);
}

/// `_get_delta`: `--by` as given (made relative), or `--to` / the dialog
/// answer as a `Pts` expression.
fn getDelta(ctx: *api.Context, subs: []const *sub_util.Event) anyerror!Pts {
    if (ctx.str("by")) |text| {
        // A bare amount would be absolute in `Pts`; a shift is relative.
        const signed = text.len > 0 and (text[0] == '+' or text[0] == '-');
        const expr = if (signed) text else try std.fmt.allocPrint(ctx.arena, "+{s}", .{text});
        return .{ .api = ctx.api, .expr = expr };
    }

    var delta: i64 = undefined;
    if (try sub_util.ptsValue(ctx, "to", null, false)) |target| {
        delta = target - subs[0].start;
    } else {
        const answer = ctx.api.gui.askShift(ctx.arena) orelse return error.CommandCanceled;
        delta = answer.value;
        if (!answer.is_relative and subs.len != 0) delta -= subs[0].start;
    }

    // `f"{delta:+d}ms"` — always signed, milliseconds.
    const expr = if (delta < 0)
        try std.fmt.allocPrint(ctx.arena, "-{d}ms", .{-delta})
    else
        try std.fmt.allocPrint(ctx.arena, "+{d}ms", .{delta});
    return .{ .api = ctx.api, .expr = expr };
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_shift};

test {
    std.testing.refAllDecls(@This());
}
