//! The contract between a bubblesub session (the GUI or `bubblesub
//! --headless`) and `bubblesub-cli`.
//!
//! Transport: JSON-RPC 2.0, one JSON message per line, over a Unix stream
//! socket in the user's runtime directory. Next to every socket lies a JSON
//! record describing the session, so the client can list and pick sessions
//! without connecting to each of them.
//!
//! Pure Zig on purpose: the client is a static binary without C libraries.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Bumped on incompatible changes; the client refuses a session with another
/// major version.
pub const version: u32 = 1;

/// JSON-RPC methods of the session.
pub const Method = struct {
    /// Handshake and session description.
    pub const session_info = "session.info";
    /// Runs one command given as argv.
    pub const run = "cmd.run";
    /// Runs several commands as one undo step.
    pub const batch = "cmd.batch";
    /// Metadata of the registered commands (help, schema, skill).
    pub const describe = "cmd.describe";
    /// Subscribes the connection to notifications.
    pub const watch = "watch";
    /// Answers once a condition holds.
    pub const wait = "wait";
};

/// Stable error codes of a failed response (`error.code`).
pub const ErrorCode = enum {
    /// The command failed (bad regex, no more undo, …).
    command_error,
    /// Unexpected failure inside the session.
    internal,
    /// Invalid arguments.
    usage,
    unknown_command,
    /// The command cannot run now (nothing selected, no video, …).
    unavailable,
    canceled,
    /// A value only a dialog could have provided is missing.
    needs_input,
    /// The feature only exists as a dialog; `hint` names the commands to use.
    interactive_only,
    /// The document changed since the revision given with `--if-rev`.
    conflict,
    /// The command would lose unsaved changes (`--unsaved`).
    unsaved_changes,
    no_session,
    ambiguous_session,
    connection,
    timeout,
    /// A dialog is open in the GUI.
    busy,

    pub fn name(self: ErrorCode) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(text: []const u8) ?ErrorCode {
        return std.meta.stringToEnum(ErrorCode, text);
    }

    /// Process exit status of `bubblesub-cli` for this error.
    pub fn exitCode(self: ErrorCode) u8 {
        return switch (self) {
            .command_error, .internal => 1,
            .usage, .unknown_command => 2,
            .unavailable, .canceled => 3,
            .needs_input, .interactive_only => 4,
            .conflict, .unsaved_changes => 5,
            .no_session, .ambiguous_session, .connection => 6,
            .timeout, .busy => 7,
        };
    }
};

/// Longest session name; keeps the socket path well within `sun_path`.
pub const max_name_len = 48;

/// Session names are used as file names: letters, digits, `-`, `_` and `.`,
/// not starting with a dot.
pub fn isValidSessionName(text: []const u8) bool {
    if (text.len == 0 or text.len > max_name_len) return false;
    if (text[0] == '.') return false;
    for (text) |char| {
        const ok = std.ascii.isAlphanumeric(char) or char == '-' or char == '_' or char == '.';
        if (!ok) return false;
    }
    return true;
}

/// Directory of the sockets and records: `$XDG_RUNTIME_DIR/bubblesub`, or
/// `/tmp/bubblesub-<uid>` when the variable is not set. Owned by the caller.
pub fn runtimeDir(gpa: Allocator, environ: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ.get("XDG_RUNTIME_DIR")) |dir| {
        if (dir.len > 0) return std.fs.path.join(gpa, &.{ dir, "bubblesub" });
    }
    return std.fmt.allocPrint(gpa, "/tmp/bubblesub-{d}", .{std.os.linux.getuid()});
}

pub fn socketPath(gpa: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}.sock", .{ dir, name });
}

pub fn recordPath(gpa: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ dir, name });
}

/// The JSON file next to a session's socket.
pub const SessionRecord = struct {
    name: []const u8,
    pid: i64,
    /// `gui` or `headless`.
    mode: []const u8,
    socket: []const u8,
    /// Subtitles file given at startup, if any (the live one is in `state`).
    file: ?[]const u8 = null,
    /// Log file of a detached headless session.
    log: ?[]const u8 = null,
    protocol: u32 = version,
    app_version: []const u8,
    /// Unix time in seconds.
    started: i64,
};

/// Whether a process with `pid` exists (signal 0).
pub fn processExists(pid: i64) bool {
    if (pid <= 0 or pid > std.math.maxInt(i32)) return false;
    const rc = std.os.linux.kill(@intCast(pid), @fromBackingInt(@intCast(0)));
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS, .PERM => true,
        else => false,
    };
}

test "session names" {
    try std.testing.expect(isValidSessionName("ep01"));
    try std.testing.expect(isValidSessionName("gui-1234"));
    try std.testing.expect(isValidSessionName("a.b_c"));
    try std.testing.expect(!isValidSessionName(""));
    try std.testing.expect(!isValidSessionName(".hidden"));
    try std.testing.expect(!isValidSessionName("a/b"));
    try std.testing.expect(!isValidSessionName("with space"));
    try std.testing.expect(!isValidSessionName(&@as([49]u8, @splat('x'))));
}

test "error codes map to exit statuses" {
    try std.testing.expectEqual(@as(u8, 2), ErrorCode.usage.exitCode());
    try std.testing.expectEqual(@as(u8, 4), ErrorCode.needs_input.exitCode());
    try std.testing.expectEqual(@as(u8, 6), ErrorCode.no_session.exitCode());
    try std.testing.expectEqual(ErrorCode.conflict, ErrorCode.fromName("conflict").?);
    try std.testing.expectEqual(@as(?ErrorCode, null), ErrorCode.fromName("nope"));
}

test "runtime dir" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("XDG_RUNTIME_DIR", "/run/user/1000");
    const dir = try runtimeDir(std.testing.allocator, &environ);
    defer std.testing.allocator.free(dir);
    try std.testing.expectEqualStrings("/run/user/1000/bubblesub", dir);

    const sock = try socketPath(std.testing.allocator, dir, "ep01");
    defer std.testing.allocator.free(sock);
    try std.testing.expectEqualStrings("/run/user/1000/bubblesub/ep01.sock", sock);
}

test "the current process exists" {
    try std.testing.expect(processExists(std.os.linux.getpid()));
    try std.testing.expect(!processExists(0));
}
