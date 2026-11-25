//! Spell checking for scripts: what the spell check dialog finds, as a list
//! (`spell-list`), and its "add to dictionary" / "ignore" buttons
//! (`spell-add`, `spell-ignore`). The checker is the session's
//! (`api.spell`), so ignored words stay ignored for the following checks.

const std = @import("std");

const api = @import("api");
const spell = @import("spell");

const spellcheck = @import("spellcheck.zig");
const sub_util = @import("sub_util.zig");

const language_arg: api.ArgSpec = .{
    .dest = "language",
    .flags = &.{"--language"},
    .help = "dictionary to use, such as en_US (default: the file's Language, else the gui.spell_check option)",
};

/// The session checker for `--language` or the file's language.
fn checker(ctx: *api.Context) anyerror!spell.BaseSpellChecker {
    const language = ctx.str("language") orelse spellcheck.languageFor(ctx.api);
    if (language.len == 0) return ctx.fail("spell check was disabled in config.", .{});
    var diag: spell.Diagnostic = .{};
    const instance = ctx.api.spell.get(language, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("{s}", .{try spellcheck.checkerErrorMessage(ctx.arena, language, err)}),
    };
    return instance.checker();
}

/// `spell-list [-t all] [--language L] [--suggestions 5] [--limit 200]`.
pub const spell_list: api.Command = .{
    .names = &.{"spell-list"},
    .category = .spell,
    .kind = .query,
    .help_text = "Lists the misspelt words of the subtitles with suggestions.",
    .help_text_extra = "Override tags and comments in braces are skipped, like in the spell check dialog.",
    .args = &.{
        .{ .dest = "target", .value_type = .selection, .flags = &.{ "-t", "--target" }, .default = "all", .help = "subtitles to check" },
        language_arg,
        .{ .dest = "suggestions", .value_type = .int, .flags = &.{"--suggestions"}, .default = "5", .help = "most suggestions per word (0: none)" },
        .{ .dest = "limit", .value_type = .int, .flags = &.{"--limit"}, .default = "200", .help = "most words in the answer (0: no limit)" },
    },
    .run = runList,
};

fn runList(ctx: *api.Context) anyerror!void {
    const check = try checker(ctx);
    const max_suggestions = try sub_util.intArg(ctx, "suggestions", "--suggestions") orelse 5;
    const limit_value = try sub_util.intArg(ctx, "limit", "--limit") orelse 200;
    if (max_suggestions < 0 or limit_value < 0) return ctx.fail("--suggestions and --limit must not be negative", .{});
    const limit: usize = if (limit_value == 0) std.math.maxInt(usize) else @intCast(limit_value);

    const indexes = try sub_util.getIndexes(ctx, "target");
    const events = ctx.api.subs.events();
    var total: usize = 0;

    const js = try ctx.out();
    try js.objectField("language");
    try js.write(check.language);
    try js.objectField("words");
    try js.beginArray();
    for (indexes) |index| {
        const subject = try std.mem.replaceOwned(u8, ctx.arena, events.get(index).text, "\\N", "\n");
        const words = try spell.spellCheckAssLine(ctx.arena, check, subject);
        for (words) |word| {
            total += 1;
            if (total > limit) continue;
            try js.beginObject();
            try js.objectField("index");
            try js.write(index + 1);
            try js.objectField("word");
            try js.write(word.word);
            try js.objectField("suggestions");
            const suggestions = try check.suggest(ctx.arena, word.word);
            try js.write(suggestions[0..@min(suggestions.len, @as(usize, @intCast(max_suggestions)))]);
            try js.endObject();
        }
    }
    try js.endArray();
    try js.objectField("count");
    try js.write(total);
    try js.objectField("truncated");
    try js.write(total > limit);
}

/// `spell-add WORD [--language L]`.
pub const spell_add: api.Command = .{
    .names = &.{"spell-add"},
    .category = .spell,
    .kind = .state,
    .help_text = "Adds a word to the personal dictionary.",
    .help_text_extra = "The word is accepted from now on, in this and later sessions.",
    .args = &.{
        .{ .dest = "word", .metavar = "word", .help = "word to accept" },
        language_arg,
    },
    .run = runAdd,
};

fn runAdd(ctx: *api.Context) anyerror!void {
    const word = try requireWord(ctx);
    (try checker(ctx)).add(word);
}

/// `spell-ignore WORD [--language L]`.
pub const spell_ignore: api.Command = .{
    .names = &.{"spell-ignore"},
    .category = .spell,
    .kind = .state,
    .help_text = "Ignores a word until the session ends.",
    .args = &.{
        .{ .dest = "word", .metavar = "word", .help = "word to accept for now" },
        language_arg,
    },
    .run = runIgnore,
};

fn runIgnore(ctx: *api.Context) anyerror!void {
    const word = try requireWord(ctx);
    (try checker(ctx)).addToSession(word);
}

fn requireWord(ctx: *api.Context) anyerror![]const u8 {
    const word = std.mem.trim(u8, ctx.str("word") orelse "", " \t");
    if (word.len == 0 or std.mem.findAny(u8, word, " \t\n") != null) return ctx.fail("expected one word, got \"{s}\"", .{word});
    return word;
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &spell_list, &spell_add, &spell_ignore };

test {
    std.testing.refAllDecls(@This());
}
