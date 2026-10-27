//! Tests of `BooleanOperation` and `FancyPath`: `cmd/common/bool.py` has no
//! dedicated Python test, so these cover the documented behaviour of the
//! class plus the dialog plumbing of `cmd/common/path.py`.

const std = @import("std");
const api = @import("api");
const cmd_common = @import("root.zig");
const BooleanOperation = cmd_common.BooleanOperation;
const FancyPath = cmd_common.FancyPath;
const testing = std.testing;

const test_util = @import("test_util.zig");
const Fixture = test_util.Fixture;

test "every default spelling applies" {
    try testing.expect(try BooleanOperation.init("1").apply(false));
    try testing.expect(try BooleanOperation.init("yes").apply(false));
    try testing.expect(try BooleanOperation.init("y").apply(false));
    try testing.expect(try BooleanOperation.init("on").apply(false));
    try testing.expect(try BooleanOperation.init("enable").apply(false));

    try testing.expect(!try BooleanOperation.init("0").apply(true));
    try testing.expect(!try BooleanOperation.init("no").apply(true));
    try testing.expect(!try BooleanOperation.init("n").apply(true));
    try testing.expect(!try BooleanOperation.init("off").apply(true));
    try testing.expect(!try BooleanOperation.init("disable").apply(true));

    try testing.expect(try BooleanOperation.init("toggle").apply(false));
    try testing.expect(!try BooleanOperation.init("toggle").apply(true));
}

test "unknown spellings raise" {
    for ([_][]const u8{ "", "maybe", "YES", "Toggle", "true", "1 ", " 0" }) |text| {
        try testing.expectError(error.UnknownOperation, BooleanOperation.init(text).apply(false));
    }
}

test "custom flavours narrow the accepted spellings" {
    // `class VisibilityMode(BooleanOperation)` with YES=["show"], NO=["hide"],
    // TOGGLE=["toggle"].
    const visibility: BooleanOperation.Values = .{
        .yes = &.{"show"},
        .no = &.{"hide"},
        .toggle = &.{"toggle"},
    };
    try testing.expect(try BooleanOperation.withValues("show", visibility).apply(false));
    try testing.expect(!try BooleanOperation.withValues("hide", visibility).apply(false));
    try testing.expect(try BooleanOperation.withValues("toggle", visibility).apply(true) == false);
    for ([_][]const u8{ "yes", "on", "enable", "1" }) |text| {
        try testing.expectError(error.UnknownOperation, BooleanOperation.withValues(text, visibility).apply(false));
    }
}

test "load path uses an explicit path when it exists" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "subs.ass", .data = "[Script Info]\n" });

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(testing.io, &buffer);
    const relative = try std.fmt.bufPrint(buffer[base_len..], "/subs.ass", .{});
    const absolute = buffer[0 .. base_len + relative.len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var path: FancyPath = .{ .api = &f.api, .value = absolute };
    const resolved = try path.getLoadPath(arena_state.allocator(), .SUBS_FILE_FILTER);
    try testing.expectEqualStrings(absolute, resolved);
    // No dialog was opened.
    try testing.expect(f.gui.dialog_directory == null);
}

test "load path rejects a missing file with the Python message" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path: FancyPath = .{ .api = &f.api, .value = "/definitely/not/here.ass" };
    try testing.expectError(error.CommandUnavailable, path.getLoadPath(arena, .SUBS_FILE_FILTER));
    try testing.expectEqualStrings(
        "file \"/definitely/not/here.ass\" does not exist",
        path.message,
    );
}

test "load path asks the dialog and remembers the directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "picked.ass", .data = "" });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(testing.io, &buffer);
    const relative = try std.fmt.bufPrint(buffer[base_len..], "/picked.ass", .{});
    const picked = buffer[0 .. base_len + relative.len];

    f.gui.open_path = picked;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path: FancyPath = .{ .api = &f.api, .value = "" };
    const resolved = try path.getLoadPath(arena, .SUBS_FILE_FILTER);
    try testing.expectEqualStrings(picked, resolved);

    // `self.api.gui.last_directory = path.parent`.
    const expected_dir = std.fs.path.dirname(picked).?;
    try testing.expectEqualStrings(expected_dir, f.api.gui.last_directory.?);
    // The dialog itself was opened in the directory `get_dialog_dir` returned
    // (there was no last directory, so the current one).
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    try testing.expectEqualStrings(cwd, f.gui.dialog_directory.?);

    // A dismissed dialog cancels the command.
    f.gui.open_path = null;
    try testing.expectError(error.CommandCanceled, path.getLoadPath(arena, null));
}

test "save path keeps explicit paths verbatim" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Python returns `Path(self.value).expanduser()` without checking whether
    // the file exists.
    var path: FancyPath = .{ .api = &f.api, .value = "/tmp/nonexistent/x.ass" };
    const resolved = try path.getSavePath(arena, .SUBS_FILE_FILTER, null, null);
    try testing.expectEqualStrings("/tmp/nonexistent/x.ass", resolved);
    try testing.expect(f.gui.dialog_directory == null);
}

test "save path sanitizes the suggested file name" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    f.gui.save_path = "/tmp/out.wav";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path: FancyPath = .{ .api = &f.api, .value = "" };
    const resolved = try path.getSavePath(
        arena,
        .AUDIO_FILE_FILTER,
        "/tmp",
        "audio-file.wav-00:00:01.000..00:00:02.000.wav",
    );
    try testing.expectEqualStrings("/tmp/out.wav", resolved);
    // `:` → `.`, `-`/`.` kept, everything else filtered.
    try testing.expectEqualStrings(
        "audio-file.wav-00.00.01.000..00.00.02.000.wav",
        f.gui.save_file_name.?,
    );
    try testing.expectEqualStrings("/tmp", f.gui.dialog_directory.?);

    // An explicit directory wins over the dialog directory.
    f.gui.save_path = "/tmp/other.wav";
    _ = try path.getSavePath(arena, null, "/var/tmp", null);
    try testing.expectEqualStrings("/var/tmp", f.gui.dialog_directory.?);
    try testing.expect(f.gui.save_file_name == null);

    // A dismissed save dialog cancels the command.
    f.gui.save_path = null;
    try testing.expectError(error.CommandCanceled, path.getSavePath(arena, null, null, null));
}

test "dialog directory falls back to the subtitles path" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // No last directory, no subtitles path: the current directory.
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const dir = try f.api.gui.getDialogDir(testing.allocator);
    defer testing.allocator.free(dir);
    try testing.expectEqualStrings(cwd, dir);

    // With a last directory set, that one is used.
    try f.api.gui.setLastDirectory("/last/used");
    const last = try f.api.gui.getDialogDir(testing.allocator);
    defer testing.allocator.free(last);
    try testing.expectEqualStrings("/last/used", last);
}

test "expand_user resolves the home directory" {
    const path = cmd_common.path;
    const expanded = try path.expandUser(testing.allocator, testing.io, "~/subs.ass");
    defer testing.allocator.free(expanded);
    if (path.homeDirectory(testing.io)) |home| {
        try testing.expect(std.mem.startsWith(u8, expanded, home));
        try testing.expect(std.mem.endsWith(u8, expanded, "/subs.ass"));
    } else {
        try testing.expectEqualStrings("~/subs.ass", expanded);
    }
}
