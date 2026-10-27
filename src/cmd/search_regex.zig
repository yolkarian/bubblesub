//! A backtracking regular-expression engine with Python `re` semantics, used
//! by the search commands (`cmd/search.zig`).
//!
//! The original program compiles the user's search text with
//! `re.compile(text if use_regexes else re.escape(text), flags=0 if
//! case_sensitive else re.I)` and then runs `re.finditer` / `re.sub` /
//! `re.findall` on it. Zig has no regular expressions in the standard library,
//! so this module implements the subset of Python's syntax that makes sense in
//! a subtitle editor, with Python's *matching rules*:
//!
//! * literals, `.`, character classes (`[...]`, `[^...]`, ranges, the class
//!   escapes `\d \D \w \W \s \S`), the escapes `\n \t \r \f \v \a \0 \xhh
//!   \uXXXX \UXXXXXXXX \N{...}`-free form and escaped punctuation;
//! * anchors `^ $ \A \Z \b \B` (`$` also matches before a final newline,
//!   `^`/`$` only match at the string edges unless `(?m)` is given);
//! * groups `(...)`, `(?:...)`, named `(?P<name>...)`, backreferences `\1` and
//!   `(?P=name)`, alternation `|`;
//! * quantifiers `* + ? {m} {m,} {m,n}` with the lazy `?` suffix, applied to
//!   the previous atom;
//! * the lookahead assertions `(?=...)` and `(?!...)`;
//! * inline flag groups `(?i)`, `(?s)`, `(?m)` and the corresponding
//!   `(?ims:...)` scoped form (see the deviation list).
//!
//! Deliberate deviations, all in the direction of "less surprising" rather
//! than of Python bug compatibility:
//!
//! * case-insensitive matching folds with the simple uppercase mapping of the
//!   `util` Unicode tables instead of Python's full case folding, so
//!   `re.I` matches `ß` with `ß` but not with `SS`;
//! * lookbehind (`(?<=...)`, `(?<!...)`) and the exotic constructs
//!   (conditional groups, `\G`, possessive quantifiers) are rejected with
//!   `error.BadPattern`; Python would accept some of them;
//! * group *names* must be ASCII identifiers;
//! * the `re` module's own limits (recursion, "regular expression is too
//!   complex") do not apply — patterns that need exponential backtracking
//!   simply take exponential time in both implementations.
//!
//! Matching works on Unicode code points; callers convert byte offsets with
//! [`CodepointMap`].

const std = @import("std");
const Allocator = std.mem.Allocator;

const unicode_tables = @import("ass_tags").unicode_tables;
const case_table = @import("case_table.zig");

/// A failed compilation; the message is stored in the [`Diagnostic`] the
/// caller passed (Python raises `re.error` with the same wording).
pub const Error = error{ BadPattern, OutOfMemory };

/// Carries the message of [`Error.BadPattern`] (same convention as the rest
/// of the project).
pub const Diagnostic = struct {
    buffer: [256]u8 = undefined,
    text: []const u8 = "",

    pub fn set(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        var w = std.Io.Writer.fixed(&self.buffer);
        w.print(fmt, args) catch {};
        self.text = w.buffered();
    }
};

/// One character class: ranges plus the built-in classes, possibly negated.
const Class = struct {
    negated: bool = false,
    ranges: []const [2]u21 = &.{},
    digit: bool = false,
    word: bool = false,
    space: bool = false,

    fn matches(self: Class, cp: u21) bool {
        var hit = false;
        for (self.ranges) |range| {
            if (cp >= range[0] and cp <= range[1]) {
                hit = true;
                break;
            }
        }
        if (!hit) {
            if (self.digit and isDecimal(cp)) hit = true;
            if (!hit and self.word and isWord(cp)) hit = true;
            if (!hit and self.space and isSpace(cp)) hit = true;
        }
        return hit != self.negated;
    }
};

const Assert = enum { line_start, line_end, text_start, text_end, word_boundary, not_word_boundary };

const Inst = union(enum) {
    /// A literal code point (already folded when ignoring case).
    char: u21,
    /// `.`
    any,
    class: u32,
    /// Continue at `[0]` first; `[1]` is the backtracking alternative.
    split: [2]u32,
    jmp: u32,
    save: u16,
    assert_: Assert,
    backref: u16,
    /// Positive/negative lookahead of the sub-program `[start, end)`.
    look: struct { negative: bool, start: u32, end: u32 },
    match,
};

/// A match range in code points, plus the group spans (`-1` = unset).
pub const Match = struct {
    start: usize,
    end: usize,
    /// `2 * (group count + 1)` entries; `[0]/[1]` is the whole match.
    saves: []isize,

    /// Start of group `index` (`null` when the group did not participate).
    pub fn groupStart(self: Match, index: usize) ?usize {
        if (2 * index + 1 >= self.saves.len) return null;
        const value = self.saves[2 * index];
        return if (value < 0) null else @intCast(value);
    }

    pub fn groupEnd(self: Match, index: usize) ?usize {
        if (2 * index + 1 >= self.saves.len) return null;
        const value = self.saves[2 * index + 1];
        return if (value < 0) null else @intCast(value);
    }
};

