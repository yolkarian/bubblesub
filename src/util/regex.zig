//! Regular expressions through PCRE2 (8-bit code units).
//!
//! The port never matches a pattern itself: every regular expression of the
//! program is compiled by PCRE2 (`libpcre2-8`) and matched through its
//! ovector. This module is the glue around it:
//!
//! * subjects are UTF-8 with Unicode properties (`PCRE2_UTF | PCRE2_UCP`) and
//!   undecodable bytes are tolerated (`PCRE2_MATCH_INVALID_UTF`, so one corrupt
//!   line cannot fail a whole search);
//! * [`Cursor`] reproduces the empty-match iteration of Python 3.7+
//!   `re.finditer`/`re.sub` — the same rule as `pcre2demo`: after an empty
//!   match, retry at the same position with
//!   `PCRE2_NOTEMPTY_ATSTART | PCRE2_ANCHORED`, and when that fails advance by
//!   one character;
//! * [`Pattern.replaceAll`] is `pcre2_substitute` with a literal replacement.
//!
//! All offsets are byte offsets, which is what PCRE2 reports and what the
//! event text, the editor widgets and the ASS parsers of the port work with.
//!
//! A [`Pattern`] owns its match data, so one instance must not run two match
//! operations at the same time.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("c_pcre2");

/// `PCRE2_UNSET`: an ovector entry of a group that did not participate. The
/// binding cannot translate the macro expression.
pub const unset: usize = std.math.maxInt(usize);

pub const Error = error{
    /// The pattern is not valid PCRE2 syntax (the [`Diagnostic`] says why).
    CompileFailed,
    OutOfMemory,
};

/// A failed compilation: PCRE2's message plus the byte offset it refers to.
pub const Diagnostic = struct {
    buffer: [256]u8 = undefined,
    text: []const u8 = "",
    offset: usize = 0,

    /// Fills the message of `code` (see `pcre2_get_error_message_8`).
    pub fn set(self: *Diagnostic, code: c_int, offset: usize) void {
        const len = c.pcre2_get_error_message_8(code, &self.buffer, self.buffer.len);
        self.text = if (len < 0) "invalid pattern" else self.buffer[0..@intCast(len)];
        self.offset = offset;
    }

    /// Fills an arbitrary message (Python's replacement-template errors name
    /// their own position).
    pub fn setMessage(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        var w = std.Io.Writer.fixed(&self.buffer);
        w.print(fmt, args) catch {};
        self.text = w.buffered();
    }
};

/// Compile options.
pub const Options = struct {
    /// Case-insensitive matching (`re.I`).
    caseless: bool = false,
    /// Take the pattern verbatim instead of as a regular expression
    /// (`PCRE2_LITERAL`), which replaces Python's `re.escape`.
    literal: bool = false,
};

/// A byte range of the subject: `text[start..end]`.
pub const Span = struct {
    start: usize,
    end: usize,
};

