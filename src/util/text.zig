//! Text helpers (port of `sanitize_file_name` and `ucfirst` from
//! `bubblesub/util.py`).
//!
//! `sanitize_file_name` is `re.sub(r"(?u)[^-\w.]", "", …)` in Python: PCRE2
//! runs the very same pattern here, so the class comes from the library rather
//! than from a hand-written table. `ucfirst` asks GLib for the uppercase
//! mapping.

const std = @import("std");
const Allocator = std.mem.Allocator;

const regex = @import("regex.zig");

const c = @import("c_glib");

/// Remove unusable characters from a file name.
///
/// Slashes become underscores, colons become dots and spaces become
/// underscores; then everything outside `[-\w.]` is dropped, the pattern being
/// compiled by PCRE2 — `re.sub(r"(?u)[^-\w.]", "", …)` of the original.
///
/// Python's `re` `\w` is `str.isalnum()` plus the ASCII underscore, i.e.
/// `[\p{L}\p{N}_]`. The class is spelled out in the pattern because PCRE2's
/// `PCRE2_UCP` `\w` is Perlish instead: it also covers `Mn` and every `Pc`
/// character.
///
/// Python additionally resolves `pathlib.Path` arguments to an absolute path;
/// callers that pass a path must do the resolution themselves
/// (`std.Io.Dir.realPathFileAlloc`) because this port takes an opaque byte
/// slice.
pub fn sanitizeFileName(gpa: Allocator, file_name: []const u8) Allocator.Error![]u8 {
    const replaced = try std.mem.replaceOwned(u8, gpa, file_name, "/", "_");
    defer gpa.free(replaced);
    const dotted = try std.mem.replaceOwned(u8, gpa, replaced, ":", ".");
    defer gpa.free(dotted);
    const underscored = try std.mem.replaceOwned(u8, gpa, dotted, " ", "_");
    defer gpa.free(underscored);

    var pattern = regex.Pattern.init("[^-\\p{L}\\p{N}_.]", .{}, null) catch |err| switch (err) {
        // The pattern above is a constant literal class.
        error.CompileFailed => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer pattern.deinit();
    return pattern.replaceAll(gpa, underscored, "");
}

/// Return `source` with its first character uppercased.
///
/// Python does `source[0].upper() + source[1:]`, i.e. the *full* uppercase
/// mapping of the first code point: `"ßa"` becomes `"SSa"`, `"ﬃx"` becomes
/// `"FFIx"`. `g_utf8_strup` applies that full mapping (and the one-code-point
/// `g_unichar_toupper` would leave `ß` alone), but it also uppercases the rest
/// of the string, so only its first character is kept. GLib's mapping is not
/// locale dependent in practice: `g_utf8_strup` special-cases `i` → `I` rather
/// than the Turkish dotted `İ`, which is Python's behaviour too.
pub fn ucfirst(gpa: Allocator, source: []const u8) Allocator.Error![]u8 {
    if (source.len == 0) return gpa.dupe(u8, source);

    const first_len = regex.charLength(source, 0);
    const zfirst = try gpa.dupeSentinel(u8, source[0..first_len], 0);
    defer gpa.free(zfirst);
    const upper = c.g_utf8_strup(zfirst.ptr, @intCast(first_len));
    if (upper == null) return gpa.dupe(u8, source);
    defer c.g_free(@ptrCast(upper));
    const mapped = std.mem.span(upper);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, mapped.len + source.len - first_len);
    try out.appendSlice(gpa, mapped);
    try out.appendSlice(gpa, source[first_len..]);
    return out.toOwnedSlice(gpa);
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
    // Python's `\w` is `str.isalnum()` plus `_`: `²` (No) and `Ⅻ` (Nl) stay,
    // combining marks and format characters do not.
    try expectSanitized("1\u{00b2}2", "1\u{00b2}2");
    try expectSanitized("a_b", "a\u{0301}_b");
    try expectSanitized("Ⅻ", "Ⅻ");
    try expectSanitized("x", "x\u{200c}");
}

test "ucfirst uppercases only the first code point" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "" },
        .{ .input = "abc", .expected = "Abc" },
        .{ .input = "ABC", .expected = "ABC" },
        .{ .input = "éa", .expected = "Éa" },
        // Python's `str.upper()` expands the sharp s.
        .{ .input = "ßa", .expected = "SSa" },
        .{ .input = "ﬃx", .expected = "FFIx" },
        .{ .input = "1abc", .expected = "1abc" },
        .{ .input = "日本語", .expected = "日本語" },
        .{ .input = "😀x", .expected = "😀x" },
        // Only the first character is touched, not the rest of the string.
        .{ .input = "aßc", .expected = "Aßc" },
    };
    for (cases) |case| {
        const actual = try ucfirst(testing.allocator, case.input);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case.expected, actual);
    }
}