/// Compiled pattern plus its match state.
pub const Regex = struct {
    gpa: Allocator,
    prog: []Inst,
    classes: []Class,
    /// Group names (`?P<name>`) mapped to their group index.
    names: std.StringHashMapUnmanaged(u16) = .empty,
    /// Number of capturing groups (excluding group 0).
    group_count: u16 = 0,
    icase: bool = false,
    dotall: bool = false,
    multiline: bool = false,

    pub fn deinit(self: *Regex) void {
        for (self.classes) |class| self.gpa.free(class.ranges);
        self.gpa.free(self.classes);
        self.gpa.free(self.prog);
        var it = self.names.keyIterator();
        while (it.next()) |key| self.gpa.free(key.*);
        self.names.deinit(self.gpa);
        self.* = undefined;
    }

    /// `re.compile(pattern, flags=re.I if not case_sensitive else 0)`.
    pub fn init(
        gpa: Allocator,
        pattern: []const u8,
        case_sensitive: bool,
    ) Error!Regex {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var parser: Parser = .{
            .arena = arena,
            .pattern = try codePoints(arena, pattern),
        };
        defer parser.deinit();

        parser.icase = !case_sensitive;
        const root = try parser.parseAlternation();
        if (parser.pos != parser.pattern.len) {
            parser.diag.set("unbalanced parenthesis at position {d}", .{parser.pos});
            return error.BadPattern;
        }

        var self: Regex = .{
            .gpa = gpa,
            .prog = &.{},
            .classes = &.{},
            .group_count = parser.group_count,
            .icase = parser.icase,
            .dotall = parser.dotall,
            .multiline = parser.multiline,
        };
        errdefer self.deinit();

        self.classes = try gpa.alloc(Class, parser.classes.items.len);
        for (self.classes, parser.classes.items) |*dest, source| {
            dest.* = .{
                .negated = source.negated,
                .digit = source.digit,
                .word = source.word,
                .space = source.space,
                .ranges = try gpa.dupe([2]u21, source.ranges),
            };
        }

        var emitter: Emitter = .{
            .gpa = gpa,
            .nodes = parser.nodes.items,
            .named = parser.named.items,
        };
        try emitter.emit(root);
        try emitter.prog.append(gpa, .match);
        self.prog = try emitter.prog.toOwnedSlice(gpa);

        for (parser.named.items) |entry| {
            const key = try gpa.dupe(u8, entry.name);
            try self.names.put(gpa, key, entry.index);
        }
        return self;
    }

    /// `regex.search(text, pos)`: the leftmost match at or after `pos`.
    /// `saves` is scratch memory owned by the caller and must hold
    /// `2 * (group_count + 1)` entries.
    pub fn search(
        self: *const Regex,
        text: []const u21,
        pos: usize,
        saves: []isize,
    ) !?Match {
        if (self.prog.len == 0) return null;
        var start = pos;
        while (start <= text.len) : (start += 1) {
            for (saves) |*slot| slot.* = -1;
            if (try self.matchAt(text, start, saves)) |end| {
                saves[0] = @intCast(start);
                saves[1] = @intCast(end);
                return .{ .start = start, .end = end, .saves = saves };
            }
        }
        return null;
    }

    /// Runs the program from `start`, returning the end position of the first
    /// accepting path.
    fn matchAt(self: *const Regex, text: []const u21, start: usize, saves: []isize) !?usize {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        return self.run(0, text, start, saves, arena_state.allocator());
    }

    const Frame = struct { pc: u32, pos: u32, saves: []isize };

    fn run(
        self: *const Regex,
        entry: u32,
        text: []const u21,
        start: usize,
        saves: []isize,
        arena: Allocator,
    ) !?usize {
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(arena);

        var pc: usize = entry;
        var pos: usize = start;

        while (true) {
            if (pc >= self.prog.len) return error.BadPattern;
            switch (self.prog[pc]) {
                .match => return pos,
                .char => |expected| {
                    if (pos < text.len and fold(text[pos], self.icase) == expected) {
                        pos += 1;
                        pc += 1;
                        continue;
                    }
                    const frame = frames.pop() orelse return null;
                    pc = frame.pc;
                    pos = frame.pos;
                    @memcpy(saves, frame.saves);
                },
                .any => {
                    if (pos < text.len and (self.dotall or text[pos] != '\n')) {
                        pos += 1;
                        pc += 1;
                        continue;
                    }
                    const frame = frames.pop() orelse return null;
                    pc = frame.pc;
                    pos = frame.pos;
                    @memcpy(saves, frame.saves);
                },
                .class => |index| {
                    if (pos < text.len and self.classes[index].matches(fold(text[pos], self.icase))) {
                        pos += 1;
                        pc += 1;
                        continue;
                    }
                    const frame = frames.pop() orelse return null;
                    pc = frame.pc;
                    pos = frame.pos;
                    @memcpy(saves, frame.saves);
                },
                .split => |targets| {
                    // Save the alternative, take the preferred branch.
                    const snapshot = try arena.dupe(isize, saves);
                    try frames.append(arena, .{ .pc = targets[1], .pos = @intCast(pos), .saves = snapshot });
                    pc = targets[0];
                },
                .jmp => |target| pc = target,
                .save => |slot| {
                    if (slot < saves.len) saves[slot] = @intCast(pos);
                    pc += 1;
                },
                .assert_ => |kind| {
                    if (self.assertHolds(kind, text, pos)) {
                        pc += 1;
                        continue;
                    }
                    const frame = frames.pop() orelse return null;
                    pc = frame.pc;
                    pos = frame.pos;
                    @memcpy(saves, frame.saves);
                },
                .backref => |index| {
                    const from = saves[2 * index];
                    const to = saves[2 * index + 1];
                    var ok = from >= 0 and to >= from;
                    if (ok) {
                        const length: usize = @intCast(to - from);
                        if (pos + length > text.len) {
                            ok = false;
                        } else {
                            var i: usize = 0;
                            while (i < length) : (i += 1) {
                                const a = fold(text[pos + i], self.icase);
                                const base: usize = @intCast(from);
                                const b = fold(text[base + i], self.icase);
                                if (a != b) {
                                    ok = false;
                                    break;
                                }
                            }
                        }
                    }
                    if (ok) {
                        pos += @intCast(to - from);
                        pc += 1;
                        continue;
                    }
                    const frame = frames.pop() orelse return null;
                    pc = frame.pc;
                    pos = frame.pos;
                    @memcpy(saves, frame.saves);
                },
                .look => |look| {
                    const inner_saves = try arena.alloc(isize, saves.len);
                    @memcpy(inner_saves, saves);
                    const matched = self.run(look.start, text, pos, inner_saves, arena);
                    const success = (matched catch |err| return err) != null;
                    if (success != look.negative) {
                        pc = look.end;
                        continue;
                    }
                    const frame = frames.pop() orelse return null;
                    pc = frame.pc;
                    pos = frame.pos;
                    @memcpy(saves, frame.saves);
                },
            }
        }
    }

    fn assertHolds(self: *const Regex, kind: Assert, text: []const u21, pos: usize) bool {
        return switch (kind) {
            .text_start => pos == 0,
            .text_end => pos == text.len,
            .line_start => pos == 0 or (self.multiline and pos > 0 and text[pos - 1] == '\n'),
            .line_end => pos == text.len or
                (self.multiline and pos < text.len and text[pos] == '\n') or
                (!self.multiline and pos + 1 == text.len and text[pos] == '\n'),
            .word_boundary, .not_word_boundary => blk: {
                const before = pos > 0 and isWord(text[pos - 1]);
                const after = pos < text.len and isWord(text[pos]);
                const boundary = before != after;
                break :blk if (kind == .word_boundary) boundary else !boundary;
            },
        };
    }

    /// `re.sub(pattern, template, text)`: replaces every non-overlapping
    /// match. `template` is Python's replacement syntax (`\1`, `\g<name>`,
    /// `\\`, `\n`, …); an invalid escape is `error.BadPattern`.
    pub fn sub(
        self: *const Regex,
        gpa: Allocator,
        text: []const u21,
        template: []const u8,
        diag: *Diagnostic,
    ) Error![]u21 {
        var out: std.ArrayList(u21) = .empty;
        errdefer out.deinit(gpa);

        const saves = try gpa.alloc(isize, 2 * (@as(usize, self.group_count) + 1));
        defer gpa.free(saves);

        var pos: usize = 0;
        while (pos <= text.len) {
            const maybe_match = try self.search(text, pos, saves);
            const m = maybe_match orelse break;
            try out.appendSlice(gpa, text[pos..m.start]);
            try self.expand(gpa, &out, text, m, template, diag);
            if (m.end == m.start) {
                // Python advances by one code point after an empty match.
                if (m.end < text.len) {
                    try out.append(gpa, text[m.end]);
                    pos = m.end + 1;
                } else {
                    pos = m.end + 1;
                }
            } else {
                pos = m.end;
            }
        }
        if (pos < text.len) try out.appendSlice(gpa, text[pos..]);
        return out.toOwnedSlice(gpa);
    }

    /// Number of non-overlapping matches (`len(re.findall(regex, text))`).
    pub fn countMatches(
        self: *const Regex,
        gpa: Allocator,
        text: []const u21,
    ) Error!usize {
        const saves = try gpa.alloc(isize, 2 * (@as(usize, self.group_count) + 1));
        defer gpa.free(saves);

        var count: usize = 0;
        var pos: usize = 0;
        while (pos <= text.len) {
            const m = (try self.search(text, pos, saves)) orelse break;
            count += 1;
            pos = if (m.end == m.start) m.end + 1 else m.end;
        }
        return count;
    }

    /// All matches in order (`re.finditer`).
    pub fn findAll(
        self: *const Regex,
        gpa: Allocator,
        text: []const u21,
    ) Error![]MatchRange {
        const saves = try gpa.alloc(isize, 2 * (@as(usize, self.group_count) + 1));
        defer gpa.free(saves);

        var result: std.ArrayList(MatchRange) = .empty;
        errdefer result.deinit(gpa);

        var pos: usize = 0;
        while (pos <= text.len) {
            const m = (try self.search(text, pos, saves)) orelse break;
            try result.append(gpa, .{ .start = m.start, .end = m.end });
            pos = if (m.end == m.start) m.end + 1 else m.end;
        }
        return result.toOwnedSlice(gpa);
    }

    fn expand(
        self: *const Regex,
        gpa: Allocator,
        out: *std.ArrayList(u21),
        text: []const u21,
        m: Match,
        template: []const u8,
        diag: *Diagnostic,
    ) Error!void {
        var index: usize = 0;
        while (index < template.len) {
            const char = template[index];
            index += 1;
            if (char != '\\') {
                // Literal text: decode the code point starting here.
                const start = index - 1;
                const len = std.unicode.utf8ByteSequenceLength(char) catch 1;
                const safe_len = if (start + len <= template.len) len else 1;
                const cp: u21 = if (safe_len == 1 and char >= 0x80)
                    char
                else
                    std.unicode.utf8Decode(template[start..][0..safe_len]) catch char;
                try out.append(gpa, cp);
                index = start + safe_len;
                continue;
            }
            if (index >= template.len) {
                diag.set("bad escape (end of pattern) at position {d}", .{index - 1});
                return error.BadPattern;
            }
            const escape = template[index];
            index += 1;
            switch (escape) {
                '0'...'9' => {
                    var number: u16 = escape - '0';
                    while (index < template.len and std.ascii.isDigit(template[index])) : (index += 1) {
                        number = number * 10 + (template[index] - '0');
                    }
                    if (number > self.group_count) {
                        diag.set("invalid group reference {d} at position {d}", .{ number, index });
                        return error.BadPattern;
                    }
                    if (m.groupStart(number)) |from| {
                        const to = m.groupEnd(number).?;
                        try out.appendSlice(gpa, text[from..to]);
                    }
                },
                'g' => {
                    if (index >= template.len or template[index] != '<') {
                        diag.set("missing < at position {d}", .{index});
                        return error.BadPattern;
                    }
                    index += 1;
                    const end = std.mem.findScalar(u8, template[index..], '>') orelse {
                        diag.set("missing >, unterminated name at position {d}", .{index});
                        return error.BadPattern;
                    };
                    const name = template[index .. index + end];
                    index += end + 1;
                    var group: ?u16 = null;
                    if (std.fmt.parseInt(u16, name, 10)) |number| {
                        if (number <= self.group_count) group = number;
                    } else |_| {
                        group = self.names.get(name);
                    }
                    const number = group orelse {
                        diag.set("unknown group name '{s}'", .{name});
                        return error.BadPattern;
                    };
                    if (m.groupStart(number)) |from| {
                        const to = m.groupEnd(number).?;
                        try out.appendSlice(gpa, text[from..to]);
                    }
                },
                '\\' => try out.append(gpa, '\\'),
                'n' => try out.append(gpa, '\n'),
                't' => try out.append(gpa, '\t'),
                'r' => try out.append(gpa, '\r'),
                'f' => try out.append(gpa, 0x0c),
                'v' => try out.append(gpa, 0x0b),
                'a' => try out.append(gpa, 0x07),
                'b' => try out.append(gpa, 0x08),
                else => {
                    diag.set("bad escape \\{c} at position {d}", .{ escape, index - 2 });
                    return error.BadPattern;
                },
            }
        }
    }
};