pub const Pattern = struct {
    code: *c.pcre2_code_8,
    match_data: *c.pcre2_match_data_8,
    /// Number of capturing groups, group 0 excluded.
    capture_count: usize,
    /// Ovector pairs filled by the last match operation.
    last_pairs: usize = 0,

    pub fn init(pattern: []const u8, options: Options, diag: ?*Diagnostic) Error!Pattern {
        // `PCRE2_LITERAL` rejects `PCRE2_UCP` ("invalid option bits"), and a
        // literal pattern has no `\w`/`\p{…}` left to interpret anyway.
        var flags: u32 = c.PCRE2_UTF | c.PCRE2_MATCH_INVALID_UTF;
        if (options.literal) {
            flags |= c.PCRE2_LITERAL;
        } else {
            flags |= c.PCRE2_UCP;
        }
        if (options.caseless) flags |= c.PCRE2_CASELESS;

        var error_code: c_int = 0;
        var error_offset: usize = 0;
        const code = c.pcre2_compile_8(
            pattern.ptr,
            pattern.len,
            flags,
            &error_code,
            &error_offset,
            null,
        ) orelse {
            if (diag) |out| out.set(error_code, error_offset);
            return error.CompileFailed;
        };
        errdefer c.pcre2_code_free_8(code);

        const match_data = c.pcre2_match_data_create_from_pattern_8(code, null) orelse
            return error.OutOfMemory;
        errdefer c.pcre2_match_data_free_8(match_data);

        var capture_count: u32 = 0;
        _ = c.pcre2_pattern_info_8(code, c.PCRE2_INFO_CAPTURECOUNT, &capture_count);
        return .{
            .code = code,
            .match_data = match_data,
            .capture_count = capture_count,
        };
    }

    pub fn deinit(self: *Pattern) void {
        c.pcre2_match_data_free_8(self.match_data);
        c.pcre2_code_free_8(self.code);
        self.* = undefined;
    }

    /// The first match that starts exactly at `offset` (Python's
    /// `re.Pattern.match`), with its capture groups in the ovector, or `null`.
    pub fn matchAt(self: *Pattern, subject: []const u8, offset: usize) ?Span {
        self.last_pairs = 0;
        if (offset > subject.len) return null;
        const rc = c.pcre2_match_8(
            self.code,
            subject.ptr,
            subject.len,
            offset,
            c.PCRE2_ANCHORED,
            self.match_data,
            null,
        );
        if (rc < 0) return null;
        const ovector = c.pcre2_get_ovector_pointer_8(self.match_data);
        self.last_pairs = @intCast(rc);
        return .{ .start = ovector[0], .end = ovector[1] };
    }

    /// A [`Cursor`] over the matches of `subject` in `self`.
    pub fn cursor(self: *Pattern, subject: []const u8) Cursor {
        return .{ .pattern = self, .subject = subject };
    }

    /// All non-overlapping matches in order (`re.finditer`). The result is
    /// owned by `gpa`.
    pub fn findAll(self: *Pattern, gpa: Allocator, subject: []const u8) Allocator.Error![]Span {
        var result: std.ArrayList(Span) = .empty;
        errdefer result.deinit(gpa);
        var it = self.cursor(subject);
        while (it.next()) |span| try result.append(gpa, span);
        return result.toOwnedSlice(gpa);
    }

    /// Number of non-overlapping matches (`len(re.findall(...))`).
    pub fn count(self: *Pattern, subject: []const u8) usize {
        var it = self.cursor(subject);
        var total: usize = 0;
        while (it.next()) |_| total += 1;
        return total;
    }

    /// `re.sub(pattern, literal, subject)` for a constant replacement, i.e.
    /// `pcre2_substitute` with `PCRE2_SUBSTITUTE_GLOBAL` and
    /// `PCRE2_SUBSTITUTE_LITERAL` (a `$` in the replacement stays a `$`). The
    /// result is owned by `gpa`.
    pub fn replaceAll(
        self: *Pattern,
        gpa: Allocator,
        subject: []const u8,
        replacement: []const u8,
    ) Allocator.Error![]u8 {
        // The first guess of `subject.len + 1` bytes covers replacements that
        // do not expand the text; `PCRE2_SUBSTITUTE_OVERFLOW_LENGTH` reports
        // the required size instead of failing, so only an expanding
        // replacement costs a second call.
        var capacity: usize = subject.len + 1;
        var buffer = try gpa.alloc(u8, capacity);
        errdefer gpa.free(buffer);

        var out_len: usize = capacity;
        var rc = pcre2Substitute(self.code, subject, replacement, buffer, &out_len);
        if (rc == c.PCRE2_ERROR_NOMEMORY and out_len > capacity) {
            gpa.free(buffer);
            capacity = out_len;
            buffer = try gpa.alloc(u8, capacity);
            out_len = capacity;
            rc = pcre2Substitute(self.code, subject, replacement, buffer, &out_len);
        }
        if (rc < 0) return error.OutOfMemory;
        return gpa.realloc(buffer, out_len);
    }

    /// Number of the group called `name`, `null` when the pattern has no such
    /// group.
    pub fn groupNumber(self: *const Pattern, name: [:0]const u8) ?usize {
        const number = c.pcre2_substring_number_from_name_8(self.code, name.ptr);
        if (number < 0) return null;
        return @intCast(number);
    }

    /// Byte range of capture group `index` in the last match, `null` when the
    /// group did not take part in it.
    pub fn groupSpan(self: *const Pattern, index: usize) ?Span {
        if (index >= self.last_pairs) return null;
        const ovector = c.pcre2_get_ovector_pointer_8(self.match_data);
        const start = ovector[2 * index];
        const end = ovector[2 * index + 1];
        if (start == unset or end == unset) return null;
        return .{ .start = start, .end = end };
    }
};

fn pcre2Substitute(
    code: *c.pcre2_code_8,
    subject: []const u8,
    replacement: []const u8,
    output: []u8,
    out_len: *usize,
) c_int {
    return c.pcre2_substitute_8(
        code,
        subject.ptr,
        subject.len,
        0,
        c.PCRE2_SUBSTITUTE_GLOBAL |
            c.PCRE2_SUBSTITUTE_LITERAL |
            c.PCRE2_SUBSTITUTE_OVERFLOW_LENGTH,
        null,
        null,
        replacement.ptr,
        replacement.len,
        output.ptr,
        out_len,
    );
}

