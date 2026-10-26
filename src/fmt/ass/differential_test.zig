//! Differential tests against the Python reference implementation.
//!
//! `testdata/ass_roundtrip.json` holds inputs fed through
//! `ass_parser.read_ass` + `ass_parser.write_ass` of the reference
//! implementation (https://github.com/bubblesub/ass_parser); every entry
//! stores the resulting text (or the exception) so the Zig port can be
//! compared byte-for-byte.
//!
//! The JSON is a flat array of objects:
//!
//! ```json
//! {"name": "…", "group": "ok", "input": "…", "kind": "ok",
//!  "output": "…" | null, "message": null | "…"}
//! ```
//!
//! `kind` is `ok` (round trip succeeded), `error` (a `CorruptAssError` was
//! raised) or `assert` (the Python code hit a bare `assert`, which the port
//! reports as a corrupt file too).
//!
//! The corpus was produced once by running the reference implementation
//! over the `input` strings; regenerate it the same way if the corpus grows.

const std = @import("std");
const fmt = @import("../root.zig");
const ass = @import("root.zig");

const testing = std.testing;

const corpus_json = @embedFile("testdata/ass_roundtrip.json");

const Case = struct {
    name: []const u8,
    group: []const u8,
    input: []const u8,
    kind: []const u8,
    output: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

/// Parses the corpus; the returned parsed JSON owns the strings and must be
/// deinitialized by the caller.
fn parseCorpus(gpa: std.mem.Allocator) !std.json.Parsed([]Case) {
    return try std.json.parseFromSlice([]Case, gpa, corpus_json, .{});
}

test "round trip matches the python reference" {
    const gpa = testing.allocator;
    const parsed = try parseCorpus(gpa);
    defer parsed.deinit();

    var checked_ok: usize = 0;
    var checked_error: usize = 0;
    for (parsed.value) |case| {
        if (std.mem.eql(u8, case.kind, "ok")) {
            var file = try ass.AssFile.parse(gpa, case.input, null);
            defer file.deinit();
            const text = try file.toOwnedString(gpa);
            defer gpa.free(text);
            testing.expectEqualStrings(case.output.?, text) catch |err| {
                std.debug.print("case \"{s}\" differs\n", .{case.name});
                return err;
            };
            checked_ok += 1;
        } else {
            var diag: ass.Diagnostic = .{};
            try testing.expectError(error.CorruptAss, ass.AssFile.parse(gpa, case.input, &diag));
            // Python's message for a bare `assert` is just "AssertionError";
            // the port reports a corrupt timestamp instead, so only compare
            // messages that Python actually produced.
            if (case.message) |expected| {
                if (std.mem.startsWith(u8, expected, "corrupt ASS file")) {
                    var buffer: [ass.errors.message_capacity + 128]u8 = undefined;
                    testing.expectEqualStrings(expected, diag.fullMessage(&buffer)) catch |err| {
                        std.debug.print("case \"{s}\" message differs\n", .{case.name});
                        return err;
                    };
                }
            }
            checked_error += 1;
        }
    }
    try testing.expect(checked_ok > 50);
    try testing.expect(checked_error > 5);
}

test "corpus covers the documented shapes" {
    const gpa = testing.allocator;
    const parsed = try parseCorpus(gpa);
    defer parsed.deinit();
    var has_bom = false;
    var has_crlf = false;
    var has_style = false;
    var has_event = false;
    var has_extra = false;
    for (parsed.value) |case| {
        if (std.mem.indexOf(u8, case.input, "\xEF\xBB\xBF") != null) has_bom = true;
        if (std.mem.indexOf(u8, case.input, "\r\n") != null) has_crlf = true;
        if (std.mem.indexOf(u8, case.input, "Style:") != null) has_style = true;
        if (std.mem.indexOf(u8, case.input, "Dialogue:") != null) has_event = true;
        if (std.mem.indexOf(u8, case.input, "[Custom Section]") != null) has_extra = true;
    }
    try testing.expect(has_bom);
    try testing.expect(has_crlf);
    try testing.expect(has_style);
    try testing.expect(has_event);
    try testing.expect(has_extra);
}
