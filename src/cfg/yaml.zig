//! YAML reading and writing for the program options.
//!
//! The Python program stores its options as YAML: it reads the built-in
//! `data/options.yaml` and writes the user file with
//! `yaml.dump(data, indent=4, default_flow_style=False)`. libyaml does the
//! YAML work here: `parse` drives `yaml_parser_parse` and builds a `Value`
//! tree from the event stream, `emitAlloc` drives `yaml_emitter_emit` - the
//! emitter behind PyYAML's CDumper - with a block-style, indent-4,
//! width-80, `allow_unicode=False` configuration.
//!
//! What stays in Zig is the part that belongs to the Python program rather
//! than to YAML itself:
//!
//! * PyYAML `SafeLoader` implicit resolution of plain scalars (see
//!   "Scalar typing" below), applied to scalars libyaml reports as
//!   `plain_implicit`; quoted and block scalars stay strings;
//! * the explicit tags the program uses - `!!str`, `!!int`, `!!float`,
//!   `!!bool`, `!!null`, `!!binary` and the non-specific `!`. Any other tag,
//!   and every alias (`*name`), is rejected with `error.SyntaxError`;
//!   anchors (`&name`) are accepted and ignored;
//! * map keys keep the scalar's text instead of being typed, duplicate keys
//!   keep their first position and the last value, and `<<` is an ordinary
//!   key (the program never writes merge keys);
//! * PyYAML's representer decisions: keys sorted lexicographically,
//!   `!!binary` written as base64 in a literal block, and the per-scalar
//!   `plain_implicit`/`quoted_implicit` flags that make the emitter quote
//!   `yes`, `1.0`, `~` and `''` exactly where PyYAML quotes them.
//!
//! Deviations from PyYAML's loader, all inconsequential for option files:
//! integers that do not fit into `i64` become floats (PyYAML has bignums),
//! timestamps (`2020-01-01`) stay strings (PyYAML yields a `datetime`) and
//! scalars that look like timestamps are written back unquoted. `emitAlloc`
//! output is PyYAML's byte for byte except for two formatting corners of
//! libyaml's emitter, both still valid YAML that parses back to the same
//! tree (see `testdata/pyyaml/` and the fixture test below).
//!
//! # Scalar typing
//!
//! Plain scalars are typed with PyYAML `SafeLoader`'s rules: `null`/`~`/empty
//! → null, `yes|no|on|off|true|false` in the exact spellings PyYAML lists →
//! boolean, YAML 1.1 integers (`0x1f`, `0b1010`, `012`, `1_000`, `1:30`) →
//! integer, YAML 1.1 floats (`1.5`, `.5`, `1.0e+16`, `.inf`, `.nan`) → float,
//! everything else → string. Note that PyYAML requires a **signed** exponent,
//! so `1e5` stays a string.

const std = @import("std");
const Allocator = std.mem.Allocator;
const libyaml = @import("c_yaml");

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
// Parser (libyaml event API, PyYAML loading rules on top)
// ---------------------------------------------------------------------------

pub const ParseError = error{ SyntaxError, OutOfMemory };

/// Where a parse error happened and why.
pub const ErrorInfo = struct {
    /// 1-based line number.
    line: usize = 0,
    /// Description of the problem; `parse` copies libyaml's text into
    /// `buffer` so that the slice outlives the parser.
    message: []const u8 = "",
    buffer: [256]u8 = @splat(0),
};

fn setInfo(info: ?*ErrorInfo, line: usize, message: []const u8) void {
    const target = info orelse return;
    target.line = line;
    const len = @min(message.len, target.buffer.len);
    @memcpy(target.buffer[0..len], message[0..len]);
    target.message = target.buffer[0..len];
}

/// A NUL-terminated C string as a slice.
fn cSpan(text: [*c]const u8) ?[]const u8 {
    if (text == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(text)));
}

