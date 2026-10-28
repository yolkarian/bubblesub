//! The search pattern of the dialog, compiled by PCRE2.
//!
//! Python's `re.compile` is PCRE2 here (`src/util/regex.zig` owns the C calls):
//! [`Regex.init`] wraps `pcre2_compile_8`, [`Regex.findAll`] and
//! [`Regex.countMatches`] the match iteration. The only Python-specific piece
//! left is `re.sub`'s *replacement* syntax (`\1`, `\g<name>`, `\g<n>`, `\\`,
//! `\n`, …): PCRE2 does not read it the same way, so [`Regex.sub`] expands it
//! over the PCRE2 ovector following `re._parser.parse_template`.
//!
//! Python's `re.escape` is not reproduced either: a text search compiles its
//! pattern verbatim with `PCRE2_LITERAL`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const regex = @import("util").regex;

/// A failed compilation or replacement template; the message is stored in the
/// [`Diagnostic`] the caller passed (Python raises `re.error` there).
pub const Error = error{ BadPattern, OutOfMemory };

/// Carries the message of [`Error.BadPattern`].
pub const Diagnostic = regex.Diagnostic;

/// A match range in bytes of the subject (`re.Match.span()`).
pub const Span = regex.Span;

/// Compiled pattern plus its match state.
pub const Regex = struct {
    pattern: regex.Pattern,

    /// `re.compile(pattern)`; `options.literal` stands for `re.escape`,
    /// `options.caseless` for `re.I`.
    pub fn init(pattern: []const u8, options: regex.Options, diag: ?*Diagnostic) Error!Regex {
        return .{ .pattern = regex.Pattern.init(pattern, options, diag) catch |err| switch (err) {
            error.CompileFailed => return error.BadPattern,
            error.OutOfMemory => return error.OutOfMemory,
        } };
    }

    pub fn deinit(self: *Regex) void {
        self.pattern.deinit();
        self.* = undefined;
    }

    /// All matches in order (`re.finditer`), as byte ranges owned by `gpa`.
    pub fn findAll(self: *Regex, gpa: Allocator, subject: []const u8) Allocator.Error![]Span {
        return self.pattern.findAll(gpa, subject);
    }

    /// Number of non-overlapping matches (`len(re.findall(...))`).
    pub fn countMatches(self: *Regex, subject: []const u8) usize {
        return self.pattern.count(subject);
    }

    /// `re.sub(pattern, template, subject)`: replaces every non-overlapping
    /// match with the expanded `template`, which uses Python's replacement
    /// syntax. The result is owned by `gpa`.
    ///
    /// The template is checked before matching, so an invalid escape is an
    /// error even when nothing matches — like `re.sub`.
    pub fn sub(
        self: *Regex,
        gpa: Allocator,
        subject: []const u8,
        template: []const u8,
        diag: *Diagnostic,
    ) Error![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const parts = try parseTemplate(arena_state.allocator(), &self.pattern, template, diag);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, subject.len);

        // `re.sub` copies the text between the matches and the expansion of
        // every match, in order.
        var last: usize = 0;
        var it = self.pattern.cursor(subject);
        while (it.next()) |span| {
            try out.appendSlice(gpa, subject[last..span.start]);
            for (parts) |part| switch (part) {
                .literal => |text| try out.appendSlice(gpa, text),
                .group => |index| if (self.pattern.groupSpan(index)) |group| {
                    try out.appendSlice(gpa, subject[group.start..group.end]);
                },
            };
            last = span.end;
        }
        try out.appendSlice(gpa, subject[last..]);
        return out.toOwnedSlice(gpa);
    }
};

/// One piece of a parsed replacement template.
const Part = union(enum) {
    /// Text to copy into every replacement.
    literal: []const u8,
    /// Contents of a capture group (nothing when the group did not take part
    /// in the match).
    group: usize,
};

/// `re._parser.ESCAPES`: the single-character escapes of the replacement
/// syntax.
fn escapeCharacter(byte: u8) ?u8 {
    return switch (byte) {
        'a' => 0x07,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        '\\' => '\\',
        else => null,
    };
}

/// `[0-7]`: [`std.fmt.charToDigit`] with base 8 rejects everything else.
fn isOctalDigit(byte: u8) bool {
    return std.fmt.charToDigit(byte, 8) != error.InvalidCharacter;
}

/// `int(digits, 8)`; `digits` holds octal digits only.
fn octalValue(digits: []const u8) u32 {
    var value: u32 = 0;
    for (digits) |byte| value = value * 8 + (byte - '0');
    return value;
}