/// Byte range of a match (`MatchRange.start`/`.end` are code point indexes).
pub const MatchRange = struct { start: usize, end: usize };

// ---------------------------------------------------------------------------
// Character predicates (Python `re` semantics)
// ---------------------------------------------------------------------------

/// Python's `\d`: the `Nd` (decimal digit) category.
fn isDecimal(cp: u21) bool {
    for (unicode_tables.decimal_digits) |entry| {
        if (cp >= entry.first and cp <= entry.last) return true;
    }
    return false;
}

fn isWord(cp: u21) bool {
    return cp == '_' or unicode_tables.contains(&unicode_tables.word, cp);
}

fn isSpace(cp: u21) bool {
    return unicode_tables.contains(&unicode_tables.whitespace, cp);
}

/// Case folding for `re.I`: the simple uppercase mapping (see the module
/// documentation for the deviation from Python's full folding).
fn fold(cp: u21, icase: bool) u21 {
    if (!icase) return cp;
    return case_table.upper(cp);
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

const NodeId = usize;

const Node = union(enum) {
    empty,
    char: u21,
    any,
    class: u32,
    concat: []NodeId,
    alt: []NodeId,
    group: struct { index: ?u16, child: NodeId },
    repeat: struct { child: NodeId, min: u32, max: ?u32, greedy: bool },
    assert_: Assert,
    backref: u16,
    /// `(?P=name)`: resolved to a group index after parsing.
    name_ref: []const u8,
    look: struct { negative: bool, child: NodeId },
};

const Named = struct { name: []const u8, index: u16 };

const Parser = struct {
    /// Scratch allocator for the parse tree; all of it dies with the parser.
    arena: Allocator,
    pattern: []const u21,
    pos: usize = 0,
    nodes: std.ArrayList(Node) = .empty,
    classes: std.ArrayList(Class) = .empty,
    named: std.ArrayList(Named) = .empty,
    group_count: u16 = 0,
    icase: bool = false,
    dotall: bool = false,
    multiline: bool = false,
    diag: Diagnostic = .{},

    fn deinit(self: *Parser) void {
        self.nodes.deinit(self.arena);
        self.classes.deinit(self.arena);
        self.named.deinit(self.arena);
    }

    fn add(self: *Parser, node: Node) Error!NodeId {
        try self.nodes.append(self.arena, node);
        return self.nodes.items.len - 1;
    }

    fn peek(self: *Parser) ?u21 {
        if (self.pos >= self.pattern.len) return null;
        return self.pattern[self.pos];
    }

    fn atEnd(self: *Parser) bool {
        return self.pos >= self.pattern.len;
    }

    fn parseAlternation(self: *Parser) Error!NodeId {
        var branches: std.ArrayList(NodeId) = .empty;
        defer branches.deinit(self.arena);

        try branches.append(self.arena, try self.parseConcat());
        while (self.peek() == '|') {
            self.pos += 1;
            try branches.append(self.arena, try self.parseConcat());
        }
        if (branches.items.len == 1) return branches.items[0];
        const owned = try self.arena.dupe(NodeId, branches.items);
        return self.add(.{ .alt = owned });
    }

    fn parseConcat(self: *Parser) Error!NodeId {
        var items: std.ArrayList(NodeId) = .empty;
        defer items.deinit(self.arena);

        while (!self.atEnd()) {
            const char = self.peek().?;
            if (char == '|' or char == ')') break;
            try items.append(self.arena, try self.parseRepeat());
        }
        if (items.items.len == 0) return self.add(.empty);
        if (items.items.len == 1) return items.items[0];
        const owned = try self.arena.dupe(NodeId, items.items);
        return self.add(.{ .concat = owned });
    }

    fn parseRepeat(self: *Parser) Error!NodeId {
        var child = try self.parseAtom();
        while (true) {
            const quantifier = self.parseQuantifier() orelse return child;
            child = try self.add(.{
                .repeat = .{
                    .child = child,
                    .min = quantifier.min,
                    .max = quantifier.max,
                    .greedy = quantifier.greedy,
                },
            });
        }
    }

    const Quantifier = struct { min: u32, max: ?u32, greedy: bool };

    fn parseQuantifier(self: *Parser) ?Quantifier {
        const start = self.pos;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (self.peek() orelse return null) {
            '*' => {
                self.pos += 1;
                max = null;
            },
            '+' => {
                self.pos += 1;
                min = 1;
            },
            '?' => {
                self.pos += 1;
                max = 1;
            },
            '{' => {
                const saved = self.pos;
                self.pos += 1;
                const low = self.parseDecimal() orelse {
                    self.pos = saved;
                    return null;
                };
                min = low;
                if (self.peek() == ',') {
                    self.pos += 1;
                    max = self.parseDecimal();
                } else {
                    max = low;
                }
                if (self.peek() != '}') {
                    self.pos = saved;
                    return null;
                }
                self.pos += 1;
            },
            else => return null,
        }
        var greedy = true;
        if (self.peek() == '?') {
            self.pos += 1;
            greedy = false;
        }
        _ = start;
        return .{ .min = min, .max = max, .greedy = greedy };
    }

    fn parseDecimal(self: *Parser) ?u32 {
        const start = self.pos;
        var value: u32 = 0;
        while (self.peek()) |char| {
            if (!std.ascii.isDigit(@intCast(char))) break;
            value = value * 10 + @as(u32, @intCast(char - '0'));
            self.pos += 1;
        }
        if (self.pos == start) return null;
        return value;
    }

    fn parseAtom(self: *Parser) Error!NodeId {
        const char = self.peek() orelse return self.add(.empty);
        switch (char) {
            '(' => return self.parseGroup(),
            '[' => return self.parseClass(),
            '.' => {
                self.pos += 1;
                return self.add(.any);
            },
            '^' => {
                self.pos += 1;
                return self.add(.{ .assert_ = .line_start });
            },
            '$' => {
                self.pos += 1;
                return self.add(.{ .assert_ = .line_end });
            },
            '*', '+', '?' => {
                self.diag.set("nothing to repeat at position {d}", .{self.pos});
                return error.BadPattern;
            },
            '\\' => return self.parseEscape(),
            else => {
                self.pos += 1;
                return self.add(.{ .char = fold(char, self.icase) });
            },
        }
    }

    fn parseGroup(self: *Parser) Error!NodeId {
        const open = self.pos;
        self.pos += 1; // '('

        var capturing = true;
        var name: ?[]const u8 = null;
        var look: ?bool = null; // negative?
        if (self.peek() == '?') {
            self.pos += 1;
            const kind = self.peek() orelse {
                self.diag.set("unexpected end of pattern at position {d}", .{self.pos});
                return error.BadPattern;
            };
            switch (kind) {
                ':' => {
                    self.pos += 1;
                    capturing = false;
                },
                'P' => {
                    self.pos += 1;
                    if (self.peek() == '=') {
                        // `(?P=name)`: a backreference by group name.
                        self.pos += 1;
                        const start = self.pos;
                        while (self.peek()) |c| : (self.pos += 1) {
                            if (c == ')') break;
                        }
                        if (self.atEnd()) {
                            self.diag.set("missing ), unterminated name at position {d}", .{start});
                            return error.BadPattern;
                        }
                        const raw = try self.arena.alloc(u8, self.pos - start);
                        for (self.pattern[start..self.pos], 0..) |cp, i| {
                            raw[i] = if (cp < 0x80) @intCast(cp) else '_';
                        }
                        self.pos += 1;
                        return self.add(.{ .name_ref = raw });
                    }
                    if (self.peek() != '<') {
                        self.diag.set("unknown extension ?P at position {d}", .{open});
                        return error.BadPattern;
                    }
                    self.pos += 1;
                    const start = self.pos;
                    while (self.peek()) |c| : (self.pos += 1) {
                        if (c == '>') break;
                    }
                    if (self.atEnd()) {
                        self.diag.set("missing >, unterminated name at position {d}", .{start});
                        return error.BadPattern;
                    }
                    // Group names are ASCII; keep them as bytes.
                    const raw = try self.arena.alloc(u8, self.pos - start);
                    for (self.pattern[start..self.pos], 0..) |cp, i| {
                        raw[i] = if (cp < 0x80) @intCast(cp) else '_';
                    }
                    name = raw;
                    self.pos += 1;
                },
                '=' => {
                    self.pos += 1;
                    look = false;
                },
                '!' => {
                    self.pos += 1;
                    look = true;
                },
                '<' => {
                    self.diag.set(
                        "look-behind requires fixed-width pattern (position {d})",
                        .{open},
                    );
                    return error.BadPattern;
                },
                'i', 's', 'm', 'x', 'a', 'u', 'L' => {
                    // Inline flags: `(?ims)` or `(?ims:...)` / `(?ims-...)`.
                    while (self.peek()) |flag| {
                        if (flag == ':') {
                            self.pos += 1;
                            capturing = false;
                            break;
                        }
                        if (flag == ')') {
                            self.pos += 1;
                            return self.add(.empty);
                        }
                        switch (flag) {
                            'i' => self.icase = true,
                            's' => self.dotall = true,
                            'm' => self.multiline = true,
                            'x' => {
                                self.diag.set("verbose mode is not supported (position {d})", .{open});
                                return error.BadPattern;
                            },
                            'a', 'u', 'L' => {},
                            '-' => {},
                            else => {
                                self.diag.set("unknown flag at position {d}", .{self.pos});
                                return error.BadPattern;
                            },
                        }
                        self.pos += 1;
                    }
                },
                else => {
                    self.diag.set("unknown extension at position {d}", .{open});
                    return error.BadPattern;
                },
            }
        }

        var index: ?u16 = null;
        if (capturing) {
            self.group_count += 1;
            index = self.group_count;
            if (name) |group_name| {
                try self.named.append(self.arena, .{ .name = group_name, .index = index.? });
            }
        }

        const child = try self.parseAlternation();
        if (self.peek() != ')') {
            self.diag.set("missing ), unterminated subpattern at position {d}", .{open});
            return error.BadPattern;
        }
        self.pos += 1;

        if (look) |negative| return self.add(.{ .look = .{ .negative = negative, .child = child } });
        if (index) |group_index| return self.add(.{ .group = .{ .index = group_index, .child = child } });
        return child;
    }

    fn parseEscape(self: *Parser) Error!NodeId {
        const start = self.pos;
        self.pos += 1; // '\'
        const char = self.peek() orelse {
            self.diag.set("bad escape (end of pattern) at position {d}", .{start});
            return error.BadPattern;
        };
        self.pos += 1;
        switch (char) {
            'd' => return self.addClass(.{ .digit = true }),
            'D' => return self.addClass(.{ .digit = true, .negated = true }),
            'w' => return self.addClass(.{ .word = true }),
            'W' => return self.addClass(.{ .word = true, .negated = true }),
            's' => return self.addClass(.{ .space = true }),
            'S' => return self.addClass(.{ .space = true, .negated = true }),
            'b' => return self.add(.{ .assert_ = .word_boundary }),
            'B' => return self.add(.{ .assert_ = .not_word_boundary }),
            'A' => return self.add(.{ .assert_ = .text_start }),
            'Z' => return self.add(.{ .assert_ = .text_end }),
            'n' => return self.add(.{ .char = '\n' }),
            't' => return self.add(.{ .char = '\t' }),
            'r' => return self.add(.{ .char = '\r' }),
            'f' => return self.add(.{ .char = 0x0c }),
            'v' => return self.add(.{ .char = 0x0b }),
            'a' => return self.add(.{ .char = 0x07 }),
            '0' => {
                const value = self.parseOctal() orelse 0;
                return self.add(.{ .char = fold(value, self.icase) });
            },
            'x' => return self.add(.{ .char = fold(try self.parseHex(2), self.icase) }),
            'u' => return self.add(.{ .char = fold(try self.parseHex(4), self.icase) }),
            'U' => return self.add(.{ .char = fold(try self.parseHex(8), self.icase) }),
            '1'...'9' => {
                var number: u16 = @intCast(char - '0');
                while (self.peek()) |digit| {
                    if (!std.ascii.isDigit(@intCast(digit))) break;
                    number = number * 10 + @as(u16, @intCast(digit - '0'));
                    self.pos += 1;
                }
                return self.add(.{ .backref = number });
            },
            else => {
                if (std.ascii.isAlphanumeric(@intCast(char))) {
                    self.diag.set("bad escape \\{c} at position {d}", .{ @as(u8, @intCast(char)), start });
                    return error.BadPattern;
                }
                return self.add(.{ .char = fold(char, self.icase) });
            },
        }
    }

    fn parseOctal(self: *Parser) ?u21 {
        var value: u21 = 0;
        var count: usize = 0;
        while (self.peek()) |char| {
            if (char < '0' or char > '7' or count == 3) break;
            value = value * 8 + (char - '0');
            self.pos += 1;
            count += 1;
        }
        return if (count == 0) null else value;
    }

    fn parseHex(self: *Parser, digits: usize) Error!u21 {
        var value: u21 = 0;
        var count: usize = 0;
        while (count < digits) : (count += 1) {
            const char = self.peek() orelse {
                self.diag.set("incomplete escape at position {d}", .{self.pos});
                return error.BadPattern;
            };
            const digit = std.fmt.charToDigit(@intCast(char), 16) catch {
                self.diag.set("incomplete escape at position {d}", .{self.pos});
                return error.BadPattern;
            };
            value = value * 16 + digit;
            self.pos += 1;
        }
        return value;
    }

    fn addClass(self: *Parser, class: Class) Error!NodeId {
        try self.classes.append(self.arena, class);
        return self.add(.{ .class = @intCast(self.classes.items.len - 1) });
    }

    fn parseClass(self: *Parser) Error!NodeId {
        const open = self.pos;
        self.pos += 1; // '['
        var class: Class = .{};
        var ranges: std.ArrayList([2]u21) = .empty;
        defer ranges.deinit(self.arena);

        if (self.peek() == '^') {
            class.negated = true;
            self.pos += 1;
        }

        var first = true;
        while (true) {
            const char = self.peek() orelse {
                self.diag.set("unterminated character set at position {d}", .{open});
                return error.BadPattern;
            };
            if (char == ']' and !first) {
                self.pos += 1;
                break;
            }
            first = false;

            const low = try self.parseClassAtom(&class);
            if (self.peek() == '-' and self.pos + 1 < self.pattern.len and
                self.pattern[self.pos + 1] != ']')
            {
                self.pos += 1;
                const high = try self.parseClassAtom(&class);
                try ranges.append(self.arena, .{ fold(low, self.icase), fold(high, self.icase) });
            } else if (low != 0) {
                const folded = fold(low, self.icase);
                try ranges.append(self.arena, .{ folded, folded });
            }
        }

        class.ranges = try self.arena.dupe([2]u21, ranges.items);
        return self.addClass(class);
    }

    /// One class member; built-in classes (`\d`, …) set the flags on `class`
    /// and return 0.
    fn parseClassAtom(self: *Parser, class: *Class) Error!u21 {
        const char = self.peek() orelse return 0;
        self.pos += 1;
        if (char != '\\') return char;

        const escape = self.peek() orelse {
            self.diag.set("bad escape (end of pattern) at position {d}", .{self.pos});
            return error.BadPattern;
        };
        self.pos += 1;
        switch (escape) {
            'd' => class.digit = true,
            'w' => class.word = true,
            's' => class.space = true,
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 0x0c,
            'v' => return 0x0b,
            'a' => return 0x07,
            'b' => return 0x08,
            'x' => return self.parseHex(2),
            'u' => return self.parseHex(4),
            'U' => return self.parseHex(8),
            '0' => return self.parseOctal() orelse 0,
            else => {
                if (std.ascii.isAlphanumeric(@intCast(escape))) {
                    self.diag.set("bad escape \\{c} at position {d}", .{
                        @as(u8, @intCast(escape)),
                        self.pos - 2,
                    });
                    return error.BadPattern;
                }
                return escape;
            },
        }
        return 0;
    }
};

// ---------------------------------------------------------------------------
// Code generation
// ---------------------------------------------------------------------------

const Emitter = struct {
    gpa: Allocator,
    nodes: []const Node,
    named: []const Named = &.{},
    prog: std.ArrayList(Inst) = .empty,

    fn emit(self: *Emitter, id: NodeId) Error!void {
        switch (self.nodes[id]) {
            .empty => {},
            .char => |char| try self.prog.append(self.gpa, .{ .char = char }),
            .any => try self.prog.append(self.gpa, .any),
            .class => |index| try self.prog.append(self.gpa, .{ .class = index }),
            .assert_ => |kind| try self.prog.append(self.gpa, .{ .assert_ = kind }),
            .backref => |index| try self.prog.append(self.gpa, .{ .backref = index }),
            .name_ref => |name| {
                var index: ?u16 = null;
                for (self.named) |entry| {
                    if (std.mem.eql(u8, entry.name, name)) index = entry.index;
                }
                try self.prog.append(self.gpa, .{ .backref = index orelse 0 });
            },
            .concat => |kids| {
                for (kids) |kid| try self.emit(kid);
            },
            .alt => |kids| {
                if (kids.len == 0) return;
                var jumps: std.ArrayList(usize) = .empty;
                defer jumps.deinit(self.gpa);
                for (kids, 0..) |kid, i| {
                    if (i + 1 == kids.len) {
                        try self.emit(kid);
                        continue;
                    }
                    const split = self.prog.items.len;
                    try self.prog.append(self.gpa, .{ .split = .{ 0, 0 } });
                    try self.emit(kid);
                    const jump = self.prog.items.len;
                    try self.prog.append(self.gpa, .{ .jmp = 0 });
                    try jumps.append(self.gpa, jump);
                    self.prog.items[split] = .{ .split = .{
                        @intCast(split + 1),
                        @intCast(self.prog.items.len),
                    } };
                }
                const end: u32 = @intCast(self.prog.items.len);
                for (jumps.items) |jump| self.prog.items[jump] = .{ .jmp = end };
            },
            .group => |group| {
                const index = group.index orelse {
                    try self.emit(group.child);
                    return;
                };
                try self.prog.append(self.gpa, .{ .save = 2 * index });
                try self.emit(group.child);
                try self.prog.append(self.gpa, .{ .save = 2 * index + 1 });
            },
            .look => |look| {
                // The body is a self-contained program ending in `match`; the
                // linear flow jumps over it and the `.look` instruction runs
                // it separately, continuing right after itself.
                const jump = self.prog.items.len;
                try self.prog.append(self.gpa, .{ .jmp = 0 });
                const body_start: u32 = @intCast(self.prog.items.len);
                try self.emit(look.child);
                try self.prog.append(self.gpa, .match);
                const look_index: u32 = @intCast(self.prog.items.len);
                try self.prog.append(self.gpa, .{ .look = .{
                    .negative = look.negative,
                    .start = body_start,
                    .end = look_index + 1,
                } });
                self.prog.items[jump] = .{ .jmp = look_index };
            },
            .repeat => |repeat| {
                var i: u32 = 0;
                while (i < repeat.min) : (i += 1) try self.emit(repeat.child);

                if (repeat.max) |max| {
                    const extra = max - repeat.min;
                    var splits: std.ArrayList(usize) = .empty;
                    defer splits.deinit(self.gpa);
                    var k: u32 = 0;
                    while (k < extra) : (k += 1) {
                        const split = self.prog.items.len;
                        try self.prog.append(self.gpa, .{ .split = .{ 0, 0 } });
                        try splits.append(self.gpa, split);
                        try self.emit(repeat.child);
                    }
                    const end: u32 = @intCast(self.prog.items.len);
                    for (splits.items) |split| {
                        self.prog.items[split] = if (repeat.greedy)
                            .{ .split = .{ @intCast(split + 1), end } }
                        else
                            .{ .split = .{ end, @intCast(split + 1) } };
                    }
                } else {
                    const loop: u32 = @intCast(self.prog.items.len);
                    try self.prog.append(self.gpa, .{ .split = .{ 0, 0 } });
                    try self.emit(repeat.child);
                    try self.prog.append(self.gpa, .{ .jmp = loop });
                    const end: u32 = @intCast(self.prog.items.len);
                    self.prog.items[loop] = if (repeat.greedy)
                        .{ .split = .{ loop + 1, end } }
                    else
                        .{ .split = .{ end, loop + 1 } };
                }
            },
        }
    }
};

/// Text -> code points (both the parser and the matcher work on code points,
/// so `.` and character classes operate on characters, like Python).
pub fn codePoints(gpa: Allocator, pattern: []const u8) Allocator.Error![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(gpa);
    if (!std.unicode.utf8ValidateSlice(pattern)) {
        // Python rejects undecodable bytes; treat them as Latin-1 so the
        // helper is total.
        for (pattern) |byte| try out.append(gpa, byte);
        return out.toOwnedSlice(gpa);
    }
    var view = std.unicode.Utf8View.initUnchecked(pattern);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| try out.append(gpa, cp);
    return out.toOwnedSlice(gpa);
}

/// Converts byte offsets and code point offsets of one subject text.
pub const CodepointMap = struct {
    gpa: Allocator,
    /// Code points of the subject.
    cps: []u21,
    /// `offsets[i]` is the byte offset of code point `i`; `offsets[len]` is
    /// the byte length.
    offsets: []usize,

    pub fn init(gpa: Allocator, text: []const u8) !CodepointMap {
        var cps: std.ArrayList(u21) = .empty;
        errdefer cps.deinit(gpa);
        var offsets: std.ArrayList(usize) = .empty;
        errdefer offsets.deinit(gpa);

        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const safe_len = if (i + len <= text.len) len else 1;
            try offsets.append(gpa, i);
            const cp: u21 = if (safe_len == 1 and text[i] >= 0x80)
                text[i]
            else
                std.unicode.utf8Decode(text[i..][0..safe_len]) catch text[i];
            try cps.append(gpa, cp);
            i += safe_len;
        }
        try offsets.append(gpa, text.len);
        return .{
            .gpa = gpa,
            .cps = try cps.toOwnedSlice(gpa),
            .offsets = try offsets.toOwnedSlice(gpa),
        };
    }

    pub fn deinit(self: *CodepointMap) void {
        self.gpa.free(self.cps);
        self.gpa.free(self.offsets);
        self.* = undefined;
    }

    pub fn byteOffset(self: *const CodepointMap, index: usize) usize {
        if (index >= self.offsets.len) return self.offsets[self.offsets.len - 1];
        return self.offsets[index];
    }
};

