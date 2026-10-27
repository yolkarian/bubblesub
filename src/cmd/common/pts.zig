//! Presentation timestamp argument (port of `bubblesub/cmd/common/pts.py`).
//!
//! `Pts` parses the little time expression language of the original editor
//! (`500ms`, `+1.5s`, `2m3s`, `1:23:45.678`, `cf`, `nf`, `2kf`, `s3.s`,
//! `cs.e`, `a.s`, `av.e`, `min`, `max`, `dsd`, `ask`, combined with `+`/`-`)
//! and evaluates it against the current program state.
//!
//! The Python implementation used the `parsimonious` PEG library plus an
//! asynchronous node visitor. This port interprets the very same grammar (see
//! [`GRAMMAR`]) with a small packrat matcher that reproduces parsimonious'
//! matching order, memoisation and *error reporting*, so the
//! `syntax error near N: …` messages match the original character for
//! character (checked against a golden corpus produced with parsimonious
//! 0.10.0, the version the project pins).
//!
//! ```zig
//! var pts: Pts = .{ .api = ctx.api, .expr = ctx.str("pos") orelse "cf" };
//! const value = pts.get(ctx.arena, null, false) catch |err| switch (err) {
//!     error.CommandError => return ctx.fail("{s}", .{pts.message}),
//!     else => return err,
//! };
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass_tags = @import("ass_tags");
const fmt = @import("fmt");
const Api = api.Api;
const Event = fmt.ass.Event;

/// The grammar of the Python module, in `parsimonious` syntax (kept for
/// reference; the table below is the executable form).
pub const GRAMMAR =
    \\line =
    \\    unary_operation /
    \\    binary_operation /
    \\    operand
    \\
    \\right_hand = binary_operation / operand
    \\unary_operation = operator _ right_hand
    \\binary_operation = operand _ operator _ right_hand
    \\
    \\operand =
    \\    time /
    \\    frame /
    \\    keyframe /
    \\    subtitle /
    \\    audio_selection /
    \\    audio_view /
    \\    rel_frame /
    \\    rel_keyframe /
    \\    rel_subtitle /
    \\    min / max /
    \\    dialog /
    \\    default_duration
    \\
    \\time             = milliseconds / seconds / minutes / colon_time
    \\milliseconds     = integer _ 'ms'
    \\seconds          = decimal _ 's'
    \\minutes          = decimal _ 'm' (_ decimal _ 's')?
    \\colon_time       = ~'((?P<h>\\d?\\d):)?(?P<m>\\d?\\d):(?P<s>\\d\\d)(\\.(?P<ms>\\d+))?'
    \\frame            = integer _ 'f'
    \\keyframe         = integer _ 'kf'
    \\subtitle         = 's' integer (start / end)
    \\audio_selection  = 'a' (start / end)
    \\audio_view       = 'av' (start / end)
    \\rel_frame        = rel 'f'
    \\rel_keyframe     = rel 'kf'
    \\rel_subtitle     = rel 's' (start / end)
    \\default_duration = 'dsd' / 'default_duration'
    \\min              = 'min'
    \\max              = 'max'
    \\dialog           = 'ask'
    \\
    \\_                = ~'\\s*'
    \\decimal           = ~'\\d+(\\.\\d+)?'
    \\integer           = ~'\\d+'
    \\operator         = '+' / '-'
    \\rel              = 'c' / 'p' / 'n' / 'l' / 'f'
    \\start            = '.start' / '.s'
    \\end              = '.end' / '.e'
;

/// Errors of the evaluator: `CommandError` carries the Python message in
/// [`Pts.message`], `CommandCanceled` is a dismissed `ask` dialog.
pub const Error = error{ CommandError, CommandCanceled, ResourceUnavailable, OutOfMemory };

/// What a sub-expression measures; `unpack` turns the first two into PTS.
pub const TimeUnit = enum { ms, frame, keyframe };

pub const Time = struct {
    value: i64 = 0,
    unit: TimeUnit = .ms,
};

/// Expression tokens (`_Token` in Python).
pub const Token = enum { previous, next, current, first, last, start, end };

pub const Pts = struct {
    api: *Api,
    /// The raw argument text (`self.expr`).
    expr: []const u8,
    /// Message of the last failure (allocated from the `gpa` of `get`).
    message: []const u8 = "",

    /// `Pts(api, value)` for a command argument.
    pub fn init(api_: *Api, expr: []const u8) Pts {
        return .{ .api = api_, .expr = expr };
    }

    /// `type=lambda value: Pts(api, value)` for an optional argument: `null`
    /// when the option was not given at all.
    pub fn fromContext(ctx: *const api.Context, dest: []const u8) ?Pts {
        const text = ctx.str(dest) orelse return null;
        return .{ .api = ctx.api, .expr = text };
    }

    /// `get(origin=…, align_to_near_frame=…)`: evaluates the expression,
    /// optionally using `origin` as the base of unary `+`/`-` expressions and
    /// aligning the result to the closest video frame.
    pub fn get(
        self: *Pts,
        gpa: Allocator,
        origin: ?i64,
        align_to_near_frame: bool,
    ) Error!i64 {
        var value = try self.eval(gpa, origin);
        if (align_to_near_frame and self.api.video.hasCurrentStream()) {
            const stream = self.api.video.currentStream() catch return error.ResourceUnavailable;
            value = stream.alignPtsToNearFrame(value) catch return error.ResourceUnavailable;
        }
        return value;
    }

    /// `_get(origin)`: parse and evaluate the stripped expression.
    fn eval(self: *Pts, gpa: Allocator, origin: ?i64) Error!i64 {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var visitor: Visitor = .{ .api = self.api, .arena = gpa, .scratch = arena, .origin = origin };
        return visitor.evaluate(self.expr) catch |err| switch (err) {
            error.CommandError => {
                self.message = visitor.message;
                return error.CommandError;
            },
            else => |other| return other,
        };
    }
};

// ---------------------------------------------------------------------------
// Grammar
// ---------------------------------------------------------------------------

const Kind = enum { one_of, sequence, literal, regex, quantifier };
const RegexKind = enum { whitespace, integer, decimal, colon_time };

