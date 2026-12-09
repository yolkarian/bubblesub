//! Registration of this process as a control session: picks a free name,
//! writes the session record next to the socket and removes both at exit.
//! The layout is `protocol.zig`'s; `bubblesub-cli` reads the same files.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const protocol = @import("protocol");

pub const Registration = struct {
    gpa: Allocator,
    io: Io,
    dir: []u8,
    name: []u8,
    socket_path: []u8,
    record_path: []u8,
    /// `<dir>/<name>.log` of a detached session.
    log_path: ?[]u8,

    pub fn deinit(self: *Registration) void {
        self.gpa.free(self.dir);
        self.gpa.free(self.name);
        self.gpa.free(self.socket_path);
        self.gpa.free(self.record_path);
        if (self.log_path) |path| self.gpa.free(path);
        self.* = undefined;
    }

    /// Deletes the socket, the record and the log (at a clean exit; the log
    /// of a session that crashed stays for the post-mortem).
    pub fn remove(self: *Registration) void {
        Io.Dir.cwd().deleteFile(self.io, self.socket_path) catch {};
        Io.Dir.cwd().deleteFile(self.io, self.record_path) catch {};
        if (self.log_path) |path| Io.Dir.cwd().deleteFile(self.io, path) catch {};
    }
};

pub const RegisterOptions = struct {
    /// `--name`; `null` picks `gui` / `gui-<pid>` / `h-<pid>`.
    name: ?[]const u8 = null,
    mode: api.SessionMode,
    pid: i64,
    file: ?[]const u8 = null,
    /// Detached: the session logs to `<dir>/<name>.log`.
    with_log: bool = false,
    app_version: []const u8,
    started: i64,
};

pub const RegisterError = error{
    InvalidName,
    /// Another live session already uses the requested name.
    NameInUse,
    RuntimeDirUnavailable,
} || Allocator.Error;

/// Creates the runtime directory, reserves a name and writes the record.
/// The caller binds the socket to `socket_path` afterwards.
pub fn register(
    gpa: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    options: RegisterOptions,
) RegisterError!Registration {
    const dir = try protocol.runtimeDir(gpa, environ);
    errdefer gpa.free(dir);
    try ensurePrivateDir(gpa, dir);

    const name = try pickName(gpa, io, dir, options);
    errdefer gpa.free(name);
    const socket_path = try protocol.socketPath(gpa, dir, name);
    errdefer gpa.free(socket_path);
    const record_path = try protocol.recordPath(gpa, dir, name);
    errdefer gpa.free(record_path);
    const log_path: ?[]u8 = if (options.with_log) try std.fmt.allocPrint(gpa, "{s}/{s}.log", .{ dir, name }) else null;
    errdefer if (log_path) |path| gpa.free(path);

    const record: protocol.SessionRecord = .{
        .name = name,
        .pid = options.pid,
        .mode = options.mode.name(),
        .socket = socket_path,
        .file = options.file,
        .log = log_path,
        .app_version = options.app_version,
        .started = options.started,
    };
    const text = try std.json.Stringify.valueAlloc(gpa, record, .{ .whitespace = .indent_2 });
    defer gpa.free(text);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = record_path, .data = text }) catch
        return error.RuntimeDirUnavailable;

    return .{
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .name = name,
        .socket_path = socket_path,
        .record_path = record_path,
        .log_path = log_path,
    };
}

/// `mkdir -m 700`; an existing directory is kept as it is.
fn ensurePrivateDir(gpa: Allocator, dir: []const u8) Allocator.Error!void {
    const path = try gpa.dupeSentinel(u8, dir, 0);
    defer gpa.free(path);
    // EEXIST is fine; any other failure shows up when the record is written.
    _ = std.c.mkdir(path, 0o700);
}

fn pickName(gpa: Allocator, io: Io, dir: []const u8, options: RegisterOptions) RegisterError![]u8 {
    if (options.name) |requested| {
        if (!protocol.isValidSessionName(requested)) return error.InvalidName;
        if (isAlive(gpa, io, dir, requested)) return error.NameInUse;
        removeStale(gpa, io, dir, requested);
        return gpa.dupe(u8, requested);
    }
    if (options.mode == .gui) {
        if (!isAlive(gpa, io, dir, "gui")) {
            removeStale(gpa, io, dir, "gui");
            return gpa.dupe(u8, "gui");
        }
        return std.fmt.allocPrint(gpa, "gui-{d}", .{options.pid});
    }
    return std.fmt.allocPrint(gpa, "h-{d}", .{options.pid});
}

/// Whether the session `name` has a record whose process still runs and a
/// socket that accepts connections.
pub fn isAlive(gpa: Allocator, io: Io, dir: []const u8, name: []const u8) bool {
    const record_path = protocol.recordPath(gpa, dir, name) catch return false;
    defer gpa.free(record_path);
    const text = Io.Dir.cwd().readFileAlloc(io, record_path, gpa, .limited(64 * 1024)) catch return false;
    defer gpa.free(text);
    const parsed = std.json.parseFromSlice(protocol.SessionRecord, gpa, text, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (!protocol.processExists(parsed.value.pid)) return false;
    return canConnect(gpa, parsed.value.socket);
}

fn removeStale(gpa: Allocator, io: Io, dir: []const u8, name: []const u8) void {
    const socket_path = protocol.socketPath(gpa, dir, name) catch return;
    defer gpa.free(socket_path);
    const record_path = protocol.recordPath(gpa, dir, name) catch return;
    defer gpa.free(record_path);
    Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    Io.Dir.cwd().deleteFile(io, record_path) catch {};
}

fn canConnect(gpa: Allocator, path: []const u8) bool {
    _ = gpa;
    var address: std.c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= address.path.len) return false;
    @memcpy(address.path[0..path.len], path);
    const fd = unixSocket(false);
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    return std.c.connect(fd, @ptrCast(&address), @sizeOf(std.c.sockaddr.un)) == 0;
}

/// A new `AF_UNIX` stream socket with `FD_CLOEXEC`, and `O_NONBLOCK` when
/// `nonblocking`; -1 on failure. Linux sets both atomically through the
/// `socket` flags. Darwin has no such flags (Zig's `SOCK.CLOEXEC` there is a
/// shim the raw libc call rejects), so `fcntl` sets them right after; only
/// the main thread starts processes, and it is the one running this.
pub fn unixSocket(nonblocking: bool) c_int {
    if (builtin.os.tag == .linux) {
        const nonblock: c_uint = if (nonblocking) std.c.SOCK.NONBLOCK else 0;
        return std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC | nonblock, 0);
    }
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd >= 0) setDescriptorFlags(fd, nonblocking);
    return fd;
}

/// `accept` of a connection that gets the flags of [`unixSocket`] (both of
/// them, `accept4` on Linux); -1 when none is pending.
pub fn acceptNonblocking(fd: c_int) c_int {
    if (builtin.os.tag == .linux) return std.c.accept4(fd, null, null, std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK);
    const client = std.c.accept(fd, null, null);
    if (client >= 0) setDescriptorFlags(client, true);
    return client;
}

fn setDescriptorFlags(fd: c_int, nonblocking: bool) void {
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    if (!nonblocking) return;
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock);
}