const testing = std.testing;

fn expectMatchSpans(pattern: []const u8, text: []const u8, expected: []const [2]usize) !void {
    var regex = try Regex.init(testing.allocator, pattern, true);
    defer regex.deinit();

    var map = try CodepointMap.init(testing.allocator, text);
    defer map.deinit();

    const matches = try regex.findAll(testing.allocator, map.cps);
    defer testing.allocator.free(matches);
    try testing.expectEqual(expected.len, matches.len);
    for (matches, expected) |actual, want| {
        try testing.expectEqual(want[0], actual.start);
        try testing.expectEqual(want[1], actual.end);
    }
}

test "literals, dots and classes" {
    try expectMatchSpans("abc", "xxabcxx", &.{.{ 2, 5 }});
    try expectMatchSpans("a.c", "abc adc a c", &.{ .{ 0, 3 }, .{ 4, 7 }, .{ 8, 11 } });
    try expectMatchSpans("[0-9]+", "a12b345", &.{ .{ 1, 3 }, .{ 4, 7 } });
    try expectMatchSpans("[^0-9]+", "a12b", &.{ .{ 0, 1 }, .{ 3, 4 } });
    try expectMatchSpans("\\d+", "x42", &.{.{ 1, 3 }});
    try expectMatchSpans("\\w+", "  hi_there! ", &.{.{ 2, 10 }});
    try expectMatchSpans("\\s+", "a b", &.{.{ 1, 2 }});
}