const ExprDef = struct {
    kind: Kind,
    /// Rule name; empty for subexpressions (`''` in parsimonious).
    name: []const u8 = "",
    members: []const ExprId = &.{},
    literal: []const u8 = "",
    /// `str()` of the expression as it appears in a parse error message:
    /// `<Literal 'ms'>` for the unnamed literals, empty for the rest.
    repr: []const u8 = "",
    regex: RegexKind = .whitespace,
    min: usize = 0,
    max: usize = std.math.maxInt(usize),
};

/// Every expression of the grammar. The order mirrors the layout of the
/// grammar table below (and, for readability, the order of `GRAMMAR`).
const ExprId = enum(u8) {
    line = 0,
    unary_operation,
    operator,
    lit_plus,
    lit_minus,
    ws,
    right_hand,
    binary_operation,
    operand,
    time,
    milliseconds,
    integer,
    lit_ms,
    seconds,
    decimal,
    lit_s,
    minutes,
    lit_m,
    optional_seconds,
    opt_seconds_seq,
    lit_s2,
    colon_time,
    frame,
    lit_f,
    keyframe,
    lit_kf,
    subtitle,
    lit_s3,
    start_end,
    start_rule,
    lit_dot_start,
    lit_dot_s,
    end_rule,
    lit_dot_end,
    lit_dot_e,
    audio_selection,
    lit_a,
    start_end2,
    audio_view,
    lit_av,
    start_end3,
    rel_frame,
    rel,
    lit_c,
    lit_p,
    lit_n,
    lit_l,
    lit_f3,
    lit_f2,
    rel_keyframe,
    lit_kf2,
    rel_subtitle,
    lit_s4,
    start_end4,
    min_rule,
    max_rule,
    dialog,
    default_duration,
    lit_dsd,
    lit_default_duration,
};

const grammar = [_]ExprDef{
    .{ .kind = .one_of, .name = "line", .members = &.{ .unary_operation, .binary_operation, .operand } },
    .{ .kind = .sequence, .name = "unary_operation", .members = &.{ .operator, .ws, .right_hand } },
    .{ .kind = .one_of, .name = "operator", .members = &.{ .lit_plus, .lit_minus } },
    .{ .kind = .literal, .literal = "+", .repr = "<Literal '+'>" },
    .{ .kind = .literal, .literal = "-", .repr = "<Literal '-'>" },
    .{ .kind = .regex, .name = "_", .regex = .whitespace },
    .{ .kind = .one_of, .name = "right_hand", .members = &.{ .binary_operation, .operand } },
    .{ .kind = .sequence, .name = "binary_operation", .members = &.{ .operand, .ws, .operator, .ws, .right_hand } },
    .{ .kind = .one_of, .name = "operand", .members = &.{
        .time,             .frame,      .keyframe,  .subtitle,
        .audio_selection,  .audio_view, .rel_frame, .rel_keyframe,
        .rel_subtitle,     .min_rule,   .max_rule,  .dialog,
        .default_duration,
    } },
    .{ .kind = .one_of, .name = "time", .members = &.{ .milliseconds, .seconds, .minutes, .colon_time } },
    .{ .kind = .sequence, .name = "milliseconds", .members = &.{ .integer, .ws, .lit_ms } },
    .{ .kind = .regex, .name = "integer", .regex = .integer },
    .{ .kind = .literal, .literal = "ms", .repr = "<Literal 'ms'>" },
    .{ .kind = .sequence, .name = "seconds", .members = &.{ .decimal, .ws, .lit_s } },
    .{ .kind = .regex, .name = "decimal", .regex = .decimal },
    .{ .kind = .literal, .literal = "s", .repr = "<Literal 's'>" },
    .{ .kind = .sequence, .name = "minutes", .members = &.{ .decimal, .ws, .lit_m, .optional_seconds } },
    .{ .kind = .literal, .literal = "m", .repr = "<Literal 'm'>" },
    .{ .kind = .quantifier, .members = &.{.opt_seconds_seq}, .min = 0, .max = 1 },
    .{ .kind = .sequence, .members = &.{ .ws, .decimal, .ws, .lit_s2 } },
    .{ .kind = .literal, .literal = "s", .repr = "<Literal 's'>" },
    .{ .kind = .regex, .name = "colon_time", .regex = .colon_time },
    .{ .kind = .sequence, .name = "frame", .members = &.{ .integer, .ws, .lit_f } },
    .{ .kind = .literal, .literal = "f", .repr = "<Literal 'f'>" },
    .{ .kind = .sequence, .name = "keyframe", .members = &.{ .integer, .ws, .lit_kf } },
    .{ .kind = .literal, .literal = "kf", .repr = "<Literal 'kf'>" },
    .{ .kind = .sequence, .name = "subtitle", .members = &.{ .lit_s3, .integer, .start_end } },
    .{ .kind = .literal, .literal = "s", .repr = "<Literal 's'>" },
    .{ .kind = .one_of, .members = &.{ .start_rule, .end_rule } },
    .{ .kind = .one_of, .name = "start", .members = &.{ .lit_dot_start, .lit_dot_s } },
    .{ .kind = .literal, .literal = ".start", .repr = "<Literal '.start'>" },
    .{ .kind = .literal, .literal = ".s", .repr = "<Literal '.s'>" },
    .{ .kind = .one_of, .name = "end", .members = &.{ .lit_dot_end, .lit_dot_e } },
    .{ .kind = .literal, .literal = ".end", .repr = "<Literal '.end'>" },
    .{ .kind = .literal, .literal = ".e", .repr = "<Literal '.e'>" },
    .{ .kind = .sequence, .name = "audio_selection", .members = &.{ .lit_a, .start_end2 } },
    .{ .kind = .literal, .literal = "a", .repr = "<Literal 'a'>" },
    .{ .kind = .one_of, .members = &.{ .start_rule, .end_rule } },
    .{ .kind = .sequence, .name = "audio_view", .members = &.{ .lit_av, .start_end3 } },
    .{ .kind = .literal, .literal = "av", .repr = "<Literal 'av'>" },
    .{ .kind = .one_of, .members = &.{ .start_rule, .end_rule } },
    .{ .kind = .sequence, .name = "rel_frame", .members = &.{ .rel, .lit_f2 } },
    .{ .kind = .one_of, .name = "rel", .members = &.{ .lit_c, .lit_p, .lit_n, .lit_l, .lit_f3 } },
    .{ .kind = .literal, .literal = "c", .repr = "<Literal 'c'>" },
    .{ .kind = .literal, .literal = "p", .repr = "<Literal 'p'>" },
    .{ .kind = .literal, .literal = "n", .repr = "<Literal 'n'>" },
    .{ .kind = .literal, .literal = "l", .repr = "<Literal 'l'>" },
    .{ .kind = .literal, .literal = "f", .repr = "<Literal 'f'>" },
    .{ .kind = .literal, .literal = "f", .repr = "<Literal 'f'>" },
    .{ .kind = .sequence, .name = "rel_keyframe", .members = &.{ .rel, .lit_kf2 } },
    .{ .kind = .literal, .literal = "kf", .repr = "<Literal 'kf'>" },
    .{ .kind = .sequence, .name = "rel_subtitle", .members = &.{ .rel, .lit_s4, .start_end4 } },
    .{ .kind = .literal, .literal = "s", .repr = "<Literal 's'>" },
    .{ .kind = .one_of, .members = &.{ .start_rule, .end_rule } },
    .{ .kind = .literal, .name = "min", .literal = "min" },
    .{ .kind = .literal, .name = "max", .literal = "max" },
    .{ .kind = .literal, .name = "dialog", .literal = "ask" },
    .{ .kind = .one_of, .name = "default_duration", .members = &.{ .lit_dsd, .lit_default_duration } },
    .{ .kind = .literal, .literal = "dsd", .repr = "<Literal 'dsd'>" },
    .{ .kind = .literal, .literal = "default_duration", .repr = "<Literal 'default_duration'>" },
};

