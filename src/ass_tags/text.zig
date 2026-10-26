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

const std = @import("std");
const Allocator = std.mem.Allocator;

const ass_parser = @import("ass_parser.zig");
const errors = @import("errors.zig");
const unicode_tables = @import("unicode_tables.zig");

const Error = errors.Error;

fn isLetter(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.letter, cp);
}

fn isSymbol(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.symbol, cp);
}

fn isNumber(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.number, cp);
}

fn isPunctuation(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.punctuation, cp);
}

fn isWordChar(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.word, cp);
}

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
    line: []const u8,
    pos: usize = 0,

    /// Returns the next word, or `null` when the line is exhausted.
    pub fn next(self: *WordIterator) ?Word {
        const line = self.line;
        while (self.pos < line.len) {
            const start = self.pos;
            const first = maskedCodePoint(line, start) orelse {
                self.pos += 1;
                continue;
            };
            if (!isLetter(first.cp) and !isSymbol(first.cp) and !isNumber(first.cp)) {
                self.pos = start + first.len;
                continue;
            }

            // Greedily extend over `[\p{L}\p{S}\p{N}\p{P}]*`, remembering the
            // last position where the trailing `\p{L}` can match (this is
            // exactly what backtracking on the greedy star would find).
            var best: ?usize = null;
            var scan = start + first.len;
            while (scan < line.len) {
                const current = maskedCodePoint(line, scan) orelse break;
                if (!isLetter(current.cp) and !isSymbol(current.cp) and
                    !isNumber(current.cp) and !isPunctuation(current.cp))
                {
                    break;
                }
                if (isLetter(current.cp)) best = scan + current.len;
                scan += current.len;
            }
            if (best) |end| {
                self.pos = end;
                return .{ .start = start, .end = end, .text = line[start..end] };
            }

            // `|\p{L}` — the first character on its own, if it is a letter.
            if (isLetter(first.cp)) {
                self.pos = start + first.len;
                return .{ .start = start, .end = start + first.len, .text = line[start .. start + first.len] };
            }
            self.pos = start + first.len;
        }
        return null;
    }
};

/// A code point of the line with `\N`, `\n` and `\h` masked to a space, which
/// is what `regex.sub(r"\\[Nnh]", "  ", text)` leaves behind (same byte length,
/// so match offsets stay valid).
fn maskedCodePoint(line: []const u8, pos: usize) ?struct { cp: u21, len: usize } {
    if (pos >= line.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
    const cp: u21 = if (len == 1 or pos + len <= line.len)
        (std.unicode.utf8Decode(line[pos..][0..len]) catch line[pos])
    else
        line[pos];
    if (cp == '\\' and pos + 1 < line.len) {
        const next = line[pos + 1];
        if (next == 'N' or next == 'n' or next == 'h') {
            return .{ .cp = ' ', .len = 2 };
        }
    }
    return .{ .cp = cp, .len = if (len == 1) 1 else (if (pos + len <= line.len) len else 1) };
}

/// `iter_words_ass_line(text)`.
///
/// Returned offsets index the input line (the two-space substitution preserves
/// them); the `\N`/`\n`/`\h` escapes themselves are part of a word match only
/// when they sit in the middle of a word — exactly like the Python regex.
pub fn iterWords(line: []const u8) WordIterator {
    return .{ .line = line };
}

/// `character_count(text)`.
///
/// Counts the `\w` code points of the plaintext form of the ASS line, which is
/// Python's `len(regex.sub(r"\W+", "", ass_to_plaintext(text), flags=regex.I |
/// regex.U))`. Case-insensitive matching cannot change the class here, and
/// `regex.U` only affects `^`/`$`, so the count is simply the number of `\w`
/// characters.
///
/// Note that a `ValueError` from the draw parser escapes Python's `character_count`
/// (e.g. `{\p1}m - 2`), which the port reproduces (`error.InvalidNumber`).
pub fn characterCount(gpa: Allocator, line: []const u8) Error!usize {
    const plain = try ass_parser.toPlaintext(gpa, line);
    defer gpa.free(plain);

    var count: usize = 0;
    var pos: usize = 0;
    while (pos < plain.len) {
        const len = std.unicode.utf8ByteSequenceLength(plain[pos]) catch 1;
        const cp: u21 = if (len == 1 or pos + len <= plain.len)
            (std.unicode.utf8Decode(plain[pos..][0..len]) catch plain[pos])
        else
            plain[pos];
        if (isWordChar(cp)) count += 1;
        pos += if (len == 1) 1 else (if (pos + len <= plain.len) len else 1);
    }
    return count;
}

const testing = std.testing;

fn words(gpa: Allocator, line: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(gpa);
    var it = iterWords(line);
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
    var it = iterWords(line);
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
    // Underscore is a `\w` character.
    try testing.expectEqual(@as(usize, 3), try characterCount(testing.allocator, "a_b"));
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
