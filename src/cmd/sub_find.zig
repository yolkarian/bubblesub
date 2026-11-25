//! Find and replace for scripts: the search dialog's matching
//! (`search.zig` helpers, PCRE2 patterns) without the dialog — `sub-find`
//! lists every match, `sub-replace` replaces them in one undo step.
//!
//! Like the dialog, the text and the note are searched with their `\N`
//! line breaks as newlines.

const std = @import("std");

const api = @import("api");

const search = @import("search.zig");
const search_regex = @import("search_regex.zig");
const sub_util = @import("sub_util.zig");

const fields = [_][]const u8{ "text", "note", "actor", "style" };

fn targetArg(comptime help: []const u8) api.ArgSpec {
    return .{ .dest = "target", .value_type = .selection, .flags = &.{ "-t", "--target" }, .default = "all", .help = help };
}

const field_arg: api.ArgSpec = .{ .dest = "field", .flags = &.{"--field"}, .choices = &fields, .default = "text", .help = "which field to search" };
const regex_arg: api.ArgSpec = .{ .dest = "regex", .flags = &.{"--regex"}, .action = .store_true, .help = "the pattern is a regular expression (PCRE2)" };
const case_arg: api.ArgSpec = .{ .dest = "case_sensitive", .flags = &.{"--case-sensitive"}, .action = .store_true, .help = "tell upper and lower case apart" };

fn modeOf(ctx: *api.Context) search.SearchMode {
    const field = ctx.str("field") orelse "text";
    return std.meta.stringToEnum(search.SearchMode, field) orelse .text;
}

fn compile(ctx: *api.Context) anyerror!search_regex.Regex {
    const pattern = ctx.str("pattern") orelse "";
    if (pattern.len == 0) return ctx.fail("the pattern is empty", .{});
    var diag: search_regex.Diagnostic = .{};
    return search.createSearchRegex(pattern, ctx.flag("case_sensitive"), ctx.flag("regex"), &diag) catch |err| switch (err) {
        error.BadPattern => ctx.fail("bad pattern: {s}", .{diag.text}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `sub-find PATTERN [-t all] [--field text] [--regex] [--case-sensitive]
/// [--select] [--limit 200]`.
pub const sub_find: api.Command = .{
    .names = &.{"sub-find"},
    .category = .search,
    .kind = .query,
    .help_text = "Finds the subtitles that contain a text or pattern.",
    .help_text_extra = "Each match is listed with its line; --select also selects the lines that match.",
    .args = &.{
        .{ .dest = "pattern", .metavar = "pattern", .help = "what to look for (a regular expression with --regex)" },
        targetArg("subtitles to search"),
        field_arg,
        regex_arg,
        case_arg,
        .{ .dest = "select", .flags = &.{"--select"}, .action = .store_true, .help = "select the lines that match" },
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "200", .help = "most matches in the answer (0: no limit)" },
    },
    .examples = &.{
        .{ .cmdline = "sub-find colour", .help = "lines with \"colour\" (any case)" },
        .{ .cmdline = "sub-find --regex '\\b(\\w+) \\1\\b'", .help = "doubled words" },
        .{ .cmdline = "sub-find --field actor --case-sensitive Bob --select", .help = "select Bob's lines" },
    },
    .run = runFind,
};

fn runFind(ctx: *api.Context) anyerror!void {
    var regex = try compile(ctx);
    defer regex.deinit();
    const mode = modeOf(ctx);
    const limit_value = try sub_util.intArg(ctx, "limit", "--limit") orelse 200;
    if (limit_value < 0) return ctx.fail("argument --limit: must not be negative", .{});
    const limit: usize = if (limit_value == 0) std.math.maxInt(usize) else @intCast(limit_value);

    const indexes = try sub_util.getIndexes(ctx, "target");
    const events = ctx.api.subs.events();
    var lines: std.ArrayList(usize) = .empty;
    var total: usize = 0;

    const js = try ctx.out();
    try js.objectField("matches");
    try js.beginArray();
    for (indexes) |index| {
        const subject = try search.subjectText(ctx.arena, mode, events.get(index));
        const spans = try regex.findAll(ctx.arena, subject);
        if (spans.len == 0) continue;
        try lines.append(ctx.arena, index);
        for (spans) |span| {
            if (total < limit) {
                try js.write(.{ .index = index + 1, .match = subject[span.start..span.end], .text = subject });
            }
            total += 1;
        }
    }
    try js.endArray();
    try js.objectField("count");
    try js.write(total);
    try js.objectField("truncated");
    try js.write(total > limit);
    try js.objectField("lines");
    try writeLineIndexes(js, lines.items);

    if (ctx.flag("select")) try ctx.api.subs.setSelectedIndexes(lines.items);
}

fn writeLineIndexes(js: *std.json.Stringify, indexes: []const usize) !void {
    try js.beginArray();
    for (indexes) |index| try js.write(index + 1);
    try js.endArray();
}

/// `sub-replace PATTERN REPLACEMENT [-t all] [--field text] [--regex]
/// [--case-sensitive]`.
pub const sub_replace: api.Command = .{
    .names = &.{"sub-replace"},
    .category = .search,
    .kind = .edit,
    .help_text = "Replaces a text or pattern in the subtitles.",
    .help_text_extra = "Without --regex the pattern and the replacement are taken as they are; with it the " ++
        "replacement can use \\1 or \\g<name> for groups. Everything is one undo step.",
    .args = &.{
        .{ .dest = "pattern", .metavar = "pattern", .help = "what to replace (a regular expression with --regex)" },
        .{ .dest = "replacement", .metavar = "replacement", .help = "what to put instead" },
        targetArg("subtitles to change"),
        field_arg,
        regex_arg,
        case_arg,
    },
    .examples = &.{
        .{ .cmdline = "sub-replace colour color", .help = "American spelling everywhere" },
        .{ .cmdline = "sub-replace --regex '\\s+$' '' -t 10..20", .help = "drop trailing spaces in lines 10 to 20" },
    },
    .run = runReplace,
};

fn runReplace(ctx: *api.Context) anyerror!void {
    var regex = try compile(ctx);
    defer regex.deinit();
    const mode = modeOf(ctx);
    const replacement = ctx.str("replacement") orelse "";
    // The template syntax treats backslashes as escapes: a literal
    // replacement doubles them.
    const template = if (ctx.flag("regex")) replacement else try std.mem.replaceOwned(u8, ctx.arena, replacement, "\\", "\\\\");

    const indexes = try sub_util.getIndexes(ctx, "target");
    const events = ctx.api.subs.events();
    var lines: std.ArrayList(usize) = .empty;
    var count: usize = 0;

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    for (indexes) |index| {
        const event = events.get(index);
        const subject = try search.subjectText(ctx.arena, mode, event);
        const hits = regex.countMatches(subject);
        if (hits == 0) continue;
        var diag: search_regex.Diagnostic = .{};
        const replaced = regex.sub(ctx.arena, subject, template, &diag) catch |err| switch (err) {
            error.BadPattern => return ctx.fail("bad replacement: {s}", .{diag.text}),
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (std.mem.eql(u8, subject, replaced)) continue;
        try search.setSubjectText(mode, event, replaced);
        try lines.append(ctx.arena, index);
        count += hits;
    }
    if (count == 0) return ctx.unavailable("nothing matched", .{});

    const js = try ctx.out();
    try js.objectField("replaced");
    try js.write(count);
    try js.objectField("lines");
    try writeLineIndexes(js, lines.items);
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &sub_find, &sub_replace };

test {
    std.testing.refAllDecls(@This());
}