fn def(id: ExprId) *const ExprDef {
    return &grammar[@backingInt(id)];
}

// ---------------------------------------------------------------------------
// Parsing: a packrat interpreter with parsimonious' error reporting
// ---------------------------------------------------------------------------

/// The expression decoded into code points; parsimonious positions are
/// character indexes and its error messages slice by character.
const Text = struct {
    bytes: []const u8,
    cps: []const u21,
    /// Byte offset of every code point, plus one extra entry for `len`.
    offsets: []const usize,

    fn init(arena: Allocator, bytes: []const u8) Allocator.Error!Text {
        var cps: std.ArrayList(u21) = .empty;
        var offsets: std.ArrayList(usize) = .empty;
        var view = std.unicode.Utf8View.init(bytes) catch {
            // Invalid UTF-8 can only come from a non-UTF-8 argument; treat
            // every byte as its own character.
            for (bytes, 0..) |byte, i| {
                try cps.append(arena, byte);
                try offsets.append(arena, i);
            }
            try offsets.append(arena, bytes.len);
            return .{ .bytes = bytes, .cps = cps.items, .offsets = offsets.items };
        };
        var it = view.iterator();
        var offset: usize = 0;
        while (it.nextCodepointSlice()) |encoded| {
            const cp = std.unicode.utf8Decode(encoded) catch 0;
            try cps.append(arena, cp);
            try offsets.append(arena, offset);
            offset += encoded.len;
        }
        try offsets.append(arena, bytes.len);
        return .{ .bytes = bytes, .cps = cps.items, .offsets = offsets.items };
    }

    fn len(self: Text) usize {
        return self.cps.len;
    }

    /// `text[start:end]` of the Python string.
    fn slice(self: Text, start: usize, end: usize) []const u8 {
        const a = self.offsets[@min(start, self.cps.len)];
        const b = self.offsets[@min(end, self.cps.len)];
        return self.bytes[a..b];
    }
};

/// Capture groups of `colon_time` (h, m, s, ms); `null` when the group did
/// not participate in the match.
const Captures = [4]?[]const u8;

/// One parse tree node; children live in the parse arena.
const Node = struct {
    expr: ExprId,
    /// Matched text (`full_text[start:end]` in parsimonious).
    text: []const u8,
    start: usize,
    end: usize,
    children: []const *const Node = &.{},
    captures: ?Captures = null,
};

const CacheKey = struct {
    expr: ExprId,
    pos: usize,
};

const ParseFailure = struct {
    /// Character position of the failure (`-1` before the first one).
    pos: isize = -1,
    expr: ?ExprId = null,
};

const ParseResult = union(enum) {
    tree: *const Node,
    failure: ParseFailure,
    /// The rule matched but did not consume the whole text.
    incomplete: struct { pos: usize },
};