/// The number spelled by a name made of ASCII decimal digits (`\g<42>`),
/// `null` when the name has any other character.
fn asciiDigits(name: []const u8) ?usize {
    if (name.len == 0) return null;
    for (name) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(usize, name, 10) catch std.math.maxInt(usize);
}

/// Stores the code point `value` (a Latin-1 character) as a literal.
fn appendCodePoint(
    gpa: Allocator,
    parts: *std.ArrayList(Part),
    value: u32,
) Allocator.Error!void {
    const buffer = try gpa.alloc(u8, 4);
    errdefer gpa.free(buffer);
    const len = std.unicode.utf8Encode(@intCast(value), buffer) catch unreachable;
    try parts.append(gpa, .{ .literal = buffer[0..len] });
}

/// Python's replacement template (`re._parser.parse_template`), as literal
/// runs and group references.
///
/// Error positions count characters of the template, like Python's string
/// indices.
fn parseTemplate(
    gpa: Allocator,
    pattern: *const regex.Pattern,
    template: []const u8,
    diag: *Diagnostic,
) Error![]Part {
    var parts: std.ArrayList(Part) = .empty;
    errdefer parts.deinit(gpa);

    var pos: usize = 0;
    // Position of `pos` in characters.
    var cp: usize = 0;
    // Start of the pending literal run.
    var literal_start: usize = 0;

    while (pos < template.len) {
        const char_len = regex.charLength(template, pos);
        if (template[pos] != '\\') {
            pos += char_len;
            cp += 1;
            continue;
        }
        if (literal_start < pos) try parts.append(gpa, .{ .literal = template[literal_start..pos] });

        if (pos + 1 >= template.len) {
            diag.setMessage("bad escape (end of pattern) at position {d}", .{cp});
            return error.BadPattern;
        }
        const escaped = template[pos + 1];
        var end = pos + 1 + regex.charLength(template, pos + 1);

        switch (escaped) {
            'g' => {
                // `\g<name>` or `\g<number>`; the angle brackets are required.
                if (end >= template.len or template[end] != '<') {
                    diag.setMessage("missing < at position {d}", .{cp + 2});
                    return error.BadPattern;
                }
                const name_start = end + 1;
                const name_cp = cp + 3;
                const close = std.mem.indexOfScalar(u8, template[name_start..], '>');
                const name_end = if (close) |offset| name_start + offset else template.len;
                const name = template[name_start..name_end];
                if (name.len == 0) {
                    diag.setMessage("missing group name at position {d}", .{name_cp});
                    return error.BadPattern;
                }
                if (close == null) {
                    diag.setMessage("missing >, unterminated name at position {d}", .{name_cp});
                    return error.BadPattern;
                }

                if (asciiDigits(name)) |number| {
                    if (number > pattern.capture_count) {
                        diag.setMessage("invalid group reference {d} at position {d}", .{ number, name_cp });
                        return error.BadPattern;
                    }
                    try parts.append(gpa, .{ .group = number });
                } else {
                    // PCRE2 keeps the group names of the pattern, so a lookup
                    // by name replaces Python's `pattern.groupindex`.
                    const zname = try gpa.dupeSentinel(u8, name, 0);
                    const index = pattern.groupNumber(zname) orelse {
                        // Python reports a name that is not an identifier as a
                        // "bad character in group name"; both are rejected.
                        diag.setMessage("unknown group name '{s}'", .{name});
                        return error.BadPattern;
                    };
                    try parts.append(gpa, .{ .group = index });
                }
                end = name_end + 1;
            },
            '0' => {
                // An octal escape of one to three digits, cut to a byte.
                var digits_end = end;
                while (digits_end < template.len and digits_end - end < 2 and
                    isOctalDigit(template[digits_end])) : (digits_end += 1)
                {}
                const value = octalValue(template[pos + 1 .. digits_end]) & 0xff;
                try appendCodePoint(gpa, &parts, value);
                end = digits_end;
            },
            '1'...'9' => {
                // One digit, or two; three octal digits form a character
                // instead of a group reference.
                var digits_end = end;
                var digits = template[pos + 1 .. digits_end];
                var is_octal = false;
                if (digits_end < template.len and std.ascii.isDigit(template[digits_end])) {
                    digits_end += 1;
                    digits = template[pos + 1 .. digits_end];
                    if (isOctalDigit(escaped) and isOctalDigit(digits[1]) and
                        digits_end < template.len and isOctalDigit(template[digits_end]))
                    {
                        digits_end += 1;
                        digits = template[pos + 1 .. digits_end];
                        const value = octalValue(digits);
                        if (value > 0o377) {
                            diag.setMessage(
                                "octal escape value \\{s} outside of range 0-0o377 at position {d}",
                                .{ digits, cp },
                            );
                            return error.BadPattern;
                        }
                        try appendCodePoint(gpa, &parts, value);
                        is_octal = true;
                    }
                }
                if (!is_octal) {
                    const number = std.fmt.parseInt(usize, digits, 10) catch std.math.maxInt(usize);
                    if (number > pattern.capture_count) {
                        diag.setMessage("invalid group reference {d} at position {d}", .{ number, cp + 1 });
                        return error.BadPattern;
                    }
                    try parts.append(gpa, .{ .group = number });
                }
                end = digits_end;
            },
            else => {
                if (escapeCharacter(escaped)) |replacement| {
                    try appendCodePoint(gpa, &parts, replacement);
                } else if (std.ascii.isAlphabetic(escaped)) {
                    diag.setMessage("bad escape \\{c} at position {d}", .{ escaped, cp });
                    return error.BadPattern;
                } else {
                    // An unknown escape keeps its backslash (`\$` stays "\$").
                    try parts.append(gpa, .{ .literal = template[pos..end] });
                }
            },
        }

        cp += regex.codePointCount(template[pos..end]);
        pos = end;
        literal_start = pos;
    }

    if (literal_start < template.len) try parts.append(gpa, .{ .literal = template[literal_start..] });
    return parts.toOwnedSlice(gpa);
}

