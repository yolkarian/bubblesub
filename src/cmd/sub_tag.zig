//! `sub-tag`: the subtitle tools of the video panel as a command. It sets or
//! clears the `\pos`, `\org`, rotation, shear and scale tags of lines,
//! writing them exactly like the mouse tools do (`ass_tags.transform`).

const std = @import("std");

const api = @import("api");
const ass_tags = @import("ass_tags");
const fmt = @import("fmt");

const sub_util = @import("sub_util.zig");

const transform = ass_tags.transform;

const Tag = union(enum) {
    pair: transform.PairKind,
    value: struct { kind: transform.ValueKind, axis: transform.Axis },
};

/// The tags the command handles, by option name.
const tags = [_]struct { name: []const u8, tag: Tag }{
    .{ .name = "pos", .tag = .{ .pair = .position } },
    .{ .name = "org", .tag = .{ .pair = .origin } },
    .{ .name = "frx", .tag = .{ .value = .{ .kind = .rotation, .axis = .x } } },
    .{ .name = "fry", .tag = .{ .value = .{ .kind = .rotation, .axis = .y } } },
    .{ .name = "frz", .tag = .{ .value = .{ .kind = .rotation, .axis = .z } } },
    .{ .name = "fax", .tag = .{ .value = .{ .kind = .shear, .axis = .x } } },
    .{ .name = "fay", .tag = .{ .value = .{ .kind = .shear, .axis = .y } } },
    .{ .name = "fscx", .tag = .{ .value = .{ .kind = .scale, .axis = .x } } },
    .{ .name = "fscy", .tag = .{ .value = .{ .kind = .scale, .axis = .y } } },
};

/// `sub-tag [-t selected] [--pos X,Y] [--org X,Y] [--frx|--fry|--frz DEG]
/// [--fax|--fay V] [--fscx|--fscy PERCENT] [--clear TAGS]`.
pub const sub_tag: api.Command = .{
    .names = &.{"sub-tag"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Sets or clears the position, rotation, shear and scale tags of subtitles.",
    .help_text_extra = "A tag goes to the start of the line and replaces the one of the same kind, " ++
        "the way the subtitle tools of the video panel write them.",
    .args = &.{
        .{ .dest = "target", .value_type = .selection, .flags = &.{ "-t", "--target" }, .default = sub_util.default_target, .help = "subtitles to change" },
        .{ .dest = "pos", .flags = &.{"--pos"}, .help = "position X,Y in script pixels (\\pos)" },
        .{ .dest = "org", .flags = &.{"--org"}, .help = "rotation origin X,Y in script pixels (\\org)" },
        .{ .dest = "frx", .value_type = .float, .flags = &.{"--frx"}, .help = "rotation around the X axis in degrees" },
        .{ .dest = "fry", .value_type = .float, .flags = &.{"--fry"}, .help = "rotation around the Y axis in degrees" },
        .{ .dest = "frz", .value_type = .float, .flags = &.{"--frz"}, .help = "rotation in the screen plane in degrees" },
        .{ .dest = "fax", .value_type = .float, .flags = &.{"--fax"}, .help = "horizontal shear factor" },
        .{ .dest = "fay", .value_type = .float, .flags = &.{"--fay"}, .help = "vertical shear factor" },
        .{ .dest = "fscx", .value_type = .float, .flags = &.{"--fscx"}, .help = "horizontal scale in percent" },
        .{ .dest = "fscy", .value_type = .float, .flags = &.{"--fscy"}, .help = "vertical scale in percent" },
        .{ .dest = "clear", .flags = &.{"--clear"}, .help = "tags to remove: comma-separated pos, org, frx, fry, frz, fax, fay, fscx, fscy, or all" },
    },
    .examples = &.{
        .{ .cmdline = "sub-tag -t 12 --pos 640,80", .help = "place line 12 at the top centre of a 1280x720 script" },
        .{ .cmdline = "sub-tag -t 12 --frz 15 --fscx 90", .help = "tilt it and make it narrower" },
        .{ .cmdline = "sub-tag -t all --clear pos,org", .help = "put every line back in its default place" },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = run,
};

const Plan = struct {
    clear: [tags.len]bool = @splat(false),
    pairs: [tags.len]?[2]f64 = @splat(null),
    values: [tags.len]?f64 = @splat(null),
};

fn run(ctx: *api.Context) anyerror!void {
    const plan = try readPlan(ctx);
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to update", .{});

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    for (subs) |sub| {
        var text: []const u8 = sub.text;
        for (tags, 0..) |entry, i| {
            const set = plan.pairs[i] != null or plan.values[i] != null;
            if (!plan.clear[i] and !set) continue;
            text = try removeAll(ctx, text, entry.tag);
            const tag = if (plan.pairs[i]) |xy|
                try transform.pairTag(ctx.arena, entry.tag.pair, xy[0], xy[1])
            else if (plan.values[i]) |value|
                try transform.valueTag(ctx.arena, entry.tag.value.kind, entry.tag.value.axis, value)
            else
                continue;
            text = try transform.prependTag(ctx.arena, text, tag);
        }
        const cleaned = try transform.cleanAssTags(ctx.arena, text);
        if (!std.mem.eql(u8, cleaned, sub.text)) try sub.setText(cleaned);
    }
}

/// Every occurrence of the tag removed.
fn removeAll(ctx: *api.Context, text: []const u8, tag: Tag) anyerror![]const u8 {
    var current = text;
    while (true) {
        const next = switch (tag) {
            .pair => |kind| try transform.removePairTag(ctx.arena, current, kind),
            .value => |value| try transform.removeValueTag(ctx.arena, current, value.kind, value.axis),
        };
        if (next.len == current.len) return current;
        current = next;
    }
}

fn readPlan(ctx: *api.Context) anyerror!Plan {
    var plan: Plan = .{};
    var any = false;
    for (tags, 0..) |entry, i| {
        const text = ctx.str(entry.name) orelse continue;
        any = true;
        switch (entry.tag) {
            .pair => plan.pairs[i] = parsePair(text) orelse
                return ctx.fail("argument --{s}: expected X,Y, got '{s}'", .{ entry.name, text }),
            .value => plan.values[i] = parseNumber(text) orelse
                return ctx.fail("argument --{s}: invalid number: '{s}'", .{ entry.name, text }),
        }
    }
    if (ctx.str("clear")) |list| {
        any = true;
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " ");
            if (std.mem.eql(u8, name, "all")) {
                plan.clear = @splat(true);
                continue;
            }
            const index = for (tags, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.name, name)) break i;
            } else return ctx.fail("argument --clear: unknown tag '{s}'", .{name});
            plan.clear[index] = true;
        }
    }
    if (!any) return ctx.unavailable("nothing to do: give tags to set or --clear", .{});
    return plan;
}

fn parseNumber(text: []const u8) ?f64 {
    const value = fmt.ass.util.pyFloat(std.mem.trim(u8, text, " ")) catch return null;
    return if (std.math.isFinite(value)) value else null;
}

fn parsePair(text: []const u8) ?[2]f64 {
    const comma = std.mem.findScalar(u8, text, ',') orelse return null;
    return .{ parseNumber(text[0..comma]) orelse return null, parseNumber(text[comma + 1 ..]) orelse return null };
}

/// Every command of the module.
pub const commands = [_]*const api.Command{&sub_tag};

test parsePair {
    try std.testing.expectEqual([2]f64{ 640, -80.5 }, parsePair("640, -80.5").?);
    try std.testing.expect(parsePair("640") == null);
    try std.testing.expect(parsePair("a,b") == null);
}