const Parser = struct {
    text: Text,
    arena: Allocator,
    cache: std.AutoHashMapUnmanaged(CacheKey, ?*const Node) = .empty,
    failure: ParseFailure = .{},

    /// `grammar.parse(text)`.
    fn parse(arena: Allocator, bytes: []const u8) Allocator.Error!ParseResult {
        var self: Parser = .{ .text = try Text.init(arena, bytes), .arena = arena };
        const node = try self.matchCore(.line, 0);
        if (node) |found| {
            if (found.end < self.text.len()) return .{ .incomplete = .{ .pos = found.end } };
            return .{ .tree = found };
        }
        return .{ .failure = self.failure };
    }

    /// `Expression.match_core`: match, memoise, then record progress for the
    /// error message.
    fn matchCore(self: *Parser, expr: ExprId, pos: usize) Allocator.Error!?*const Node {
        const key: CacheKey = .{ .expr = expr, .pos = pos };
        var node: ?*const Node = undefined;
        if (self.cache.get(key)) |cached| {
            node = cached;
        } else {
            node = try self.uncachedMatch(expr, pos);
            try self.cache.put(self.arena, key, node);
        }

        // `Expression.match_core`'s error bookkeeping: a named expression
        // always claims the furthest failure, an unnamed one only when
        // nothing was recorded yet (parsimonious compares the recorded
        // expression's `name` against `None`, which is true only for the
        // initial empty error).
        if (node == null and @as(isize, @intCast(pos)) >= self.failure.pos) {
            if (def(expr).name.len > 0 or self.failure.expr == null) {
                self.failure.expr = expr;
                self.failure.pos = @intCast(pos);
            }
        }
        return node;
    }

    fn uncachedMatch(self: *Parser, expr: ExprId, pos: usize) Allocator.Error!?*const Node {
        const definition = def(expr);
        switch (definition.kind) {
            .literal => return self.matchLiteral(expr, pos),
            .regex => return self.matchRegex(expr, pos),
            .sequence => {
                var new_pos = pos;
                var children: std.ArrayList(*const Node) = .empty;
                for (definition.members) |member| {
                    const child = try self.matchCore(member, new_pos) orelse return null;
                    try children.append(self.arena, child);
                    new_pos += child.end - child.start;
                }
                return try self.makeNode(expr, pos, new_pos, children.items, null);
            },
            .one_of => {
                for (definition.members) |member| {
                    if (try self.matchCore(member, pos)) |child| {
                        const children = try self.arena.alloc(*const Node, 1);
                        children[0] = child;
                        return try self.makeNode(expr, pos, child.end, children, null);
                    }
                }
                return null;
            },
            .quantifier => {
                var new_pos = pos;
                var children: std.ArrayList(*const Node) = .empty;
                const size = self.text.len();
                while (new_pos < size and children.items.len < definition.max) {
                    const child = try self.matchCore(definition.members[0], new_pos) orelse break;
                    try children.append(self.arena, child);
                    const length = child.end - child.start;
                    if (children.items.len >= definition.min and length == 0) break;
                    new_pos += length;
                }
                if (children.items.len >= definition.min) {
                    return try self.makeNode(expr, pos, new_pos, children.items, null);
                }
                return null;
            },
        }
    }

    fn matchLiteral(self: *Parser, expr: ExprId, pos: usize) Allocator.Error!?*const Node {
        const literal = def(expr).literal;
        if (pos + literal.len > self.text.len()) return null;
        for (literal, 0..) |byte, i| {
            if (self.text.cps[pos + i] != byte) return null;
        }
        return try self.makeNode(expr, pos, pos + literal.len, &.{}, null);
    }

    fn makeNode(
        self: *Parser,
        expr: ExprId,
        start: usize,
        end: usize,
        children: []const *const Node,
        captures: ?Captures,
    ) Allocator.Error!*const Node {
        const node = try self.arena.create(Node);
        node.* = .{
            .expr = expr,
            .text = self.text.slice(start, end),
            .start = start,
            .end = end,
            .children = children,
            .captures = captures,
        };
        return node;
    }

    fn matchRegex(self: *Parser, expr: ExprId, pos: usize) Allocator.Error!?*const Node {
        switch (def(expr).regex) {
            .whitespace => {
                var i = pos;
                while (i < self.text.len() and isSpace(self.text.cps[i])) : (i += 1) {}
                return try self.makeNode(expr, pos, i, &.{}, null);
            },
            .integer => {
                const end = digitsEnd(self.text.cps, pos);
                if (end == pos) return null;
                return try self.makeNode(expr, pos, end, &.{}, null);
            },
            .decimal => {
                const int_end = digitsEnd(self.text.cps, pos);
                if (int_end == pos) return null;
                var end = int_end;
                if (end < self.text.len() and self.text.cps[end] == '.') {
                    const frac_end = digitsEnd(self.text.cps, end + 1);
                    if (frac_end > end + 1) end = frac_end;
                }
                return try self.makeNode(expr, pos, end, &.{}, null);
            },
            .colon_time => {
                const groups = matchColonTime(self.text.cps, pos) orelse return null;
                // Order of `Captures`: hours, minutes, seconds, milliseconds.
                var captures: Captures = .{
                    null,
                    self.text.slice(groups.minutes[0], groups.minutes[1]),
                    self.text.slice(groups.seconds[0], groups.seconds[1]),
                    null,
                };
                if (groups.hours) |span| captures[0] = self.text.slice(span[0], span[1]);
                if (groups.ms) |span| captures[3] = self.text.slice(span[0], span[1]);
                return try self.makeNode(expr, pos, groups.end, &.{}, captures);
            },
        }
    }
};

/// Python's `str.isspace()`, which is also what the `regex` module's `\s`
/// matches.
fn isSpace(cp: u21) bool {
    return ass_tags.unicode_tables.contains(&ass_tags.unicode_tables.whitespace, cp);
}

/// End position of a `\d+` run (Unicode decimal digits).
fn digitsEnd(cps: []const u21, start: usize) usize {
    var i = start;
    while (i < cps.len and digitValue(cps[i]) != null) : (i += 1) {}
    return i;
}

fn digitValue(cp: u21) ?u8 {
    const table = &ass_tags.unicode_tables.decimal_digits;
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const entry = table[mid];
        if (cp < entry.first) {
            hi = mid;
        } else if (cp > entry.last) {
            lo = mid + 1;
        } else {
            return @intCast(@as(u32, entry.value) + (cp - entry.first));
        }
    }
    return null;
}

/// Number of decimal digits at `pos`, at most `max_count`.
fn digitsCount(cps: []const u21, pos: usize, max_count: usize) usize {
    var count: usize = 0;
    while (count < max_count and pos + count < cps.len and digitValue(cps[pos + count]) != null) {
        count += 1;
    }
    return count;
}

/// Capture spans of a `colon_time` match plus the position after it.
const ColonTimeMatch = struct {
    hours: ?[2]usize,
    minutes: [2]usize,
    seconds: [2]usize,
    ms: ?[2]usize,
    end: usize,
};

/// `((?P<h>\d?\d):)?(?P<m>\d?\d):(?P<s>\d\d)(\.(?P<ms>\d+))?` matched at `pos`
/// with backtracking (the hour group is greedy and may be dropped).
fn matchColonTime(cps: []const u21, pos: usize) ?ColonTimeMatch {
    var hour_digits = digitsCount(cps, pos, 2);
    while (hour_digits > 0) : (hour_digits -= 1) {
        const hour_end = pos + hour_digits;
        if (hour_end < cps.len and cps[hour_end] == ':') {
            const hours: [2]usize = .{ pos, hour_end };
            if (matchColonTimeRest(cps, hour_end + 1, hours)) |result| return result;
        }
    }
    return matchColonTimeRest(cps, pos, null);
}

