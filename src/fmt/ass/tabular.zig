//! Shared machinery for the tabular ASS sections (port of
//! `ass_sections/ass_base_tabular_section.py` and the section-heading regex).
//!
//! A tabular section looks like this:
//!
//! ```text
//! [Events]
//! Format: Layer, Start, Text
//! Dialogue: 0,0:00:01.00,hello
//! ```
//!
//! The `Format` line names the columns; every following line is split into
//! exactly that many values (the last value keeps any remaining commas).
//! Duplicate column names collapse into a single column that keeps its first
//! position and the value of its last occurrence, like Python's `dict`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const util = @import("util.zig");

/// One line of the parsed document: its 1-based number and stripped contents.
pub const Line = struct { num: usize, text: []const u8 };

/// A named column of a table row.
pub const Field = struct { name: []const u8, value: []const u8 };

/// A parsed table row.
pub const Row = struct {
    /// Text before the `": "` separator (`Dialogue`, `Style`, …).
    item_type: []const u8,
    /// Deduplicated columns in file order.
    fields: []const Field,

    pub fn get(self: *const Row, name: []const u8) ?[]const u8 {
        for (self.fields) |field| {
            if (std.mem.eql(u8, field.name, name)) return field.value;
        }
        return null;
    }

    /// Like `get`, but records a diagnostic message when the column is absent
    /// (Python raises `KeyError` here; see the module notes in `ass/root.zig`).
    pub fn require(self: *const Row, msg: *errors.Message, name: []const u8) error{BadData}![]const u8 {
        return self.get(name) orelse {
            msg.set("missing field \"{s}\"", .{name});
            return error.BadData;
        };
    }
};

/// The column list of a section, parsed from its `Format:` line.
pub const Header = struct {
    /// Storage for the deduplicated names; only the first `field_count`
    /// entries are used. The names point into the parsed text.
    names: [][]const u8,
    /// For every entry of `names`, the index of the value that holds its
    /// contents (the last occurrence of a duplicated column).
    value_index: []usize,
    /// Number of columns to split every row into (duplicates included).
    column_count: usize,
    /// Number of columns after removing duplicates.
    field_count: usize,

    pub fn deinit(self: *Header, gpa: Allocator) void {
        gpa.free(self.names);
        gpa.free(self.value_index);
        self.* = undefined;
    }
};

/// `SECTION_HEADING_RE.match`: `^\[([^\]]+)\]$`.
pub fn headingName(line: []const u8) ?[]const u8 {
    if (line.len < 3 or line[0] != '[' or line[line.len - 1] != ']') return null;
    const inner = line[1 .. line.len - 1];
    if (std.mem.indexOfScalar(u8, inner, ']') != null) return null;
    return inner;
}

/// Python's `text.split(sep, maxsplit)` for `maxsplit >= 0`.
///
/// Writes at most `out.len` parts into `out` and returns how many were
/// written; `maxsplit` is the number of separators consumed (so at most
/// `maxsplit + 1` parts are produced). The final part keeps the rest of the
/// input, including any further separators.
pub fn splitLimited(text: []const u8, sep: []const u8, maxsplit: usize, out: [][]const u8) usize {
    std.debug.assert(sep.len != 0);
    var count: usize = 0;
    var pos: usize = 0;
    while (count < maxsplit and count + 1 < out.len) {
        const found = std.mem.indexOfPos(u8, text, pos, sep) orelse break;
        out[count] = text[pos..found];
        count += 1;
        pos = found + sep.len;
    }
    out[count] = text[pos..];
    return count + 1;
}