/// Parses a single YAML document. libyaml (`yaml_parser_parse`) scans and
/// parses the text; the events are turned into a `Value` tree with PyYAML's
/// loading rules (see the module comment). The tree is owned by the caller.
pub fn parse(gpa: Allocator, text: []const u8, info: ?*ErrorInfo) ParseError!Value {
    var parser: libyaml.yaml_parser_t = undefined;
    if (libyaml.yaml_parser_initialize(&parser) == 0) return error.OutOfMemory;
    defer libyaml.yaml_parser_delete(&parser);
    libyaml.yaml_parser_set_input_string(&parser, text.ptr, text.len);

    var builder: Builder = .{ .gpa = gpa, .info = info };
    defer builder.deinit();

    while (true) {
        var event: libyaml.yaml_event_t = undefined;
        if (libyaml.yaml_parser_parse(&parser, &event) == 0) {
            if (@as(c_int, @intCast(parser.@"error")) == libyaml.YAML_MEMORY_ERROR) return error.OutOfMemory;
            const problem = cSpan(parser.problem) orelse "syntax error";
            setInfo(info, parser.problem_mark.line + 1, problem);
            return error.SyntaxError;
        }
        defer libyaml.yaml_event_delete(&event);
        switch (@as(c_int, @intCast(event.type))) {
            libyaml.YAML_STREAM_START_EVENT => {},
            libyaml.YAML_STREAM_END_EVENT => return builder.finish(),
            libyaml.YAML_DOCUMENT_START_EVENT => {
                // The program reads a single document (`yaml.safe_load`).
                if (builder.started) return builder.fail(event.start_mark, "expected a single document in the stream");
                builder.started = true;
            },
            libyaml.YAML_DOCUMENT_END_EVENT => {},
            libyaml.YAML_ALIAS_EVENT => return builder.fail(event.start_mark, "aliases are not supported"),
            libyaml.YAML_SCALAR_EVENT => try builder.scalar(&event),
            libyaml.YAML_SEQUENCE_START_EVENT => try builder.startCollection(&event, cSpan(event.data.sequence_start.tag), .list),
            libyaml.YAML_MAPPING_START_EVENT => try builder.startCollection(&event, cSpan(event.data.mapping_start.tag), .map),
            libyaml.YAML_SEQUENCE_END_EVENT, libyaml.YAML_MAPPING_END_EVENT => try builder.endCollection(),
            else => return builder.fail(event.start_mark, "unsupported YAML event"),
        }
    }
}

/// The explicit tags the program understands.
const Tag = enum { implicit, non_specific, str, int, float, boolean, null_, binary, unsupported };

fn classifyTag(tag: []const u8) Tag {
    if (std.mem.eql(u8, tag, "!")) return .non_specific;
    if (std.mem.eql(u8, tag, "tag:yaml.org,2002:str")) return .str;
    if (std.mem.eql(u8, tag, "tag:yaml.org,2002:int")) return .int;
    if (std.mem.eql(u8, tag, "tag:yaml.org,2002:float")) return .float;
    if (std.mem.eql(u8, tag, "tag:yaml.org,2002:bool")) return .boolean;
    if (std.mem.eql(u8, tag, "tag:yaml.org,2002:null")) return .null_;
    if (std.mem.eql(u8, tag, "tag:yaml.org,2002:binary")) return .binary;
    return .unsupported;
}

