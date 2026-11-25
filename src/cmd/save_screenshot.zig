//! `save-screenshot` command (port of
//! `bubblesub/cmd/save_screenshot.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");
const util = @import("util");
const common = @import("common/root.zig");

/// `"Portable Network Graphics (*.png)"`.
pub const png_filter: api.FileFilter = .{
    .name = "Portable Network Graphics",
    .patterns = &.{"*.png"},
};

fn isEnabled(ctx: *api.Context) bool {
    if (!ctx.api.video.hasCurrentStream()) return false;
    const stream = ctx.api.video.currentStream() catch return false;
    return stream.isReady();
}

/// `int(self.args.width)` / `int(self.args.height)`: the value must be a
/// positive image dimension.
fn sizeArg(ctx: *api.Context, dest: []const u8) anyerror!?u32 {
    const text = ctx.str(dest) orelse return null;
    const value = fmt.ass.util.pyInt(text, 10) catch
        return ctx.fail("argument --{s}: invalid int value: '{s}'", .{ dest, text });
    if (value <= 0) return null;
    return @intCast(value);
}

fn run(ctx: *api.Context) anyerror!void {
    const video = &ctx.api.video;
    const stream = video.currentStream() catch return error.ResourceUnavailable;

    var pts_expr = common.Pts.fromContext(ctx, "pts") orelse
        return ctx.fail("missing argument: pts", .{});
    const pts = pts_expr.get(ctx.arena, null, false) catch |err| switch (err) {
        error.CommandError => return ctx.fail("{s}", .{pts_expr.message}),
        error.CommandCanceled => return error.CommandCanceled,
        error.ResourceUnavailable => return error.ResourceUnavailable,
        error.OutOfMemory => return error.OutOfMemory,
    };

    const name = try ctx.arena.dupe(u8, std.fs.path.basename(stream.path));
    const pts_str = try util.msToStrAlloc(ctx.arena, pts);
    const default_name = try std.fmt.allocPrint(
        ctx.arena,
        "shot-{s}-{s}.png",
        .{ name, pts_str },
    );

    var path: common.FancyPath = .{
        .api = ctx.api,
        .value = ctx.str("path") orelse "",
    };
    const resolved = path.getSavePath(
        ctx.arena,
        png_filter,
        null,
        default_name,
    ) catch |err| switch (err) {
        error.CommandCanceled => return error.CommandCanceled,
        error.GuiUnavailable => return error.CommandUnavailable,
        else => return error.OutOfMemory,
    };

    const width = try sizeArg(ctx, "width");
    const height = try sizeArg(ctx, "height");

    stream.screenshot(
        pts,
        resolved,
        ctx.flag("include_subs"),
        width,
        height,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ResourceUnavailable,
    };
    ctx.api.log.info("saved screenshot to {s}", .{resolved});

    const js = try ctx.out();
    try js.objectField("path");
    try js.write(resolved);
    try js.objectField("pts");
    try ctx.writeTime(js, pts);
    if (stream.screenshotSize(width, height)) |size| {
        try js.objectField("width");
        try js.write(size.w);
        try js.objectField("height");
        try js.write(size.h);
    } else |_| {}
}

pub const save_screenshot: api.Command = .{
    .names = &.{"save-screenshot"},
    .category = .@"export",
    .kind = .query,
    .help_text = "Makes a screenshot of given video frame.",
    .help_text_extra = "Prompts user to choose where to save the file to if the path wasn't " ++
        "specified in the command arguments.",
    .args = &.{
        .{
            .dest = "pts",
            .value_type = .time,
            .flags = &.{"--pts"},
            .default = "cf",
            .help = "which frame to make screenshot of",
        },
        .{
            .dest = "path",
            .value_type = .path,
            .flags = &.{ "-p", "--path" },
            .default = "",
            .help = "path to save the screenshot to",
        },
        .{
            .dest = "include_subs",
            .flags = &.{ "-i", "--include-subs" },
            .action = .store_true,
            .help = "whether to \"burn\" the subtitles into the screenshot",
        },
        .{
            .dest = "width",
            .value_type = .int,
            .flags = &.{"--width"},
            .help = "width of the screenshot (by default, original video width)",
        },
        .{
            .dest = "height",
            .value_type = .int,
            .flags = &.{"--height"},
            .help = "height of the screenshot (by default, original video height)",
        },
    },
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&save_screenshot};
