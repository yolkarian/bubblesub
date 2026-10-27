//! `file-properties` command (port of `bubblesub/cmd/file_properties.py`).
//!
//! The Python module is almost entirely a Qt dialog; only the rescaling of
//! styles and of `\bord`/`\pos`/`\move`/`\fs` override tags is not widget
//! code. That logic lives here as pure functions so the dialog in
//! `src/ui/dialogs/` can call them:
//!
//! * [`rescaleStyles`] — `_rescale_styles(api, factor)`;
//! * [`rescaleAssTags`] — `_rescale_ass_tags(api, x_factor, y_factor)`;
//! * [`resolutionRescaleFactors`] — the `old_res`/`new_res` decision of
//!   `_commit` (which factors to apply, if any).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass_tags = @import("ass_tags");
const fmt = @import("fmt");

/// `_rescale_styles(api, factor)`: scales every style of the file.
pub fn rescaleStyles(a: *api.Api, factor: f64) void {
    const styles = a.subs.styles();
    for (styles.slice()) |style| style.scale(factor);
}

/// The two factors computed by `_commit` when the resolution changes, or
/// `null` when the old or the new resolution has a zero side (in which case
/// the Python code does not rescale).
pub fn resolutionRescaleFactors(old_res: [2]i64, new_res: [2]i64) ?[2]f64 {
    if (old_res[0] == new_res[0] and old_res[1] == new_res[1]) return null;
    if (old_res[0] == 0 or old_res[1] == 0) return null;
    if (new_res[0] == 0 or new_res[1] == 0) return null;
    return .{
        @as(f64, @floatFromInt(new_res[0])) / @as(f64, @floatFromInt(old_res[0])),
        @as(f64, @floatFromInt(new_res[1])) / @as(f64, @floatFromInt(old_res[1])),
    };
}