/// Parse the `Format:` line of a tabular section.
pub fn parseHeader(gpa: Allocator, line: Line, diag: ?*errors.Diagnostic) (Allocator.Error || errors.Error)!Header {
    const text = line.text;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse
        return errors.failLine(diag, line.num, text, "expected a colon", .{});
    if (!std.mem.eql(u8, text[0..colon], "Format")) {
        return errors.failLine(
            diag,
            line.num,
            text,
            "expected the table header to be named \"Format\"",
            .{},
        );
    }
    const rest = util.strip(text[colon + 1 ..]);

    var column_count: usize = 1;
    for (rest) |c| {
        if (c == ',') column_count += 1;
    }

    const names = try gpa.alloc([]const u8, column_count);
    errdefer gpa.free(names);
    const value_index = try gpa.alloc(usize, column_count);
    errdefer gpa.free(value_index);

    var written: usize = 0;
    var parts = std.mem.splitScalar(u8, rest, ',');
    while (parts.next()) |part| {
        names[written] = util.strip(part);
        written += 1;
    }
    std.debug.assert(written == column_count);

    // `dict(zip(names, values))`: first position wins, last value wins.
    var field_count: usize = 0;
    for (0..column_count) |i| {
        var existing: ?usize = null;
        for (0..field_count) |j| {
            if (std.mem.eql(u8, names[j], names[i])) {
                existing = j;
                break;
            }
        }
        if (existing) |j| {
            value_index[j] = i;
        } else {
            names[field_count] = names[i];
            value_index[field_count] = i;
            field_count += 1;
        }
    }

    return .{
        .names = names,
        .value_index = value_index,
        .column_count = column_count,
        .field_count = field_count,
    };
}

/// Scratch space needed to parse the rows of one section.
pub const RowBuffers = struct {
    values: [][]const u8,
    fields: []Field,

    pub fn init(gpa: Allocator, header: *const Header) Allocator.Error!RowBuffers {
        const values = try gpa.alloc([]const u8, header.column_count);
        errdefer gpa.free(values);
        const fields = try gpa.alloc(Field, header.field_count);
        return .{ .values = values, .fields = fields };
    }

    pub fn deinit(self: *RowBuffers, gpa: Allocator) void {
        gpa.free(self.values);
        gpa.free(self.fields);
        self.* = undefined;
    }
};

/// Parse one table row into the caller provided scratch space.
pub fn parseRow(
    header: *const Header,
    line: Line,
    buffers: *RowBuffers,
    diag: ?*errors.Diagnostic,
) errors.Error!Row {
    const text = line.text;
    const sep = std.mem.indexOf(u8, text, ": ") orelse
        return errors.failLine(diag, line.num, text, "expected a colon", .{});
    const rest = util.strip(text[sep + 2 ..]);
    const count = splitLimited(rest, ",", header.column_count - 1, buffers.values);
    if (count != header.column_count) {
        return errors.failLine(diag, line.num, text, "expected {d} values", .{header.column_count});
    }
    for (0..header.field_count) |i| {
        buffers.fields[i] = .{
            .name = header.names[i],
            .value = buffers.values[header.value_index[i]],
        };
    }
    return .{ .item_type = text[0..sep], .fields = buffers.fields[0..header.field_count] };
}

/// Write `text`, replacing commas with semicolons (ASS column separator).
pub fn writeCommaEscaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| try w.writeByte(if (c == ',') ';' else c);
}

/// Length of `text` after `writeCommaEscaped`.
pub fn commaEscapedLen(text: []const u8) usize {
    return text.len;
}

const testing = std.testing;

test "heading regex" {
    try testing.expectEqualStrings("Events", headingName("[Events]").?);
    try testing.expectEqualStrings("V4+ Styles", headingName("[V4+ Styles]").?);
    try testing.expectEqual(@as(?[]const u8, null), headingName("[]"));
    try testing.expectEqual(@as(?[]const u8, null), headingName("[Events"));
    try testing.expectEqual(@as(?[]const u8, null), headingName("Events]"));
    try testing.expectEqual(@as(?[]const u8, null), headingName("[Events] "));
    try testing.expectEqual(@as(?[]const u8, null), headingName(""));
    try testing.expectEqual(@as(?[]const u8, null), headingName("[a][b]"));
    try testing.expectEqual(@as(?[]const u8, null), headingName("[a]b]"));
}

