//! The override tags the video panel's subtitle tools maintain — `\pos`,
//! `\org`, `\frx`/`\fry`/`\frz`, `\fax`/`\fay` and `\fscx`/`\fscy`
//! (port of the handlers of `bubblesub/ui/video.py`): finding them in a line,
//! removing them and prepending a new value, as the GUI's mouse tools and
//! the `sub-tag` command do.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `clean_ass_tags`: joins `{a}{b}` tag groups into `{ab}` and drops empty
/// `{}` groups.
pub fn cleanAssTags(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '}' and i + 1 < text.len and text[i + 1] == '{') {
            i += 2;
            continue;
        }
        if (text[i] == '{' and i + 1 < text.len and text[i + 1] == '}') {
            i += 2;
            continue;
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Half of the ASS tags a subtitle transform mode maintains.
pub const PairKind = enum { position, origin };

/// The single-number tags (`\frX`, `\faX`, `\fscX`).
pub const ValueKind = enum { rotation, shear, scale };

/// The ASS axis of a value tag.
pub const Axis = enum { x, y, z };

fn axisName(axis: Axis) []const u8 {
    return switch (axis) {
        .x => "x",
        .y => "y",
        .z => "z",
    };
}

/// `\pos(` / `\org(`.
pub fn pairPrefix(kind: PairKind) []const u8 {
    return switch (kind) {
        .position => "\\pos(",
        .origin => "\\org(",
    };
}

/// The tag name used when writing a pair tag (`{\pos(…)}}`).
pub fn pairTagName(kind: PairKind) []const u8 {
    return switch (kind) {
        .position => "pos",
        .origin => "org",
    };
}

/// `_get_regex` of the value handlers.
pub fn valuePrefix(kind: ValueKind, axis: Axis) []const u8 {
    return switch (kind) {
        .rotation => switch (axis) {
            .x => "\\frx",
            .y => "\\fry",
            .z => "\\frz",
        },
        .shear => switch (axis) {
            .x => "\\fax",
            .y => "\\fay",
            .z => "\\faz",
        },
        .scale => switch (axis) {
            .x => "\\fscx",
            .y => "\\fscy",
            .z => "\\fscz",
        },
    };
}

/// Where one tag occurrence sits in the text.
pub const TagSpan = struct {
    start: usize,
    end: usize,
    x: ?f64 = null,
    y: ?f64 = null,
    value: ?f64 = null,
};

/// Finds the first `\pos(`/`\org(` tag and its coordinates.
pub fn findPairTag(text: []const u8, prefix: []const u8) ?TagSpan {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    var index = start + prefix.len;
    const x_value = parseNumber(text, &index) orelse return null;
    if (index >= text.len or text[index] != ',') return null;
    index += 1;
    const y_value = parseNumber(text, &index) orelse return null;
    if (index >= text.len or text[index] != ')') return null;
    return .{ .start = start, .end = index + 1, .x = x_value, .y = y_value };
}

/// Finds the first single-number tag (`\frx`, `\fax`, `\fscx`, …).
pub fn findValueTag(text: []const u8, prefix: []const u8) ?TagSpan {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    var index = start + prefix.len;
    const value = parseNumber(text, &index) orelse return null;
    return .{ .start = start, .end = index, .value = value };
}

/// Python's `float()` for the shapes the tag regexes accept: optional sign,
/// digits and dots. Advances `index` past the number.
fn parseNumber(text: []const u8, index: *usize) ?f64 {
    const start = index.*;
    var end = start;
    if (end < text.len and (text[end] == '-' or text[end] == '+')) end += 1;
    const digits_start = end;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) end += 1;
    if (end == digits_start) return null;
    const value = std.fmt.parseFloat(f64, text[start..end]) catch return null;
    index.* = end;
    return value;
}

/// Removes the tag span from `text` (Python's `regex.sub("", text)`).
pub fn cutSpan(gpa: Allocator, text: []const u8, span: TagSpan) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, text.len - (span.end - span.start));
    @memcpy(out[0..span.start], text[0..span.start]);
    @memcpy(out[span.start..], text[span.end..]);
    return out;
}

/// `regex.sub("", text)` for a pair tag.
pub fn removePairTag(gpa: Allocator, text: []const u8, kind: PairKind) Allocator.Error![]u8 {
    const span = findPairTag(text, pairPrefix(kind)) orelse return gpa.dupe(u8, text);
    return cutSpan(gpa, text, span);
}

/// `regex.sub("", text)` for a value tag.
pub fn removeValueTag(gpa: Allocator, text: []const u8, kind: ValueKind, axis: Axis) Allocator.Error![]u8 {
    const span = findValueTag(text, valuePrefix(kind, axis)) orelse return gpa.dupe(u8, text);
    return cutSpan(gpa, text, span);
}