/// Iterates the non-overlapping matches of a [`Pattern`], including empty
/// ones, exactly like Python 3.7+ `re.finditer` (and `pcre2demo`).
pub const Cursor = struct {
    pattern: *Pattern,
    subject: []const u8,
    /// Offset of the next match attempt.
    start: usize = 0,
    /// Extra match options of the next attempt (`PCRE2_NOTEMPTY_ATSTART` after
    /// an empty match).
    options: u32 = 0,
    finished: bool = false,

    /// The next match; the pattern's ovector holds its capture groups until
    /// the following call.
    pub fn next(self: *Cursor) ?Span {
        while (!self.finished) {
            if (self.start > self.subject.len) {
                self.finished = true;
                return null;
            }
            const rc = c.pcre2_match_8(
                self.pattern.code,
                self.subject.ptr,
                self.subject.len,
                self.start,
                self.options,
                self.pattern.match_data,
                null,
            );
            if (rc < 0) {
                if (self.options != 0) {
                    // The anchored retry failed: resume one character later.
                    self.options = 0;
                    self.start += charLength(self.subject, self.start);
                    continue;
                }
                // `PCRE2_ERROR_NOMATCH`, or a resource error (only match/heap
                // limits are reported here): the iteration ends.
                self.finished = true;
                return null;
            }
            const ovector = c.pcre2_get_ovector_pointer_8(self.pattern.match_data);
            self.pattern.last_pairs = @intCast(rc);
            const span: Span = .{ .start = ovector[0], .end = ovector[1] };
            if (span.start == span.end) {
                if (span.end >= self.subject.len) {
                    self.finished = true;
                    return span;
                }
                // An empty match: a non-empty one may still start here.
                self.options = c.PCRE2_NOTEMPTY_ATSTART | c.PCRE2_ANCHORED;
                self.start = span.end;
                return span;
            }
            self.options = 0;
            self.start = span.end;
            return span;
        }
        return null;
    }
};

/// Byte length of the character at `pos`; an undecodable byte counts as one
/// character (`PCRE2_MATCH_INVALID_UTF` does the same).
pub fn charLength(text: []const u8, pos: usize) usize {
    if (pos >= text.len) return 0;
    const len = std.unicode.utf8ByteSequenceLength(text[pos]) catch return 1;
    return if (pos + len <= text.len) len else 1;
}

/// Number of characters of an UTF-8 string (`len(text)` on the Python side).
///
/// [`std.unicode.utf8CountCodepoints`]; it rejects truncated input, where every
/// undecodable byte counts as one character (`PCRE2_MATCH_INVALID_UTF` does the
/// same), so such text is counted with the same rule here.
pub fn codePointCount(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch {
        var count: usize = 0;
        var pos: usize = 0;
        while (pos < text.len) : (count += 1) pos += charLength(text, pos);
        return count;
    };
}

const testing = std.testing;

fn expectSpans(pattern: []const u8, options: Options, subject: []const u8, expected: []const Span) !void {
    var compiled = try Pattern.init(pattern, options, null);
    defer compiled.deinit();
    const spans = try compiled.findAll(testing.allocator, subject);
    defer testing.allocator.free(spans);
    try testing.expectEqual(expected.len, spans.len);
    for (spans, expected) |actual, want| {
        try testing.expectEqual(want.start, actual.start);
        try testing.expectEqual(want.end, actual.end);
    }
}

test "empty matches follow the python finditer rule" {
    // `pcre2demo`'s rule is Python's: `a*` on "baa" yields (0,0), (1,3), (3,3).
    try expectSpans("a*", .{}, "baa", &.{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 3 }, .{ .start = 3, .end = 3 } });
    try expectSpans("x*", .{}, "abc", &.{
        .{ .start = 0, .end = 0 },
        .{ .start = 1, .end = 1 },
        .{ .start = 2, .end = 2 },
        .{ .start = 3, .end = 3 },
    });
    // An empty alternative first, then the non-empty match at the same spot.
    try expectSpans("|a", .{}, "a", &.{ .{ .start = 0, .end = 0 }, .{ .start = 0, .end = 1 }, .{ .start = 1, .end = 1 } });
    try expectSpans("", .{}, "", &.{.{ .start = 0, .end = 0 }});
    try expectSpans("\\b", .{}, "ab cd", &.{
        .{ .start = 0, .end = 0 },
        .{ .start = 2, .end = 2 },
        .{ .start = 3, .end = 3 },
        .{ .start = 5, .end = 5 },
    });
    // A multi-byte character is one step of the empty-match iteration:
    // `list(re.finditer("x*", "äx"))` gives (0,0), (1,2), (2,2) in characters.
    try expectSpans("x*", .{}, "äx", &.{
        .{ .start = 0, .end = 0 },
        .{ .start = 2, .end = 3 },
        .{ .start = 3, .end = 3 },
    });
}