/// Builds a `Value` tree from libyaml's event stream.
const Builder = struct {
    gpa: Allocator,
    info: ?*ErrorInfo,
    started: bool = false,
    root: ?Value = null,
    stack: std.ArrayList(Frame) = .empty,

    /// A collection being filled.
    const Frame = struct {
        value: Value,
        /// Pending mapping key (owned).
        key: ?[]u8 = null,
    };

    fn fail(self: *Builder, mark: libyaml.yaml_mark_t, message: []const u8) ParseError {
        setInfo(self.info, mark.line + 1, message);
        return error.SyntaxError;
    }

    fn deinit(self: *Builder) void {
        for (self.stack.items) |*frame| {
            if (frame.key) |key| self.gpa.free(key);
            frame.value.deinit(self.gpa);
        }
        self.stack.deinit(self.gpa);
        if (self.root) |*value| value.deinit(self.gpa);
    }

    fn finish(self: *Builder) ParseError!Value {
        std.debug.assert(self.stack.items.len == 0);
        const root = self.root orelse return .null;
        self.root = null;
        return root;
    }

    fn scalar(self: *Builder, event: *const libyaml.yaml_event_t) ParseError!void {
        const data = &event.data.scalar;
        const text = data.value[0..data.length];
        if (self.stack.items.len > 0) {
            const frame = &self.stack.items[self.stack.items.len - 1];
            if (frame.value == .map and frame.key == null) {
                // Keys keep the scalar's text, like the previous parser
                // (PyYAML instead types the key and writes `1:` for `1`).
                frame.key = self.gpa.dupe(u8, text) catch return error.OutOfMemory;
                return;
            }
        }
        // Only plain scalars go through the implicit resolvers: libyaml sets
        // `plain_implicit` for the plain style and for the non-specific `!`
        // tag, which keeps quoted scalars strings.
        const plain = data.plain_implicit != 0 and
            @as(c_int, @intCast(data.style)) == libyaml.YAML_PLAIN_SCALAR_STYLE;
        try self.attach(try self.scalarValue(text, cSpan(data.tag), plain, event.start_mark));
    }

    fn scalarValue(
        self: *Builder,
        text: []const u8,
        tag: ?[]const u8,
        plain: bool,
        mark: libyaml.yaml_mark_t,
    ) ParseError!Value {
        const kind: Tag = if (tag) |t| classifyTag(t) else .implicit;
        switch (kind) {
            .unsupported => return self.fail(mark, "unsupported tag"),
            .implicit, .non_specific => {
                // Plain scalars without an explicit tag get typed the way
                // PyYAML's implicit resolvers type them.
                if (!plain) return self.string(text);
                var value = resolvePlain(text);
                if (value == .string) value.string = (try self.string(text)).string;
                return value;
            },
            .str => return self.string(text),
            .int => switch (pyInt(text)) {
                .value => |value| return .{ .integer = value },
                .overflow => |value| return .{ .float = value },
                .none => return self.fail(mark, "invalid !!int scalar"),
            },
            .float => return .{ .float = pyFloat(text) orelse return self.fail(mark, "invalid !!float scalar") },
            .boolean => return .{ .boolean = isPyBool(text) orelse return self.fail(mark, "invalid !!bool scalar") },
            .null_ => return .null,
            .binary => return self.decodeBinary(text, mark),
        }
    }

    /// A string value owning a copy of `text`.
    fn string(self: *Builder, text: []const u8) Allocator.Error!Value {
        return .{ .string = try self.gpa.dupe(u8, text) };
    }

    fn decodeBinary(self: *Builder, text: []const u8, mark: libyaml.yaml_mark_t) ParseError!Value {
        var compact: std.ArrayList(u8) = .empty;
        defer compact.deinit(self.gpa);
        for (text) |byte| {
            if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') continue;
            compact.append(self.gpa, byte) catch return error.OutOfMemory;
        }
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(compact.items) catch
            return self.fail(mark, "invalid base64 data in a !!binary scalar");
        const out = self.gpa.alloc(u8, size) catch return error.OutOfMemory;
        errdefer self.gpa.free(out);
        decoder.decode(out, compact.items) catch
            return self.fail(mark, "invalid base64 data in a !!binary scalar");
        return .{ .binary = out };
    }

    fn startCollection(
        self: *Builder,
        event: *const libyaml.yaml_event_t,
        tag: ?[]const u8,
        kind: Value.Kind,
    ) ParseError!void {
        // A collection may only carry the non-specific `!` or `!!str`; the
        // program never writes any other tag on one.
        if (tag) |t| {
            if (!std.mem.eql(u8, t, "!") and !std.mem.eql(u8, t, "tag:yaml.org,2002:str")) {
                return self.fail(event.start_mark, "unsupported tag on a collection");
            }
        }
        if (self.stack.items.len > 0) {
            const frame = &self.stack.items[self.stack.items.len - 1];
            if (frame.value == .map and frame.key == null) {
                return self.fail(event.start_mark, "complex mapping keys are not supported");
            }
        }
        const value: Value = switch (kind) {
            .list => .{ .list = .empty },
            .map => .{ .map = .empty },
            else => unreachable,
        };
        self.stack.append(self.gpa, .{ .value = value }) catch return error.OutOfMemory;
    }

    fn endCollection(self: *Builder) ParseError!void {
        const frame = self.stack.pop() orelse unreachable;
        std.debug.assert(frame.key == null);
        try self.attach(frame.value);
    }

    /// Adds a finished node to the enclosing collection (or the root).
    /// Takes ownership of `value` even when it returns an error.
    fn attach(self: *Builder, value: Value) ParseError!void {
        if (self.stack.items.len == 0) {
            std.debug.assert(self.root == null);
            self.root = value;
            return;
        }
        const frame = &self.stack.items[self.stack.items.len - 1];
        switch (frame.value) {
            .list => |*list| list.append(self.gpa, value) catch {
                var discard = value;
                discard.deinit(self.gpa);
                return error.OutOfMemory;
            },
            .map => |*map| {
                const key = frame.key orelse unreachable;
                frame.key = null;
                const gop = map.getOrPut(self.gpa, key) catch {
                    self.gpa.free(key);
                    var discard = value;
                    discard.deinit(self.gpa);
                    return error.OutOfMemory;
                };
                if (gop.found_existing) {
                    // Duplicate keys keep their first position, last value
                    // wins - like PyYAML's loader.
                    gop.value_ptr.deinit(self.gpa);
                    gop.value_ptr.* = value;
                    self.gpa.free(key);
                } else {
                    gop.key_ptr.* = key;
                    gop.value_ptr.* = value;
                }
            },
            else => unreachable,
        }
    }
};

