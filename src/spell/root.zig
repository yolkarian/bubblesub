//! Port of `spell_check/__init__.py`: the spell checker factory, plus
//! `bubblesub/ass_util.py`'s `spell_check_ass_line`.
//!
//! Python's factory tries the `enchant` backend and then the `pyspellchecker`
//! one (both are optional imports) and raises `SpellCheckerNotFound` when
//! neither module can be imported. The Zig port always has the enchant backend
//! compiled in, so the factory goes straight to it; the absence of libenchant
//! or of the requested dictionary surfaces as [`common.Error`] instead.
//! `pyspellchecker.py` — the Windows fallback of the original — is out of
//! scope, since it only exists because `pyenchant` is awkward to install on
//! Windows.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ass_tags = @import("ass_tags");

const common = @import("common.zig");
const enchant = @import("enchant.zig");

pub const Error = common.Error || Allocator.Error;
pub const Diagnostic = common.Diagnostic;
pub const BaseSpellChecker = common.BaseSpellChecker;
pub const Suggestions = common.Suggestions;
pub const freeSuggestions = common.freeSuggestions;
pub const EnchantSpellChecker = enchant.EnchantSpellChecker;

/// `create_spell_checker(language)`: a checker for `language`.
///
/// The caller owns the returned checker and must call `deinit` plus free it
/// with `gpa`.
pub fn createSpellChecker(
    gpa: Allocator,
    language: []const u8,
    diag: ?*Diagnostic,
) Error!*EnchantSpellChecker {
    const checker = try gpa.create(EnchantSpellChecker);
    errdefer gpa.destroy(checker);
    checker.* = try EnchantSpellChecker.init(gpa, language, null, diag);
    return checker;
}

/// One badly spelt word of an ASS line.
pub const BadWord = struct {
    /// Byte offset of the first byte of the word in the input line.
    start: usize,
    /// Byte offset one past the last byte of the word.
    end: usize,
    /// The misspelt word (the bytes `line[start..end]`, owned by `gpa`).
    word: []const u8,

    pub fn eql(a: BadWord, b: BadWord) bool {
        return a.start == b.start and a.end == b.end and std.mem.eql(u8, a.word, b.word);
    }
};

/// `ass_util.spell_check_ass_line(spell_checker, text)`: every badly spelt
/// word of an ASS line, in reading order.
///
/// Only plain text runs are checked: override tags, comments and drawing
/// commands are skipped, exactly like the Python original, which walks
/// `ass_tag_parser.parse_ass(text)` and only looks at `AssText` items. A line
/// that fails to parse yields no results (`ParseError` is swallowed), matching
/// Python's `except ParseError: return []`.
///
/// The returned slice and the words it points to are owned by `gpa`; free them
/// with [`freeBadWords`].
pub fn spellCheckAssLine(
    gpa: Allocator,
    checker: BaseSpellChecker,
    line: []const u8,
) Allocator.Error![]BadWord {
    const items = ass_tags.parse(gpa, line, null) catch |err| switch (err) {
        // `except ass_tag_parser.ParseError: return []`.
        error.ParseError, error.InvalidNumber => return &.{},
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer ass_tags.freeItems(gpa, items);

    var result: std.ArrayList(BadWord) = .empty;
    errdefer {
        for (result.items) |word| gpa.free(word.word);
        result.deinit(gpa);
    }

    for (items) |item| switch (item) {
        .text => |text_item| {
            const meta = text_item.meta orelse ass_tags.Meta{ .text = text_item.text };
            var it = try ass_tags.text.iterWords(gpa, text_item.text);
            defer it.deinit(gpa);
            while (it.next()) |word| {
                if (checker.check(word.text)) continue;
                try result.append(gpa, .{
                    .start = meta.start + word.start,
                    .end = meta.start + word.end,
                    .word = try gpa.dupe(u8, word.text),
                });
            }
        },
        else => {},
    };

    return result.toOwnedSlice(gpa);
}

/// Frees the result of [`spellCheckAssLine`].
pub fn freeBadWords(gpa: Allocator, words: []const BadWord) void {
    for (words) |word| gpa.free(word.word);
    gpa.free(words);
}

const testing = std.testing;

fn hasEnglishDictionary(gpa: Allocator) bool {
    var diag: Diagnostic = .{};
    const checker = createSpellChecker(gpa, "en_US", &diag) catch return false;
    checker.deinit();
    gpa.destroy(checker);
    return true;
}

test "ass line spell checking reports misspelt words with positions" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    var diag: Diagnostic = .{};
    const checker = try createSpellChecker(testing.allocator, "en_US", &diag);
    defer {
        checker.deinit();
        testing.allocator.destroy(checker);
    }

    const api = checker.checker();

    {
        const words = try spellCheckAssLine(testing.allocator, api, "hello world");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 0), words.len);
    }

    {
        const line = "helo world";
        const words = try spellCheckAssLine(testing.allocator, api, line);
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 1), words.len);
        try testing.expectEqual(@as(usize, 0), words[0].start);
        try testing.expectEqual(@as(usize, 4), words[0].end);
        try testing.expectEqualStrings("helo", words[0].word);
        try testing.expectEqualStrings("helo", line[words[0].start..words[0].end]);
    }

    {
        // Override tags are not checked, and text positions account for them.
        const line = "{\\i1}helo{\\i0} wrld";
        const words = try spellCheckAssLine(testing.allocator, api, line);
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 2), words.len);
        try testing.expectEqualStrings("helo", words[0].word);
        try testing.expectEqualStrings("wrld", words[1].word);
        try testing.expectEqual(@as(usize, 5), words[0].start);
        try testing.expectEqual(@as(usize, 9), words[0].end);
        try testing.expectEqualStrings("helo", line[words[0].start..words[0].end]);
        try testing.expectEqualStrings("wrld", line[words[1].start..words[1].end]);
    }
}