test "quantifiers and alternation" {
    try expectMatchSpans("ab*c", "ac abc abbbc", &.{ .{ 0, 2 }, .{ 3, 6 }, .{ 7, 12 } });
    try expectMatchSpans("ab+c", "ac abc", &.{.{ 3, 6 }});
    try expectMatchSpans("colou?r", "color colour", &.{ .{ 0, 5 }, .{ 6, 12 } });
    try expectMatchSpans("a{2,3}", "a aa aaa aaaa", &.{ .{ 2, 4 }, .{ 5, 8 }, .{ 9, 12 } });
    try expectMatchSpans("cat|dog", "cat dog", &.{ .{ 0, 3 }, .{ 4, 7 } });
    try expectMatchSpans("a.*?b", "axxbxxb", &.{.{ 0, 4 }});
}

test "anchors and word boundaries" {
    try expectMatchSpans("^abc$", "abc", &.{.{ 0, 3 }});
    try expectMatchSpans("^b", "ab", &.{});
    try expectMatchSpans("b$", "ab\n", &.{.{ 1, 2 }});
    try expectMatchSpans("\\bcat\\b", "cat category", &.{.{ 0, 3 }});
    try expectMatchSpans("\\Bcat", "concat cat", &.{.{ 3, 6 }});
}

test "groups and backreferences" {
    var regex = try Regex.init(testing.allocator, "(a+)(b+)", true);
    defer regex.deinit();

    var map = try CodepointMap.init(testing.allocator, "aaabb");
    defer map.deinit();

    const saves = try testing.allocator.alloc(isize, 2 * (@as(usize, regex.group_count) + 1));
    defer testing.allocator.free(saves);

    const m = (try regex.search(map.cps, 0, saves)).?;
    try testing.expectEqual(@as(usize, 0), m.start);
    try testing.expectEqual(@as(usize, 5), m.end);
    try testing.expectEqual(@as(?usize, 0), m.groupStart(1));
    try testing.expectEqual(@as(?usize, 3), m.groupEnd(1));
    try testing.expectEqual(@as(?usize, 3), m.groupStart(2));

    try expectMatchSpans("(ab)\\1", "abab ab", &.{.{ 0, 4 }});
    try expectMatchSpans("(?P<x>a)(?P=x)", "aa", &.{.{ 0, 2 }});
}