test "literal patterns are not interpreted" {
    try expectSpans("a.b [c]", .{ .literal = true }, "xxa.b [c]yy", &.{.{ .start = 2, .end = 9 }});
    try expectSpans("A.B", .{ .literal = true, .caseless = true }, "a.b", &.{.{ .start = 0, .end = 3 }});
    // `re.escape` is `PCRE2_LITERAL`: backslashes and dollars stay literal.
    try expectSpans("$1\\.5", .{ .literal = true }, "$$1\\.5", &.{.{ .start = 1, .end = 6 }});
}

test "undecodable bytes are barriers, not characters" {
    // Python strings cannot hold these bytes. PCRE2 treats an invalid sequence
    // as a barrier that no pattern item matches (not even `.` or `[^a]`), so
    // the search keeps working on the valid fragments around it.
    try expectSpans("[^a]", .{}, "a\xff b", &.{ .{ .start = 2, .end = 3 }, .{ .start = 3, .end = 4 } });
    try expectSpans(".", .{}, "ä\xffb", &.{ .{ .start = 0, .end = 2 }, .{ .start = 3, .end = 4 } });
}

test "compile errors carry the pcre2 message" {
    var diag: Diagnostic = .{};
    try testing.expectError(error.CompileFailed, Pattern.init("(a", .{}, &diag));
    try testing.expect(diag.text.len > 0);
    try testing.expect(diag.offset <= 2);
}

test "replace all substitutes globally and literally" {
    var compiled = try Pattern.init("[0-9]+", .{}, null);
    defer compiled.deinit();
    const replaced = try compiled.replaceAll(testing.allocator, "a1b22c", "#");
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings("a#b#c", replaced);

    const empty = try compiled.replaceAll(testing.allocator, "a1b22c", "");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("abc", empty);

    // The replacement is literal: `$1`, `\1` and `\\n` are not templates.
    const literal = try compiled.replaceAll(testing.allocator, "x9", "$1\\1\\n");
    defer testing.allocator.free(literal);
    try testing.expectEqualStrings("x$1\\1\\n", literal);

    // Python's `a*` replacement, including the matches at the ends.
    var star = try Pattern.init("a*", .{}, null);
    defer star.deinit();
    const dashed = try star.replaceAll(testing.allocator, "baa", "-");
    defer testing.allocator.free(dashed);
    try testing.expectEqualStrings("-b--", dashed);
}

test "groups are readable from the last match" {
    var compiled = try Pattern.init("(a+)(b+)?", .{}, null);
    defer compiled.deinit();
    const span = compiled.matchAt("xaabb", 1).?;
    try testing.expectEqual(@as(usize, 1), span.start);
    try testing.expectEqual(@as(usize, 5), span.end);
    try testing.expectEqual(@as(?usize, 1), compiled.groupSpan(1).?.start);
    try testing.expectEqual(@as(?usize, 3), compiled.groupSpan(1).?.end);
    try testing.expectEqual(@as(?usize, 3), compiled.groupSpan(2).?.start);
    try testing.expectEqual(@as(usize, 5), compiled.groupSpan(2).?.end);

    try testing.expect(compiled.matchAt("xaabb", 3) == null);
    try testing.expect(compiled.groupSpan(2) == null);
    // Only named groups can be looked up by name.
    try testing.expect(compiled.groupNumber("name") == null);
}

test "anchored matching and byte offsets" {
    var compiled = try Pattern.init("\\d+(\\.\\d+)?", .{}, null);
    defer compiled.deinit();
    const span = compiled.matchAt("ä1.5s", 2).?;
    try testing.expectEqual(@as(usize, 2), span.start);
    try testing.expectEqual(@as(usize, 5), span.end);
    try testing.expectEqual(@as(usize, 3), compiled.groupSpan(1).?.start);
    try testing.expectEqual(@as(usize, 5), compiled.groupSpan(1).?.end);
    try testing.expect(compiled.matchAt("ä1.5s", 0) == null);
    try testing.expectEqual(@as(usize, 4), codePointCount("ä1.5"));
    try testing.expectEqual(@as(usize, 3), codePointCount("a\xffb"));
}
