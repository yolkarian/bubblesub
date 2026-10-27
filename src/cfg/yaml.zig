//! YAML subset parser and emitter.
//!
//! The original program stores its options as YAML: it reads the built-in
//! `options.yaml` and writes the user file with
//! `yaml.dump(data, indent=4, default_flow_style=False)`. This module
//! implements the part of YAML that PyYAML produces for such a tree, plus the
//! constructs that appear in hand-written user files. The emitter is a port of
//! PyYAML's block-style emitter and reproduces its output byte for byte
//! (verified against dumps produced by PyYAML 6.0.3, see `testdata/pyyaml/`).
//!
//! # Supported syntax
//!
//! * block mappings and block sequences, including indentless sequences
//!   (`key:` followed by `- item` at the same column) and compact
//!   `- key: value` items, nested arbitrarily;
//! * flow sequences and mappings, also spanning several lines;
//! * plain, single-quoted and double-quoted scalars, with YAML line folding
//!   inside quoted and plain scalars;
//! * literal (`|`) and folded (`>`) block scalars, including the `+`/`-`
//!   chomping and `1`-`9` indentation indicators — this is how PyYAML writes
//!   `!!binary` data (blobs stored by the Python version);
//! * comments, blank lines, one `---` document start marker, `...` document
//!   end marker and `%` directives (ignored);
//! * tags `!!binary` (base64 decoded into `Value.binary`), `!!str`, `!!int`,
//!   `!!float`, `!!bool`, `!!null` and the non-specific `!`;
//! * anchors `&name` are parsed and ignored.
//!
//! Rejected (with `error.SyntaxError` and a line number in `ErrorInfo`):
//! aliases (`*name`), complex keys (`? key`), explicit collection tags and
//! several documents in one text. PyYAML emits an alias only for a node that
//! appears in the tree twice, which never happens for an option tree.
//!
//! Deviations from PyYAML's loader, all inconsequential for option files:
//!
//! * map keys stay the source text instead of being typed (PyYAML turns a key
//!   `1` into the integer 1, so dumping it back writes `1:`, while this module
//!   keeps whatever text was read);
//! * integers that do not fit into `i64` become floats (PyYAML has bignums);
//! * timestamps (`2020-01-01`) stay strings (PyYAML yields a `datetime`);
//! * a tab in a plain scalar at the end of a line is accepted (PyYAML raises).
//!
//! # Scalar typing
//!
//! Plain scalars are typed with PyYAML `SafeLoader`'s regular expressions:
//! `null`/`~`/empty → null, `yes|no|on|off|true|false` in the exact spellings
//! PyYAML lists → boolean, YAML 1.1 integers (`0x1f`, `0b1010`, `012`, `1_000`,
//! `1:30`) → integer, YAML 1.1 floats (`1.5`, `.5`, `1.0e+16`, `.inf`, `.nan`)
//! → float, everything else → string. Note that PyYAML requires a **signed**
//! exponent, so `1e5` stays a string.
//!
//! # Emitter
//!
//! `emit` reproduces PyYAML's block style: 4-space indentation, indentless
//! sequences inside mappings, keys sorted lexicographically, PyYAML's
//! plain/single-quoted/double-quoted style selection, line folding at 80
//! columns, non-ASCII escaped as `\uXXXX` (like `allow_unicode=False`) and
//! `!!binary` literal blocks with 76-column base64. Parsing what `emit` writes
//! yields an equal `Value` tree.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Value tree
// ---------------------------------------------------------------------------

/// A parsed YAML value. Strings, keys and binary blobs are owned by the tree;
/// lists and maps own their elements.
pub const Value = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    /// Contents of a `!!binary` scalar, kept apart from `string` because the
    /// bytes are not necessarily valid UTF-8.
    binary: []const u8,
    list: List,
    map: Map,

    /// Insertion-ordered list of values.
    pub const List = std.ArrayList(Value);
    /// Insertion-ordered string-keyed map of values.
    pub const Map = std.array_hash_map.String(Value);

    pub const Kind = enum { null, boolean, integer, float, string, binary, list, map };

    pub fn kind(self: Value) Kind {
        return switch (self) {
            .null => .null,
            .boolean => .boolean,
            .integer => .integer,
            .float => .float,
            .string => .string,
            .binary => .binary,
            .list => .list,
            .map => .map,
        };
    }

    /// Name of the kind, for diagnostics.
    pub fn kindName(self: Value) []const u8 {
        return switch (self.kind()) {
            .null => "null",
            .boolean => "boolean",
            .integer => "integer",
            .float => "float",
            .string => "string",
            .binary => "binary",
            .list => "list",
            .map => "map",
        };
    }

    /// Frees everything owned by the value (recursively) and resets it to null.
    pub fn deinit(self: *Value, gpa: Allocator) void {
        switch (self.*) {
            .string, .binary => |s| gpa.free(s),
            .list => |*list| {
                for (list.items) |*item| item.deinit(gpa);
                list.deinit(gpa);
            },
            .map => |*map| {
                for (map.keys(), map.values()) |key, *value| {
                    gpa.free(key);
                    value.deinit(gpa);
                }
                map.deinit(gpa);
            },
            else => {},
        }
        self.* = .null;
    }

    /// Deep copy.
    pub fn clone(self: Value, gpa: Allocator) Allocator.Error!Value {
        return switch (self) {
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .integer => |i| .{ .integer = i },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = try gpa.dupe(u8, s) },
            .binary => |s| .{ .binary = try gpa.dupe(u8, s) },
            .list => |list| blk: {
                var out: List = .empty;
                errdefer {
                    for (out.items) |*item| item.deinit(gpa);
                    out.deinit(gpa);
                }
                try out.ensureTotalCapacity(gpa, list.items.len);
                for (list.items) |item| out.appendAssumeCapacity(try item.clone(gpa));
                break :blk .{ .list = out };
            },
            .map => |map| blk: {
                var out: Map = .empty;
                errdefer {
                    for (out.keys(), out.values()) |key, *value| {
                        gpa.free(key);
                        value.deinit(gpa);
                    }
                    out.deinit(gpa);
                }
                try out.ensureTotalCapacity(gpa, map.count());
                for (map.keys(), map.values()) |key, value| {
                    const owned_key = try gpa.dupe(u8, key);
                    errdefer gpa.free(owned_key);
                    out.putAssumeCapacity(owned_key, try value.clone(gpa));
                }
                break :blk .{ .map = out };
            },
        };
    }

    /// Structural equality. Maps compare unordered, like Python's dicts.
    pub fn eql(a: Value, b: Value) bool {
        if (a.kind() != b.kind()) return false;
        return switch (a) {
            .null => true,
            .boolean => |x| x == b.boolean,
            .integer => |x| x == b.integer,
            // NaN is not equal to itself, but a round trip must compare equal.
            .float => |x| x == b.float or (std.math.isNan(x) and std.math.isNan(b.float)),
            .string => |x| std.mem.eql(u8, x, b.string),
            .binary => |x| std.mem.eql(u8, x, b.binary),
            .list => |list| blk: {
                if (list.items.len != b.list.items.len) break :blk false;
                for (list.items, b.list.items) |x, y| {
                    if (!eql(x, y)) break :blk false;
                }
                break :blk true;
            },
            .map => |map| blk: {
                if (map.count() != b.map.count()) break :blk false;
                for (map.keys(), map.values()) |key, value| {
                    const other = b.map.get(key) orelse break :blk false;
                    if (!eql(value, other)) break :blk false;
                }
                break :blk true;
            },
        };
    }

    /// Returns a pointer to the value stored under `key` (maps only).
    pub fn getPtr(self: *Value, key: []const u8) ?*Value {
        return switch (self.*) {
            .map => |*map| map.getPtr(key),
            else => null,
        };
    }

    /// Returns the value stored under `key` (`null` for non-maps).
    pub fn get(self: Value, key: []const u8) ?Value {
        return switch (self) {
            .map => |map| map.get(key),
            else => null,
        };
    }

    /// Inserts `value` under `key`, replacing (and freeing) a previous value.
    /// `key` is copied. Only valid for maps.
    pub fn putString(self: *Value, gpa: Allocator, key: []const u8, value: Value) Allocator.Error!void {
        const map = &self.map;
        const gop = try map.getOrPut(gpa, key);
        if (gop.found_existing) {
            gop.value_ptr.deinit(gpa);
            gpa.free(gop.key_ptr.*);
            gop.key_ptr.* = try gpa.dupe(u8, key);
            gop.value_ptr.* = value;
        } else {
            gop.key_ptr.* = try gpa.dupe(u8, key);
            gop.value_ptr.* = value;
        }
    }

    /// Deep-merges `source` into `self` (both maps), moving the values out of
    /// `source`. This is the port of `OptionsConfig._merge`: mapping values
    /// merge recursively, everything else replaces the target value. The
    /// source is left as an empty map.
    pub fn mergeInto(self: *Value, gpa: Allocator, source: *Value) Allocator.Error!void {
        const Pair = struct { key: []const u8, value: Value };
        std.debug.assert(self.* == .map);
        std.debug.assert(source.* == .map);

        var pairs: std.ArrayList(Pair) = .empty;
        defer pairs.deinit(gpa);
        try pairs.ensureTotalCapacity(gpa, source.map.count());
        for (source.map.keys(), source.map.values()) |key, value| {
            pairs.appendAssumeCapacity(.{ .key = key, .value = value });
        }
        // All keys and values were moved into `pairs`; only the map's own
        // bookkeeping arrays are still owned by `source`.
        source.map.deinit(gpa);
        source.* = .{ .map = .empty };

        var i: usize = 0;
        errdefer {
            while (i < pairs.items.len) : (i += 1) {
                gpa.free(pairs.items[i].key);
                pairs.items[i].value.deinit(gpa);
            }
        }
        while (i < pairs.items.len) : (i += 1) {
            const pair = pairs.items[i];
            if (self.map.getPtr(pair.key)) |existing| {
                if (pair.value == .map and existing.* == .map) {
                    var child = pair.value;
                    try existing.mergeInto(gpa, &child);
                    gpa.free(pair.key);
                    continue;
                }
                existing.deinit(gpa);
                const index = self.map.getIndex(pair.key).?;
                gpa.free(self.map.keys()[index]);
                self.map.keys()[index] = pair.key;
                self.map.values()[index] = pair.value;
            } else {
                try self.map.put(gpa, pair.key, pair.value);
            }
        }
    }
};

/// A `Value` holding a copy of `text`.
pub fn initString(gpa: Allocator, text: []const u8) Allocator.Error!Value {
    return .{ .string = try gpa.dupe(u8, text) };
}

// ---------------------------------------------------------------------------
// Scalar resolution (PyYAML SafeLoader rules)
// ---------------------------------------------------------------------------