/// The `minutes:seconds(.fraction)` part of `colon_time`.
fn matchColonTimeRest(cps: []const u21, start: usize, hours: ?[2]usize) ?ColonTimeMatch {
    var minute_digits = digitsCount(cps, start, 2);
    while (minute_digits > 0) : (minute_digits -= 1) {
        const minute_end = start + minute_digits;
        if (minute_end >= cps.len or cps[minute_end] != ':') continue;
        const minutes: [2]usize = .{ start, minute_end };
        var i = minute_end + 1;
        if (digitsCount(cps, i, 2) < 2) continue;
        const seconds: [2]usize = .{ i, i + 2 };
        i += 2;

        var ms: ?[2]usize = null;
        if (i < cps.len and cps[i] == '.') {
            const fraction_end = digitsEnd(cps, i + 1);
            if (fraction_end > i + 1) {
                ms = [2]usize{ i + 1, fraction_end };
                i = fraction_end;
            }
        }
        return .{ .hours = hours, .minutes = minutes, .seconds = seconds, .ms = ms, .end = i };
    }
    return null;
}

// ---------------------------------------------------------------------------
// Evaluation (the node visitor)
// ---------------------------------------------------------------------------

/// One visited node value; the `list` variant mirrors the Python lists the
/// visitor returns for uninteresting nodes (`_flatten` erases them).
const Value = union(enum) {
    nothing,
    text: []const u8,
    integer: i64,
    float: f64,
    time: Time,
    token: Token,
    list: []const Value,
};

fn asText(value: Value) ?[]const u8 {
    return switch (value) {
        .text => |text| text,
        else => null,
    };
}