test "ass line spell checking handles multiple lines and unparseable input" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    const checker = try createSpellChecker(testing.allocator, "en_US", null);
    defer {
        checker.deinit();
        testing.allocator.destroy(checker);
    }
    const api = checker.checker();

    {
        const words = try spellCheckAssLine(testing.allocator, api, "hello\\Nworld");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 0), words.len);
    }

    {
        const words = try spellCheckAssLine(testing.allocator, api, "helo\\Nwrld");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 2), words.len);
        try testing.expectEqualStrings("helo", words[0].word);
        try testing.expectEqualStrings("wrld", words[1].word);
        try testing.expectEqual(@as(usize, 0), words[0].start);
        try testing.expectEqual(@as(usize, 6), words[1].start);
    }

    {
        // A malformed override tag makes `parse_ass` raise: the Python
        // function returns an empty result.
        const words = try spellCheckAssLine(testing.allocator, api, "{\\bad}helo");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 0), words.len);
    }

    {
        const words = try spellCheckAssLine(testing.allocator, api, "");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 0), words.len);
    }
}

test "ass line spell checking skips drawings and checks karaoke text" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    const checker = try createSpellChecker(testing.allocator, "en_US", null);
    defer {
        checker.deinit();
        testing.allocator.destroy(checker);
    }
    const api = checker.checker();

    {
        const words = try spellCheckAssLine(testing.allocator, api, "{\\p1}m 0 0 l 10 10");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 0), words.len);
    }

    {
        const line = "{\\k20}helo";
        const words = try spellCheckAssLine(testing.allocator, api, line);
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 1), words.len);
        try testing.expectEqualStrings("helo", words[0].word);
        try testing.expectEqualStrings("helo", line[words[0].start..words[0].end]);
    }
}

test "added words stop being reported" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const dir = try testing.allocator.dupe(u8, buffer[0..len]);
    defer testing.allocator.free(dir);
    const pwl_path = try std.fs.path.join(testing.allocator, &.{ dir, "en_US.dic" });
    defer testing.allocator.free(pwl_path);

    var impl = try EnchantSpellChecker.init(testing.allocator, "en_US", pwl_path, null);
    defer impl.deinit();
    const api = impl.checker();

    {
        const words = try spellCheckAssLine(testing.allocator, api, "bubblesubby");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 1), words.len);
    }

    api.addToSession("bubblesubby");
    {
        const words = try spellCheckAssLine(testing.allocator, api, "bubblesubby");
        defer freeBadWords(testing.allocator, words);
        try testing.expectEqual(@as(usize, 0), words.len);
    }
}