fn isDigitByte(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHexByte(c: u8) bool {
    return isDigitByte(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn isSpaceByte(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isBreakByte(c: u8) bool {
    return c == '\n' or c == '\r';
}

fn isBlankOrBreak(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Whether a `:` followed by `next` ends a plain scalar (and thus starts a
/// mapping value). In flow context `,[]{}` terminate it as well. `next == null`
/// means the end of the text, which always terminates.
fn isColonTerminator(next: ?u8, block: bool) bool {
    const c = next orelse return true;
    if (isBlankOrBreak(c)) return true;
    if (block) return false;
    return c == ',' or c == '[' or c == ']' or c == '{' or c == '}';
}

/// Copies `text` without `_` separators into `buffer`; `null` if it does not
/// fit (such scalars are far longer than anything YAML carries).
fn stripUnderscores(buffer: []u8, text: []const u8) ?[]const u8 {
    if (text.len > buffer.len) return null;
    var n: usize = 0;
    for (text) |c| {
        if (c == '_') continue;
        buffer[n] = c;
        n += 1;
    }
    return buffer[0..n];
}

fn digitsValue(text: []const u8, base: u8) ?i64 {
    if (text.len == 0) return null;
    var value: i64 = 0;
    for (text) |c| {
        const digit: i64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        if (digit >= base) return null;
        value = std.math.mul(i64, value, base) catch return null;
        value = std.math.add(i64, value, digit) catch return null;
    }
    return value;
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!isDigitByte(c)) return false;
    }
    return true;
}

fn isPyNull(text: []const u8) bool {
    return text.len == 0 or
        std.mem.eql(u8, text, "~") or
        std.mem.eql(u8, text, "null") or
        std.mem.eql(u8, text, "Null") or
        std.mem.eql(u8, text, "NULL");
}

fn isPyBool(text: []const u8) ?bool {
    const truthy = [_][]const u8{ "yes", "Yes", "YES", "true", "True", "TRUE", "on", "On", "ON" };
    const falsy = [_][]const u8{ "no", "No", "NO", "false", "False", "FALSE", "off", "Off", "OFF" };
    for (truthy) |item| {
        if (std.mem.eql(u8, text, item)) return true;
    }
    for (falsy) |item| {
        if (std.mem.eql(u8, text, item)) return false;
    }
    return null;
}

const IntValue = union(enum) { none, value: i64, overflow: f64 };

/// PyYAML's integer resolver plus `construct_yaml_int`:
/// `[-+]?0b[0-1_]+ | [-+]?0[0-7_]+ | [-+]?(0|[1-9][0-9_]*) |
/// [-+]?0x[0-9a-fA-F_]+ | [-+]?[1-9][0-9_]*(:[0-5]?[0-9])+`.
fn pyInt(text: []const u8) IntValue {
    var buffer: [80]u8 = undefined;
    const clean = stripUnderscores(&buffer, text) orelse return .none;
    if (clean.len == 0) return .none;

    var body = clean;
    var negative = false;
    if (body[0] == '+' or body[0] == '-') {
        negative = body[0] == '-';
        body = body[1..];
        if (body.len == 0) return .none;
    }

    var magnitude: i64 = undefined;
    if (body.len > 2 and body[0] == '0' and body[1] == 'b') {
        magnitude = digitsValue(body[2..], 2) orelse return .none;
    } else if (body.len > 2 and body[0] == '0' and body[1] == 'x') {
        magnitude = digitsValue(body[2..], 16) orelse return .none;
    } else if (std.mem.findScalar(u8, body, ':') != null) {
        return sexagesimalInt(body, negative);
    } else if (body.len > 1 and body[0] == '0') {
        magnitude = digitsValue(body[1..], 8) orelse return .none;
    } else if (allDigits(body)) {
        magnitude = digitsValue(body, 10) orelse {
            // PyYAML has bignums; keep the value as a float instead.
            var fbuf: [80]u8 = undefined;
            const as_float = stripUnderscores(&fbuf, body) orelse return .none;
            const value = std.fmt.parseFloat(f64, as_float) catch return .none;
            return .{ .overflow = if (negative) -value else value };
        };
    } else {
        return .none;
    }
    return .{ .value = if (negative) -magnitude else magnitude };
}

fn sexagesimalInt(body: []const u8, negative: bool) IntValue {
    var total: i64 = 0;
    var parts = std.mem.splitScalar(u8, body, ':');
    var first = true;
    while (parts.next()) |part| {
        if (first) {
            if (part.len == 0 or part[0] == '0') return .none;
        } else if (part.len == 0 or part.len > 2) {
            return .none;
        }
        const value = digitsValue(part, 10) orelse return .none;
        if (!first and value > 59) return .none;
        total = std.math.mul(i64, total, 60) catch {
            var fbuf: [80]u8 = undefined;
            const clean = stripUnderscores(&fbuf, body) orelse return .none;
            const as_float = parseSexagesimalFloat(clean) orelse return .none;
            return .{ .overflow = if (negative) -as_float else as_float };
        };
        total = std.math.add(i64, total, value) catch {
            var fbuf: [80]u8 = undefined;
            const clean = stripUnderscores(&fbuf, body) orelse return .none;
            const as_float = parseSexagesimalFloat(clean) orelse return .none;
            return .{ .overflow = if (negative) -as_float else as_float };
        };
        first = false;
    }
    if (first) return .none;
    return .{ .value = if (negative) -total else total };
}

/// PyYAML's float resolver plus `construct_yaml_float`; `null` when the text is
/// not a float:
/// `[-+]?([0-9][0-9_]*)\.[0-9_]*([eE][-+][0-9]+)?`,
/// `\.[0-9][0-9_]*([eE][-+][0-9]+)?`,
/// `[-+]?[0-9][0-9_]*(:[0-5]?[0-9])+\.[0-9_]*`,
/// `[-+]?\.(inf|Inf|INF)`, `\.(nan|NaN|NAN)`.
fn pyFloat(text: []const u8) ?f64 {
    var buffer: [80]u8 = undefined;
    const clean = stripUnderscores(&buffer, text) orelse return null;
    if (clean.len == 0) return null;

    if (std.mem.eql(u8, clean, ".nan") or std.mem.eql(u8, clean, ".NaN") or std.mem.eql(u8, clean, ".NAN")) {
        return std.math.nan(f64);
    }

    var body = clean;
    var negative = false;
    if (body[0] == '+' or body[0] == '-') {
        negative = body[0] == '-';
        body = body[1..];
        if (body.len == 0) return null;
    }
    const sign: f64 = if (negative) -1 else 1;

    if (std.mem.eql(u8, body, ".inf") or std.mem.eql(u8, body, ".Inf") or std.mem.eql(u8, body, ".INF")) {
        return sign * std.math.inf(f64);
    }

    if (std.mem.findScalar(u8, body, ':') != null) {
        const value = parseSexagesimalFloat(body) orelse return null;
        return sign * value;
    }

    const dot = std.mem.findScalar(u8, body, '.') orelse return null;
    const int_part = body[0..dot];
    const rest = body[dot + 1 ..];

    if (int_part.len > 0) {
        if (!allDigits(int_part)) return null;
    }
    var frac_end: usize = 0;
    while (frac_end < rest.len and isDigitByte(rest[frac_end])) frac_end += 1;
    if (int_part.len == 0 and frac_end == 0) return null;
    const exp_part = rest[frac_end..];
    if (exp_part.len > 0) {
        if (exp_part.len < 3) return null;
        if (exp_part[0] != 'e' and exp_part[0] != 'E') return null;
        if (exp_part[1] != '+' and exp_part[1] != '-') return null;
        if (!allDigits(exp_part[2..])) return null;
    }
    const value = std.fmt.parseFloat(f64, body) catch return null;
    return sign * value;
}

/// `[-+]?[0-9][0-9_]*(:[0-5]?[0-9])+\.[0-9_]*` without sign and underscores.
fn parseSexagesimalFloat(body: []const u8) ?f64 {
    const dot = std.mem.findScalar(u8, body, '.') orelse return null;
    var total: f64 = 0;
    var parts = std.mem.splitScalar(u8, body[0..dot], ':');
    var first = true;
    while (parts.next()) |part| {
        if (first) {
            if (part.len == 0 or !allDigits(part)) return null;
        } else if (part.len == 0 or part.len > 2) {
            return null;
        }
        const value = digitsValue(part, 10) orelse return null;
        if (!first and value > 59) return null;
        total = total * 60 + @as(f64, @floatFromInt(value));
        first = false;
    }
    if (first) return null;

    var scale: f64 = 0.1;
    for (body[dot + 1 ..]) |c| {
        if (!isDigitByte(c)) return null;
        total += @as(f64, @floatFromInt(c - '0')) * scale;
        scale *= 0.1;
    }
    return total;
}

/// Types a plain scalar with PyYAML's implicit resolvers.
pub fn resolvePlain(text: []const u8) Value {
    if (isPyBool(text)) |flag| return .{ .boolean = flag };
    if (isPyNull(text)) return .null;
    switch (pyInt(text)) {
        .value => |value| return .{ .integer = value },
        .overflow => |value| return .{ .float = value },
        .none => {},
    }
    if (pyFloat(text)) |value| return .{ .float = value };
    return .{ .string = text };
}

/// Whether a plain scalar resolves to a string (i.e. may stay unquoted).
pub fn resolvesToString(text: []const u8) bool {
    return resolvePlain(text) == .string;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

pub const ParseError = error{ SyntaxError, OutOfMemory };

/// Where a parse error happened and why (the message is a static string).
pub const ErrorInfo = struct {
    /// 1-based line number.
    line: usize = 0,
    message: []const u8 = "",
};

/// Parses a single YAML document. The returned tree is owned by the caller.
pub fn parse(gpa: Allocator, text: []const u8, info: ?*ErrorInfo) ParseError!Value {
    if (!std.unicode.utf8ValidateSlice(text)) {
        setInfo(info, 1, "invalid UTF-8");
        return error.SyntaxError;
    }
    var parser: Parser = .{ .gpa = gpa, .text = text, .info = info };
    return parser.parseStream();
}

fn setInfo(info: ?*ErrorInfo, line: usize, message: []const u8) void {
    if (info) |i| i.* = .{ .line = line, .message = message };
}

const Tag = enum { none, non_specific, str, int, float, boolean, null_, binary };

const Parser = struct {
    gpa: Allocator,
    text: []const u8,
    pos: usize = 0,
    line: usize = 1,
    line_start: usize = 0,
    info: ?*ErrorInfo,

    const SavePoint = struct { pos: usize, line: usize, line_start: usize };

    fn fail(self: *Parser, message: []const u8) ParseError {
        setInfo(self.info, self.line, message);
        return error.SyntaxError;
    }

    fn oom(self: *Parser) ParseError {
        _ = self;
        return error.OutOfMemory;
    }

    fn atEof(self: *Parser) bool {
        return self.pos >= self.text.len;
    }

    fn column(self: *Parser) usize {
        return self.pos - self.line_start;
    }

    fn byteAt(self: *Parser, offset: usize) ?u8 {
        const index = self.pos + offset;
        return if (index < self.text.len) self.text[index] else null;
    }

    fn save(self: *Parser) SavePoint {
        return .{ .pos = self.pos, .line = self.line, .line_start = self.line_start };
    }

    fn restore(self: *Parser, point: SavePoint) void {
        self.pos = point.pos;
        self.line = point.line;
        self.line_start = point.line_start;
    }

    fn bump(self: *Parser, count: usize) void {
        const end = @min(self.pos + count, self.text.len);
        while (self.pos < end) {
            const c = self.text[self.pos];
            self.pos += 1;
            if (c == '\n') {
                self.line += 1;
                self.line_start = self.pos;
            }
        }
    }

    fn skipSpaces(self: *Parser) void {
        const point = self.save();
        while (!self.atEof() and self.text[self.pos] == ' ') self.pos += 1;
        if (!self.atEof() and self.text[self.pos] == '\t') {
            // Tabs are not valid indentation; leave them for the caller to
            // reject (PyYAML raises "found character '\t'").
            self.restore(point);
        }
    }

    fn skipLineBreak(self: *Parser) void {
        if (self.atEof()) return;
        const c = self.text[self.pos];
        if (c == '\r') {
            self.pos += 1;
            if (!self.atEof() and self.text[self.pos] == '\n') self.pos += 1;
            self.line += 1;
            self.line_start = self.pos;
            return;
        }
        if (c == '\n') {
            self.pos += 1;
            self.line += 1;
            self.line_start = self.pos;
        }
    }

    fn atLineEnd(self: *Parser) bool {
        return self.atEof() or isBreakByte(self.text[self.pos]);
    }

    fn skipComment(self: *Parser) void {
        while (!self.atEof() and !isBreakByte(self.text[self.pos])) self.pos += 1;
    }

    fn isDocMarker(self: *Parser) bool {
        if (self.column() != 0) return false;
        const rest = self.text[self.pos..];
        if (rest.len < 3) return false;
        if (!std.mem.eql(u8, rest[0..3], "---") and !std.mem.eql(u8, rest[0..3], "...")) return false;
        return rest.len == 3 or isBlankOrBreak(rest[3]);
    }

    /// Skips blank lines and comments and the indentation of the next content
    /// line. Returns its column, or `null` at the end of the document (or at a
    /// document marker). Idempotent when already at content.
    fn nextContent(self: *Parser) ParseError!?usize {
        while (!self.atEof()) {
            self.skipSpaces();
            if (self.atEof()) return null;
            const c = self.text[self.pos];
            if (isBreakByte(c)) {
                self.skipLineBreak();
                continue;
            }
            if (c == '#') {
                self.skipComment();
                continue;
            }
            if (self.isDocMarker()) return null;
            return self.column();
        }
        return null;
    }

    fn isSequenceEntry(self: *Parser) bool {
        if (self.atEof() or self.text[self.pos] != '-') return false;
        const next = self.byteAt(1) orelse return true;
        return isBlankOrBreak(next);
    }

    fn parseStream(self: *Parser) ParseError!Value {
        // `%` directives are accepted and ignored; only one document is parsed.
        while (true) {
            self.skipSpaces();
            if (self.atEof()) return .null;
            const c = self.text[self.pos];
            if (isBreakByte(c)) {
                self.skipLineBreak();
                continue;
            }
            if (c == '#') {
                self.skipComment();
                continue;
            }
            if (c == '%') {
                self.skipComment();
                continue;
            }
            break;
        }

        var value: Value = .null;
        var have_value = false;

        if (self.isDocMarker() and self.text[self.pos] == '-') {
            self.bump(3);
            self.skipSpaces();
            if (self.atLineEnd()) {
                self.skipLineBreak();
            } else {
                value = try self.parseBlockNode(self.column(), -1);
                have_value = true;
            }
        }

        if (!have_value) {
            const col = (try self.nextContent()) orelse {
                if (!self.atEof() and self.isDocMarker() and self.text[self.pos] == '.') self.bump(3);
                return .null;
            };
            value = try self.parseBlockNode(col, -1);
        }

        // After the root node only blanks, comments and an optional `...` may
        // follow.
        var result = value;
        while (true) {
            self.skipSpaces();
            if (self.atEof()) return result;
            const c = self.text[self.pos];
            if (isBreakByte(c)) {
                self.skipLineBreak();
                continue;
            }
            if (c == '#') {
                self.skipComment();
                continue;
            }
            if (self.isDocMarker() and c == '.') {
                self.bump(3);
                self.skipSpaces();
                if (!self.atLineEnd()) {
                    result.deinit(self.gpa);
                    return self.fail("unexpected content after a document end marker");
                }
                continue;
            }
            result.deinit(self.gpa);
            if (self.isDocMarker() and c == '-') {
                return self.fail("expected a single document in the stream");
            }
            return self.fail("unexpected content after the document root");
        }
    }

    fn parseProperties(self: *Parser, out_tag: *Tag, flow: bool) ParseError!void {
        out_tag.* = .none;
        while (!self.atEof()) {
            const c = self.text[self.pos];
            if (c == '!') {
                try self.parseTag(out_tag);
                self.skipPropertySpace(flow);
                continue;
            }
            if (c == '&') {
                self.bump(1);
                while (!self.atEof()) {
                    const ch = self.text[self.pos];
                    if (isBlankOrBreak(ch) or ch == ',' or ch == '[' or ch == ']' or ch == '{' or ch == '}') break;
                    self.pos += 1;
                }
                self.skipPropertySpace(flow);
                continue;
            }
            if (c == '*') return self.fail("aliases are not supported");
            break;
        }
    }

    fn skipPropertySpace(self: *Parser, flow: bool) void {
        if (flow) {
            while (!self.atEof() and isSpaceByte(self.text[self.pos])) self.pos += 1;
        } else {
            self.skipSpaces();
        }
    }

    fn parseTag(self: *Parser, out_tag: *Tag) ParseError!void {
        self.bump(1); // '!'
        if (!self.atEof() and self.text[self.pos] == '!') {
            self.bump(1);
            const start = self.pos;
            while (!self.atEof()) {
                const c = self.text[self.pos];
                if (isBlankOrBreak(c) or c == ',' or c == '[' or c == ']' or c == '{' or c == '}' or c == '#') break;
                self.pos += 1;
            }
            const name = self.text[start..self.pos];
            if (std.mem.eql(u8, name, "binary")) {
                out_tag.* = .binary;
            } else if (std.mem.eql(u8, name, "str")) {
                out_tag.* = .str;
            } else if (std.mem.eql(u8, name, "int")) {
                out_tag.* = .int;
            } else if (std.mem.eql(u8, name, "float")) {
                out_tag.* = .float;
            } else if (std.mem.eql(u8, name, "bool")) {
                out_tag.* = .boolean;
            } else if (std.mem.eql(u8, name, "null")) {
                out_tag.* = .null_;
            } else if (std.mem.eql(u8, name, "map") or std.mem.eql(u8, name, "seq")) {
                return self.fail("unsupported tag on a collection");
            } else {
                return self.fail("unsupported tag");
            }
            return;
        }
        if (!self.atEof() and self.text[self.pos] == '<') {
            return self.fail("unsupported tag");
        }
        const start = self.pos;
        while (!self.atEof()) {
            const c = self.text[self.pos];
            if (isBlankOrBreak(c) or c == ',' or c == '[' or c == ']' or c == '{' or c == '}' or c == '#') break;
            self.pos += 1;
        }
        if (self.pos != start) return self.fail("unsupported tag");
        out_tag.* = .non_specific;
    }

    /// Parses the node that starts at the cursor (the first content character
    /// of a line). `parent_indent` is the column of the enclosing block or `-1`
    /// at the document root; continuation lines of plain scalars must be
    /// indented deeper and block scalars derive their indentation from it.
    fn parseBlockNode(self: *Parser, col: usize, parent_indent: i64) ParseError!Value {
        var tag: Tag = .none;
        try self.parseProperties(&tag, false);
        if (self.atEof()) return self.fail("unexpected end of document");

        if (self.isSequenceEntry()) {
            if (tag != .none) return self.fail("unexpected tag on a collection");
            return self.parseBlockSequence(col);
        }
        if (self.atBlockScalarStart()) {
            var text = try self.parseBlockScalar(parent_indent);
            defer text.deinit(self.gpa);
            return self.applyTag(tag, text.items, false);
        }
        if (try self.looksLikeMappingEntry()) {
            if (tag != .none) return self.fail("unexpected tag on a collection");
            return self.parseBlockMapping(col);
        }
        if (self.text[self.pos] == '[' or self.text[self.pos] == '{') {
            var value = try self.parseFlowNode();
            errdefer value.deinit(self.gpa);
            try self.expectLineEnd("unexpected content after a flow collection");
            return applyTagToNode(self, tag, value);
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        var plain = false;
        if (self.text[self.pos] == '\'' or self.text[self.pos] == '"') {
            try self.scanQuoted(&out);
            try self.expectLineEnd("unexpected content after a quoted scalar");
        } else {
            plain = true;
            try self.validatePlainStart();
            try self.scanPlainBlock(&out, parent_indent);
            try self.expectLineEnd("unexpected content after a scalar");
        }
        return self.applyTag(tag, out.items, plain);
    }

    fn expectLineEnd(self: *Parser, message: []const u8) ParseError!void {
        self.skipSpaces();
        if (!self.atEof() and self.text[self.pos] != '#' and !isBreakByte(self.text[self.pos])) {
            return self.fail(message);
        }
        self.finishLine();
    }

    fn finishLine(self: *Parser) void {
        self.skipSpaces();
        if (!self.atEof() and self.text[self.pos] == '#') self.skipComment();
        if (self.atEof()) return;
        if (isBreakByte(self.text[self.pos])) self.skipLineBreak();
    }

    fn applyTag(self: *Parser, tag: Tag, text: []const u8, plain: bool) ParseError!Value {
        switch (tag) {
            .none, .non_specific => {
                if (!plain) return .{ .string = try self.gpa.dupe(u8, text) };
                return self.resolveOwned(text);
            },
            .str => return .{ .string = try self.gpa.dupe(u8, text) },
            .binary => return self.decodeBinary(text),
            .int => {
                switch (pyInt(text)) {
                    .value => |value| return .{ .integer = value },
                    .overflow => |value| return .{ .float = value },
                    .none => return self.fail("invalid !!int scalar"),
                }
            },
            .float => {
                const value = pyFloat(text) orelse return self.fail("invalid !!float scalar");
                return .{ .float = value };
            },
            .boolean => {
                const value = isPyBool(text) orelse return self.fail("invalid !!bool scalar");
                return .{ .boolean = value };
            },
            .null_ => return .null,
        }
    }

    fn resolveOwned(self: *Parser, text: []const u8) ParseError!Value {
        var value = resolvePlain(text);
        if (value == .string) value.string = try self.gpa.dupe(u8, text);
        return value;
    }

    fn applyTagToNode(self: *Parser, tag: Tag, value: Value) ParseError!Value {
        switch (tag) {
            .none, .non_specific, .str => return value,
            else => {
                var discard = value;
                discard.deinit(self.gpa);
                return self.fail("unexpected tag on a collection");
            },
        }
    }

    fn decodeBinary(self: *Parser, text: []const u8) ParseError!Value {
        var compact: std.ArrayList(u8) = .empty;
        defer compact.deinit(self.gpa);
        for (text) |c| {
            if (isBlankOrBreak(c)) continue;
            compact.append(self.gpa, c) catch return self.oom();
        }
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(compact.items) catch
            return self.fail("invalid base64 data in a !!binary scalar");
        const out = self.gpa.alloc(u8, size) catch return self.oom();
        errdefer self.gpa.free(out);
        decoder.decode(out, compact.items) catch
            return self.fail("invalid base64 data in a !!binary scalar");
        return .{ .binary = out };
    }

    /// Whether the current line is `key:` (a mapping entry). Does not move the
    /// cursor.
    fn looksLikeMappingEntry(self: *Parser) ParseError!bool {
        const saved = self.save();
        defer self.restore(saved);

        if (self.atEof()) return false;
        const c = self.text[self.pos];
        if (c == '?' and (self.byteAt(1) == null or isBlankOrBreak(self.byteAt(1).?))) return true;
        if (c == '\'' or c == '"') {
            var discard: std.ArrayList(u8) = .empty;
            defer discard.deinit(self.gpa);
            self.scanQuoted(&discard) catch return false;
            self.skipSpaces();
            if (self.atLineEnd()) return false;
            return self.text[self.pos] == ':';
        }
        var previous: ?u8 = null;
        while (!self.atEof()) {
            const ch = self.text[self.pos];
            if (isBreakByte(ch)) return false;
            if (ch == '#' and previous != null and isBlankOrBreak(previous.?)) return false;
            if (ch == ':' and isColonTerminator(self.byteAt(1), true)) return true;
            previous = ch;
            self.pos += 1;
        }
        return false;
    }

    fn parseBlockMapping(self: *Parser, indent: usize) ParseError!Value {
        var map: Value.Map = .empty;
        errdefer {
            for (map.keys(), map.values()) |key, *value| {
                self.gpa.free(key);
                value.deinit(self.gpa);
            }
            map.deinit(self.gpa);
        }

        var first = true;
        while (true) {
            if (!first) {
                const col = (try self.nextContent()) orelse break;
                if (col < indent) break;
                if (col > indent) return self.fail("mapping values are not allowed here");
                if (self.isSequenceEntry()) break;
            }
            first = false;

            var key: []u8 = undefined;
            var explicit_simple = false;
            if (self.text[self.pos] == '?' and (self.byteAt(1) == null or isBlankOrBreak(self.byteAt(1).?))) {
                // Complex (explicit) key: `? key` followed by `: value`.
                const complex = try self.parseComplexKey(indent);
                key = complex.key;
                explicit_simple = complex.simple;
            } else {
                key = try self.scanKey();
            }
            errdefer self.gpa.free(key);
            if (!explicit_simple) {
                if (self.atEof() or self.text[self.pos] != ':') {
                    return self.fail("expected ':' after a mapping key");
                }
                self.bump(1);
                self.skipSpaces();
            }

            var value: Value = undefined;
            if (self.atLineEnd() or (!self.atEof() and self.text[self.pos] == '#')) {
                self.finishLine();
                value = try self.parseBlockValueAfterKey(indent);
            } else {
                value = try self.parseInlineValue(indent);
            }

            const gop = map.getOrPut(self.gpa, key) catch {
                self.gpa.free(key);
                var v = value;
                v.deinit(self.gpa);
                return self.oom();
            };
            if (gop.found_existing) {
                // Duplicate keys: the last one wins, like PyYAML's loader.
                gop.value_ptr.deinit(self.gpa);
                gop.value_ptr.* = value;
                self.gpa.free(key);
            } else {
                gop.key_ptr.* = key;
                gop.value_ptr.* = value;
            }
        }

        return .{ .map = map };
    }

    /// Parses `? key` (PyYAML writes this form for long and multiline keys)
    /// and the following `:` line. Returns the key text and whether the `:`
    /// was already consumed.
    fn parseComplexKey(self: *Parser, indent: usize) ParseError!struct { key: []u8, simple: bool } {
        self.bump(1); // '?'
        self.skipSpaces();

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        if (self.atLineEnd() or self.text[self.pos] == '#') {
            return self.fail("multiline complex keys are not supported");
        }
        if (self.text[self.pos] == '\'' or self.text[self.pos] == '"') {
            try self.scanQuoted(&out);
            try self.expectLineEnd("unexpected content after a mapping key");
        } else {
            try self.validatePlainStart();
            try self.scanPlainBlock(&out, @intCast(indent));
            try self.expectLineEnd("unexpected content after a mapping key");
        }

        const col = (try self.nextContent()) orelse return self.fail("expected ':' after a mapping key");
        if (col != indent or self.atEof() or self.text[self.pos] != ':') {
            return self.fail("expected ':' after a mapping key");
        }
        self.bump(1);
        self.skipSpaces();
        const key = self.gpa.dupe(u8, out.items) catch return self.oom();
        return .{ .key = key, .simple = true };
    }

    fn parseBlockValueAfterKey(self: *Parser, indent: usize) ParseError!Value {
        const col = (try self.nextContent()) orelse return .null;
        if (col < indent) return .null;
        if (col == indent) {
            if (self.isSequenceEntry()) return self.parseBlockSequence(col);
            return .null;
        }
        return self.parseBlockNode(col, @intCast(indent));
    }

    fn parseBlockSequence(self: *Parser, indent: usize) ParseError!Value {
        var list: Value.List = .empty;
        errdefer {
            for (list.items) |*item| item.deinit(self.gpa);
            list.deinit(self.gpa);
        }

        var first = true;
        while (true) {
            if (!first) {
                const col = (try self.nextContent()) orelse break;
                if (col < indent) break;
                if (col > indent) return self.fail("bad indentation of a sequence entry");
                if (!self.isSequenceEntry()) break;
            }
            first = false;

            self.bump(1); // '-'
            self.skipSpaces();

            var value: Value = undefined;
            if (self.atLineEnd() or (!self.atEof() and self.text[self.pos] == '#')) {
                self.finishLine();
                const col = (try self.nextContent()) orelse {
                    list.append(self.gpa, .null) catch return self.oom();
                    break;
                };
                if (col <= indent) {
                    value = .null;
                } else {
                    value = try self.parseBlockNode(col, @intCast(indent));
                }
            } else {
                value = try self.parseBlockNode(self.column(), @intCast(indent));
            }
            list.append(self.gpa, value) catch {
                var v = value;
                v.deinit(self.gpa);
                return self.oom();
            };
        }

        return .{ .list = list };
    }

    /// Parses a value that starts on the line of its key or dash. `indent` is
    /// the column of the enclosing block; plain-scalar continuation lines must
    /// be indented deeper and block scalars are indented relative to it.
    fn parseInlineValue(self: *Parser, indent: usize) ParseError!Value {
        var tag: Tag = .none;
        try self.parseProperties(&tag, false);
        if (self.atEof()) return self.fail("unexpected end of document");

        if (self.atBlockScalarStart()) {
            var text = try self.parseBlockScalar(@intCast(indent));
            defer text.deinit(self.gpa);
            return self.applyTag(tag, text.items, false);
        }
        if (self.text[self.pos] == '[' or self.text[self.pos] == '{') {
            var value = try self.parseFlowNode();
            errdefer value.deinit(self.gpa);
            try self.expectLineEnd("unexpected content after a flow collection");
            return applyTagToNode(self, tag, value);
        }
        if (self.text[self.pos] == '\'' or self.text[self.pos] == '"') {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            try self.scanQuoted(&out);
            try self.expectLineEnd("unexpected content after a quoted scalar");
            return self.applyTag(tag, out.items, false);
        }
        if (self.isSequenceEntry()) {
            return self.fail("sequence entries are not allowed here");
        }
        if (self.text[self.pos] == '?' and (self.byteAt(1) == null or isBlankOrBreak(self.byteAt(1).?))) {
            return self.fail("mapping keys are not allowed here");
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try self.validatePlainStart();
        try self.scanPlainBlock(&out, @intCast(indent));
        try self.expectLineEnd("unexpected content after a scalar");
        return self.applyTag(tag, out.items, true);
    }

    fn scanKey(self: *Parser) ParseError![]u8 {
        if (self.atEof()) return self.fail("unexpected end of document");
        const c = self.text[self.pos];
        if (c == '\'' or c == '"') {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            try self.scanQuoted(&out);
            self.skipSpaces();
            return self.gpa.dupe(u8, out.items) catch self.oom();
        }
        const start = self.pos;
        while (!self.atEof()) {
            const ch = self.text[self.pos];
            if (isBreakByte(ch)) return self.fail("unexpected line break in a mapping key");
            if (ch == '#' and self.pos > start and isBlankOrBreak(self.text[self.pos - 1])) {
                return self.fail("unexpected comment in a mapping key");
            }
            if (ch == ':' and isColonTerminator(self.byteAt(1), true)) break;
            self.pos += 1;
        }
        const raw = std.mem.trimEnd(u8, self.text[start..self.pos], " \t");
        if (raw.len == 0) return self.fail("expected a mapping key");
        return self.gpa.dupe(u8, raw) catch self.oom();
    }

    // --- scalars -----------------------------------------------------------

    /// Rejects the indicators that may not start a plain scalar in block
    /// context (PyYAML raises a scanner error for them).
    fn validatePlainStart(self: *Parser) ParseError!void {
        if (self.atEof()) return self.fail("unexpected end of document");
        const c = self.text[self.pos];
        const next = self.byteAt(1);
        const followed_by_blank = next == null or isBlankOrBreak(next.?);
        switch (c) {
            '#', ',', '[', ']', '{', '}', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' => {
                return self.fail("found a character that cannot start a plain scalar");
            },
            '-', '?', ':' => if (followed_by_blank) {
                return self.fail("found a character that cannot start a plain scalar");
            },
            else => {},
        }
    }

    /// Port of PyYAML's `scan_plain` + `scan_plain_spaces`: scans a plain
    /// scalar in block context. `block_indent` is the column of the enclosing
    /// block (-1 at the root); continuation lines must be indented at least one
    /// column deeper. The cursor is left at the line break that ends the
    /// scalar, so the caller can finish the line.
    fn scanPlainBlock(self: *Parser, out: *std.ArrayList(u8), block_indent: i64) ParseError!void {
        const required_column: usize = @intCast(@max(block_indent + 1, 0));
        // Whitespace consumed after the previous segment; appended only when
        // another segment follows.
        var pending_spaces: usize = 0;
        var pending_breaks: ?usize = null;

        while (true) {
            if (self.atEof()) return;
            if (self.text[self.pos] == '#') return;

            const start = self.pos;
            while (!self.atEof()) {
                const c = self.text[self.pos];
                if (isBlankOrBreak(c)) break;
                if (c == ':' and isColonTerminator(self.byteAt(1), true)) break;
                self.bump(1);
            }
            if (self.pos == start) return;

            if (pending_breaks) |breaks| {
                if (breaks == 0) {
                    out.append(self.gpa, ' ') catch return self.oom();
                } else {
                    out.appendNTimes(self.gpa, '\n', breaks) catch return self.oom();
                }
            } else if (pending_spaces > 0) {
                out.appendNTimes(self.gpa, ' ', pending_spaces) catch return self.oom();
            }
            pending_breaks = null;
            pending_spaces = 0;

            out.appendSlice(self.gpa, self.text[start..self.pos]) catch return self.oom();

            const spaces_start = self.pos;
            while (!self.atEof() and self.text[self.pos] == ' ') self.pos += 1;
            pending_spaces = self.pos - spaces_start;

            if (self.atEof() or !isBreakByte(self.text[self.pos])) {
                // The scalar continues on this line only when spaces follow;
                // otherwise the next character ends it.
                if (pending_spaces == 0) return;
                continue;
            }

            // Fold the line break and the following blank/indented lines. If
            // the scalar does not continue, the cursor is restored to the line
            // break so the caller can finish the line.
            const before_fold = self.save();
            self.skipLineBreak();
            if (self.isDocMarker()) {
                self.restore(before_fold);
                return;
            }
            var breaks: usize = 0;
            while (!self.atEof()) {
                const c = self.text[self.pos];
                if (c == ' ') {
                    self.pos += 1;
                    continue;
                }
                if (isBreakByte(c)) {
                    self.skipLineBreak();
                    breaks += 1;
                    if (self.isDocMarker()) {
                        self.restore(before_fold);
                        return;
                    }
                    continue;
                }
                break;
            }
            pending_spaces = 0;
            pending_breaks = breaks;
            if (self.atEof()) {
                self.restore(before_fold);
                return;
            }
            if (self.text[self.pos] == '#') {
                self.restore(before_fold);
                return;
            }
            if (self.column() < required_column) {
                self.restore(before_fold);
                return;
            }
        }
    }

    /// Port of PyYAML's `scan_plain` in flow context.
    fn scanPlainFlow(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        var pending_spaces: usize = 0;
        var pending_breaks: ?usize = null;
        while (true) {
            if (self.atEof()) return;
            const start = self.pos;
            while (!self.atEof()) {
                const c = self.text[self.pos];
                if (isBlankOrBreak(c)) break;
                if (c == ',' or c == '[' or c == ']' or c == '{' or c == '}') break;
                if (c == ':' and isColonTerminator(self.byteAt(1), false)) break;
                if (c == '#' and self.pos > start and isBlankOrBreak(self.text[self.pos - 1])) break;
                self.bump(1);
            }
            if (self.pos == start) return;

            if (pending_breaks) |breaks| {
                if (breaks == 0) {
                    out.append(self.gpa, ' ') catch return self.oom();
                } else {
                    out.appendNTimes(self.gpa, '\n', breaks) catch return self.oom();
                }
            } else if (pending_spaces > 0) {
                out.appendNTimes(self.gpa, ' ', pending_spaces) catch return self.oom();
            }
            pending_breaks = null;
            pending_spaces = 0;
            out.appendSlice(self.gpa, self.text[start..self.pos]) catch return self.oom();

            const spaces_start = self.pos;
            while (!self.atEof() and self.text[self.pos] == ' ') self.pos += 1;
            pending_spaces = self.pos - spaces_start;
            if (self.atEof() or !isBreakByte(self.text[self.pos])) return;

            const before_fold = self.save();
            self.skipLineBreak();
            var breaks: usize = 0;
            while (!self.atEof()) {
                const c = self.text[self.pos];
                if (c == ' ') {
                    self.pos += 1;
                    continue;
                }
                if (isBreakByte(c)) {
                    self.skipLineBreak();
                    breaks += 1;
                    continue;
                }
                break;
            }
            pending_spaces = 0;
            pending_breaks = breaks;
            if (self.atEof() or self.text[self.pos] == '#' or self.isDocMarker()) {
                self.restore(before_fold);
                return;
            }
        }
    }

    fn scanQuoted(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        if (self.atEof()) return self.fail("unexpected end of document");
        if (self.text[self.pos] == '\'') {
            try self.scanSingleQuoted(out);
        } else {
            try self.scanDoubleQuoted(out);
        }
    }

    fn scanSingleQuoted(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        self.bump(1);
        while (true) {
            if (self.atEof()) return self.fail("unexpected end of a quoted scalar");
            const c = self.text[self.pos];
            if (c == '\'') {
                if (self.byteAt(1) == '\'') {
                    out.append(self.gpa, '\'') catch return self.oom();
                    self.bump(2);
                    continue;
                }
                self.bump(1);
                return;
            }
            if (isBreakByte(c) or isSpaceByte(c)) {
                try self.scanQuotedSpace(out);
                continue;
            }
            const start = self.pos;
            while (!self.atEof()) {
                const ch = self.text[self.pos];
                if (ch == '\'' or isSpaceByte(ch) or isBreakByte(ch)) break;
                self.bump(1);
            }
            out.appendSlice(self.gpa, self.text[start..self.pos]) catch return self.oom();
        }
    }

    fn scanDoubleQuoted(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        self.bump(1);
        while (true) {
            if (self.atEof()) return self.fail("unexpected end of a quoted scalar");
            const c = self.text[self.pos];
            if (c == '"') {
                self.bump(1);
                return;
            }
            if (isBreakByte(c) or isSpaceByte(c)) {
                try self.scanQuotedSpace(out);
                continue;
            }
            if (c == '\\') {
                self.bump(1);
                if (self.atEof()) return self.fail("unexpected end of a quoted scalar");
                const escape = self.text[self.pos];
                if (isBreakByte(escape)) {
                    // An escaped line break is removed together with the
                    // following indentation.
                    self.skipLineBreak();
                    self.skipSpaces();
                    while (!self.atEof() and isBreakByte(self.text[self.pos])) {
                        self.skipLineBreak();
                        out.append(self.gpa, '\n') catch return self.oom();
                        self.skipSpaces();
                    }
                    continue;
                }
                const replacement: ?u21 = switch (escape) {
                    0 => null,
                    '0' => 0,
                    'a' => 0x07,
                    'b' => 0x08,
                    't', '\t' => '\t',
                    'n' => '\n',
                    'v' => 0x0b,
                    'f' => 0x0c,
                    'r' => '\r',
                    'e' => 0x1b,
                    ' ' => ' ',
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'N' => 0x85,
                    '_' => 0xa0,
                    'L' => 0x2028,
                    'P' => 0x2029,
                    else => null,
                };
                if (replacement) |cp| {
                    self.bump(1);
                    try self.appendCodepoint(out, cp);
                    continue;
                }
                const hex_len: usize = switch (escape) {
                    'x' => 2,
                    'u' => 4,
                    'U' => 8,
                    else => return self.fail("found a character that cannot start any token"),
                };
                self.bump(1);
                if (self.pos + hex_len > self.text.len) return self.fail("truncated escape sequence");
                var code: u32 = 0;
                for (self.text[self.pos..][0..hex_len]) |digit| {
                    const value = std.fmt.charToDigit(digit, 16) catch
                        return self.fail("expected a hexadecimal escape sequence");
                    code = code * 16 + value;
                }
                self.bump(hex_len);
                if (code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF)) {
                    return self.fail("invalid code point in an escape sequence");
                }
                try self.appendCodepoint(out, @intCast(code));
                continue;
            }
            const start = self.pos;
            while (!self.atEof()) {
                const ch = self.text[self.pos];
                if (ch == '"' or ch == '\\' or isSpaceByte(ch) or isBreakByte(ch)) break;
                self.bump(1);
            }
            out.appendSlice(self.gpa, self.text[start..self.pos]) catch return self.oom();
        }
    }

    fn appendCodepoint(self: *Parser, out: *std.ArrayList(u8), cp: u21) ParseError!void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buffer) catch
            return self.fail("invalid code point in an escape sequence");
        out.appendSlice(self.gpa, buffer[0..len]) catch return self.oom();
    }

    /// Port of PyYAML's `scan_flow_scalar_spaces`.
    fn scanQuotedSpace(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        const spaces_start = self.pos;
        while (!self.atEof() and self.text[self.pos] == ' ') self.pos += 1;
        const spaces = self.pos - spaces_start;
        if (self.atEof()) return self.fail("found unexpected end of a quoted scalar");
        if (!isBreakByte(self.text[self.pos])) {
            out.appendNTimes(self.gpa, ' ', spaces) catch return self.oom();
            return;
        }
        self.skipLineBreak();
        var breaks: usize = 0;
        while (!self.atEof()) {
            self.skipSpaces();
            if (!isBreakByte(self.text[self.pos])) break;
            self.skipLineBreak();
            breaks += 1;
        }
        if (breaks == 0) {
            out.append(self.gpa, ' ') catch return self.oom();
        } else {
            out.appendNTimes(self.gpa, '\n', breaks) catch return self.oom();
        }
    }

    // --- block scalars -----------------------------------------------------

    const Chomping = enum { clip, strip, keep };

    /// Port of PyYAML's `scan_block_scalar`.
    fn parseBlockScalar(self: *Parser, parent_indent: i64) ParseError!std.ArrayList(u8) {
        const folded = self.text[self.pos] == '>';
        self.bump(1);

        var chomping: Chomping = .clip;
        var increment: ?usize = null;
        var c = self.byteAt(0);
        if (c != null and (c.? == '+' or c.? == '-')) {
            chomping = if (c.? == '+') .keep else .strip;
            self.bump(1);
            c = self.byteAt(0);
            if (c != null and isDigitByte(c.?)) {
                increment = c.? - '0';
                if (increment.? == 0) return self.fail("expected an indentation indicator in the range 1-9");
                self.bump(1);
            }
        } else if (c != null and isDigitByte(c.?)) {
            increment = c.? - '0';
            if (increment.? == 0) return self.fail("expected an indentation indicator in the range 1-9");
            self.bump(1);
            c = self.byteAt(0);
            if (c != null and (c.? == '+' or c.? == '-')) {
                chomping = if (c.? == '+') .keep else .strip;
                self.bump(1);
            }
        }
        c = self.byteAt(0);
        if (c != null and !isBlankOrBreak(c.?)) {
            return self.fail("expected chomping or indentation indicators");
        }
        self.skipSpaces();
        if (!self.atEof() and self.text[self.pos] == '#') self.skipComment();
        if (!self.atLineEnd()) return self.fail("expected a comment or a line break");
        self.skipLineBreak();

        const min_indent: usize = @max(@as(usize, @intCast(parent_indent + 1)), 1);
        var indent: usize = min_indent;
        var breaks: std.ArrayList(u8) = .empty;
        defer breaks.deinit(self.gpa);

        if (increment) |inc| {
            indent = min_indent + inc - 1;
            try self.scanBlockScalarBreaks(indent, &breaks);
        } else {
            var max_indent: usize = 0;
            while (!self.atEof()) {
                const ch = self.text[self.pos];
                if (isSpaceByte(ch)) {
                    self.pos += 1;
                    if (self.column() > max_indent) max_indent = self.column();
                } else if (isBreakByte(ch)) {
                    self.skipLineBreak();
                    breaks.append(self.gpa, '\n') catch return self.oom();
                } else break;
            }
            indent = @max(min_indent, max_indent);
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        var last_line_break: u8 = 0;

        while (!self.atEof() and self.column() == indent) {
            out.appendSlice(self.gpa, breaks.items) catch return self.oom();
            breaks.clearRetainingCapacity();

            const leading_non_space = !isSpaceByte(self.text[self.pos]);
            const start = self.pos;
            while (!self.atEof() and !isBreakByte(self.text[self.pos])) self.pos += 1;
            out.appendSlice(self.gpa, self.text[start..self.pos]) catch return self.oom();

            last_line_break = 0;
            if (!self.atEof()) {
                self.skipLineBreak();
                last_line_break = '\n';
            }
            try self.scanBlockScalarBreaks(indent, &breaks);

            if (!self.atEof() and self.column() == indent) {
                if (folded and last_line_break == '\n' and leading_non_space and
                    !isSpaceByte(self.text[self.pos]))
                {
                    if (breaks.items.len == 0) out.append(self.gpa, ' ') catch return self.oom();
                } else {
                    out.append(self.gpa, last_line_break) catch return self.oom();
                }
            } else break;
        }

        if (chomping != .strip and last_line_break != 0) {
            out.append(self.gpa, last_line_break) catch return self.oom();
        }
        if (chomping == .keep) {
            out.appendSlice(self.gpa, breaks.items) catch return self.oom();
        }
        return out;
    }

    /// Port of PyYAML's `scan_block_scalar_breaks`.
    fn scanBlockScalarBreaks(self: *Parser, indent: usize, breaks: *std.ArrayList(u8)) ParseError!void {
        while (self.column() < indent and !self.atEof() and isSpaceByte(self.text[self.pos])) {
            self.pos += 1;
        }
        while (!self.atEof() and isBreakByte(self.text[self.pos])) {
            self.skipLineBreak();
            breaks.append(self.gpa, '\n') catch return self.oom();
            while (self.column() < indent and !self.atEof() and isSpaceByte(self.text[self.pos])) {
                self.pos += 1;
            }
        }
    }

    // --- flow collections --------------------------------------------------

    fn skipFlowSpace(self: *Parser) void {
        while (!self.atEof()) {
            const c = self.text[self.pos];
            if (isSpaceByte(c)) {
                self.pos += 1;
                continue;
            }
            if (isBreakByte(c)) {
                self.skipLineBreak();
                continue;
            }
            if (c == '#') {
                self.skipComment();
                continue;
            }
            break;
        }
    }

    fn parseFlowNode(self: *Parser) ParseError!Value {
        self.skipFlowSpace();
        if (self.atEof()) return self.fail("unexpected end of a flow collection");
        var tag: Tag = .none;
        try self.parseProperties(&tag, true);
        self.skipFlowSpace();
        if (self.atEof()) return self.fail("expected a node");

        const c = self.text[self.pos];
        if (c == '[') return self.applyTagToNode(tag, try self.parseFlowSequence());
        if (c == '{') return self.applyTagToNode(tag, try self.parseFlowMapping());
        if (c == ']' or c == '}' or c == ',') return self.fail("expected a node");
        if (c == '?' and (self.byteAt(1) == null or isBlankOrBreak(self.byteAt(1).?))) {
            return self.fail("complex mapping keys are not supported");
        }
        if (c == '\'' or c == '"') {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            try self.scanQuoted(&out);
            return self.applyTag(tag, out.items, false);
        }
        if (self.atBlockScalarStart()) return self.fail("block scalars are not allowed in a flow collection");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try self.scanPlainFlow(&out);
        if (out.items.len == 0) return self.fail("expected a node");
        return self.applyTag(tag, out.items, true);
    }

    fn parseFlowSequence(self: *Parser) ParseError!Value {
        self.bump(1); // '['
        var list: Value.List = .empty;
        errdefer {
            for (list.items) |*item| item.deinit(self.gpa);
            list.deinit(self.gpa);
        }
        while (true) {
            self.skipFlowSpace();
            if (self.atEof()) return self.fail("unexpected end of a flow sequence");
            if (self.text[self.pos] == ']') {
                self.bump(1);
                break;
            }

            const value = try self.parseFlowNode();
            self.skipFlowSpace();
            if (!self.atEof() and self.text[self.pos] == ':' and
                (self.byteAt(1) == null or isBlankOrBreak(self.byteAt(1).?) or
                    self.byteAt(1).? == ',' or self.byteAt(1).? == ']'))
            {
                // A single-pair mapping inside a flow sequence: `[a: b]`.
                self.bump(1);
                var map: Value.Map = .empty;
                errdefer {
                    for (map.keys(), map.values()) |key, *item| {
                        self.gpa.free(key);
                        item.deinit(self.gpa);
                    }
                    map.deinit(self.gpa);
                }
                const key = try self.keyFromValue(value);
                self.skipFlowSpace();
                var item_value: Value = .null;
                if (!self.atEof() and self.text[self.pos] != ',' and self.text[self.pos] != ']') {
                    item_value = try self.parseFlowNode();
                }
                map.put(self.gpa, key, item_value) catch {
                    self.gpa.free(key);
                    var v = item_value;
                    v.deinit(self.gpa);
                    return self.oom();
                };
                list.append(self.gpa, .{ .map = map }) catch {
                    for (map.keys(), map.values()) |k, *v| {
                        self.gpa.free(k);
                        v.deinit(self.gpa);
                    }
                    map.deinit(self.gpa);
                    return self.oom();
                };
            } else {
                list.append(self.gpa, value) catch {
                    var v = value;
                    v.deinit(self.gpa);
                    return self.oom();
                };
            }

            self.skipFlowSpace();
            if (self.atEof()) return self.fail("unexpected end of a flow sequence");
            const c = self.text[self.pos];
            if (c == ',') {
                self.bump(1);
                continue;
            }
            if (c == ']') {
                self.bump(1);
                break;
            }
            return self.fail("expected ',' or ']' in a flow sequence");
        }
        return .{ .list = list };
    }

    /// Converts a scalar node used as a mapping key into its source text.
    fn keyFromValue(self: *Parser, value: Value) ParseError![]u8 {
        var copy = value;
        defer copy.deinit(self.gpa);
        return switch (value) {
            .string => |s| self.gpa.dupe(u8, s) catch self.oom(),
            else => self.fail("complex mapping keys are not supported"),
        };
    }

    fn parseFlowMapping(self: *Parser) ParseError!Value {
        self.bump(1); // '{'
        var map: Value.Map = .empty;
        errdefer {
            for (map.keys(), map.values()) |key, *value| {
                self.gpa.free(key);
                value.deinit(self.gpa);
            }
            map.deinit(self.gpa);
        }
        while (true) {
            self.skipFlowSpace();
            if (self.atEof()) return self.fail("unexpected end of a flow mapping");
            if (self.text[self.pos] == '}') {
                self.bump(1);
                break;
            }

            const key_node = try self.parseFlowNode();
            const key = try self.keyFromValue(key_node);
            self.skipFlowSpace();
            var value: Value = .null;
            if (!self.atEof() and self.text[self.pos] == ':') {
                self.bump(1);
                self.skipFlowSpace();
                if (!self.atEof() and self.text[self.pos] != ',' and self.text[self.pos] != '}') {
                    value = try self.parseFlowNode();
                }
            }

            const gop = map.getOrPut(self.gpa, key) catch {
                self.gpa.free(key);
                var v = value;
                v.deinit(self.gpa);
                return self.oom();
            };
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.gpa);
                gop.value_ptr.* = value;
                self.gpa.free(key);
            } else {
                gop.key_ptr.* = key;
                gop.value_ptr.* = value;
            }

            self.skipFlowSpace();
            if (self.atEof()) return self.fail("unexpected end of a flow mapping");
            const c = self.text[self.pos];
            if (c == ',') {
                self.bump(1);
                continue;
            }
            if (c == '}') {
                self.bump(1);
                break;
            }
            return self.fail("expected ',' or '}' in a flow mapping");
        }
        return .{ .map = map };
    }

    fn atBlockScalarStart(self: *Parser) bool {
        if (self.atEof()) return false;
        const c = self.text[self.pos];
        return c == '|' or c == '>';
    }
};

// ---------------------------------------------------------------------------
// Emitter (port of PyYAML's block-style emitter with indent=4, width=80)
// ---------------------------------------------------------------------------

pub const EmitError = error{OutOfMemory};

/// Writes `value` in the same layout PyYAML's
/// `yaml.dump(value, indent=4, default_flow_style=False)` produces.
pub fn emit(gpa: Allocator, w: *Io.Writer, value: Value) EmitError!void {
    var emitter: Emitter = .{ .gpa = gpa, .w = w };
    defer emitter.indents.deinit(gpa);
    try emitter.emitDocument(value);
}

/// `emit` into freshly allocated memory.
pub fn emitAlloc(gpa: Allocator, value: Value) EmitError![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try emit(gpa, &aw.writer, value);
    return aw.toOwnedSlice();
}

const Style = enum { none, plain, single, double, literal, folded };

const Analysis = struct {
    empty: bool = false,
    multiline: bool = false,
    allow_flow_plain: bool = true,
    allow_block_plain: bool = true,
    allow_single_quoted: bool = true,
    allow_double_quoted: bool = true,
    allow_block: bool = true,
};

fn isWsCp(cp: u21) bool {
    return cp == 0 or cp == ' ' or cp == '\t' or cp == '\r' or cp == '\n' or
        cp == 0x85 or cp == 0x2028 or cp == 0x2029;
}

fn isBreakCp(cp: u21) bool {
    return cp == '\n' or cp == 0x85 or cp == 0x2028 or cp == 0x2029;
}

/// Port of PyYAML's `analyze_scalar` (with `allow_unicode=False`).
fn analyzeScalar(cps: []const u21) Analysis {
    var a: Analysis = .{};
    if (cps.len == 0) {
        a.empty = true;
        a.allow_flow_plain = false;
        a.allow_block_plain = true;
        a.allow_single_quoted = true;
        a.allow_double_quoted = true;
        a.allow_block = false;
        return a;
    }

    var block_indicators = false;
    var flow_indicators = false;
    var line_breaks = false;
    var special_characters = false;
    var leading_space = false;
    var leading_break = false;
    var trailing_space = false;
    var trailing_break = false;
    var break_space = false;
    var space_break = false;

    if (cps.len >= 3 and cps[0] == '-' and cps[1] == '-' and cps[2] == '-') {
        block_indicators = true;
        flow_indicators = true;
    }
    if (cps.len >= 3 and cps[0] == '.' and cps[1] == '.' and cps[2] == '.') {
        block_indicators = true;
        flow_indicators = true;
    }

    var preceded_by_whitespace = true;
    var followed_by_whitespace = cps.len == 1 or isWsCp(cps[1]);
    var previous_space = false;
    var previous_break = false;

    for (cps, 0..) |ch, index| {
        if (index == 0) {
            switch (ch) {
                '#', ',', '[', ']', '{', '}', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' => {
                    flow_indicators = true;
                    block_indicators = true;
                },
                '?', ':' => {
                    flow_indicators = true;
                    if (followed_by_whitespace) block_indicators = true;
                },
                '-' => if (followed_by_whitespace) {
                    flow_indicators = true;
                    block_indicators = true;
                },
                else => {},
            }
        } else {
            switch (ch) {
                ',', '?', '[', ']', '{', '}' => flow_indicators = true,
                ':' => {
                    flow_indicators = true;
                    if (followed_by_whitespace) block_indicators = true;
                },
                '#' => if (preceded_by_whitespace) {
                    flow_indicators = true;
                    block_indicators = true;
                },
                else => {},
            }
        }

        if (isBreakCp(ch)) line_breaks = true;
        if (ch != '\n' and !(ch >= 0x20 and ch <= 0x7E)) special_characters = true;

        if (ch == ' ') {
            if (index == 0) leading_space = true;
            if (index == cps.len - 1) trailing_space = true;
            if (previous_break) break_space = true;
            previous_space = true;
            previous_break = false;
        } else if (isBreakCp(ch)) {
            if (index == 0) leading_break = true;
            if (index == cps.len - 1) trailing_break = true;
            if (previous_space) space_break = true;
            previous_space = false;
            previous_break = true;
        } else {
            previous_space = false;
            previous_break = false;
        }

        preceded_by_whitespace = isWsCp(ch);
        // PyYAML increments `index` before this check, so it looks two code
        // points ahead.
        followed_by_whitespace = index + 2 >= cps.len or isWsCp(cps[index + 2]);
    }

    if (leading_space or leading_break or trailing_space or trailing_break) {
        a.allow_flow_plain = false;
        a.allow_block_plain = false;
    }
    if (trailing_space) a.allow_block = false;
    if (break_space) {
        a.allow_flow_plain = false;
        a.allow_block_plain = false;
        a.allow_single_quoted = false;
    }
    if (space_break or special_characters) {
        a.allow_flow_plain = false;
        a.allow_block_plain = false;
        a.allow_single_quoted = false;
        a.allow_block = false;
    }
    if (line_breaks) {
        a.allow_flow_plain = false;
        a.allow_block_plain = false;
    }
    if (flow_indicators) a.allow_flow_plain = false;
    if (block_indicators) a.allow_block_plain = false;
    a.multiline = line_breaks;
    return a;
}

/// Decodes UTF-8 into code points. Bytes that are not part of a valid UTF-8
/// sequence are mapped to the code points of the same value (this can only
/// happen for `Value.binary` used as a string, which the parser never does).
fn decodeCodepoints(gpa: Allocator, text: []const u8) EmitError![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(gpa);
    out.ensureTotalCapacity(gpa, text.len) catch return error.OutOfMemory;
    var view = std.unicode.Utf8View.init(text) catch {
        for (text) |b| out.appendAssumeCapacity(b);
        return out.toOwnedSlice(gpa) catch error.OutOfMemory;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| out.appendAssumeCapacity(cp);
    return out.toOwnedSlice(gpa) catch error.OutOfMemory;
}

const Emitter = struct {
    gpa: Allocator,
    w: *Io.Writer,
    best_indent: usize = 4,
    best_width: usize = 80,
    column: usize = 0,
    whitespace: bool = true,
    indention: bool = true,
    indent: ?usize = null,
    indents: std.ArrayList(?usize) = .empty,
    root_context: bool = false,
    sequence_context: bool = false,
    mapping_context: bool = false,
    simple_key_context: bool = false,
    open_ended: bool = false,

    fn writeAll(self: *Emitter, bytes: []const u8) EmitError!void {
        self.w.writeAll(bytes) catch return error.OutOfMemory;
    }

    fn writeByte(self: *Emitter, byte: u8) EmitError!void {
        self.w.writeByte(byte) catch return error.OutOfMemory;
    }

    fn emitDocument(self: *Emitter, value: Value) EmitError!void {
        try self.emitNode(value, .{ .root = true });
        try self.writeIndent();
        if (self.open_ended) {
            try self.writeIndicator("...", true, false, false);
            try self.writeLineBreak();
        }
    }

    fn writeLineBreak(self: *Emitter) EmitError!void {
        try self.writeByte('\n');
        self.column = 0;
        self.whitespace = true;
        self.indention = true;
    }

    fn writeIndent(self: *Emitter) EmitError!void {
        const indent = self.indent orelse 0;
        if (!self.indention or self.column > indent or
            (self.column == indent and !self.whitespace))
        {
            try self.writeLineBreak();
        }
        if (self.column < indent) {
            self.whitespace = true;
            while (self.column < indent) : (self.column += 1) try self.writeByte(' ');
        }
    }

    fn writeIndicator(
        self: *Emitter,
        indicator: []const u8,
        need_whitespace: bool,
        whitespace: bool,
        indention: bool,
    ) EmitError!void {
        if (!self.whitespace and need_whitespace) {
            try self.writeByte(' ');
            self.column += 1;
        }
        try self.writeAll(indicator);
        self.whitespace = whitespace;
        self.indention = self.indention and indention;
        self.column += indicator.len;
        self.open_ended = false;
    }

    fn increaseIndent(self: *Emitter, flow: bool, indentless: bool) EmitError!void {
        self.indents.append(self.gpa, self.indent) catch return error.OutOfMemory;
        if (self.indent == null) {
            self.indent = if (flow) self.best_indent else 0;
        } else if (!indentless) {
            self.indent = self.indent.? + self.best_indent;
        }
    }

    fn decreaseIndent(self: *Emitter) void {
        self.indent = self.indents.pop().?;
    }

    const Contexts = struct {
        root: bool = false,
        sequence: bool = false,
        mapping: bool = false,
        simple_key: bool = false,
    };

    fn emitNode(self: *Emitter, value: Value, contexts: Contexts) EmitError!void {
        self.root_context = contexts.root;
        self.sequence_context = contexts.sequence;
        self.mapping_context = contexts.mapping;
        self.simple_key_context = contexts.simple_key;

        switch (value) {
            .list => |list| {
                if (list.items.len == 0) {
                    // PyYAML writes empty collections in flow style.
                    try self.writeIndicator("[]", true, true, false);
                } else {
                    try self.emitBlockSequence(list.items);
                }
            },
            .map => |map| {
                if (map.count() == 0) {
                    try self.writeIndicator("{}", true, true, false);
                } else {
                    try self.emitBlockMapping(map);
                }
            },
            else => try self.emitScalar(value),
        }
    }

    fn emitBlockSequence(self: *Emitter, items: []const Value) EmitError!void {
        const indentless = self.mapping_context and !self.indention;
        try self.increaseIndent(false, indentless);
        for (items) |item| {
            try self.writeIndent();
            try self.writeIndicator("-", true, false, true);
            try self.emitNode(item, .{ .sequence = true });
        }
        self.decreaseIndent();
    }

    fn emitBlockMapping(self: *Emitter, map: Value.Map) EmitError!void {
        try self.increaseIndent(false, false);

        const keys = map.keys();
        const sorted = self.gpa.alloc([]const u8, keys.len) catch return error.OutOfMemory;
        defer self.gpa.free(sorted);
        @memcpy(sorted, keys);
        std.mem.sort([]const u8, sorted, {}, lessThanString);

        for (sorted) |key| {
            const value = map.get(key).?;
            try self.writeIndent();
            if (self.isSimpleKey(key)) {
                try self.emitNode(.{ .string = key }, .{ .mapping = true, .simple_key = true });
                try self.writeIndicator(":", false, false, false);
                try self.emitNode(value, .{ .mapping = true });
            } else {
                try self.writeIndicator("?", true, false, true);
                try self.emitNode(.{ .string = key }, .{ .mapping = true });
                try self.writeIndent();
                try self.writeIndicator(":", true, false, true);
                try self.emitNode(value, .{ .mapping = true });
            }
        }
        self.decreaseIndent();
    }

    fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// Port of PyYAML's `check_simple_key` for a string key: the prepared tag
    /// (`!!str`, 5 bytes) plus the code point count of the scalar must stay
    /// below 128, and the scalar must not be empty or multiline.
    fn isSimpleKey(self: *Emitter, key: []const u8) bool {
        _ = self;
        if (key.len == 0) return false;
        if (std.mem.findAny(u8, key, "\r\n") != null) return false;
        const points = std.unicode.utf8CountCodepoints(key) catch key.len;
        return 5 + points < 128;
    }

    fn emitScalar(self: *Emitter, value: Value) EmitError!void {
        var buffer: [400]u8 = undefined;
        switch (value) {
            .binary => |blob| {
                const encoded = try self.base64Lines(blob);
                defer self.gpa.free(encoded);
                try self.increaseIndent(true, false);
                try self.writeScalar(encoded, false, .literal, true);
                self.decreaseIndent();
                return;
            },
            else => {},
        }

        const text: []const u8 = switch (value) {
            .string => |s| s,
            .binary => unreachable,
            .integer => |i| std.fmt.bufPrint(&buffer, "{d}", .{i}) catch unreachable,
            .float => |f| formatPyFloat(&buffer, f),
            .boolean => |b| if (b) "true" else "false",
            .null => "null",
            .list, .map => unreachable,
        };
        const implicit_plain = value != .string or resolvesToString(text);
        try self.increaseIndent(true, false);
        try self.writeScalar(text, implicit_plain, .none, false);
        self.decreaseIndent();
    }

    fn writeScalar(self: *Emitter, text: []const u8, implicit_plain: bool, forced: Style, binary_tag: bool) EmitError!void {
        const cps = try decodeCodepoints(self.gpa, text);
        defer self.gpa.free(cps);
        const analysis = analyzeScalar(cps);
        const style = self.chooseScalarStyle(analysis, implicit_plain, forced);

        if (binary_tag) {
            // The `!!binary` tag is written before the scalar itself.
            try self.writeIndicator("!!binary", true, false, false);
        }

        const split = !self.simple_key_context;
        switch (style) {
            .plain => try self.writePlain(cps, split),
            .single => try self.writeSingleQuoted(cps, split),
            .double => try self.writeDoubleQuoted(cps, split),
            .literal => try self.writeLiteral(cps),
            .folded => try self.writeFolded(cps),
            .none => unreachable,
        }
    }

    /// Port of PyYAML's `choose_scalar_style` (block style only, so
    /// `flow_level` is always 0).
    fn chooseScalarStyle(self: *Emitter, analysis: Analysis, implicit_plain: bool, forced: Style) Style {
        if (forced == .double) return .double;
        if (forced == .none and implicit_plain) {
            const blocked = self.simple_key_context and (analysis.empty or analysis.multiline);
            if (!blocked and analysis.allow_block_plain) return .plain;
        }
        if ((forced == .literal or forced == .folded) and !self.simple_key_context and analysis.allow_block) {
            return forced;
        }
        if ((forced == .none or forced == .single) and analysis.allow_single_quoted and
            !(self.simple_key_context and analysis.multiline))
        {
            return .single;
        }
        return .double;
    }

    fn writeCodepoints(self: *Emitter, cps: []const u21) EmitError!void {
        var buffer: [4]u8 = undefined;
        for (cps) |cp| {
            const len = std.unicode.utf8Encode(cp, &buffer) catch
                // Cannot happen: the parser rejects invalid UTF-8 and all
                // escapes are validated.
                return error.OutOfMemory;
            try self.writeAll(buffer[0..len]);
        }
    }

    fn writePlain(self: *Emitter, cps: []const u21, split: bool) EmitError!void {
        if (self.root_context) self.open_ended = true;
        if (cps.len == 0) return;
        if (!self.whitespace) {
            try self.writeByte(' ');
            self.column += 1;
        }
        self.whitespace = false;
        self.indention = false;

        var spaces = false;
        var breaks = false;
        var start: usize = 0;
        var end: usize = 0;
        while (end <= cps.len) : (end += 1) {
            const ch: ?u21 = if (end < cps.len) cps[end] else null;
            if (spaces) {
                if (ch == null or ch.? != ' ') {
                    if (end == start + 1 and self.column > self.best_width and split) {
                        try self.writeIndent();
                        self.whitespace = false;
                        self.indention = false;
                    } else {
                        try self.writeCodepoints(cps[start..end]);
                        self.column += end - start;
                    }
                    start = end;
                }
            } else if (breaks) {
                if (ch == null or !isBreakCp(ch.?)) {
                    if (cps[start] == '\n') try self.writeLineBreak();
                    var i = start;
                    while (i < end) : (i += 1) try self.writeLineBreak();
                    try self.writeIndent();
                    self.whitespace = false;
                    self.indention = false;
                    start = end;
                }
            } else {
                if (ch == null or ch.? == ' ' or isBreakCp(ch.?)) {
                    try self.writeCodepoints(cps[start..end]);
                    self.column += end - start;
                    start = end;
                }
            }
            if (ch) |cp| {
                spaces = cp == ' ';
                breaks = isBreakCp(cp);
            }
        }
    }

    fn writeSingleQuoted(self: *Emitter, cps: []const u21, split: bool) EmitError!void {
        try self.writeIndicator("'", true, false, false);

        var spaces = false;
        var breaks = false;
        var start: usize = 0;
        var end: usize = 0;
        while (end <= cps.len) : (end += 1) {
            const ch: ?u21 = if (end < cps.len) cps[end] else null;
            if (spaces) {
                if (ch == null or ch.? != ' ') {
                    if (end == start + 1 and self.column > self.best_width and split and
                        start != 0 and end != cps.len)
                    {
                        try self.writeIndent();
                    } else {
                        try self.writeCodepoints(cps[start..end]);
                        self.column += end - start;
                    }
                    start = end;
                }
            } else if (breaks) {
                if (ch == null or !isBreakCp(ch.?)) {
                    if (cps[start] == '\n') try self.writeLineBreak();
                    var i = start;
                    while (i < end) : (i += 1) try self.writeLineBreak();
                    try self.writeIndent();
                    start = end;
                }
            } else {
                if (ch == null or ch.? == ' ' or isBreakCp(ch.?) or ch.? == '\'') {
                    try self.writeCodepoints(cps[start..end]);
                    self.column += end - start;
                    start = end;
                }
            }
            if (ch != null and ch.? == '\'') {
                try self.writeAll("''");
                self.column += 2;
                start = end + 1;
            }
            if (ch) |cp| {
                spaces = cp == ' ';
                breaks = isBreakCp(cp);
            }
        }
        try self.writeIndicator("'", false, false, false);
    }

    fn writeDoubleQuoted(self: *Emitter, cps: []const u21, split: bool) EmitError!void {
        try self.writeIndicator("\"", true, false, false);

        var start: usize = 0;
        var end: usize = 0;
        while (end <= cps.len) : (end += 1) {
            const ch: ?u21 = if (end < cps.len) cps[end] else null;
            const needs_escape = ch == null or ch.? == '"' or ch.? == '\\' or
                ch.? == 0x85 or ch.? == 0x2028 or ch.? == 0x2029 or ch.? == 0xFEFF or
                !(ch.? >= 0x20 and ch.? <= 0x7E);
            if (needs_escape) {
                if (start < end) {
                    try self.writeCodepoints(cps[start..end]);
                    self.column += end - start;
                    start = end;
                }
                if (ch) |cp| {
                    var buffer: [10]u8 = undefined;
                    const escaped = escapeCodepoint(&buffer, cp);
                    try self.writeAll(escaped);
                    self.column += escaped.len;
                    start = end + 1;
                }
            }
            const remaining: isize = @as(isize, @intCast(end)) - @as(isize, @intCast(start));
            if (end > 0 and end + 1 < cps.len and
                (ch == null or ch.? == ' ' or start >= end) and
                @as(isize, @intCast(self.column)) + remaining > @as(isize, @intCast(self.best_width)) and split)
            {
                // Python slices clamp: `text[start:end]` is empty when
                // `start >= end`.
                if (start < end) {
                    try self.writeCodepoints(cps[start..end]);
                    self.column += end - start;
                    start = end;
                }
                try self.writeByte('\\');
                self.column += 1;
                try self.writeIndent();
                self.whitespace = false;
                self.indention = false;
                if (cps[start] == ' ') {
                    try self.writeByte('\\');
                    self.column += 1;
                }
            }
        }
        try self.writeIndicator("\"", false, false, false);
    }

    fn escapeCodepoint(buffer: *[10]u8, cp: u21) []const u8 {
        const simple: ?u8 = switch (cp) {
            0 => '0',
            0x07 => 'a',
            0x08 => 'b',
            '\t' => 't',
            '\n' => 'n',
            0x0b => 'v',
            0x0c => 'f',
            '\r' => 'r',
            0x1b => 'e',
            '"' => '"',
            '\\' => '\\',
            0x85 => 'N',
            0xa0 => '_',
            0x2028 => 'L',
            0x2029 => 'P',
            else => null,
        };
        if (simple) |c| {
            buffer[0] = '\\';
            buffer[1] = c;
            return buffer[0..2];
        }
        const hex = "0123456789ABCDEF";
        if (cp <= 0xFF) {
            buffer[0] = '\\';
            buffer[1] = 'x';
            buffer[2] = hex[(cp >> 4) & 0xF];
            buffer[3] = hex[cp & 0xF];
            return buffer[0..4];
        }
        if (cp <= 0xFFFF) {
            buffer[0] = '\\';
            buffer[1] = 'u';
            buffer[2] = hex[(cp >> 12) & 0xF];
            buffer[3] = hex[(cp >> 8) & 0xF];
            buffer[4] = hex[(cp >> 4) & 0xF];
            buffer[5] = hex[cp & 0xF];
            return buffer[0..6];
        }
        const wide: u32 = cp;
        buffer[0] = '\\';
        buffer[1] = 'U';
        buffer[2] = hex[(wide >> 28) & 0xF];
        buffer[3] = hex[(wide >> 24) & 0xF];
        buffer[4] = hex[(wide >> 20) & 0xF];
        buffer[5] = hex[(wide >> 16) & 0xF];
        buffer[6] = hex[(wide >> 12) & 0xF];
        buffer[7] = hex[(wide >> 8) & 0xF];
        buffer[8] = hex[(wide >> 4) & 0xF];
        buffer[9] = hex[wide & 0xF];
        return buffer[0..10];
    }

    /// Port of `determine_block_hints`.
    fn blockHints(cps: []const u21, buffer: *[3]u8) []const u8 {
        var n: usize = 0;
        if (cps.len > 0) {
            if (cps[0] == ' ' or isBreakCp(cps[0])) {
                buffer[n] = '4'; // str(best_indent)
                n += 1;
            }
            if (!isBreakCp(cps[cps.len - 1])) {
                buffer[n] = '-';
                n += 1;
            } else if (cps.len == 1 or isBreakCp(cps[cps.len - 2])) {
                buffer[n] = '+';
                n += 1;
            }
        }
        return buffer[0..n];
    }

    fn writeBlockHeader(self: *Emitter, indicator: u8, hints: []const u8) EmitError!void {
        var buffer: [4]u8 = undefined;
        buffer[0] = indicator;
        @memcpy(buffer[1..][0..hints.len], hints);
        try self.writeIndicator(buffer[0 .. 1 + hints.len], true, false, false);
        if (hints.len > 0 and hints[hints.len - 1] == '+') self.open_ended = true;
        try self.writeLineBreak();
    }

    fn writeLiteral(self: *Emitter, cps: []const u21) EmitError!void {
        var hint_buffer: [3]u8 = undefined;
        const hints = blockHints(cps, &hint_buffer);
        try self.writeBlockHeader('|', hints);

        var breaks = true;
        var start: usize = 0;
        var end: usize = 0;
        while (end <= cps.len) : (end += 1) {
            const ch: ?u21 = if (end < cps.len) cps[end] else null;
            if (breaks) {
                if (ch == null or !isBreakCp(ch.?)) {
                    var i = start;
                    while (i < end) : (i += 1) try self.writeLineBreak();
                    if (ch != null) try self.writeIndent();
                    start = end;
                }
            } else {
                if (ch == null or isBreakCp(ch.?)) {
                    try self.writeCodepoints(cps[start..end]);
                    self.column += end - start;
                    if (ch == null) try self.writeLineBreak();
                    start = end;
                }
            }
            if (ch) |cp| breaks = isBreakCp(cp);
        }
    }

    fn writeFolded(self: *Emitter, cps: []const u21) EmitError!void {
        var hint_buffer: [3]u8 = undefined;
        const hints = blockHints(cps, &hint_buffer);
        try self.writeBlockHeader('>', hints);

        var leading_space = true;
        var spaces = false;
        var breaks = true;
        var start: usize = 0;
        var end: usize = 0;
        while (end <= cps.len) : (end += 1) {
            const ch: ?u21 = if (end < cps.len) cps[end] else null;
            if (breaks) {
                if (ch == null or !isBreakCp(ch.?)) {
                    if (!leading_space and ch != null and ch.? != ' ' and cps[start] == '\n') {
                        try self.writeLineBreak();
                    }
                    leading_space = ch != null and ch.? == ' ';
                    var i = start;
                    while (i < end) : (i += 1) try self.writeLineBreak();
                    if (ch != null) try self.writeIndent();
                    start = end;
                }
            } else if (spaces) {
                if (ch == null or ch.? != ' ') {
                    if (end == start + 1 and self.column > self.best_width) {
                        try self.writeIndent();
                    } else {
                        try self.writeCodepoints(cps[start..end]);
                        self.column += end - start;
                    }
                    start = end;
                }
            } else {
                if (ch == null or ch.? == ' ' or isBreakCp(ch.?)) {
                    try self.writeCodepoints(cps[start..end]);
                    self.column += end - start;
                    if (ch == null) try self.writeLineBreak();
                    start = end;
                }
            }
            if (ch) |cp| {
                breaks = isBreakCp(cp);
                spaces = cp == ' ';
            }
        }
    }

    /// base64-encodes `data` the way `base64.encodebytes` does: 76 characters
    /// per line, each line terminated by `\n`.
    fn base64Lines(self: *Emitter, data: []const u8) EmitError![]u8 {
        const size = std.base64.standard.Encoder.calcSize(data.len);
        const encoded = self.gpa.alloc(u8, size) catch return error.OutOfMemory;
        defer self.gpa.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, data);

        const line_width = 76;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        var i: usize = 0;
        while (i < encoded.len) : (i += line_width) {
            out.appendSlice(self.gpa, encoded[i..@min(i + line_width, encoded.len)]) catch
                return error.OutOfMemory;
            out.append(self.gpa, '\n') catch return error.OutOfMemory;
        }
        return out.toOwnedSlice(self.gpa) catch error.OutOfMemory;
    }
};

/// Formats a float the way PyYAML writes it: `repr()` (shortest round-trip) in
/// fixed notation when the decimal exponent is in [-4, 15] and in scientific
/// notation otherwise, with `.0` added to integral scientific mantissas.
/// `buffer` must hold at least 64 bytes.
fn formatPyFloat(buffer: []u8, value: f64) []const u8 {
    if (std.math.isNan(value)) return ".nan";
    if (std.math.isInf(value)) return if (value < 0) "-.inf" else ".inf";

    // Shortest round-trip digits in scientific form, e.g. "-1.2345e16".
    var sci_buffer: [53]u8 = undefined;
    const sci = std.fmt.float.render(&sci_buffer, value, .{ .mode = .scientific }) catch
        return ".nan";

    var negative = false;
    var rest = sci;
    if (rest.len > 0 and rest[0] == '-') {
        negative = true;
        rest = rest[1..];
    }
    const e_index = std.mem.findScalar(u8, rest, 'e') orelse return ".nan";
    const mantissa = rest[0..e_index];
    const exponent = std.fmt.parseInt(i32, rest[e_index + 1 ..], 10) catch return ".nan";

    var digits_buffer: [32]u8 = undefined;
    var digits_len: usize = 0;
    for (mantissa) |c| {
        if (c == '.') continue;
        if (digits_len == digits_buffer.len) return ".nan";
        digits_buffer[digits_len] = c;
        digits_len += 1;
    }
    const digits = digits_buffer[0..digits_len];

    var n: usize = 0;
    if (negative) {
        buffer[n] = '-';
        n += 1;
    }
    if (exponent >= -4 and exponent < 16) {
        if (exponent >= 0) {
            const int_digits: usize = @intCast(exponent + 1);
            if (digits.len <= int_digits) {
                @memcpy(buffer[n..][0..digits.len], digits);
                n += digits.len;
                var zeros = int_digits - digits.len;
                while (zeros > 0) : (zeros -= 1) {
                    buffer[n] = '0';
                    n += 1;
                }
                buffer[n] = '.';
                buffer[n + 1] = '0';
                n += 2;
            } else {
                @memcpy(buffer[n..][0..int_digits], digits[0..int_digits]);
                n += int_digits;
                buffer[n] = '.';
                n += 1;
                const frac = digits[int_digits..];
                @memcpy(buffer[n..][0..frac.len], frac);
                n += frac.len;
            }
        } else {
            buffer[n] = '0';
            buffer[n + 1] = '.';
            n += 2;
            var zeros: i32 = -exponent - 1;
            while (zeros > 0) : (zeros -= 1) {
                buffer[n] = '0';
                n += 1;
            }
            @memcpy(buffer[n..][0..digits.len], digits);
            n += digits.len;
        }
    } else {
        buffer[n] = digits[0];
        n += 1;
        buffer[n] = '.';
        n += 1;
        if (digits.len > 1) {
            @memcpy(buffer[n..][0 .. digits.len - 1], digits[1..]);
            n += digits.len - 1;
        } else {
            buffer[n] = '0';
            n += 1;
        }
        buffer[n] = 'e';
        n += 1;
        const magnitude: u32 = @intCast(if (exponent < 0) -exponent else exponent);
        buffer[n] = if (exponent < 0) '-' else '+';
        n += 1;
        var exp_digits: [8]u8 = undefined;
        var exp_len: usize = 0;
        var mag = magnitude;
        while (mag > 0) : (mag /= 10) {
            exp_digits[exp_len] = '0' + @as(u8, @intCast(mag % 10));
            exp_len += 1;
        }
        if (exp_len < 2) {
            exp_digits[exp_len] = '0';
            exp_len += 1;
        }
        var i = exp_len;
        while (i > 0) {
            i -= 1;
            buffer[n] = exp_digits[i];
            n += 1;
        }
    }
    return buffer[0..n];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn freeValue(gpa: Allocator, value: Value) void {
    var copy = value;
    copy.deinit(gpa);
}

fn expectParseError(text: []const u8, expected_line: usize) !void {
    var info: ErrorInfo = .{};
    const result = parse(testing.allocator, text, &info);
    try testing.expectError(error.SyntaxError, result);
    try testing.expectEqual(expected_line, info.line);
}

test "parse the built-in options.yaml" {
    const text = @embedFile("data/options.yaml");
    var info: ErrorInfo = .{};
    const value = parse(testing.allocator, text, &info) catch |err| {
        std.debug.print("parse error at line {d}: {s}\n", .{ info.line, info.message });
        return err;
    };
    defer freeValue(testing.allocator, value);

    try testing.expectEqual(Value.Kind.map, value.kind());
    try testing.expectEqual(@as(i64, 1000), value.get("basic").?.get("max_undo").?.integer);
    try testing.expectEqual(false, value.get("basic").?.get("vim_mode").?.boolean);
    try testing.expectEqualStrings(
        "Test テスト\n0123456789",
        value.get("styles").?.get("preview_test_text").?.string,
    );
    try testing.expectEqualStrings("grid.png", value.get("styles").?.get("preview_background").?.string);

    const log_levels = value.get("basic").?.get("log_levels").?.list.items;
    try testing.expectEqual(@as(usize, 4), log_levels.len);
    try testing.expectEqualStrings("error", log_levels[0].string);
    try testing.expectEqualStrings("cmd-echo", log_levels[3].string);

    const visibility = value.get("gui").?.get("visibility").?;
    try testing.expectEqual(false, visibility.get("console-container").?.boolean);
    try testing.expectEqual(true, visibility.get("note-editor").?.boolean);
    try testing.expectEqual(true, visibility.get("video-controller").?.boolean);

    try testing.expectEqual(@as(usize, 0), value.get("gui").?.get("console_history").?.list.items.len);
    try testing.expectEqual(@as(usize, 0), value.get("gui").?.get("grid_columns").?.map.count());
    try testing.expectEqual(@as(i64, 1), value.get("search").?.get("mode").?.integer);
    try testing.expectEqual(@as(i64, 15), value.get("subs").?.get("max_characters_per_second").?.integer);
    try testing.expectEqual(@as(i64, 2000), value.get("subs").?.get("default_duration").?.integer);
    try testing.expectEqual(@as(i64, 65), value.get("video").?.get("subs_sync_interval").?.integer);
    try testing.expectEqual(true, value.get("video").?.get("sync_pos_to_selection").?.boolean);
    try testing.expectEqualStrings("full", value.get("view").?.get("current").?.string);
    try testing.expectEqualStrings("dynamic", value.get("audio").?.get("auto_view_style").?.string);
    try testing.expectEqual(true, value.get("audio").?.get("auto_sel_subtitle").?.boolean);
    try testing.expectEqualStrings("en", value.get("gui").?.get("spell_check").?.string);
    try testing.expectEqualStrings("system-light", value.get("gui").?.get("current_theme").?.string);
}

test "emit the built-in options tree exactly like PyYAML" {
    const expected = @embedFile("testdata/pyyaml/options_dump.yaml");
    const value = try parse(testing.allocator, @embedFile("data/options.yaml"), null);
    defer freeValue(testing.allocator, value);

    const actual = try emitAlloc(testing.allocator, value);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "parse scalars, sequences and flow collections" {
    const text =
        \\# a comment
        \\plain: hello world
        \\number: 42
        \\negative: -7
        \\with_underscores: 1_000
        \\hex: 0x1f
        \\octal: 012
        \\binary_number: 0b1010
        \\sexagesimal: 1:30
        \\float: 1.5
        \\exp: 1.5e+10
        \\not_exp: 1e5
        \\truthy: yes
        \\falsy: Off
        \\nothing: ~
        \\empty:
        \\quoted: "a\tb"
        \\single: 'it''s'
        \\flow_seq: [1, two, "three", [4]]
        \\flow_map: {a: 1, "b": 2}
        \\multiline_flow: {x: 1,
        \\  y: 2}
        \\single_pair: [a: b]
        \\list:
        \\- one
        \\- two
        \\-
        \\  - nested
        \\- key: value
        \\  other: 3
        \\
    ;
    var info: ErrorInfo = .{};
    const value = parse(testing.allocator, text, &info) catch |err| {
        std.debug.print("parse error at line {d}: {s}\n", .{ info.line, info.message });
        return err;
    };
    defer freeValue(testing.allocator, value);

    try testing.expectEqualStrings("hello world", value.get("plain").?.string);
    try testing.expectEqual(@as(i64, 42), value.get("number").?.integer);
    try testing.expectEqual(@as(i64, -7), value.get("negative").?.integer);
    try testing.expectEqual(@as(i64, 1000), value.get("with_underscores").?.integer);
    try testing.expectEqual(@as(i64, 31), value.get("hex").?.integer);
    try testing.expectEqual(@as(i64, 10), value.get("octal").?.integer);
    try testing.expectEqual(@as(i64, 10), value.get("binary_number").?.integer);
    try testing.expectEqual(@as(i64, 90), value.get("sexagesimal").?.integer);
    try testing.expectEqual(@as(f64, 1.5), value.get("float").?.float);
    try testing.expectEqual(@as(f64, 1.5e10), value.get("exp").?.float);
    // PyYAML requires a signed exponent for floats, so `1e5` is a string.
    try testing.expectEqualStrings("1e5", value.get("not_exp").?.string);
    try testing.expectEqual(true, value.get("truthy").?.boolean);
    try testing.expectEqual(false, value.get("falsy").?.boolean);
    try testing.expectEqual(Value.Kind.null, value.get("nothing").?.kind());
    try testing.expectEqual(Value.Kind.null, value.get("empty").?.kind());
    try testing.expectEqualStrings("a\tb", value.get("quoted").?.string);
    try testing.expectEqualStrings("it's", value.get("single").?.string);

    const seq = value.get("flow_seq").?.list.items;
    try testing.expectEqual(@as(usize, 4), seq.len);
    try testing.expectEqual(@as(i64, 1), seq[0].integer);
    try testing.expectEqualStrings("two", seq[1].string);
    try testing.expectEqualStrings("three", seq[2].string);
    try testing.expectEqual(@as(i64, 4), seq[3].list.items[0].integer);

    const fmap = value.get("flow_map").?.map;
    try testing.expectEqual(@as(usize, 2), fmap.count());
    try testing.expectEqual(@as(i64, 1), fmap.get("a").?.integer);
    try testing.expectEqual(@as(i64, 2), fmap.get("b").?.integer);
    try testing.expectEqual(@as(i64, 2), value.get("multiline_flow").?.get("y").?.integer);

    const pair = value.get("single_pair").?.list.items;
    try testing.expectEqual(@as(usize, 1), pair.len);
    try testing.expectEqualStrings("b", pair[0].get("a").?.string);

    const list = value.get("list").?.list.items;
    try testing.expectEqual(@as(usize, 4), list.len);
    try testing.expectEqualStrings("one", list[0].string);
    // `-` with an indented block on the following lines is a nested node.
    try testing.expectEqualStrings("nested", list[2].list.items[0].string);
    try testing.expectEqualStrings("value", list[3].get("key").?.string);
    try testing.expectEqual(@as(i64, 3), list[3].get("other").?.integer);
}

test "parse block scalars" {
    const text =
        \\literal: |
        \\  line one
        \\  line two
        \\folded: >
        \\  folded one
        \\  folded two
        \\strip: |-
        \\  no trailing newline
        \\keep: |+
        \\  keep
        \\
        \\
        \\indent: |2
        \\   indented
        \\after: 1
        \\
    ;
    var info: ErrorInfo = .{};
    const value = parse(testing.allocator, text, &info) catch |err| {
        std.debug.print("parse error at line {d}: {s}\n", .{ info.line, info.message });
        return err;
    };
    defer freeValue(testing.allocator, value);

    try testing.expectEqualStrings("line one\nline two\n", value.get("literal").?.string);
    try testing.expectEqualStrings("folded one folded two\n", value.get("folded").?.string);
    try testing.expectEqualStrings("no trailing newline", value.get("strip").?.string);
    // Two blank lines after the last content line: one is the line break, the
    // other is kept.
    try testing.expectEqualStrings("keep\n\n\n", value.get("keep").?.string);
    try testing.expectEqualStrings(" indented\n", value.get("indent").?.string);
    try testing.expectEqual(@as(i64, 1), value.get("after").?.integer);
}

test "parse multiline plain and quoted scalars" {
    const text =
        \\plain: one
        \\  two
        \\  three
        \\blank: one
        \\
        \\  two
        \\folded_single: 'a
        \\  b'
        \\folded_double: "a
        \\  b"
        \\escaped: "a\
        \\  b"
        \\dash: x
        \\ - y
        \\own_line:
        \\  value here
        \\  continues
        \\
    ;
    const value = try parse(testing.allocator, text, null);
    defer freeValue(testing.allocator, value);

    try testing.expectEqualStrings("one two three", value.get("plain").?.string);
    try testing.expectEqualStrings("one\ntwo", value.get("blank").?.string);
    try testing.expectEqualStrings("a b", value.get("folded_single").?.string);
    try testing.expectEqualStrings("a b", value.get("folded_double").?.string);
    try testing.expectEqualStrings("ab", value.get("escaped").?.string);
    try testing.expectEqualStrings("x - y", value.get("dash").?.string);
    try testing.expectEqualStrings("value here continues", value.get("own_line").?.string);
}

test "parse !!binary" {
    const text =
        \\blob: !!binary |
        \\  AP8AAAEAAAD9////AAAAAAIAAAAA
        \\empty: !!binary ""
        \\
    ;
    const value = try parse(testing.allocator, text, null);
    defer freeValue(testing.allocator, value);

    try testing.expectEqualSlices(u8, &.{
        0x00, 0xff, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0xfd, 0xff, 0xff,
        0xff, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
    }, value.get("blob").?.binary);
    try testing.expectEqual(@as(usize, 0), value.get("empty").?.binary.len);
}

test "parse tagged scalars" {
    const text =
        \\str: !!str 5
        \\int: !!int '5'
        \\float: !!float '1.5'
        \\bool: !!bool 'yes'
        \\null: !!null whatever
        \\non_specific: ! 5
        \\non_specific_str: ! '5'
        \\anchored: &name 7
        \\
    ;
    const value = try parse(testing.allocator, text, null);
    defer freeValue(testing.allocator, value);

    try testing.expectEqualStrings("5", value.get("str").?.string);
    try testing.expectEqual(@as(i64, 5), value.get("int").?.integer);
    try testing.expectEqual(@as(f64, 1.5), value.get("float").?.float);
    try testing.expectEqual(true, value.get("bool").?.boolean);
    try testing.expectEqual(Value.Kind.null, value.get("null").?.kind());
    try testing.expectEqual(@as(i64, 5), value.get("non_specific").?.integer);
    try testing.expectEqualStrings("5", value.get("non_specific_str").?.string);
    try testing.expectEqual(@as(i64, 7), value.get("anchored").?.integer);
}

test "parse documents and comments" {
    const value = try parse(testing.allocator,
        \\%YAML 1.1
        \\---
        \\a: 1 # trailing comment
        \\# standalone comment
        \\
        \\b: 2
        \\...
        \\
    , null);
    defer freeValue(testing.allocator, value);
    try testing.expectEqual(@as(i64, 1), value.get("a").?.integer);
    try testing.expectEqual(@as(i64, 2), value.get("b").?.integer);

    const empty = try parse(testing.allocator, "", null);
    try testing.expectEqual(Value.Kind.null, empty.kind());

    const comment_only = try parse(testing.allocator, "# nothing\n", null);
    try testing.expectEqual(Value.Kind.null, comment_only.kind());

    const inline_doc = try parse(testing.allocator, "--- 5\n", null);
    try testing.expectEqual(@as(i64, 5), inline_doc.integer);

    const root_seq = try parse(testing.allocator, "- 1\n- 2\n", null);
    defer freeValue(testing.allocator, root_seq);
    try testing.expectEqual(@as(usize, 2), root_seq.list.items.len);

    const root_scalar = try parse(testing.allocator, "just a value\n", null);
    defer freeValue(testing.allocator, root_scalar);
    try testing.expectEqualStrings("just a value", root_scalar.string);

    const indentless = try parse(testing.allocator, "a:\n- 1\n- 2\nb: 3\n", null);
    defer freeValue(testing.allocator, indentless);
    try testing.expectEqual(@as(usize, 2), indentless.get("a").?.list.items.len);
    try testing.expectEqual(@as(i64, 3), indentless.get("b").?.integer);

    const explicit_key = try parse(testing.allocator, "? key\n: 1\n", null);
    defer freeValue(testing.allocator, explicit_key);
    try testing.expectEqual(@as(i64, 1), explicit_key.get("key").?.integer);

    const compact = try parse(testing.allocator, "- - 1\n  - 2\n- - 3\n", null);
    defer freeValue(testing.allocator, compact);
    try testing.expectEqual(@as(usize, 2), compact.list.items.len);
    try testing.expectEqual(@as(usize, 2), compact.list.items[0].list.items.len);
    try testing.expectEqual(@as(i64, 3), compact.list.items[1].list.items[0].integer);
}

test "parse errors carry a line number" {
    try expectParseError("a: 1\nb: [1, 2\n", 3);

    var info: ErrorInfo = .{};
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: 'unterminated\n", &info));
    try testing.expectEqual(@as(usize, 2), info.line);

    info = .{};
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: 1\nalias: *x\n", &info));
    try testing.expectEqual(@as(usize, 2), info.line);

    try expectParseError("a: 1\nb\n", 2);
    try expectParseError("a: 1\n  b: 2\n", 2);
    try expectParseError("a: [1, 2] extra\n", 1);
    try expectParseError("a: 'x' extra\n", 1);
    try expectParseError("a: - 1\n", 1);
    try expectParseError("key: \"bad \\q escape\"\n", 1);
    try expectParseError("a: 1\n---\nb: 2\n", 2);
    try expectParseError("a: b: c\n", 1);
}

test "parse every PyYAML dump fixture and re-emit it unchanged" {
    const fixtures = [_][]const u8{
        @embedFile("testdata/pyyaml/nested_seq.yaml"),
        @embedFile("testdata/pyyaml/seq_of_maps.yaml"),
        @embedFile("testdata/pyyaml/map_in_seq_in_map.yaml"),
        @embedFile("testdata/pyyaml/empty_collections.yaml"),
        @embedFile("testdata/pyyaml/strings.yaml"),
        @embedFile("testdata/pyyaml/floats.yaml"),
        @embedFile("testdata/pyyaml/scalars.yaml"),
        @embedFile("testdata/pyyaml/keys.yaml"),
        @embedFile("testdata/pyyaml/multiline.yaml"),
        @embedFile("testdata/pyyaml/binary.yaml"),
        @embedFile("testdata/pyyaml/deep.yaml"),
        @embedFile("testdata/pyyaml/style_state.yaml"),
        @embedFile("testdata/pyyaml/unicode_keys.yaml"),
        @embedFile("testdata/pyyaml/options_dump.yaml"),
    };

    for (fixtures) |text| {
        var info: ErrorInfo = .{};
        const value = parse(testing.allocator, text, &info) catch |err| {
            std.debug.print("fixture parse error at line {d}: {s}\n{s}\n", .{ info.line, info.message, text });
            return err;
        };
        defer freeValue(testing.allocator, value);

        const emitted = try emitAlloc(testing.allocator, value);
        defer testing.allocator.free(emitted);
        if (!std.mem.eql(u8, text, emitted)) {
            std.debug.print("expected:\n{s}\nactual:\n{s}\n", .{ text, emitted });
            return error.TestUnexpectedResult;
        }

        const reparsed = try parse(testing.allocator, emitted, null);
        defer freeValue(testing.allocator, reparsed);
        try testing.expect(Value.eql(value, reparsed));
    }
}

test "value clone and equality" {
    const text =
        \\a: 1
        \\b: [x, y]
        \\c:
        \\  d: true
        \\
    ;
    const value = try parse(testing.allocator, text, null);
    defer freeValue(testing.allocator, value);

    var copy = try value.clone(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expect(Value.eql(value, copy));

    // Maps compare unordered.
    const reordered = try parse(testing.allocator,
        \\c:
        \\  d: true
        \\b: [x, y]
        \\a: 1
        \\
    , null);
    defer freeValue(testing.allocator, reordered);
    try testing.expect(Value.eql(value, reordered));

    // Insertion order is preserved.
    try testing.expectEqualStrings("a", value.map.keys()[0]);
    try testing.expectEqualStrings("c", value.map.keys()[2]);
}

test "mergeInto deep-merges maps like OptionsConfig._merge" {
    var target = try parse(testing.allocator,
        \\a: 1
        \\nested:
        \\  keep: true
        \\  replace: 1
        \\list: [1]
        \\
    , null);
    defer target.deinit(testing.allocator);

    var source = try parse(testing.allocator,
        \\a: 2
        \\nested:
        \\  replace: 2
        \\  add: 3
        \\list: [2, 3]
        \\new: x
        \\
    , null);
    defer source.deinit(testing.allocator);

    try target.mergeInto(testing.allocator, &source);
    try testing.expectEqual(@as(usize, 0), source.map.count());

    try testing.expectEqual(@as(i64, 2), target.get("a").?.integer);
    const nested = target.get("nested").?;
    try testing.expectEqual(true, nested.get("keep").?.boolean);
    try testing.expectEqual(@as(i64, 2), nested.get("replace").?.integer);
    try testing.expectEqual(@as(i64, 3), nested.get("add").?.integer);
    try testing.expectEqual(@as(usize, 2), target.get("list").?.list.items.len);
    try testing.expectEqualStrings("x", target.get("new").?.string);

    // New keys are appended, existing keys keep their position.
    try testing.expectEqualStrings("a", target.map.keys()[0]);
    try testing.expectEqualStrings("new", target.map.keys()[3]);
}

test "float formatting matches Python repr and PyYAML" {
    const cases = [_]struct { value: f64, expected: []const u8 }{
        .{ .value = 1.0, .expected = "1.0" },
        .{ .value = -0.0, .expected = "-0.0" },
        .{ .value = 1.5, .expected = "1.5" },
        .{ .value = 0.1, .expected = "0.1" },
        .{ .value = 1e15, .expected = "1000000000000000.0" },
        .{ .value = 1e16, .expected = "1.0e+16" },
        .{ .value = 1e17, .expected = "1.0e+17" },
        .{ .value = 1e-4, .expected = "0.0001" },
        .{ .value = 1e-5, .expected = "1.0e-05" },
        .{ .value = 1.0 / 3.0, .expected = "0.3333333333333333" },
        .{ .value = 1234567890.123, .expected = "1234567890.123" },
        .{ .value = 1e20, .expected = "1.0e+20" },
        .{ .value = 5e-324, .expected = "5.0e-324" },
        .{ .value = 1.7976931348623157e308, .expected = "1.7976931348623157e+308" },
        .{ .value = std.math.inf(f64), .expected = ".inf" },
        .{ .value = -std.math.inf(f64), .expected = "-.inf" },
        .{ .value = -1.5, .expected = "-1.5" },
        .{ .value = 1234567890123456.0, .expected = "1234567890123456.0" },
        .{ .value = 1.2345678901234568e16, .expected = "1.2345678901234568e+16" },
        .{ .value = 9.999e-05, .expected = "9.999e-05" },
        .{ .value = 1e100, .expected = "1.0e+100" },
        .{ .value = 2.5, .expected = "2.5" },
        .{ .value = 100.0, .expected = "100.0" },
        .{ .value = 0.0001, .expected = "0.0001" },
        .{ .value = 3.0e-5, .expected = "3.0e-05" },
        .{ .value = 1e7, .expected = "10000000.0" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(case.expected, formatPyFloat(&buffer, case.value));
    }
}

test "nan is written as .nan" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(".nan", formatPyFloat(&buffer, std.math.nan(f64)));
}

test "emitter quotes like PyYAML" {
    var map: Value.Map = .empty;
    defer {
        for (map.keys(), map.values()) |key, *value| {
            testing.allocator.free(key);
            value.deinit(testing.allocator);
        }
        map.deinit(testing.allocator);
    }

    const cases = [_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "hello", .expected = "plain: hello\n" },
        .{ .text = "", .expected = "plain: ''\n" },
        .{ .text = "42", .expected = "plain: '42'\n" },
        .{ .text = "a: b", .expected = "plain: 'a: b'\n" },
        .{ .text = "a#b", .expected = "plain: a#b\n" },
        .{ .text = "it's", .expected = "plain: it's\n" },
        .{ .text = "x ", .expected = "plain: 'x '\n" },
        .{ .text = "a\tb", .expected = "plain: \"a\\tb\"\n" },
        .{ .text = "a\nb", .expected = "plain: 'a\n\n    b'\n" },
        .{ .text = "ü", .expected = "plain: \"\\xFC\"\n" },
        .{ .text = "-x", .expected = "plain: -x\n" },
        .{ .text = "- x", .expected = "plain: '- x'\n" },
        .{ .text = "---", .expected = "plain: '---'\n" },
        .{ .text = "?x", .expected = "plain: ?x\n" },
    };
    const key = try testing.allocator.dupe(u8, "plain");
    var have_key = true;
    defer if (have_key) testing.allocator.free(key);

    for (cases) |case| {
        if (map.count() == 0) {
            try map.ensureTotalCapacity(testing.allocator, 1);
            map.putAssumeCapacity(key, try initString(testing.allocator, case.text));
            have_key = false;
        } else {
            map.values()[0].deinit(testing.allocator);
            map.values()[0] = try initString(testing.allocator, case.text);
        }
        const emitted = try emitAlloc(testing.allocator, .{ .map = map });
        defer testing.allocator.free(emitted);
        try testing.expectEqualStrings(case.expected, emitted);

        const reparsed = try parse(testing.allocator, emitted, null);
        defer freeValue(testing.allocator, reparsed);
        try testing.expect(Value.eql(.{ .map = map }, reparsed));
    }
}