const Visitor = struct {
    api: *Api,
    /// Allocator of the caller-visible message (the command arena).
    arena: Allocator,
    /// Short-lived allocations (node values, flattening buffers).
    scratch: Allocator,
    origin: ?i64,
    message: []const u8 = "",

    fn fail(self: *Visitor, comptime fmt_text: []const u8, args: anytype) Error {
        self.message = std.fmt.allocPrint(self.arena, fmt_text, args) catch "";
        return error.CommandError;
    }

    /// `node_visitor.parse(self.expr.strip())`.
    fn evaluate(self: *Visitor, expr: []const u8) Error!i64 {
        const stripped = strip(expr);
        var arena_state = std.heap.ArenaAllocator.init(self.scratch);
        defer arena_state.deinit();
        const parse_arena = arena_state.allocator();

        const result = try Parser.parse(parse_arena, stripped);
        switch (result) {
            .tree => |node| {
                // `visit_line` already resolved the time into a PTS
                // (`_flatten(visited)[0].unpack(self._api)`).
                const value = try self.visit(node);
                return switch (value) {
                    .integer => |pts| pts,
                    else => self.fail("unknown expression result", .{}),
                };
            },
            .failure => |failure| {
                const position: usize = if (failure.pos < 0) 0 else @intCast(failure.pos);
                // `ParseError.__str__`: a named rule is rendered quoted, an
                // unnamed one as its own description (`<Literal 'ms'>`).
                var rule: RuleName = .{};
                if (failure.expr) |rule_expr| {
                    const definition = def(rule_expr);
                    if (definition.name.len > 0) {
                        rule.named = definition.name;
                    } else {
                        rule.raw = definition.repr;
                    }
                }
                return self.fail("syntax error near {d}: {s}", .{
                    failure.pos,
                    try self.describe(parse_arena, stripped, position, rule, false),
                });
            },
            .incomplete => |incomplete| return self.fail("syntax error near {d}: {s}", .{
                incomplete.pos,
                try self.describe(parse_arena, stripped, incomplete.pos, .{ .named = "line" }, true),
            }),
        }
    }

    /// How the failing rule appears in the message: `named` renders quoted
    /// (`'line'`), `raw` verbatim (`<Literal 'ms'>`).
    const RuleName = struct {
        named: ?[]const u8 = null,
        raw: []const u8 = "",
    };

    /// `str(ParseError)` / `str(IncompleteParseError)`, character exact.
    fn describe(
        self: *Visitor,
        gpa: Allocator,
        stripped: []const u8,
        position: usize,
        rule: RuleName,
        incomplete: bool,
    ) Error![]const u8 {
        _ = self;
        const text = try Text.init(gpa, stripped);
        const window = text.slice(position, position + 20);
        const line = std.mem.count(u8, text.slice(0, position), "\n") + 1;
        const column = columnOf(text.cps, position);
        const rule_text = if (rule.named) |name| try std.fmt.allocPrint(gpa, "'{s}'", .{name}) else rule.raw;
        if (incomplete) {
            return std.fmt.allocPrint(
                gpa,
                "Rule {s} matched in its entirety, but it didn't consume all the text. " ++
                    "The non-matching portion of the text begins with '{s}' (line {d}, column {d}).",
                .{ rule_text, window, line, column },
            );
        }
        return std.fmt.allocPrint(
            gpa,
            "Rule {s} didn't match at '{s}' (line {d}, column {d}).",
            .{ rule_text, window, line, column },
        );
    }

    fn visit(self: *Visitor, node: *const Node) Error!Value {
        var visited: std.ArrayList(Value) = .empty;
        for (node.children) |child| {
            try visited.append(self.scratch, try self.visit(child));
        }
        return self.dispatch(node, visited.items);
    }

    /// `NodeVisitor.visit`: children first, then `visit_<rule>` or
    /// `generic_visit`.
    fn dispatch(self: *Visitor, node: *const Node, visited: []const Value) Error!Value {
        return switch (node.expr) {
            .unary_operation => self.visitUnaryOperation(visited),
            .binary_operation => self.visitBinaryOperation(visited),
            .line => self.visitLine(visited),
            .integer => .{ .integer = parsePyInt(node.text) orelse 0 },
            .decimal => .{ .float = parsePyFloat(node.text) orelse 0 },
            .rel => .{ .token = tokenFromText(node.text) orelse .current },
            .start_rule => .{ .token = .start },
            .end_rule => .{ .token = .end },
            .milliseconds => self.visitMilliseconds(visited),
            .seconds => self.visitSeconds(visited),
            .minutes => self.visitMinutes(visited),
            .colon_time => self.visitColonTime(node),
            .subtitle => self.visitSubtitle(visited),
            .frame => self.visitFrame(visited, .frame),
            .keyframe => self.visitFrame(visited, .keyframe),
            .rel_subtitle => self.visitRelSubtitle(visited),
            .rel_frame => self.visitRelFrame(visited),
            .rel_keyframe => self.visitRelKeyframe(visited),
            .audio_selection => self.visitAudioSelection(visited),
            .audio_view => self.visitAudioView(visited),
            .default_duration => .{ .time = .{ .value = self.api.cfg.opt.getInt("subs.default_duration") } },
            .min_rule => .{ .time = .{ .value = 0 } },
            .max_rule => .{ .time = .{ .value = self.api.playback.maxPts() } },
            .dialog => self.visitDialog(),
            else => self.genericVisit(node, visited),
        };
    }

    /// `generic_visit`: the leaf text for unnamed nodes without children,
    /// otherwise the flattened children.
    fn genericVisit(self: *Visitor, node: *const Node, visited: []const Value) Error!Value {
        if (def(node.expr).name.len == 0 and node.children.len == 0) {
            return .{ .text = node.text };
        }
        return .{ .list = try self.flatten(visited) };
    }

    fn flatten(self: *Visitor, items: []const Value) Error![]const Value {
        var out: std.ArrayList(Value) = .empty;
        for (items) |item| {
            switch (item) {
                .nothing => {},
                .list => |sublist| try out.appendSlice(self.scratch, try self.flatten(sublist)),
                else => try out.append(self.scratch, item),
            }
        }
        return out.items;
    }

    fn flattenChecked(self: *Visitor, visited: []const Value, count: usize) Error![]const Value {
        const flat = try self.flatten(visited);
        if (flat.len != count) return self.fail("unexpected expression shape", .{});
        return flat;
    }

    fn visitUnaryOperation(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const operator = asText(flat[0]) orelse return self.fail("unexpected expression shape", .{});
        var time = switch (flat[1]) {
            .time => |time| time,
            else => return self.fail("unexpected expression shape", .{}),
        };
        if (self.origin) |origin| {
            const base: Time = .{ .value = origin };
            return self.timeMod(base, time, if (std.mem.eql(u8, operator, "+")) .add else .sub);
        }
        if (std.mem.eql(u8, operator, "-")) time.value = -time.value;
        return .{ .time = time };
    }

    fn visitBinaryOperation(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 3);
        const time1 = switch (flat[0]) {
            .time => |time| time,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const operator = asText(flat[1]) orelse return self.fail("unexpected expression shape", .{});
        const time2 = switch (flat[2]) {
            .time => |time| time,
            else => return self.fail("unexpected expression shape", .{}),
        };
        return self.timeMod(time1, time2, if (std.mem.eql(u8, operator, "+")) .add else .sub);
    }

    fn visitLine(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 1);
        return switch (flat[0]) {
            .time => |time| .{ .integer = try self.unpack(time) },
            else => self.fail("unexpected expression shape", .{}),
        };
    }

    fn visitMilliseconds(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const value = switch (flat[0]) {
            .integer => |value| value,
            else => return self.fail("unexpected expression shape", .{}),
        };
        return .{ .time = .{ .value = value } };
    }

    fn visitSeconds(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const seconds = switch (flat[0]) {
            .float => |value| value,
            else => return self.fail("unexpected expression shape", .{}),
        };
        return .{ .time = .{ .value = truncToInt(seconds * 1000.0) } };
    }

    fn visitMinutes(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flatten(visited);
        if (flat.len < 2) return self.fail("unexpected expression shape", .{});
        const minutes = switch (flat[0]) {
            .float => |value| value,
            else => return self.fail("unexpected expression shape", .{}),
        };
        // `visited[2] if len(visited) >= 3 and visited[2] else 0`: an absent
        // optional seconds group yields the empty string.
        var seconds: f64 = 0;
        if (flat.len >= 3) {
            seconds = switch (flat[2]) {
                .float => |value| value,
                .integer => |value| @floatFromInt(value),
                .text => |text| if (text.len == 0) 0 else parsePyFloat(text) orelse 0,
                else => 0,
            };
        }
        seconds += minutes * 60.0;
        return .{ .time = .{ .value = truncToInt(seconds * 1000.0) } };
    }

    fn visitColonTime(self: *Visitor, node: *const Node) Error!Value {
        const captures = node.captures orelse return self.fail("unexpected expression shape", .{});
        var value: f64 = if (captures[3]) |ms| parseFraction(ms) orelse 0 else 0;
        if (captures[2]) |s| value += @floatFromInt(parsePyInt(s) orelse 0);
        if (captures[1]) |m| value += @as(f64, @floatFromInt(parsePyInt(m) orelse 0)) * 60.0;
        if (captures[0]) |h| value += @as(f64, @floatFromInt(parsePyInt(h) orelse 0)) * 3600.0;
        return .{ .time = .{ .value = truncToInt(value * 1000.0) } };
    }

    fn visitSubtitle(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 3);
        const num = switch (flat[1]) {
            .integer => |value| value,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const boundary = switch (flat[2]) {
            .token => |token| token,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const events = self.api.subs.events();
        const count: i64 = @intCast(events.len());
        if (count == 0) return .{ .time = .{} };
        const idx = @max(1, @min(num, count)) - 1;
        const event = events.get(@intCast(idx));
        return .{ .time = .{ .value = boundaryOf(event, boundary) } };
    }

    fn visitFrame(self: *Visitor, visited: []const Value, unit: TimeUnit) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const num = switch (flat[0]) {
            .integer => |value| value,
            else => return self.fail("unexpected expression shape", .{}),
        };
        return .{ .time = .{ .value = num, .unit = unit } };
    }

    fn visitRelSubtitle(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 3);
        const direction = switch (flat[0]) {
            .token => |token| token,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const boundary = switch (flat[2]) {
            .token => |token| token,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const events = self.api.subs.events();
        const event: ?*Event = switch (direction) {
            .first => if (events.len() > 0) events.get(0) else null,
            .last => if (events.len() > 0) events.get(events.len() - 1) else null,
            else => blk: {
                const selection = self.api.subs.selectedIndexes();
                if (selection.len == 0) break :blk null;
                const selected = events.get(selection[0]);
                break :blk switch (direction) {
                    .previous => selected.prev(),
                    .current => selected,
                    .next => selected.next(),
                    else => null,
                };
            },
        } orelse return .{ .time = .{} };
        return .{ .time = .{ .value = boundaryOf(event.?, boundary) } };
    }

    fn visitRelFrame(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const direction = switch (flat[0]) {
            .token => |token| token,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const origin = self.api.playback.currentPts();
        switch (direction) {
            .first => return .{ .time = .{ .value = 1, .unit = .frame } },
            .last => {
                const stream = self.currentStream("timecode information is not available") catch |err| return err;
                const timecodes = stream.timecodes() catch
                    return self.fail("timecode information is not available", .{});
                return .{ .time = .{ .value = @intCast(timecodes.len), .unit = .frame } };
            },
            .current => return .{ .time = .{ .value = origin } },
            else => return .{ .time = .{ .value = try self.applyFrame(origin, deltaFromDirection(direction)) } },
        }
    }

    fn visitRelKeyframe(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const direction = switch (flat[0]) {
            .token => |token| token,
            else => return self.fail("unexpected expression shape", .{}),
        };
        const origin = self.api.playback.currentPts();
        switch (direction) {
            .first => return .{ .time = .{ .value = 1, .unit = .keyframe } },
            .last => {
                const stream = self.currentStream("timecode information is not available") catch |err| return err;
                const keyframes = stream.keyframes() catch
                    return self.fail("timecode information is not available", .{});
                return .{ .time = .{ .value = @intCast(keyframes.len), .unit = .keyframe } };
            },
            else => return .{ .time = .{ .value = try self.applyKeyframe(origin, deltaFromDirection(direction)) } },
        }
    }

    fn visitAudioSelection(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const boundary = switch (flat[1]) {
            .token => |token| token,
            else => return self.fail("unknown boundary", .{}),
        };
        return switch (boundary) {
            .start => .{ .time = .{ .value = self.api.audio_view.selection_start } },
            .end => .{ .time = .{ .value = self.api.audio_view.selection_end } },
            else => self.fail("unknown boundary", .{}),
        };
    }

    fn visitAudioView(self: *Visitor, visited: []const Value) Error!Value {
        const flat = try self.flattenChecked(visited, 2);
        const boundary = switch (flat[1]) {
            .token => |token| token,
            else => return self.fail("unknown boundary", .{}),
        };
        return switch (boundary) {
            .start => .{ .time = .{ .value = self.api.audio_view.view_start } },
            .end => .{ .time = .{ .value = self.api.audio_view.view_end } },
            else => self.fail("unknown boundary", .{}),
        };
    }

    fn visitDialog(self: *Visitor) Error!Value {
        const answer = self.api.gui.askTime(.{
            .value = self.api.playback.currentPts(),
            .relative_checked = false,
            .show_radio = self.origin != null,
        }) orelse return error.CommandCanceled;
        if (answer.is_relative) {
            const origin = self.origin orelse return self.fail("unknown time unit: relative time", .{});
            return .{ .time = .{ .value = origin + answer.value } };
        }
        return .{ .time = .{ .value = answer.value } };
    }

    // -- time arithmetic ----------------------------------------------------

    const Operation = enum { add, sub };

    /// `_Time.mod`: keep the unit when both sides agree, resolve frames to PTS
    /// otherwise.
    fn timeMod(self: *Visitor, time1: Time, time2: Time, operation: Operation) Error!Value {
        if (time1.unit == time2.unit) {
            return .{ .time = .{
                .value = applyOp(operation, time1.value, time2.value),
                .unit = time1.unit,
            } };
        }
        if (time2.unit == .ms) {
            return .{ .time = .{ .value = applyOp(operation, try self.unpack(time1), time2.value) } };
        }
        const origin = try self.unpack(time1);
        const delta = applyOp(operation, 0, time2.value);
        const value = switch (time2.unit) {
            .frame => try self.applyFrame(origin, delta),
            .keyframe => try self.applyKeyframe(origin, delta),
            .ms => unreachable,
        };
        return .{ .time = .{ .value = value } };
    }

    fn currentStream(self: *Visitor, message: []const u8) Error!*api.VideoStream {
        if (!self.api.video.hasCurrentStream()) return self.fail("{s}", .{message});
        return self.api.video.currentStream() catch self.fail("{s}", .{message});
    }

    /// `_Time.unpack`: resolve frame indexes into PTS.
    fn unpack(self: *Visitor, time: Time) Error!i64 {
        switch (time.unit) {
            .ms => return time.value,
            .frame => {
                const stream = try self.currentStream("timecode information is not available");
                const timecodes = stream.timecodes() catch
                    return self.fail("timecode information is not available", .{});
                if (timecodes.len == 0) return self.fail("timecode information is not available", .{});
                const count: i64 = @intCast(timecodes.len);
                const idx = @max(1, @min(time.value, count)) - 1;
                return timecodes[@intCast(idx)];
            },
            .keyframe => {
                const stream = try self.currentStream("keyframe information is not available");
                const timecodes = stream.timecodes() catch
                    return self.fail("keyframe information is not available", .{});
                const keyframes = stream.keyframes() catch
                    return self.fail("keyframe information is not available", .{});
                const count: i64 = @intCast(keyframes.len);
                const idx = @max(1, @min(time.value, count)) - 1;
                if (keyframes.len == 0) return self.fail("list index out of range", .{});
                const frame_idx = keyframes[@intCast(idx)];
                if (frame_idx >= timecodes.len) return self.fail("list index out of range", .{});
                return timecodes[frame_idx];
            },
        }
    }

    fn applyFrame(self: *Visitor, origin: i64, delta: i64) Error!i64 {
        const stream = try self.currentStream("timecode information is not available");
        const timecodes = stream.timecodes() catch
            return self.fail("timecode information is not available", .{});
        if (timecodes.len == 0) return self.fail("timecode information is not available", .{});
        return bisect(timecodes, origin, delta);
    }

    fn applyKeyframe(self: *Visitor, origin: i64, delta: i64) Error!i64 {
        const stream = try self.currentStream("keyframe information is not available");
        const timecodes = stream.timecodes() catch
            return self.fail("keyframe information is not available", .{});
        const keyframes = stream.keyframes() catch
            return self.fail("keyframe information is not available", .{});
        if (keyframes.len == 0) return self.fail("keyframe information is not available", .{});

        var possible: std.ArrayList(i64) = .empty;
        defer possible.deinit(self.scratch);
        for (keyframes) |frame_idx| {
            if (frame_idx >= timecodes.len) return self.fail("list index out of range", .{});
            try possible.append(self.scratch, timecodes[frame_idx]);
        }
        return bisect(possible.items, origin, delta);
    }
};

fn applyOp(operation: Visitor.Operation, a: i64, b: i64) i64 {
    return switch (operation) {
        .add => a + b,
        .sub => a - b,
    };
}

/// `_bisect`: the frame `delta` steps away from `origin`.
fn bisect(source: []const i64, origin: i64, delta: i64) i64 {
    var idx: i64 = undefined;
    if (delta >= 0) {
        idx = @as(i64, @intCast(upperBound(source, origin))) + delta - 1;
    } else {
        idx = @as(i64, @intCast(lowerBound(source, origin))) + delta;
    }
    const limit: i64 = @as(i64, @intCast(source.len)) - 1;
    idx = @max(0, @min(idx, limit));
    return source[@intCast(idx)];
}

/// `bisect.bisect_right`: first index whose value is `> origin`.
fn upperBound(items: []const i64, origin: i64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid] <= origin) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// `bisect.bisect_left`: first index whose value is `>= origin`.
fn lowerBound(items: []const i64, origin: i64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid] < origin) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn boundaryOf(event: *const Event, token: Token) i64 {
    return switch (token) {
        .start => event.start,
        .end => event.end,
        else => 0,
    };
}

