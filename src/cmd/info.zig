//! Script info commands for scripts: the `[Script Info]` part of the file
//! properties dialog, one operation per command (`info-list` is in
//! `query.zig`). Each change is one undo step.

const std = @import("std");

const api = @import("api");

const file_properties = @import("file_properties.zig");
const sub_util = @import("sub_util.zig");

/// `info-set KEY VALUE`.
pub const info_set: api.Command = .{
    .names = &.{"info-set"},
    .category = .info,
    .kind = .edit,
    .help_text = "Sets a script info entry.",
    .args = &.{
        .{ .dest = "key", .metavar = "key", .help = "entry name, such as Title or YCbCr Matrix" },
        .{ .dest = "value", .metavar = "value", .help = "its new value" },
    },
    .examples = &.{
        .{ .cmdline = "info-set Title 'Episode 1'", .help = "set the title" },
        .{ .cmdline = "info-set 'YCbCr Matrix' 'TV.709'", .help = "the color matrix of HD video" },
    },
    .run = runSet,
};

fn runSet(ctx: *api.Context) anyerror!void {
    const key = std.mem.trim(u8, ctx.str("key") orelse "", " \t");
    const value = std.mem.trim(u8, ctx.str("value") orelse "", " \t");
    if (key.len == 0 or std.mem.findAny(u8, key, ":\n\r") != null) {
        return ctx.fail("\"{s}\" cannot be a script info key (empty, or with ':' or a line break)", .{key});
    }
    if (std.mem.findAny(u8, value, "\n\r") != null) return ctx.fail("a script info value cannot span lines", .{});
    const info = ctx.api.subs.scriptInfo();
    if (info.get(key)) |current| {
        if (std.mem.eql(u8, current, value)) return ctx.unavailable("{s} is already \"{s}\"", .{ key, value });
    }
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    try info.set(key, value);
}

/// `info-unset KEY`.
pub const info_unset: api.Command = .{
    .names = &.{"info-unset"},
    .category = .info,
    .kind = .edit,
    .help_text = "Removes a script info entry.",
    .args = &.{
        .{ .dest = "key", .metavar = "key", .help = "entry to remove" },
    },
    .run = runUnset,
};

fn runUnset(ctx: *api.Context) anyerror!void {
    const key = ctx.str("key") orelse "";
    const info = ctx.api.subs.scriptInfo();
    if (info.get(key) == null) return ctx.fail("there is no script info entry \"{s}\"", .{key});
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    info.remove(key);
}

/// `info-set-resolution WIDTH HEIGHT [--rescale]`.
pub const info_set_resolution: api.Command = .{
    .names = &.{"info-set-resolution"},
    .category = .info,
    .kind = .edit,
    .help_text = "Sets the script resolution (PlayResX and PlayResY).",
    .help_text_extra = "With --rescale the styles and the position, size and border tags of every line " ++
        "are scaled to the new resolution, like the file properties dialog offers.",
    .args = &.{
        .{ .dest = "width", .value_type = .int, .metavar = "width", .help = "new PlayResX" },
        .{ .dest = "height", .value_type = .int, .metavar = "height", .help = "new PlayResY" },
        .{ .dest = "rescale", .flags = &.{"--rescale"}, .action = .store_true, .help = "scale the styles and override tags along" },
    },
    .examples = &.{
        .{ .cmdline = "info-set-resolution 1920 1080 --rescale", .help = "convert a 720p script to 1080p" },
    },
    .run = runSetResolution,
};

fn runSetResolution(ctx: *api.Context) anyerror!void {
    const width = try sub_util.intArg(ctx, "width", "width") orelse 0;
    const height = try sub_util.intArg(ctx, "height", "height") orelse 0;
    if (width <= 0 or height <= 0) return ctx.fail("the resolution must be positive, got {d}x{d}", .{ width, height });

    const info = ctx.api.subs.scriptInfo();
    const old: [2]i64 = .{ resolution(info.get("PlayResX")), resolution(info.get("PlayResY")) };

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    var buffer: [24]u8 = undefined;
    try info.set("PlayResX", try std.fmt.bufPrint(&buffer, "{d}", .{width}));
    try info.set("PlayResY", try std.fmt.bufPrint(&buffer, "{d}", .{height}));
    const changed = old[0] != width or old[1] != height;
    if (ctx.flag("rescale") and changed) {
        const factors = file_properties.resolutionRescaleFactors(old, .{ width, height }) orelse
            return ctx.fail("cannot rescale from {d}x{d}: the old resolution is unknown", .{ old[0], old[1] });
        file_properties.rescaleStyles(ctx.api, factors[1]);
        try file_properties.rescaleAssTags(ctx.api, factors[0], factors[1]);
    }
}

/// `int(script_info.get(key, "0"))`, 0 when missing or unparsable.
fn resolution(raw: ?[]const u8) i64 {
    const text = raw orelse return 0;
    return std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t"), 10) catch 0;
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &info_set, &info_unset, &info_set_resolution };

test {
    std.testing.refAllDecls(@This());
}
