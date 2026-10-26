//! Text helpers (port of `sanitize_file_name` and `ucfirst` from
//! `bubblesub/util.py`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const unicode_table = @import("unicode_table.zig");

/// Replaces every character outside `[-\w.]` (Unicode `\w`), then removes the
/// slash, colon and space replacements introduced before that.
fn isWordCodePoint(cp: u21) bool {
    if (cp == '_') return true; // `\w` includes the underscore
    // Binary search over the sorted, non-overlapping alphanumeric ranges.
    var lo: usize = 0;
    var hi: usize = unicode_table.word_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const range = unicode_table.word_ranges[mid];
        if (cp < range.first) {
            hi = mid;
        } else if (cp > range.last) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Remove unusable characters from a file name.
///
/// Slashes become underscores, colons become dots and spaces become
/// underscores; then everything outside `[-\w.]` (`\w` being Python's
/// Unicode `\w`) is dropped.
///
/// Python additionally resolves `pathlib.Path` arguments to an absolute path;
/// callers that pass a path must do the resolution themselves
/// (`std.Io.Dir.realPathFileAlloc`) because this port takes an opaque byte
/// slice.
pub fn sanitizeFileName(gpa: Allocator, file_name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, file_name.len);

    var view = std.unicode.Utf8View.init(file_name) catch {
        // Python strings are always valid Unicode; an invalid byte sequence
        // can only come from a non-UTF-8 path, which we map byte-wise.
        for (file_name) |c| {
            switch (c) {
                '/' => try out.append(gpa, '_'),
                ':' => try out.append(gpa, '.'),
                ' ' => try out.append(gpa, '_'),
                '-', '.', '_', '0'...'9', 'A'...'Z', 'a'...'z' => try out.append(gpa, c),
                else => {},
            }
        }
        return out.toOwnedSlice(gpa);
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            '/' => try out.append(gpa, '_'),
            ':' => try out.append(gpa, '.'),
            ' ' => try out.append(gpa, '_'),
            '-' => try out.append(gpa, '-'),
            else => if (isWordCodePoint(cp) or cp == '.') {
                var buffer: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
                try out.appendSlice(gpa, buffer[0..len]);
            },
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Return `source` with its first character uppercased.
///
/// Python does `source[0].upper() + source[1:]` on code points, so `"ßa"`
/// becomes `"SSa"` (the mapping expands); this port produces the same full
/// uppercase mapping per code point.
pub fn ucfirst(gpa: Allocator, source: []const u8) Allocator.Error![]u8 {
    if (source.len == 0) return gpa.dupe(u8, source);

    var view = std.unicode.Utf8View.init(source) catch return gpa.dupe(u8, source);
    var it = view.iterator();
    const first = it.nextCodepoint() orelse return gpa.dupe(u8, source);
    const rest_start = it.i;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try upperCodePoint(gpa, &out, first);
    try out.appendSlice(gpa, source[rest_start..]);
    return out.toOwnedSlice(gpa);
}

/// Appends the full uppercase mapping of `cp` to `out`.
fn upperCodePoint(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    if (cp < 0x80) {
        try out.append(gpa, std.ascii.toUpper(@intCast(cp)));
        return;
    }
    var lo: usize = 0;
    var hi: usize = unicode_table.upper_entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const entry = unicode_table.upper_entries[mid];
        if (cp < entry.cp) {
            hi = mid;
        } else if (cp > entry.cp) {
            lo = mid + 1;
        } else {
            const blob = unicode_table.case_blob[entry.offset..][0..entry.len];
            try out.appendSlice(gpa, blob);
            return;
        }
    }
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
    try out.appendSlice(gpa, buffer[0..len]);
}

const testing = std.testing;

fn expectSanitized(expected: []const u8, input: []const u8) !void {
    const actual = try sanitizeFileName(testing.allocator, input);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "sanitizeFileName replaces and strips characters" {
    try expectSanitized("_a_b_c.mkv", "/a/b/c.mkv");
    try expectSanitized("a.b_c", "a:b c");
    try expectSanitized("日本_語.mkv", "日本 語.mkv");
    try expectSanitized("x-y_z.w.1", "x-y_z.w.1");
    try expectSanitized("ab", "a\\b");
    try expectSanitized("tabhere", "tab\there");
    try expectSanitized("", "");
    try expectSanitized("...", "...");
    try expectSanitized("Ünïcödé", "Ünïcödé");
    try expectSanitized("emoji", "emoji😀");
}

test "ucfirst uppercases only the first code point" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "" },
        .{ .input = "abc", .expected = "Abc" },
        .{ .input = "ABC", .expected = "ABC" },
        .{ .input = "éa", .expected = "Éa" },
        // Python's str.upper() expands the sharp s.
        .{ .input = "ßa", .expected = "SSa" },
        .{ .input = "1abc", .expected = "1abc" },
        .{ .input = "日本語", .expected = "日本語" },
        .{ .input = "😀x", .expected = "😀x" },
    };
    for (cases) |case| {
        const actual = try ucfirst(testing.allocator, case.input);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case.expected, actual);
    }
}