fn tokenFromText(text: []const u8) ?Token {
    if (text.len != 1) return null;
    return switch (text[0]) {
        'c' => .current,
        'p' => .previous,
        'n' => .next,
        'f' => .first,
        'l' => .last,
        else => null,
    };
}

/// `_Token.delta_from_direction`: only the spatial directions have a delta.
fn deltaFromDirection(token: Token) i64 {
    return switch (token) {
        .previous => -1,
        .current => 0,
        .next => 1,
        else => 0,
    };
}

/// Python `str.strip()`.
fn strip(text: []const u8) []const u8 {
    var view = std.unicode.Utf8View.init(text) catch return std.mem.trim(u8, text, " \t\n\r");
    var start: usize = text.len;
    var end: usize = 0;
    var it = view.iterator();
    var offset: usize = 0;
    while (it.nextCodepointSlice()) |encoded| {
        const cp = std.unicode.utf8Decode(encoded) catch 0;
        if (!isSpace(cp)) {
            if (start == text.len) start = offset;
            end = offset + encoded.len;
        }
        offset += encoded.len;
    }
    if (start == text.len) return "";
    return text[start..end];
}

/// `int(text)` for a run of Unicode decimal digits.
fn parsePyInt(text: []const u8) ?i64 {
    var view = std.unicode.Utf8View.init(text) catch return null;
    var it = view.iterator();
    var value: i64 = 0;
    var seen = false;
    while (it.nextCodepointSlice()) |encoded| {
        const cp = std.unicode.utf8Decode(encoded) catch return null;
        const digit = digitValue(cp) orelse return null;
        value = std.math.mul(i64, value, 10) catch return null;
        value = std.math.add(i64, value, digit) catch return null;
        seen = true;
    }
    return if (seen) value else null;
}