// ---------------------------------------------------------------------------
// Emitter (libyaml, configured like PyYAML's CDumper)
// ---------------------------------------------------------------------------

pub const EmitError = error{OutOfMemory};

const tag_binary: [*:0]const u8 = "tag:yaml.org,2002:binary";

/// Writes `value` the way PyYAML's
/// `yaml.dump(value, indent=4, default_flow_style=False)` writes it, using
/// libyaml's emitter on a growable buffer.
pub fn emitAlloc(gpa: Allocator, value: Value) EmitError![]u8 {
    var output: Output = .{ .gpa = gpa };
    errdefer output.buffer.deinit(gpa);

    var emitter: libyaml.yaml_emitter_t = undefined;
    if (libyaml.yaml_emitter_initialize(&emitter) == 0) return error.OutOfMemory;
    defer libyaml.yaml_emitter_delete(&emitter);
    libyaml.yaml_emitter_set_output(&emitter, writeHandler, &output);
    libyaml.yaml_emitter_set_indent(&emitter, 4);
    libyaml.yaml_emitter_set_width(&emitter, 80);
    libyaml.yaml_emitter_set_unicode(&emitter, 0);

    var writer: Writer = .{ .gpa = gpa, .emitter = &emitter };
    try writer.stream(value);
    return output.buffer.toOwnedSlice(gpa) catch error.OutOfMemory;
}

const Output = struct {
    gpa: Allocator,
    buffer: std.ArrayList(u8) = .empty,
};