/// `_rescale_ass_tags(api, x_factor, y_factor)`: rescales the border/shadow
/// sizes, positions, moves and font sizes of every event text.
///
/// Like the Python helper, an unparsable line leaves the *whole* pass
/// unfinished: the events processed before it keep their new text and the
/// remaining ones are not touched (the Python `return` inside the loop does
/// exactly that).
pub fn rescaleAssTags(a: *api.Api, x_factor: f64, y_factor: f64) !void {
    const gpa = a.gpa;
    for (a.subs.events().slice()) |event| {
        const items = ass_tags.parse(gpa, event.text, null) catch |err| switch (err) {
            // `except ass_tag_parser.ParseError: return`.
            error.ParseError, error.InvalidNumber => return,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer ass_tags.freeItems(gpa, items);

        const mutable = try gpa.dupe(ass_tags.Item, items);
        defer gpa.free(mutable);

        for (mutable) |*item| {
            switch (item.*) {
                .border => |*tag| if (tag.size) |size| {
                    tag.size = size * y_factor;
                },
                .x_border => |*tag| if (tag.size) |size| {
                    tag.size = size * y_factor;
                },
                .y_border => |*tag| if (tag.size) |size| {
                    tag.size = size * y_factor;
                },
                .shadow => |*tag| if (tag.size) |size| {
                    tag.size = size * y_factor;
                },
                .x_shadow => |*tag| if (tag.size) |size| {
                    tag.size = size * y_factor;
                },
                .y_shadow => |*tag| if (tag.size) |size| {
                    tag.size = size * y_factor;
                },
                .position => |*tag| {
                    if (tag.x) |x| tag.x = @floatFromInt(pyInt(@as(f64, x) * x_factor));
                    if (tag.y) |y| tag.y = @floatFromInt(pyInt(@as(f64, y) * y_factor));
                },
                .rotation_origin => |*tag| {
                    if (tag.x) |x| tag.x = @floatFromInt(pyInt(@as(f64, x) * x_factor));
                    if (tag.y) |y| tag.y = @floatFromInt(pyInt(@as(f64, y) * y_factor));
                },
                .move => |*tag| {
                    tag.x1 = @floatFromInt(pyInt(tag.x1 * x_factor));
                    tag.y1 = @floatFromInt(pyInt(tag.y1 * y_factor));
                    tag.x2 = @floatFromInt(pyInt(tag.x2 * x_factor));
                    tag.y2 = @floatFromInt(pyInt(tag.y2 * y_factor));
                },
                .font_size => |*tag| if (tag.size) |size| {
                    // `item.size = int(item.size * y_factor)`.
                    tag.size = @floatFromInt(pyInt(size * y_factor));
                },
                else => {},
            }
        }

        const composed = ass_tags.compose(gpa, mutable) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer gpa.free(composed);
        try event.setText(composed);
    }
}

/// Python's `int(float)`: truncation toward zero (the ASS tag fields are
/// ints there, so the multiplied values are truncated the same way).
fn pyInt(value: f64) i64 {
    if (std.math.isNan(value)) return 0;
    if (!std.math.isFinite(value)) {
        return if (value > 0) std.math.maxInt(i32) else std.math.minInt(i32);
    }
    const truncated = @trunc(value);
    if (truncated >= 2147483647.0) return std.math.maxInt(i32);
    if (truncated <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(truncated);
}

// ---------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------

fn run(ctx: *api.Context) anyerror!void {
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    try ctx.api.gui.showFileProperties();
}

pub const file_properties: api.Command = .{
    .names = &.{"file-properties"},
    .help_text = "Opens up the metadata editor dialog.",
    .run = run,
};

pub const commands = [_]*const api.Command{&file_properties};

const testing = std.testing;
const cmd_test_util = @import("common/test_util.zig");

test "resolution rescale factors match the commit logic" {
    try testing.expectEqual(@as(?[2]f64, null), resolutionRescaleFactors(.{ 640, 480 }, .{ 640, 480 }));
    try testing.expectEqual(@as(?[2]f64, null), resolutionRescaleFactors(.{ 0, 480 }, .{ 1280, 720 }));
    try testing.expectEqual(@as(?[2]f64, null), resolutionRescaleFactors(.{ 640, 480 }, .{ 0, 720 }));

    const factors = resolutionRescaleFactors(.{ 640, 480 }, .{ 1280, 960 }).?;
    try testing.expectEqual(@as(f64, 2.0), factors[0]);
    try testing.expectEqual(@as(f64, 2.0), factors[1]);

    const halves = resolutionRescaleFactors(.{ 1280, 720 }, .{ 640, 360 }).?;
    try testing.expectEqual(@as(f64, 0.5), halves[0]);
    try testing.expectEqual(@as(f64, 0.5), halves[1]);
}

test "rescale styles scales every style" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    const styles = f.api.subs.styles();
    try styles.append(try fmt.ass.Style.create(testing.allocator, .{
        .name = "Default",
        .font_size = 20,
        .outline = 3,
        .shadow = 2,
        .margin_left = 10,
        .margin_right = 20,
        .margin_vertical = 30,
    }));

    rescaleStyles(&f.api, 2);
    const style = styles.get(0);
    try testing.expectEqual(@as(i32, 40), style.font_size);
    try testing.expectEqual(@as(f64, 6), style.outline);
    try testing.expectEqual(@as(f64, 4), style.shadow);
    try testing.expectEqual(@as(i32, 20), style.margin_left);
    try testing.expectEqual(@as(i32, 40), style.margin_right);
    try testing.expectEqual(@as(i32, 60), style.margin_vertical);
}

test "rescale ass tags rescales borders, positions, moves and font sizes" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    const events = f.api.subs.events();
    try events.append(try fmt.ass.Event.create(testing.allocator, .{
        .text = "{\\bord2\\shad3\\pos(100,200)\\move(10,20,30,40)\\fs12}text",
    }));
    try events.append(try fmt.ass.Event.create(testing.allocator, .{
        .text = "plain text",
    }));

    try rescaleAssTags(&f.api, 2, 4);
    try testing.expectEqualStrings(
        "{\\bord8\\shad12\\pos(200,800)\\move(20,80,60,160)\\fs48}text",
        events.get(0).text,
    );
    try testing.expectEqualStrings("plain text", events.get(1).text);
}

test "a malformed line stops the tag rescaling" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    const events = f.api.subs.events();
    try events.append(try fmt.ass.Event.create(testing.allocator, .{
        .text = "{\\fs10}first",
    }));
    try events.append(try fmt.ass.Event.create(testing.allocator, .{
        .text = "{unclosed",
    }));
    try events.append(try fmt.ass.Event.create(testing.allocator, .{
        .text = "{\\fs20}last",
    }));

    try rescaleAssTags(&f.api, 1, 2);
    // The first two lines were processed before the parse error, the third
    // one was not reached.
    try testing.expectEqualStrings("{\\fs20}first", events.get(0).text);
    try testing.expectEqualStrings("{unclosed", events.get(1).text);
    try testing.expectEqualStrings("{\\fs20}last", events.get(2).text);
}