test "split limited matches python" {
    var out: [8][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 3), splitLimited("a,b,c", ",", 2, &out));
    try testing.expectEqualSlices(u8, "a", out[0]);
    try testing.expectEqualSlices(u8, "b", out[1]);
    try testing.expectEqualSlices(u8, "c", out[2]);

    try testing.expectEqual(@as(usize, 2), splitLimited("a,b,c", ",", 1, &out));
    try testing.expectEqualSlices(u8, "a", out[0]);
    try testing.expectEqualSlices(u8, "b,c", out[1]);

    try testing.expectEqual(@as(usize, 1), splitLimited("a,b", ",", 0, &out));
    try testing.expectEqualSlices(u8, "a,b", out[0]);

    try testing.expectEqual(@as(usize, 1), splitLimited("", ",", 0, &out));
    try testing.expectEqualSlices(u8, "", out[0]);

    try testing.expectEqual(@as(usize, 1), splitLimited("", ",", 5, &out));
    try testing.expectEqualSlices(u8, "", out[0]);

    try testing.expectEqual(@as(usize, 2), splitLimited("a,", ",", 5, &out));
    try testing.expectEqualSlices(u8, "a", out[0]);
    try testing.expectEqualSlices(u8, "", out[1]);

    try testing.expectEqual(@as(usize, 2), splitLimited("a, b", ",", 5, &out));
    try testing.expectEqualSlices(u8, "a", out[0]);
    try testing.expectEqualSlices(u8, " b", out[1]);
}

test "header parsing" {
    const gpa = testing.allocator;
    var header = try parseHeader(gpa, .{
        .num = 1,
        .text = "Format: Layer, Start,Text",
    }, null);
    defer header.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), header.column_count);
    try testing.expectEqual(@as(usize, 3), header.field_count);
    try testing.expectEqualStrings("Layer", header.names[0]);
    try testing.expectEqualStrings("Start", header.names[1]);
    try testing.expectEqualStrings("Text", header.names[2]);

    var dupe = try parseHeader(gpa, .{ .num = 1, .text = "Format: a,a,b" }, null);
    defer dupe.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), dupe.column_count);
    try testing.expectEqual(@as(usize, 2), dupe.field_count);
    try testing.expectEqualStrings("a", dupe.names[0]);
    try testing.expectEqualStrings("b", dupe.names[1]);
    try testing.expectEqual(@as(usize, 1), dupe.value_index[0]);
    try testing.expectEqual(@as(usize, 2), dupe.value_index[1]);

    var diag: errors.Diagnostic = .{};
    try testing.expectError(error.CorruptAss, parseHeader(gpa, .{ .num = 4, .text = "nocolon" }, &diag));
    try testing.expectEqual(@as(usize, 4), diag.line_num);
    try testing.expectEqualStrings("expected a colon", diag.message);
    try testing.expectError(error.CorruptAss, parseHeader(gpa, .{ .num = 5, .text = "Something else: x" }, &diag));
    try testing.expectEqualStrings("expected the table header to be named \"Format\"", diag.message);
}

test "row parsing" {
    const gpa = testing.allocator;
    var header = try parseHeader(gpa, .{ .num = 1, .text = "Format: a, b, c" }, null);
    defer header.deinit(gpa);
    var buffers = try RowBuffers.init(gpa, &header);
    defer buffers.deinit(gpa);

    const row = try parseRow(&header, .{ .num = 2, .text = "Item: 1,2,3,4" }, &buffers, null);
    try testing.expectEqualStrings("Item", row.item_type);
    try testing.expectEqualStrings("1", row.get("a").?);
    try testing.expectEqualStrings("2", row.get("b").?);
    try testing.expectEqualStrings("3,4", row.get("c").?);

    var diag: errors.Diagnostic = .{};
    // Python splits on the ": " separator, so a missing separator is the
    // "expected a colon" case and a short row is the "expected N values" case.
    try testing.expectError(
        error.CorruptAss,
        parseRow(&header, .{ .num = 7, .text = "Item:novalue" }, &buffers, &diag),
    );
    try testing.expectEqual(@as(usize, 7), diag.line_num);
    try testing.expectEqualStrings("expected a colon", diag.message);

    try testing.expectError(
        error.CorruptAss,
        parseRow(&header, .{ .num = 9, .text = "Item: novalue" }, &buffers, &diag),
    );
    try testing.expectEqualStrings("expected 3 values", diag.message);

    try testing.expectError(
        error.CorruptAss,
        parseRow(&header, .{ .num = 8, .text = "Item: 1,2" }, &buffers, &diag),
    );
    try testing.expectEqualStrings("expected 3 values", diag.message);
}
