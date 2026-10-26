//! Base config types (port of `bubblesub/cfg/base.py`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Base config error (`ConfigError(RuntimeError)`). The message is carried in
/// `diagnostic` next to the error, following the project-wide convention.
pub const ConfigError = error{ConfigError};

/// Diagnostic buffer for `ConfigError`: a human readable message. Allocated
/// strings live until the owning config replaces them.
pub const Diagnostic = struct {
    /// Static or owned message; owned messages are created by the config that
    /// reports the error and freed by its `deinit`.
    message: []const u8 = "",
    /// Whether `message` was allocated and must be freed.
    owned: bool = false,

    pub fn setStatic(self: *Diagnostic, message: []const u8) void {
        self.clear(std.heap.page_allocator);
        self.message = message;
        self.owned = false;
    }

    /// `error loading <path>: <message>`, formatted with the given allocator.
    pub fn setFormatted(
        self: *Diagnostic,
        gpa: std.mem.Allocator,
        comptime fmt: []const u8,
        args: anytype,
    ) std.mem.Allocator.Error!void {
        self.deinit(gpa);
        self.message = try std.fmt.allocPrint(gpa, fmt, args);
        self.owned = true;
    }

    pub fn clear(self: *Diagnostic, gpa: std.mem.Allocator) void {
        if (self.owned) gpa.free(self.message);
        self.message = "";
        self.owned = false;
    }

    pub fn deinit(self: *Diagnostic, gpa: std.mem.Allocator) void {
        self.clear(gpa);
    }
};

/// Absolute path of `dir` (used where a path — not a directory handle — is
/// needed, e.g. `Config.load(root_dir)`).
pub fn absolutePath(io: Io, dir: Io.Dir, gpa: Allocator) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buffer);
    return gpa.dupe(u8, buffer[0..len]);
}