fn writeHandler(data: ?*anyopaque, bytes: [*c]u8, size: usize) callconv(.c) c_int {
    const output: *Output = @ptrCast(@alignCast(data orelse return 0));
    output.buffer.appendSlice(output.gpa, bytes[0..size]) catch return 0;
    return 1;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const Writer = struct {
    gpa: Allocator,
    emitter: *libyaml.yaml_emitter_t,

    /// Hands `event` to libyaml, which takes ownership of it.
    fn emit(self: *Writer, event: *libyaml.yaml_event_t) EmitError!void {
        // libyaml returns 0 on failure: the write handler ran out of memory
        // or the event is not valid here, and the events above always are.
        if (libyaml.yaml_emitter_emit(self.emitter, event) == 0) {
            std.debug.assert(@as(c_int, @intCast(self.emitter.@"error")) != libyaml.YAML_EMITTER_ERROR);
            return error.OutOfMemory;
        }
    }

    fn stream(self: *Writer, value: Value) EmitError!void {
        var event: libyaml.yaml_event_t = undefined;
        if (libyaml.yaml_stream_start_event_initialize(&event, @intCast(libyaml.YAML_UTF8_ENCODING)) == 0) return error.OutOfMemory;
        try self.emit(&event);
        // `implicit=1`: no `---` document start marker.
        if (libyaml.yaml_document_start_event_initialize(&event, null, null, null, 1) == 0) return error.OutOfMemory;
        try self.emit(&event);
        try self.node(value);
        if (libyaml.yaml_document_end_event_initialize(&event, 1) == 0) return error.OutOfMemory;
        try self.emit(&event);
        if (libyaml.yaml_stream_end_event_initialize(&event) == 0) return error.OutOfMemory;
        try self.emit(&event);
    }

    fn node(self: *Writer, value: Value) EmitError!void {
        switch (value) {
            .null => try self.scalar("null", .{ .plain = true }),
            .boolean => |flag| try self.scalar(if (flag) "true" else "false", .{ .plain = true }),
            .integer => |number| {
                var buffer: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable;
                try self.scalar(text, .{ .plain = true });
            },
            .float => |number| {
                var buffer: [64]u8 = undefined;
                try self.scalar(formatPyFloat(&buffer, number), .{ .plain = true });
            },
            .string => |text| {
                // PyYAML's serializer: a plain scalar stays unquoted exactly
                // when its text resolves back to the string tag.
                try self.scalar(text, .{ .plain = resolvesToString(text), .quoted = true });
            },
            .binary => |blob| {
                const encoded = try base64Lines(self.gpa, blob);
                defer self.gpa.free(encoded);
                try self.scalar(encoded, .{
                    .tag = tag_binary,
                    .style = @intCast(libyaml.YAML_LITERAL_SCALAR_STYLE),
                });
            },
            .list => |list| {
                var event: libyaml.yaml_event_t = undefined;
                if (libyaml.yaml_sequence_start_event_initialize(&event, null, null, 1, @intCast(libyaml.YAML_BLOCK_SEQUENCE_STYLE)) == 0) {
                    return error.OutOfMemory;
                }
                try self.emit(&event);
                for (list.items) |item| try self.node(item);
                if (libyaml.yaml_sequence_end_event_initialize(&event) == 0) return error.OutOfMemory;
                try self.emit(&event);
            },
            .map => |map| {
                var event: libyaml.yaml_event_t = undefined;
                if (libyaml.yaml_mapping_start_event_initialize(&event, null, null, 1, @intCast(libyaml.YAML_BLOCK_MAPPING_STYLE)) == 0) {
                    return error.OutOfMemory;
                }
                try self.emit(&event);
                // PyYAML's `dump` sorts the keys of a mapping.
                const sorted = self.gpa.alloc([]const u8, map.count()) catch return error.OutOfMemory;
                defer self.gpa.free(sorted);
                @memcpy(sorted, map.keys());
                std.mem.sort([]const u8, sorted, {}, lessThanString);
                for (sorted) |key| {
                    try self.node(.{ .string = key });
                    try self.node(map.get(key).?);
                }
                if (libyaml.yaml_mapping_end_event_initialize(&event) == 0) return error.OutOfMemory;
                try self.emit(&event);
            },
        }
    }

    const ScalarOptions = struct {
        tag: ?[*:0]const u8 = null,
        /// The plain style produces a scalar with the same tag (PyYAML's
        /// `implicit[0]`).
        plain: bool = false,
        /// The quoted style produces a scalar with the same tag, which is the
        /// case for every string (PyYAML's `implicit[1]`).
        quoted: bool = false,
        style: libyaml.yaml_scalar_style_t = 0,
    };

    fn scalar(self: *Writer, text: []const u8, options: ScalarOptions) EmitError!void {
        std.debug.assert(text.len <= std.math.maxInt(c_int));
        var event: libyaml.yaml_event_t = undefined;
        var tag: [*c]const u8 = null;
        if (options.tag) |t| tag = t;
        const initialized = libyaml.yaml_scalar_event_initialize(
            &event,
            null,
            tag,
            text.ptr,
            @intCast(text.len),
            @intFromBool(options.plain),
            @intFromBool(options.quoted),
            options.style,
        );
        // Failure means out of memory or a string that is not valid UTF-8;
        // option values are always UTF-8 (they come from the parser).
        if (initialized == 0) return error.OutOfMemory;
        try self.emit(&event);
    }
};

/// Base64 of `data` the way PyYAML's `represent_binary` writes it:
/// `base64.encodebytes`, i.e. 76-column lines each ending with a line break.
fn base64Lines(gpa: Allocator, data: []const u8) EmitError![]u8 {
    const line_bytes = 57;
    const lines = (data.len + line_bytes - 1) / line_bytes;
    const out = gpa.alloc(u8, std.base64.standard.Encoder.calcSize(data.len) + lines) catch
        return error.OutOfMemory;
    errdefer gpa.free(out);
    var written: usize = 0;
    var offset: usize = 0;
    while (offset < data.len) : (offset += line_bytes) {
        const chunk = data[offset..@min(offset + line_bytes, data.len)];
        const encoded_len = std.base64.standard.Encoder.calcSize(chunk.len);
        _ = std.base64.standard.Encoder.encode(out[written..][0..encoded_len], chunk);
        written += encoded_len;
        out[written] = '\n';
        written += 1;
    }
    std.debug.assert(written == out.len);
    return out;
}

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

    var info: ErrorInfo = .{};
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: !foo 1\n", &info));
    try testing.expectEqual(@as(usize, 1), info.line);
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: !!map {b: 1}\n", &info));

    const collection_tags = try parse(testing.allocator, "a: ! [1]\nb: !!str {c: 2}\n", null);
    defer freeValue(testing.allocator, collection_tags);
    try testing.expectEqual(@as(i64, 1), collection_tags.get("a").?.list.items[0].integer);
    try testing.expectEqual(@as(i64, 2), collection_tags.get("b").?.get("c").?.integer);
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

test "map keys keep their text" {
    const value = try parse(testing.allocator, "1: 2\n<<: 3\n", null);
    defer freeValue(testing.allocator, value);

    // PyYAML would key the first pair with the integer 1 and merge the `<<`
    // mapping; the program keeps both keys as written and ignores merge keys.
    try testing.expectEqual(@as(i64, 2), value.get("1").?.integer);
    try testing.expectEqual(@as(i64, 3), value.get("<<").?.integer);
}

test "duplicate keys keep their position and take the last value" {
    const value = try parse(testing.allocator, "a: 1\nb: 2\na: 3\n", null);
    defer freeValue(testing.allocator, value);

    try testing.expectEqual(@as(usize, 2), value.map.count());
    try testing.expectEqualStrings("a", value.map.keys()[0]);
    try testing.expectEqual(@as(i64, 3), value.get("a").?.integer);
}

test "parse errors carry a line number" {
    try expectParseError("a: 1\nb: [1, 2\n", 3);
    try expectParseError("a: 1\nb\n", 3);

    var info: ErrorInfo = .{};
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: 'unterminated\n", &info));
    try testing.expectEqual(@as(usize, 2), info.line);
    try testing.expect(info.message.len > 0);

    info = .{};
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: 1\nalias: *x\n", &info));
    try testing.expectEqual(@as(usize, 2), info.line);
    try testing.expectEqualStrings("aliases are not supported", info.message);

    try expectParseError("a: 1\n  b: 2\n", 2);
    try expectParseError("a: [1, 2] extra\n", 1);
    try expectParseError("a: 'x' extra\n", 1);
    try expectParseError("a: - 1\n", 1);
    try expectParseError("key: \"bad \\q escape\"\n", 1);
    try expectParseError("a: 1\n---\nb: 2\n", 2);
    try expectParseError("a: b: c\n", 1);
    try expectParseError("a: b\n\tc: 1\n", 2);
}

test "invalid UTF-8 and bad binary are syntax errors" {
    var info: ErrorInfo = .{};
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "a: \xff\xfe\n", &info));
    try testing.expectEqual(@as(usize, 1), info.line);
    try expectParseError("a: !!binary '***'\n", 1);
}

