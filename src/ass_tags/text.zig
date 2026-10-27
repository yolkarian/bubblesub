//! Port of the `ass_util.py` text helpers: [`characterCount`] and
//! [`iterWords`] (the spell checker counterpart lives in the `spell` module).
//!
//! `iter_words_ass_line` applies the `regex` module to the raw ASS line after
//! replacing `\N`, `\n` and `\h` by two spaces (to preserve match positions):
//!
//! ```text
//! [\p{L}\p{S}\p{N}][\p{L}\p{S}\p{N}\p{P}]*\p{L}|\p{L}
//! ```
//!
//! i.e. a word starts with a letter/symbol/number, continues with those plus
//! punctuation and must end with a letter; a single letter also matches.
//!
//! `character_count` counts the `\w` code points (Python `regex`'s Unicode
//! `\w`) of the plaintext form of the line, i.e. `len(re.sub(r"\W+", "", …))`
//! with `regex.I | regex.U`.
//!
//! Both patterns are compiled and matched by PCRE2 (`src/util/regex.zig`); the
//! per-character classes of the original are what PCRE2's `PCRE2_UCP`
//! properties answer.

const std = @import("std");
const Allocator = std.mem.Allocator;

const regex = @import("util").regex;

const ass_parser = @import("ass_parser.zig");
const errors = @import("errors.zig");

const Error = errors.Error;

/// The `iter_words_ass_line` pattern of the original, with Python's `\w`
/// written out: see the module comment.
const word_pattern = "[\\p{L}\\p{S}\\p{N}][\\p{L}\\p{S}\\p{N}\\p{P}]*\\p{L}|\\p{L}";

/// `\N`, `\n` and `\h` as the `regex.sub(r"\\[Nnh]", "  ", text)` of the
/// original leaves them: two spaces, i.e. the same byte length, so the match
/// offsets of [`iterWords`] stay valid for the input line.
const escaped_tag_pattern = "\\\\[Nnh]";

/// One word of an ASS line, as byte offsets into the *input* line.
pub const Word = struct {
    /// Byte offset of the first byte of the word.
    start: usize,
    /// Byte offset one past the last byte of the word.
    end: usize,
    /// The matched bytes (`line[start..end]`).
    text: []const u8,
};

/// Iterates over the words of an ASS line (see [`iterWords`]).
pub const WordIterator = struct {
    pattern: *regex.Pattern,
    /// The line with the `\N`/`\n`/`\h` escapes masked.
    masked: []const u8,
    /// The matches of `pattern` in `masked`.
    cursor: regex.Cursor,
    /// The original line the offsets refer to.
    line: []const u8,

    /// Returns the next word, or `null` when the line is exhausted.
    pub fn next(self: *WordIterator) ?Word {
        const span = self.cursor.next() orelse return null;
        return .{ .start = span.start, .end = span.end, .text = self.line[span.start..span.end] };
    }

    pub fn deinit(self: *WordIterator, gpa: Allocator) void {
        self.pattern.deinit();
        gpa.destroy(self.pattern);
        gpa.free(self.masked);
    }
};