test "lookahead" {
    try expectMatchSpans("foo(?=bar)", "foobar fooqux", &.{.{ 0, 3 }});
    try expectMatchSpans("foo(?!bar)", "foobar fooqux", &.{.{ 7, 10 }});
}

test "case insensitive matching" {
    var regex = try Regex.init(testing.allocator, "äbc", false);
    defer regex.deinit();
    var map = try CodepointMap.init(testing.allocator, "ÄBC");
    defer map.deinit();
    const saves = try testing.allocator.alloc(isize, 2 * (@as(usize, regex.group_count) + 1));
    defer testing.allocator.free(saves);
    try testing.expect((try regex.search(map.cps, 0, saves)) != null);

    var ascii = try Regex.init(testing.allocator, "aBc", false);
    defer ascii.deinit();
    var ascii_map = try CodepointMap.init(testing.allocator, "xxABCxx");
    defer ascii_map.deinit();
    const ascii_saves = try testing.allocator.alloc(isize, 2);
    defer testing.allocator.free(ascii_saves);
    const m = (try ascii.search(ascii_map.cps, 0, ascii_saves)).?;
    try testing.expectEqual(@as(usize, 2), m.start);
    try testing.expectEqual(@as(usize, 5), m.end);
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
    };
    for (cases) |case| {
        var regex = try Regex.init(testing.allocator, case.pattern, true);
        defer regex.deinit();
        var map = try CodepointMap.init(testing.allocator, case.text);
        defer map.deinit();
        var diag: Diagnostic = .{};
        const result = try regex.sub(testing.allocator, map.cps, case.template, &diag);
        defer testing.allocator.free(result);

        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        for (result) |cp| {
            var buf: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(cp, &buf);
            try aw.writer.writeAll(buf[0..len]);
        }
        try testing.expectEqualStrings(case.expected, aw.written());
    }
}