test "parse every PyYAML dump fixture and re-emit it" {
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
        const expected = libyamlFormatting(text);
        defer testing.allocator.free(expected);
        // Only the two fixtures listed above may differ from PyYAML's text.
        if (!std.mem.eql(u8, text, expected)) {
            try testing.expect(std.mem.eql(u8, text, @embedFile("testdata/pyyaml/keys.yaml")) or
                std.mem.eql(u8, text, @embedFile("testdata/pyyaml/strings.yaml")));
        }
        if (!std.mem.eql(u8, expected, emitted)) {
            std.debug.print("expected:\n{s}\nactual:\n{s}\n", .{ expected, emitted });
            return error.TestUnexpectedResult;
        }

        const reparsed = try parse(testing.allocator, emitted, null);
        defer freeValue(testing.allocator, reparsed);
        try testing.expect(Value.eql(value, reparsed));
    }
}

/// The two corners where libyaml's emitter formats differently from PyYAML's,
/// applied to the stored fixtures before comparing, so that the fixtures stay
/// the PyYAML text. Both forms are valid YAML and parse back to the same tree:
///
/// * `keys.yaml`: PyYAML writes an empty key with an explicit `?` and a
///   separate `:` line, libyaml writes it inline;
/// * `strings.yaml`: PyYAML breaks a long double-quoted scalar at its escape
///   sequences with a `\`-continued line, libyaml only breaks at spaces.
fn libyamlFormatting(text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        // PyYAML's explicit `? ''` / `: 1` form for an empty key.
        if (std.mem.startsWith(u8, text[i..], "? ''\n: ")) {
            out.appendSlice(testing.allocator, "'': ") catch unreachable;
            i += 7;
            continue;
        }
        // PyYAML's `\` line continuation inside a double-quoted scalar.
        if (std.mem.startsWith(u8, text[i..], "\\\n    ")) {
            i += 6;
            continue;
        }
        out.append(testing.allocator, text[i]) catch unreachable;
        i += 1;
    }
    return out.toOwnedSlice(testing.allocator) catch unreachable;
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