const testing = std.testing;

fn expectSpans(pattern: []const u8, subject: []const u8, expected: []const [2]usize) !void {
    var compiled = try Regex.init(pattern, .{}, null);
    defer compiled.deinit();

    const matches = try compiled.findAll(testing.allocator, subject);
    defer testing.allocator.free(matches);
    try testing.expectEqual(expected.len, matches.len);
    for (matches, expected) |actual, want| {
        try testing.expectEqual(want[0], actual.start);
        try testing.expectEqual(want[1], actual.end);
    }
}

fn expectSub(pattern: []const u8, template: []const u8, subject: []const u8, expected: []const u8) !void {
    var compiled = try Regex.init(pattern, .{}, null);
    defer compiled.deinit();
    var diag: Diagnostic = .{};
    const result = try compiled.sub(testing.allocator, subject, template, &diag);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(expected, result);
}

test "literals, dots, classes and quantifiers" {
    try expectSpans("abc", "xxabcxx", &.{.{ 2, 5 }});
    try expectSpans("a.c", "abc adc a c", &.{ .{ 0, 3 }, .{ 4, 7 }, .{ 8, 11 } });
    try expectSpans("[0-9]+", "a12b345", &.{ .{ 1, 3 }, .{ 4, 7 } });
    try expectSpans("[^0-9]+", "a12b", &.{ .{ 0, 1 }, .{ 3, 4 } });
    try expectSpans("\\d+", "x42", &.{.{ 1, 3 }});
    try expectSpans("\\w+", "  hi_there! ", &.{.{ 2, 10 }});
    try expectSpans("\\s+", "a b", &.{.{ 1, 2 }});
    try expectSpans("ab*c", "ac abc abbbc", &.{ .{ 0, 2 }, .{ 3, 6 }, .{ 7, 12 } });
    try expectSpans("a{2,3}", "a aa aaa aaaa", &.{ .{ 2, 4 }, .{ 5, 8 }, .{ 9, 12 } });
    try expectSpans("cat|dog", "cat dog", &.{ .{ 0, 3 }, .{ 4, 7 } });
    try expectSpans("a.*?b", "axxbxxb", &.{.{ 0, 4 }});
    try expectSpans("(ab)\\1", "abab ab", &.{.{ 0, 4 }});
    try expectSpans("(?P<x>a)(?P=x)", "aa", &.{.{ 0, 2 }});
    try expectSpans("foo(?=bar)", "foobar fooqux", &.{.{ 0, 3 }});
    try expectSpans("foo(?!bar)", "foobar fooqux", &.{.{ 7, 10 }});
}

test "anchors and word boundaries" {
    try expectSpans("^abc$", "abc", &.{.{ 0, 3 }});
    try expectSpans("^b", "ab", &.{});
    try expectSpans("b$", "ab", &.{.{ 1, 2 }});
    try expectSpans("\\bcat\\b", "cat category", &.{.{ 0, 3 }});
    try expectSpans("\\Bcat", "concat cat", &.{.{ 3, 6 }});
}

