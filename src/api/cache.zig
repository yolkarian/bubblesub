//! Caching utilities (port of `bubblesub/cache.py`).
//!
//! The Python original pickles arbitrary objects into `$XDG_CACHE_HOME/
//! bubblesub/<name>.dat`. The Zig port persists opaque byte strings instead
//! (`load` returns the bytes that `save` wrote), wrapped in a small header so
//! that foreign files — e.g. leftover pickle files from the Python program —
//! are reported as a cache miss rather than misinterpreted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Suffix of cache files (`CACHE_SUFFIX`).
pub const CACHE_SUFFIX = ".dat";

/// Header written in front of every cache payload.
pub const magic = "BSUBv1\x00";

/// Largest cache file read back (the original pickles media indexes).
pub const max_file_size: usize = 512 * 1024 * 1024;

/// Full path of a cache file: `<cache_dir>/<name>.dat` (owned by the caller).
pub fn filePath(gpa: Allocator, cache_dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    const file_name = try std.mem.concat(gpa, u8, &.{ name, CACHE_SUFFIX });
    defer gpa.free(file_name);
    return std.fs.path.join(gpa, &.{ cache_dir, file_name });
}

/// Loads the bytes stored under `name`, or `null` when the cache is missing,
/// unreadable as a cache file, or written by a different format version.
pub fn load(gpa: Allocator, io: Io, cache_dir: []const u8, name: []const u8) !?[]u8 {
    const path = try filePath(gpa, cache_dir, name);
    defer gpa.free(path);

    const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer gpa.free(data);

    if (data.len < magic.len or !std.mem.eql(u8, data[0..magic.len], magic)) {
        // Not one of our files: `pickle.load` would raise here as well.
        gpa.free(data);
        return null;
    }
    const payload = try gpa.dupe(u8, data[magic.len..]);
    gpa.free(data);
    return payload;
}

/// Stores `bytes` under `name`, creating the cache directory if needed.
pub fn save(io: Io, cache_dir: []const u8, name: []const u8, bytes: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, cache_dir);
    // The payload can be large, so the header and the body are streamed to the
    // file instead of being concatenated in memory first.
    const path = try filePath(std.heap.page_allocator, cache_dir, name);
    defer std.heap.page_allocator.free(path);

    var file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, magic);
    try file.writeStreamingAll(io, bytes);
}

/// Deletes every `*.dat` file in the cache directory (`wipe_cache`). A missing
/// directory means there is nothing to wipe.
pub fn wipe(io: Io, cache_dir: []const u8) !void {
    var dir = Io.Dir.cwd().openDir(io, cache_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, CACHE_SUFFIX)) continue;
        try dir.deleteFile(io, entry.name);
    }
}

const testing = std.testing;

fn tempDirPath(dir: std.Io.Dir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

test "save then load round trips" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    try testing.expectEqual(@as(?[]u8, null), try load(testing.allocator, testing.io, dir, "probe"));

    try save(testing.io, dir, "probe", "hello\x00world");
    const data = (try load(testing.allocator, testing.io, dir, "probe")).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("hello\x00world", data);

    // Overwriting replaces the payload.
    try save(testing.io, dir, "probe", "second");
    const second = (try load(testing.allocator, testing.io, dir, "probe")).?;
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("second", second);
}

test "foreign files are a cache miss" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "legacy.dat", .data = "a pickle file" });
    try testing.expectEqual(@as(?[]u8, null), try load(testing.allocator, testing.io, dir, "legacy"));

    // A truncated header is a miss too.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "short.dat", .data = "BSU" });
    try testing.expectEqual(@as(?[]u8, null), try load(testing.allocator, testing.io, dir, "short"));
}

test "wipe removes only .dat files and tolerates a missing directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    try save(testing.io, dir, "one", "1");
    try save(testing.io, dir, "two", "2");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep.txt", .data = "x" });
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/nested.dat", .data = "x" });

    try wipe(testing.io, dir);

    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "one.dat", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "two.dat", .{}));
    try tmp.dir.access(testing.io, "keep.txt", .{});
    try tmp.dir.access(testing.io, "sub/nested.dat", .{});

    // A directory that does not exist is not an error.
    const missing = try std.fs.path.join(testing.allocator, &.{ dir, "does-not-exist" });
    defer testing.allocator.free(missing);
    try wipe(testing.io, missing);
}