/// `iter_words_ass_line(text)`: the words of an ASS line.
///
/// The returned iterator owns its compiled pattern and masked copy; release
/// them with [`WordIterator.deinit`]. `gpa` is the allocator they come from.
///
/// The offsets index the input line (the two-space substitution preserves
/// them); the `\N`/`\n`/`\h` escapes themselves are part of a word match only
/// when the two spaces land in the middle of a word — exactly like the Python
/// regex.
pub fn iterWords(gpa: Allocator, line: []const u8) Allocator.Error!WordIterator {
    const pattern = try gpa.create(regex.Pattern);
    errdefer gpa.destroy(pattern);
    pattern.* = regex.Pattern.init(word_pattern, .{}, null) catch |err| switch (err) {
        // The pattern above is a constant literal class.
        error.CompileFailed => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer pattern.deinit();

    var escape_pattern = regex.Pattern.init(escaped_tag_pattern, .{}, null) catch |err| switch (err) {
        error.CompileFailed => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer escape_pattern.deinit();
    const masked = try escape_pattern.replaceAll(gpa, line, "  ");
    errdefer gpa.free(masked);

    return .{
        .pattern = pattern,
        .masked = masked,
        .cursor = pattern.cursor(masked),
        .line = line,
    };
}

/// `character_count(text)`.
///
/// Counts the `\w` code points of the plaintext form of the ASS line, which is
/// Python's `len(regex.sub(r"\W+", "", ass_to_plaintext(text), flags=regex.I |
/// regex.U))`. Case-insensitive matching cannot change the class here, and
/// `regex.U` only affects `^`/`$`, so the count is the number of `\w`
/// characters left after `pcre2_substitute` removes the others.
///
/// Note that a `ValueError` from the draw parser escapes Python's
/// `character_count` (e.g. `{\p1}m - 2`), which the port reproduces
/// (`error.InvalidNumber`).
pub fn characterCount(gpa: Allocator, line: []const u8) Error!usize {
    const plain = try ass_parser.toPlaintext(gpa, line);
    defer gpa.free(plain);

    // The `regex` module's `\w` (the original imports `regex`, not `re`) is
    // `[\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\x{200c}\x{200d}]`, which is not any
    // single PCRE2 class: spell it out.
    var pattern = regex.Pattern.init(
        "[^\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]+",
        .{},
        null,
    ) catch |err| switch (err) {
        error.CompileFailed => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer pattern.deinit();
    const stripped = pattern.replaceAll(gpa, plain, "") catch return error.OutOfMemory;
    defer gpa.free(stripped);
    return regex.codePointCount(stripped);
}

const testing = std.testing;

fn words(gpa: Allocator, line: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(gpa);
    var it = try iterWords(gpa, line);
    defer it.deinit(gpa);
    while (it.next()) |word| try result.append(gpa, word.text);
    return result.toOwnedSlice(gpa);
}

fn expectWords(line: []const u8, expected: []const []const u8) !void {
    const actual = try words(testing.allocator, line);
    defer testing.allocator.free(actual);
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "iter words ass line" {
    try expectWords("test", &.{"test"});
    try expectWords("one two", &.{ "one", "two" });
    try expectWords("one\\Ntwo", &.{ "one", "two" });
    try expectWords("one\\ntwo", &.{ "one", "two" });
    try expectWords("one\\htwo", &.{ "one", "two" });
    try expectWords("\\None two", &.{ "one", "two" });
    try expectWords("\\none two", &.{ "one", "two" });
    try expectWords("\\hone two", &.{ "one", "two" });
    try expectWords("1st", &.{"1st"});
    try expectWords("1st 2nd", &.{ "1st", "2nd" });
}

test "iter words edges" {
    try expectWords("", &.{});
    try expectWords("   ", &.{});
    try expectWords("a", &.{"a"});
    try expectWords("ab", &.{"ab"});
    // A word must end with a letter: the trailing digit is not part of it.
    try expectWords("a1", &.{"a"});
    try expectWords("x5y", &.{"x5y"});
    try expectWords("1a", &.{"1a"});
    try expectWords("1", &.{});
    try expectWords("1 2 a", &.{"a"});
    // Trailing punctuation is dropped (the match must end with a letter).
    try expectWords("word...", &.{"word"});
    try expectWords("don't", &.{"don't"});
    try expectWords("e-mail", &.{"e-mail"});
    // Symbols and numbers may start a word but it still has to end in a
    // letter, so `$5` and `€100` do not match at all.
    try expectWords("$5", &.{});
    try expectWords("€100", &.{});
    try expectWords("$a", &.{"$a"});
    try expectWords("€1a", &.{"€1a"});
    try expectWords("日本語", &.{"日本語"});
    // Offsets point into the input line.
    const line = "  hello, world  ";
    var it = try iterWords(testing.allocator, line);
    defer it.deinit(testing.allocator);
    const first = it.next().?;
    try testing.expectEqual(@as(usize, 2), first.start);
    try testing.expectEqual(@as(usize, 7), first.end);
    try testing.expectEqualStrings("hello", first.text);
    const second = it.next().?;
    try testing.expectEqualStrings("world", second.text);
    try testing.expectEqual(@as(usize, 9), second.start);
    try testing.expectEqual(@as(usize, 14), second.end);
    try testing.expect(it.next() == null);
}

test "iter words masks escapes inside words" {
    // `\N` inside a word splits it: the escape is masked to two spaces.
    try expectWords("a\\Nb", &.{ "a", "b" });
    // A `\` is Unicode punctuation, so it may sit inside a word.
    try expectWords("a\\zb", &.{"a\\zb"});
}

test "character count" {
    try testing.expectEqual(@as(usize, 4), try characterCount(testing.allocator, "test"));
    try testing.expectEqual(@as(usize, 6), try characterCount(testing.allocator, "one two"));
    try testing.expectEqual(@as(usize, 2), try characterCount(testing.allocator, "{\\b1}ab"));
    try testing.expectEqual(@as(usize, 0), try characterCount(testing.allocator, "{\\b1}"));
    try testing.expectEqual(@as(usize, 4), try characterCount(testing.allocator, "a b c d"));
    // `\N` becomes a newline, punctuation is dropped.
    try testing.expectEqual(@as(usize, 2), try characterCount(testing.allocator, "a\\Nb"));
    try testing.expectEqual(@as(usize, 0), try characterCount(testing.allocator, "!?.,"));
    // Underscore is a `\Pc` character, a combining mark a `\p{M}` one: the
    // `regex` module's `\w` covers both.
    try testing.expectEqual(@as(usize, 3), try characterCount(testing.allocator, "a_b"));
    try testing.expectEqual(@as(usize, 2), try characterCount(testing.allocator, "a\u{0301}"));
    // Unclosed tags fall back to the regex `{[^}]*}` removal.
    try testing.expectEqual(@as(usize, 3), try characterCount(testing.allocator, "{abc"));
    // Huge code points are counted as one character each.
    try testing.expectEqual(@as(usize, 3), try characterCount(testing.allocator, "日本語"));
    // A broken line falls back to the `{[^}]*}` removal: a `{` without a
    // matching `}` survives together with its text, a complete group is
    // removed even when the rest of the line is broken.
    try testing.expectEqual(@as(usize, 2), try characterCount(testing.allocator, "a{b"));
    try testing.expectEqual(@as(usize, 1), try characterCount(testing.allocator, "a{\\b1}"));
    try testing.expectEqual(@as(usize, 3), try characterCount(testing.allocator, "{abc"));
}

test "character count propagates draw ValueError" {
    // Python: `int('-')` inside the draw parser raises ValueError.
    try testing.expectError(error.InvalidNumber, characterCount(testing.allocator, "{\\p1}m - 2"));
}