test "case insensitive and literal patterns" {
    var insensitive = try Regex.init("äbc", .{ .caseless = true }, null);
    defer insensitive.deinit();
    const spans = try insensitive.findAll(testing.allocator, "ÄBC");
    defer testing.allocator.free(spans);
    try testing.expectEqual(@as(usize, 1), spans.len);

    var literal = try Regex.init("a.b [c]", .{ .literal = true }, null);
    defer literal.deinit();
    const literal_spans = try literal.findAll(testing.allocator, "xxa.b [c]yy");
    defer testing.allocator.free(literal_spans);
    try testing.expectEqual(@as(usize, 1), literal_spans.len);
    try testing.expectEqual(@as(usize, 9), literal_spans[0].end);
}

test "sub matches python" {
    const cases = [_]struct { pattern: []const u8, template: []const u8, text: []const u8, expected: []const u8 }{
        .{ .pattern = "a", .template = "x", .text = "banana", .expected = "bxnxnx" },
        .{ .pattern = "a*", .template = "-", .text = "baa", .expected = "-b--" },
        .{ .pattern = "x*", .template = "-", .text = "abc", .expected = "-a-b-c-" },
        .{ .pattern = "", .template = "-", .text = "ab", .expected = "-a-b-" },
        .{ .pattern = "(a)(b)", .template = "\\2\\1", .text = "ab", .expected = "ba" },
        .{ .pattern = "(a)|b", .template = "[\\1]", .text = "abab", .expected = "[a][][a][]" },
        .{ .pattern = "(a)(b)?", .template = "<\\1|\\2>", .text = "ab a", .expected = "<a|b> <a|>" },
        .{ .pattern = "a", .template = "\\\\", .text = "a", .expected = "\\" },
        .{ .pattern = "\\b", .template = "|", .text = "ab cd", .expected = "|ab| |cd|" },
        .{ .pattern = "(?P<x>a)", .template = "<\\g<x>>", .text = "a", .expected = "<a>" },
        .{ .pattern = "(a)", .template = "\\g<0>!", .text = "a", .expected = "a!" },
        .{ .pattern = "a", .template = "\\100", .text = "a", .expected = "@" },
        .{ .pattern = "a", .template = "\\09", .text = "a", .expected = "\x009" },
        .{ .pattern = "ä", .template = "\\n", .text = "ä", .expected = "\n" },
        .{ .pattern = "zzz", .template = "x", .text = "abc", .expected = "abc" },
    };
    for (cases) |case| try expectSub(case.pattern, case.template, case.text, case.expected);
}

test "invalid replacement escapes are rejected" {
    const cases = [_]struct { pattern: []const u8, template: []const u8, message: []const u8 }{
        .{ .pattern = "a", .template = "\\q", .message = "bad escape \\q at position 0" },
        .{ .pattern = "a", .template = "trail\\", .message = "bad escape (end of pattern) at position 5" },
        .{ .pattern = "a", .template = "\\g", .message = "missing < at position 2" },
        .{ .pattern = "a", .template = "\\g<", .message = "missing group name at position 3" },
        .{ .pattern = "a", .template = "\\g<>", .message = "missing group name at position 3" },
        .{ .pattern = "a", .template = "\\g<x", .message = "missing >, unterminated name at position 3" },
        .{ .pattern = "a", .template = "\\g<foo>", .message = "unknown group name 'foo'" },
        .{ .pattern = "(a)", .template = "\\g<2>", .message = "invalid group reference 2 at position 3" },
        .{ .pattern = "(a)", .template = "\\2", .message = "invalid group reference 2 at position 1" },
        .{ .pattern = "a", .template = "\\777", .message = "octal escape value \\777 outside of range 0-0o377 at position 0" },
        // The template is checked even when the pattern matches nothing.
        .{ .pattern = "zzz", .template = "\\q", .message = "bad escape \\q at position 0" },
    };
    for (cases) |case| {
        var compiled = try Regex.init(case.pattern, .{}, null);
        defer compiled.deinit();
        var diag: Diagnostic = .{};
        try testing.expectError(
            error.BadPattern,
            compiled.sub(testing.allocator, "abc", case.template, &diag),
        );
        try testing.expectEqualStrings(case.message, diag.text);
    }
}

test "count matches and reject bad patterns" {
    var compiled = try Regex.init("a", .{}, null);
    defer compiled.deinit();
    try testing.expectEqual(@as(usize, 3), compiled.countMatches("aaa"));

    var diag: Diagnostic = .{};
    try testing.expectError(error.BadPattern, Regex.init("(a", .{}, &diag));
    try testing.expect(diag.text.len > 0);
    try testing.expect(diag.offset <= 2);
    try testing.expectError(error.BadPattern, Regex.init("a)", .{}, null));
    try testing.expectError(error.BadPattern, Regex.init("[a", .{}, null));
    try testing.expectError(error.BadPattern, Regex.init("*", .{}, null));
}