test "emitted floats read back like Python repr" {
    const cases = [_]struct { value: f64, expected: []const u8 }{
        .{ .value = 1.0, .expected = "1.0" },
        .{ .value = -0.0, .expected = "-0.0" },
        .{ .value = 1e15, .expected = "1000000000000000.0" },
        .{ .value = 1e16, .expected = "1.0e+16" },
        .{ .value = 1e-5, .expected = "1.0e-05" },
        .{ .value = 1.0 / 3.0, .expected = "0.3333333333333333" },
        .{ .value = 1234567890.123, .expected = "1234567890.123" },
        .{ .value = 5e-324, .expected = "5.0e-324" },
        .{ .value = 1.7976931348623157e308, .expected = "1.7976931348623157e+308" },
        .{ .value = std.math.inf(f64), .expected = ".inf" },
        .{ .value = -std.math.inf(f64), .expected = "-.inf" },
        .{ .value = std.math.nan(f64), .expected = ".nan" },
        .{ .value = 9.999e-05, .expected = "9.999e-05" },
        .{ .value = 1e7, .expected = "10000000.0" },
    };
    for (cases) |case| {
        const emitted = try emitAlloc(testing.allocator, .{ .float = case.value });
        defer testing.allocator.free(emitted);
        var expected_buffer: [64]u8 = undefined;
        const expected = std.fmt.bufPrint(&expected_buffer, "{s}\n", .{case.expected}) catch unreachable;
        try testing.expectEqualStrings(expected, emitted);

        const reparsed = try parse(testing.allocator, emitted, null);
        defer freeValue(testing.allocator, reparsed);
        try testing.expect(reparsed == .float);
        if (!std.math.isNan(case.value)) try testing.expectEqual(case.value, reparsed.float);
    }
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
        // Resolver lookalikes: PyYAML quotes what would read back as another type.
        .{ .text = "yes", .expected = "plain: 'yes'\n" },
        .{ .text = "~", .expected = "plain: '~'\n" },
        .{ .text = "1.0", .expected = "plain: '1.0'\n" },
        .{ .text = "0x10", .expected = "plain: '0x10'\n" },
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

test "emit binary as a base64 literal block" {
    const blob = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const value: Value = .{ .binary = @constCast(&blob) };
    const emitted = try emitAlloc(testing.allocator, value);
    defer testing.allocator.free(emitted);
    try testing.expectEqualStrings("!!binary |\n    AAECAwQFBgcICQoLDA0ODw==\n", emitted);

    const reparsed = try parse(testing.allocator, emitted, null);
    defer freeValue(testing.allocator, reparsed);
    try testing.expectEqualSlices(u8, &blob, reparsed.binary);

    // PyYAML writes empty bytes as `!!binary ""` too (a literal block would
    // have no content).
    const empty: Value = .{ .binary = &.{} };
    const empty_text = try emitAlloc(testing.allocator, empty);
    defer testing.allocator.free(empty_text);
    const empty_reparsed = try parse(testing.allocator, empty_text, null);
    defer freeValue(testing.allocator, empty_reparsed);
    try testing.expectEqual(@as(usize, 0), empty_reparsed.binary.len);
}