/// `{{\pos(x,y)}}` / `{{\org(x,y)}}`.
pub fn pairTag(gpa: Allocator, kind: PairKind, x: f64, y: f64) Allocator.Error![]u8 {
    return gpa.print("{{\\{s}({d:.2},{d:.2})}}", .{ pairTagName(kind), x, y });
}

/// `{{\frx45.0}}` / `{{\fax1.00}}` / `{{\fscx100.00}}`.
pub fn valueTag(gpa: Allocator, kind: ValueKind, axis: Axis, value: f64) Allocator.Error![]u8 {
    const name = switch (kind) {
        .rotation => "fr",
        .shear => "fa",
        .scale => "fsc",
    };
    return switch (kind) {
        .rotation => gpa.print("{{\\{s}{s}{d:.1}}}", .{ name, axisName(axis), value }),
        .shear, .scale => gpa.print("{{\\{s}{s}{d:.2}}}", .{ name, axisName(axis), value }),
    };
}

/// Prepends `tag` to `text` and joins adjacent tag groups (`_get_ass_tag` +
/// `clean_ass_tags`).
pub fn prependTag(gpa: Allocator, text: []const u8, tag: []const u8) Allocator.Error![]u8 {
    const combined = try std.mem.concat(gpa, u8, &.{ tag, text });
    defer gpa.free(combined);
    return cleanAssTags(gpa, combined);
}

const testing = std.testing;

test "clean_ass_tags joins and drops empty tag groups" {
    const got = try cleanAssTags(testing.allocator, "{\\pos(1,2)}{\\frz3}text{}more");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("{\\pos(1,2)\\frz3}textmore", got);

    const untouched = try cleanAssTags(testing.allocator, "plain text");
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings("plain text", untouched);
}

test "pair tags are found and removed" {
    const span = findPairTag("{\\pos(12.50,-3)}hello", "\\pos(").?;
    try testing.expectEqual(@as(f64, 12.5), span.x.?);
    try testing.expectEqual(@as(f64, -3), span.y.?);
    const cut = try cutSpan(testing.allocator, "{\\pos(12.50,-3)}hello", span);
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings("{}hello", cut);
    try testing.expect(findPairTag("{\\pos(1,2,3)}x", "\\pos(") == null);
    try testing.expect(findPairTag("no tag here", "\\org(") == null);

    // The regex only covers the tag itself; the empty `{}` left behind is
    // removed by `clean_ass_tags`, exactly like the Python code.
    const removed = try removePairTag(testing.allocator, "a{\\org(1,2)}b", .origin);
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("a{}b", removed);
    const cleaned = try cleanAssTags(testing.allocator, removed);
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("ab", cleaned);
}

test "value tags are found with their initial value" {
    const span = findValueTag("{\\frx45.5}hi", "\\frx").?;
    try testing.expectEqual(@as(f64, 45.5), span.value.?);
    try testing.expect(findValueTag("{\\fry1}", "\\frx") == null);
    const shear = findValueTag("{\\fax-2.25}x", "\\fax").?;
    try testing.expectEqual(@as(f64, -2.25), shear.value.?);

    const removed = try removeValueTag(testing.allocator, "a{\\fscy200}b", .scale, .y);
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("a{}b", removed);
    const cleaned = try cleanAssTags(testing.allocator, removed);
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("ab", cleaned);
}

test "tag text matches the Python formatting" {
    const gpa = testing.allocator;

    const pos = try pairTag(gpa, .position, 12.5, -3);
    defer gpa.free(pos);
    try testing.expectEqualStrings("{\\pos(12.50,-3.00)}", pos);

    const origin = try pairTag(gpa, .origin, 1, 2);
    defer gpa.free(origin);
    try testing.expectEqualStrings("{\\org(1.00,2.00)}", origin);

    const rotation = try valueTag(gpa, .rotation, .z, 45);
    defer gpa.free(rotation);
    try testing.expectEqualStrings("{\\frz45.0}", rotation);

    const shear = try valueTag(gpa, .shear, .x, 1.5);
    defer gpa.free(shear);
    try testing.expectEqualStrings("{\\fax1.50}", shear);

    const scale = try valueTag(gpa, .scale, .y, 100);
    defer gpa.free(scale);
    try testing.expectEqualStrings("{\\fscy100.00}", scale);
}

test "prepend joins adjacent tag groups" {
    const got = try prependTag(testing.allocator, "{\\b1}text", "{\\pos(1.00,2.00)}");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("{\\pos(1.00,2.00)\\b1}text", got);
}

test "tag prefixes match the Python regexes" {
    try testing.expectEqualStrings("\\pos(", pairPrefix(.position));
    try testing.expectEqualStrings("\\org(", pairPrefix(.origin));
    try testing.expectEqualStrings("\\fax", valuePrefix(.shear, .x));
    try testing.expectEqualStrings("\\fay", valuePrefix(.shear, .y));
    try testing.expectEqualStrings("\\fscx", valuePrefix(.scale, .x));
    try testing.expectEqualStrings("\\fscy", valuePrefix(.scale, .y));
}