/// `float(text)` where the text is `\d+(\.\d+)?`, computed like CPython
/// (correctly rounded decimal → double) for the digits that matter here.
fn parsePyFloat(text: []const u8) ?f64 {
    if (std.mem.findScalar(u8, text, '.')) |dot| {
        const int_part = parsePyInt(text[0..dot]) orelse return null;
        const frac_part = parsePyInt(text[dot + 1 ..]) orelse return null;
        const digits = text.len - dot - 1;
        var scale: f64 = 1;
        for (0..digits) |_| scale *= 10;
        return @as(f64, @floatFromInt(int_part)) + @as(f64, @floatFromInt(frac_part)) / scale;
    }
    const value = parsePyInt(text) orelse return null;
    return @floatFromInt(value);
}

/// `float("0." + digits)` for the milliseconds group of a colon time.
fn parseFraction(digits: []const u8) ?f64 {
    const value = parsePyInt(digits) orelse return null;
    var scale: f64 = 1;
    for (0..digits.len) |_| scale *= 10;
    return @as(f64, @floatFromInt(value)) / scale;
}

/// `int(float_value)`: truncation toward zero.
fn truncToInt(value: f64) i64 {
    if (std.math.isNan(value)) return 0;
    if (value >= 9.2e18) return std.math.maxInt(i64);
    if (value <= -9.2e18) return std.math.minInt(i64);
    return @intFromFloat(@trunc(value));
}

/// `ParseError.column()`: 1-based column, `pos - text.rindex("\n", 0, pos)`;
/// with no newline before `pos` Python's `ValueError` branch yields `pos + 1`.
fn columnOf(cps: []const u21, pos: usize) usize {
    var i = @min(pos, cps.len);
    while (i > 0) : (i -= 1) {
        if (cps[i - 1] == '\n') return pos - (i - 1);
    }
    return pos + 1;
}