test "count matches and reject bad patterns" {
    var regex = try Regex.init(testing.allocator, "a", true);
    defer regex.deinit();
    var map = try CodepointMap.init(testing.allocator, "aaa");
    defer map.deinit();
    try testing.expectEqual(@as(usize, 3), try regex.countMatches(testing.allocator, map.cps));

    try testing.expectError(error.BadPattern, Regex.init(testing.allocator, "(a", true));
    try testing.expectError(error.BadPattern, Regex.init(testing.allocator, "a)", true));
    try testing.expectError(error.BadPattern, Regex.init(testing.allocator, "[a", true));
    try testing.expectError(error.BadPattern, Regex.init(testing.allocator, "*", true));
    try testing.expectError(error.BadPattern, Regex.init(testing.allocator, "\\q", true));
}

test "invalid replacement escapes are rejected" {
    var regex = try Regex.init(testing.allocator, "a", true);
    defer regex.deinit();
    var map = try CodepointMap.init(testing.allocator, "a");
    defer map.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.BadPattern,
        regex.sub(testing.allocator, map.cps, "\\q", &diag),
    );
    try testing.expectEqualStrings("bad escape \\q at position 0", diag.text);
}

test "codepoint map converts offsets" {
    var map = try CodepointMap.init(testing.allocator, "aä😀");
    defer map.deinit();
    try testing.expectEqual(@as(usize, 3), map.cps.len);
    try testing.expectEqual(@as(usize, 0), map.byteOffset(0));
    try testing.expectEqual(@as(usize, 1), map.byteOffset(1));
    try testing.expectEqual(@as(usize, 3), map.byteOffset(2));
    try testing.expectEqual(@as(usize, 7), map.byteOffset(3));
}
