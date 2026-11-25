//! The control server: accepts `bubblesub-cli` connections on the session's
//! Unix socket and serves JSON-RPC 2.0 requests, one JSON message per line.
//!
//! Everything runs on the GLib main loop — the GTK loop in the GUI, a plain
//! `GMainLoop` headless — so requests execute on the main thread like a menu
//! click would, and the GUI repaints from the same signals. Sockets are
//! watched with `g_unix_fd_add`; responses are written with `send` and
//! `MSG_NOSIGNAL`, so a client that went away cannot kill the editor.
//!
//! Methods (see `protocol.Method`): `session.info`, `cmd.run`, `cmd.batch`,
//! `cmd.describe`, `watch` (notifications `{"method":"notify",…}`) and
//! `wait` (answers when a condition holds or its timeout expires).
//!
//! While the GUI runs a modal dialog (a nested main loop), requests stay
//! queued: the dialog holds document state that a concurrent change would
//! invalidate. A dialog opened by a request itself (`--interactive`) also
//! blocks further requests until it closes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const c = @import("c_glib");
const api = @import("api");
const util = @import("util");
const protocol = @import("protocol");

const runner_mod = @import("runner.zig");
const describe = @import("describe.zig");
const main_loop = util.main_loop;

pub const Options = struct {
    socket_path: []const u8,
    /// A person sits at a GUI (`--interactive` possible).
    gui_session: bool,
    app_version: []const u8,
    /// GUI: whether a dialog's nested loop is running right now.
    busy: ?Busy = null,

    pub const Busy = struct {
        ctx: ?*anyopaque,
        isBusy: *const fn (ctx: ?*anyopaque) bool,
    };
};

/// Notification topics of `watch`.
pub const Topic = enum {
    /// The document changed (`rev`), or a file was loaded.
    subs,
    selection,
    /// Playhead, pause and readiness.
    playback,
    /// Streams loaded, failed or switched.
    media,
    log,
    /// The session is closing.
    session,
};
const Topics = std.EnumSet(Topic);

pub const Condition = enum {
    media_ready,
    selection_changed,
    subs_changed,
    playback_stopped,

    fn fromName(text: []const u8) ?Condition {
        const map = std.StaticStringMap(Condition).initComptime(.{
            .{ "media-ready", .media_ready },
            .{ "selection-changed", .selection_changed },
            .{ "subs-changed", .subs_changed },
            .{ "playback-stopped", .playback_stopped },
        });
        return map.get(text);
    }

    fn name(self: Condition) []const u8 {
        return switch (self) {
            .media_ready => "media-ready",
            .selection_changed => "selection-changed",
            .subs_changed => "subs-changed",
            .playback_stopped => "playback-stopped",
        };
    }
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    api: *api.Api,
    runner: runner_mod.Runner,
    options: Options,
    listen_fd: c_int = -1,
    listen_source: c.guint = 0,
    clients: std.ArrayList(*Client) = .empty,
    waits: std.ArrayList(*Wait) = .empty,
    /// Topics with an event since the last flush.
    pending: Topics = .empty,
    flush_source: c.guint = 0,
    /// Requests are held back while the GUI is busy; this timer retries.
    retry_source: c.guint = 0,
    /// The last selection change seen, for `wait selection-changed`.
    selection_serial: u64 = 0,

    /// Binds the socket and starts serving.
    pub fn start(gpa: Allocator, io: Io, a: *api.Api, options: Options) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .api = a,
            .runner = .{ .api = a, .gui_session = options.gui_session },
            .options = options,
        };
        self.listen_fd = try listenUnix(gpa, options.socket_path);
        errdefer _ = std.c.close(self.listen_fd);
        self.listen_source = main_loop.addFdWatch(self.listen_fd, main_loop.IoCondition.in, onAccept, self);
        try self.connectSignals();
        return self;
    }

    /// Tells the watchers the session closes, drops every client and closes
    /// the socket. The caller removes the socket file (`Registration`).
    pub fn stop(self: *Server) void {
        self.disconnectSignals();
        self.notifyAll(.session, "{\"event\":\"closing\"}");
        for (self.waits.items) |wait| {
            self.answerWaitError(wait, .connection, "the session is closing");
            self.gpa.destroy(wait);
        }
        // `closeClient` scans the waits of the client it closes.
        self.waits.deinit(self.gpa);
        self.waits = .empty;
        while (self.clients.items.len > 0) self.closeClient(self.clients.items[0], false);
        self.clients.deinit(self.gpa);
        if (self.flush_source != 0) main_loop.removeSource(self.flush_source);
        if (self.retry_source != 0) main_loop.removeSource(self.retry_source);
        if (self.listen_source != 0) main_loop.removeSource(self.listen_source);
        _ = std.c.close(self.listen_fd);
        self.gpa.destroy(self);
    }

    fn isBusy(self: *Server) bool {
        const busy = self.options.busy orelse return false;
        return busy.isBusy(busy.ctx);
    }

    // -- connections ----------------------------------------------------------

    fn onAccept(fd: c_int, condition: c.GIOCondition, data: ?*anyopaque) callconv(.c) c.gboolean {
        _ = condition;
        const self: *Server = @ptrCast(@alignCast(data.?));
        while (true) {
            const client_fd = std.c.accept4(fd, null, null, std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK);
            if (client_fd < 0) break;
            self.addClient(client_fd) catch {
                _ = std.c.close(client_fd);
                break;
            };
        }
        return main_loop.SOURCE_CONTINUE;
    }

    fn addClient(self: *Server, fd: c_int) !void {
        const client = try self.gpa.create(Client);
        errdefer self.gpa.destroy(client);
        client.* = .{ .server = self, .fd = fd };
        try self.clients.append(self.gpa, client);
        client.watch();
    }

    /// Forgets a client. `from_callback`: called from the client's own watch,
    /// which then returns `SOURCE_REMOVE` instead of being removed here.
    fn closeClient(self: *Server, client: *Client, from_callback: bool) void {
        if (!from_callback and client.source != 0) main_loop.removeSource(client.source);
        client.source = 0;
        var i: usize = self.waits.items.len;
        while (i > 0) {
            i -= 1;
            const wait = self.waits.items[i];
            if (wait.client != client) continue;
            wait.cancelTimer();
            _ = self.waits.swapRemove(i);
            self.gpa.free(wait.id);
            self.gpa.destroy(wait);
        }
        for (self.clients.items, 0..) |candidate, index| {
            if (candidate == client) {
                _ = self.clients.swapRemove(index);
                break;
            }
        }
        _ = std.c.close(client.fd);
        client.buffer.deinit(self.gpa);
        self.gpa.destroy(client);
    }

    /// Handles the complete lines of every client, unless the GUI is busy.
    fn processAll(self: *Server) void {
        var i: usize = 0;
        while (i < self.clients.items.len) {
            const client = self.clients.items[i];
            if (client.process()) {
                i += 1;
            } else {
                self.closeClient(client, false);
            }
        }
    }

    fn scheduleRetry(self: *Server) void {
        if (self.retry_source != 0) return;
        self.retry_source = main_loop.addTimeout(100, onRetry, self);
    }

    fn onRetry(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Server = @ptrCast(@alignCast(data.?));
        if (self.isBusy()) return main_loop.SOURCE_CONTINUE;
        self.retry_source = 0;
        self.processAll();
        return main_loop.SOURCE_REMOVE;
    }

    // -- requests -------------------------------------------------------------

    /// Answers one request line; returns the response line (without the
    /// newline), or null for a notification without an id.
    fn handle(self: *Server, arena: Allocator, client: *Client, line: []const u8) runner_mod.Error!?[]const u8 {
        const request = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch
            return try rpcError(arena, null, -32700, "parse error: the request is not valid JSON");
        if (request != .object) return try rpcError(arena, null, -32600, "invalid request: not an object");
        const object = request.object;
        const id = object.get("id");
        const method_value = object.get("method") orelse return try rpcError(arena, id, -32600, "invalid request: no method");
        if (method_value != .string) return try rpcError(arena, id, -32600, "invalid request: method must be a string");
        const method = method_value.string;
        const params: std.json.ObjectMap = if (object.get("params")) |value| switch (value) {
            .object => |map| map,
            else => return try rpcError(arena, id, -32602, "params must be an object"),
        } else .empty;

        const result: []const u8 = if (std.mem.eql(u8, method, protocol.Method.session_info))
            try self.sessionInfo(arena)
        else if (std.mem.eql(u8, method, protocol.Method.run)) blk: {
            const argv = stringArray(arena, params.get("argv")) catch
                return try rpcError(arena, id, -32602, "argv must be an array of strings");
            const opts = parseOptions(params.get("options")) catch |err|
                return try rpcError(arena, id, -32602, @errorName(err));
            break :blk try self.runner.run(arena, argv, opts);
        } else if (std.mem.eql(u8, method, protocol.Method.batch)) blk: {
            const items = batchItems(arena, params.get("items")) catch
                return try rpcError(arena, id, -32602, "items must be an array of argv arrays or command lines");
            const opts = parseOptions(params.get("options")) catch |err|
                return try rpcError(arena, id, -32602, @errorName(err));
            const atomic = if (params.get("atomic")) |value| value == .bool and value.bool else true;
            break :blk try self.runner.batch(arena, items, atomic, opts);
        } else if (std.mem.eql(u8, method, protocol.Method.describe))
            try self.describeCommands(arena)
        else if (std.mem.eql(u8, method, protocol.Method.watch)) blk: {
            const topics = parseTopics(params.get("topics")) catch
                return try rpcError(arena, id, -32602, "topics must be an array of: subs, selection, playback, media, log, session, all");
            client.topics = topics;
            break :blk try writeJson(arena, .{ .ok = true });
        } else if (std.mem.eql(u8, method, protocol.Method.wait)) {
            return try self.startWait(arena, client, id, params);
        } else return try rpcError(arena, id, -32601, "method not found");

        return try rpcResult(arena, id, result);
    }

    fn sessionInfo(self: *Server, arena: Allocator) Allocator.Error![]const u8 {
        const a = self.api;
        return writeJson(arena, .{
            .name = a.session.name,
            .mode = a.session.mode.name(),
            .pid = a.session.pid,
            .protocol = protocol.version,
            .app_version = self.options.app_version,
            .file = a.subs.path,
            .rev = a.subs.revision,
            .dirty = a.undo.needsSave(),
            .events = a.subs.events().len(),
        });
    }

    fn describeCommands(self: *Server, arena: Allocator) Allocator.Error![]const u8 {
        var aw: Io.Writer.Allocating = .init(arena);
        var js: std.json.Stringify = .{ .writer = &aw.writer };
        describe.write(arena, &js, self.options.app_version, try describe.registered(arena, self.api)) catch
            return error.OutOfMemory;
        return aw.written();
    }

    // -- wait -----------------------------------------------------------------

    fn startWait(self: *Server, arena: Allocator, client: *Client, id: ?std.json.Value, params: std.json.ObjectMap) Allocator.Error!?[]const u8 {
        const condition_name = if (params.get("condition")) |value| (if (value == .string) value.string else "") else "";
        const condition = Condition.fromName(condition_name) orelse
            return try rpcError(arena, id, -32602, "condition must be one of: media-ready, selection-changed, subs-changed, playback-stopped");
        const timeout_ms: u32 = if (params.get("timeout_ms")) |value| switch (value) {
            .integer => |ms| @intCast(std.math.clamp(ms, 0, std.math.maxInt(i32))),
            else => 30_000,
        } else 30_000;

        if (self.conditionHolds(condition, null)) {
            return try rpcResult(arena, id, try self.waitResult(arena, condition));
        }

        const wait = try self.gpa.create(Wait);
        errdefer self.gpa.destroy(wait);
        wait.* = .{
            .server = self,
            .client = client,
            .id = try std.json.Stringify.valueAlloc(self.gpa, id orelse .null, .{}),
            .condition = condition,
            .rev = self.api.subs.revision,
            .selection_serial = self.selection_serial,
        };
        errdefer self.gpa.free(wait.id);
        try self.waits.append(self.gpa, wait);
        wait.timer = main_loop.addTimeout(@max(timeout_ms, 1), Wait.onTimeout, wait);
        return null;
    }

    fn conditionHolds(self: *Server, condition: Condition, wait: ?*const Wait) bool {
        const a = self.api;
        return switch (condition) {
            .media_ready => streamSettled(a.video.currentStream()) and streamSettled(a.audio.currentStream()),
            .playback_stopped => a.playback.isPaused(),
            .subs_changed => if (wait) |w| a.subs.revision != w.rev else false,
            .selection_changed => if (wait) |w| self.selection_serial != w.selection_serial else false,
        };
    }

    fn waitResult(self: *Server, arena: Allocator, condition: Condition) Allocator.Error![]const u8 {
        const a = self.api;
        return writeJson(arena, .{
            .ok = true,
            .condition = condition.name(),
            .rev = a.subs.revision,
            .media = .{
                .video = streamState(a.video.currentStream()),
                .audio = streamState(a.audio.currentStream()),
            },
        });
    }

    fn checkWaits(self: *Server) void {
        var i: usize = 0;
        while (i < self.waits.items.len) {
            const wait = self.waits.items[i];
            if (!self.conditionHolds(wait.condition, wait)) {
                i += 1;
                continue;
            }
            _ = self.waits.swapRemove(i);
            wait.cancelTimer();
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const result = self.waitResult(arena, wait.condition) catch "{\"ok\":true}";
            const line = rpcResultRaw(arena, wait.id, result) catch null;
            if (line) |text| wait.client.send(text);
            self.gpa.free(wait.id);
            self.gpa.destroy(wait);
        }
    }

    fn answerWaitError(self: *Server, wait: *Wait, code: protocol.ErrorCode, message: []const u8) void {
        wait.cancelTimer();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const result = writeJson(arena, .{
            .ok = false,
            .@"error" = .{ .code = code.name(), .message = message },
        }) catch return;
        const line = rpcResultRaw(arena, wait.id, result) catch return;
        wait.client.send(line);
        self.gpa.free(wait.id);
    }

    // -- notifications --------------------------------------------------------

    fn connectSignals(self: *Server) !void {
        const a = self.api;
        const gpa = self.gpa;
        try a.subs.events().changed.connect(gpa, self, onSubsChanged);
        try a.subs.styles().changed.connect(gpa, self, onSubsChanged);
        try a.subs.scriptInfo().changed.connect(gpa, self, onSubsChanged);
        try a.subs.loaded.connect(gpa, self, onSubsChanged);
        try a.subs.selection_changed.connect(gpa, self, onSelectionChanged);
        try a.playback.current_pts_changed.connect(gpa, self, onPlaybackChanged);
        try a.playback.pause_changed.connect(gpa, self, onPauseChanged);
        try a.playback.state_changed.connect(gpa, self, onPlaybackStateChanged);
        try a.video.stream_loaded.connect(gpa, self, onVideoStream);
        try a.video.stream_errored.connect(gpa, self, onVideoStream);
        try a.video.stream_unloaded.connect(gpa, self, onVideoStream);
        try a.audio.stream_loaded.connect(gpa, self, onAudioStream);
        try a.audio.stream_errored.connect(gpa, self, onAudioStream);
        try a.audio.stream_unloaded.connect(gpa, self, onAudioStream);
        try a.log.logged.connect(gpa, self, onLogged);
    }

    fn disconnectSignals(self: *Server) void {
        const a = self.api;
        a.subs.events().changed.disconnectAll(self);
        a.subs.styles().changed.disconnectAll(self);
        a.subs.scriptInfo().changed.disconnectAll(self);
        a.subs.loaded.disconnectAll(self);
        a.subs.selection_changed.disconnectAll(self);
        a.playback.current_pts_changed.disconnectAll(self);
        a.playback.pause_changed.disconnectAll(self);
        a.playback.state_changed.disconnectAll(self);
        a.video.stream_loaded.disconnectAll(self);
        a.video.stream_errored.disconnectAll(self);
        a.video.stream_unloaded.disconnectAll(self);
        a.audio.stream_loaded.disconnectAll(self);
        a.audio.stream_errored.disconnectAll(self);
        a.audio.stream_unloaded.disconnectAll(self);
        a.log.logged.disconnectAll(self);
    }

    fn onSubsChanged(self: *Server) void {
        self.mark(.subs);
    }

    fn onSelectionChanged(self: *Server, change: api.SelectionChange) void {
        if (!change.changed) return;
        self.selection_serial +%= 1;
        self.mark(.selection);
    }

    fn onPlaybackChanged(self: *Server) void {
        self.mark(.playback);
    }

    fn onPauseChanged(self: *Server, _: bool) void {
        self.mark(.playback);
    }

    fn onPlaybackStateChanged(self: *Server, _: api.PlaybackState) void {
        self.mark(.playback);
        self.mark(.media);
    }

    fn onVideoStream(self: *Server, _: *api.VideoStream) void {
        self.mark(.media);
    }

    fn onAudioStream(self: *Server, _: *api.AudioStream) void {
        self.mark(.media);
    }

    fn onLogged(self: *Server, entry: api.LogEntry) void {
        if (entry.level == .debug) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const payload = writeJson(arena_state.allocator(), .{ .level = entry.level.name(), .text = entry.text }) catch return;
        self.notifyAll(.log, payload);
    }

    /// Records an event; one idle flush sends one notification per topic, so
    /// a command touching a hundred lines notifies once.
    fn mark(self: *Server, topic: Topic) void {
        self.pending.insert(topic);
        if (self.flush_source != 0) return;
        self.flush_source = c.g_idle_add(onFlush, self);
    }

    fn onFlush(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Server = @ptrCast(@alignCast(data.?));
        self.flush_source = 0;
        const pending = self.pending;
        self.pending = .empty;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const a = self.api;
        var it = pending.iterator();
        while (it.next()) |topic| {
            const payload: ?[]const u8 = switch (topic) {
                .subs => writeJson(arena, .{
                    .rev = a.subs.revision,
                    .events = a.subs.events().len(),
                    .file = a.subs.path,
                    .dirty = a.undo.needsSave(),
                }) catch null,
                .selection => selectionPayload(arena, a) catch null,
                .playback => writeJson(arena, .{
                    .state = a.playback.getState().name(),
                    .pts = a.playback.currentPts(),
                    .paused = a.playback.isPaused(),
                }) catch null,
                .media => writeJson(arena, .{
                    .video = streamState(a.video.currentStream()),
                    .audio = streamState(a.audio.currentStream()),
                }) catch null,
                .log, .session => null,
            };
            if (payload) |text| self.notifyAll(topic, text);
        }
        self.checkWaits();
        return main_loop.SOURCE_REMOVE;
    }

    /// Sends `{"jsonrpc":"2.0","method":"notify","params":{"topic":…,…payload}}`
    /// to the clients watching `topic`.
    fn notifyAll(self: *Server, topic: Topic, payload: []const u8) void {
        var watched = false;
        for (self.clients.items) |client| {
            if (client.topics.contains(topic)) watched = true;
        }
        if (!watched) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var aw: Io.Writer.Allocating = .init(arena_state.allocator());
        const w = &aw.writer;
        // `payload` is an object; splice the topic in as its first field.
        const body = if (payload.len >= 2) payload[1 .. payload.len - 1] else "";
        w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"notify\",\"params\":{{\"topic\":\"{s}\"{s}{s}}}}}", .{
            @tagName(topic),
            if (body.len > 0) "," else "",
            body,
        }) catch return;
        for (self.clients.items) |client| {
            if (client.topics.contains(topic)) client.send(aw.written());
        }
    }
};

/// One connection.
const Client = struct {
    server: *Server,
    fd: c_int,
    source: c.guint = 0,
    /// Bytes received and not handled yet.
    buffer: std.ArrayList(u8) = .empty,
    topics: Topics = .empty,
    /// A write failed; the connection is closed at the next chance.
    broken: bool = false,

    fn watch(self: *Client) void {
        self.source = main_loop.addFdWatch(
            self.fd,
            main_loop.IoCondition.in | main_loop.IoCondition.hup | main_loop.IoCondition.err,
            onReadable,
            self,
        );
    }

    fn onReadable(fd: c_int, condition: c.GIOCondition, data: ?*anyopaque) callconv(.c) c.gboolean {
        _ = fd;
        const self: *Client = @ptrCast(@alignCast(data.?));
        const server = self.server;
        var eof = (condition & (main_loop.IoCondition.hup | main_loop.IoCondition.err)) != 0;
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            const n = std.c.read(self.fd, &chunk, chunk.len);
            if (n > 0) {
                self.buffer.appendSlice(server.gpa, chunk[0..@intCast(n)]) catch {
                    eof = true;
                    break;
                };
                continue;
            }
            if (n == 0) eof = true;
            break; // EAGAIN (or an error, handled as EOF by the next poll)
        }
        // This source ends here (`SOURCE_REMOVE`); a new watch is added once
        // the requests are handled, see `process`.
        self.source = 0;
        const alive = self.process();
        if (!alive or eof) {
            server.closeClient(self, true);
            return main_loop.SOURCE_REMOVE;
        }
        self.watch();
        return main_loop.SOURCE_REMOVE;
    }

    /// Handles every complete line; returns false when the client is gone.
    /// The client's watch is off meanwhile: a request that opens a dialog
    /// spins a nested main loop, which must not re-enter this client.
    fn process(self: *Client) bool {
        const server = self.server;
        const had_watch = self.source != 0;
        if (had_watch) {
            main_loop.removeSource(self.source);
            self.source = 0;
        }
        defer if (had_watch and !self.broken) self.watch();
        while (!self.broken) {
            const newline = std.mem.findScalar(u8, self.buffer.items, '\n') orelse break;
            if (server.isBusy()) {
                server.scheduleRetry();
                break;
            }
            var arena_state = std.heap.ArenaAllocator.init(server.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const line = arena.dupe(u8, std.mem.trimEnd(u8, self.buffer.items[0..newline], "\r")) catch return false;
            self.buffer.replaceRange(server.gpa, 0, newline + 1, &.{}) catch return false;
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            const response = server.handle(arena, self, line) catch
                (rpcError(arena, null, -32603, "out of memory") catch return false);
            if (response) |text| self.send(text);
        }
        return !self.broken;
    }

    /// Writes one line (blocking up to a few seconds per chunk).
    fn send(self: *Client, text: []const u8) void {
        if (self.broken) return;
        self.writeAll(text) catch {
            self.broken = true;
            return;
        };
        self.writeAll("\n") catch {
            self.broken = true;
        };
    }

    fn writeAll(self: *Client, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = std.c.send(self.fd, rest.ptr, rest.len, std.c.MSG.NOSIGNAL);
            if (n >= 0) {
                rest = rest[@intCast(n)..];
                continue;
            }
            switch (std.c.errno(n)) {
                .INTR => continue,
                .AGAIN => {
                    var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                    const ready = std.posix.poll(&fds, 5000) catch return error.WriteFailed;
                    if (ready == 0) return error.WriteFailed;
                },
                else => return error.WriteFailed,
            }
        }
    }
};

/// A parked `wait` request.
const Wait = struct {
    server: *Server,
    client: *Client,
    /// The request id as JSON text.
    id: []u8,
    condition: Condition,
    rev: u64,
    selection_serial: u64,
    timer: c.guint = 0,

    fn cancelTimer(self: *Wait) void {
        if (self.timer == 0) return;
        main_loop.removeSource(self.timer);
        self.timer = 0;
    }

    fn onTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Wait = @ptrCast(@alignCast(data.?));
        const server = self.server;
        self.timer = 0;
        for (server.waits.items, 0..) |candidate, index| {
            if (candidate == self) {
                _ = server.waits.swapRemove(index);
                break;
            }
        }
        server.answerWaitError(self, .timeout, "the condition did not hold before the timeout");
        server.gpa.destroy(self);
        return main_loop.SOURCE_REMOVE;
    }
};

// -- helpers ------------------------------------------------------------------

/// Whether a stream is done loading (or absent).
fn streamSettled(current: anytype) bool {
    const stream = current catch return true;
    return stream.isReady() or stream.hasFailed();
}

fn streamState(current: anytype) []const u8 {
    const stream = current catch return "none";
    if (stream.isReady()) return "ready";
    if (stream.hasFailed()) return "failed";
    return "loading";
}

fn selectionPayload(arena: Allocator, a: *api.Api) Allocator.Error![]const u8 {
    const indexes = a.subs.selectedIndexes();
    const one_based = try arena.alloc(usize, indexes.len);
    for (indexes, 0..) |index, i| one_based[i] = index + 1;
    return writeJson(arena, .{ .selection = one_based });
}

fn writeJson(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn rpcResult(arena: Allocator, id: ?std.json.Value, result: []const u8) Allocator.Error![]const u8 {
    const id_text = try std.json.Stringify.valueAlloc(arena, id orelse .null, .{});
    return rpcResultRaw(arena, id_text, result);
}

fn rpcResultRaw(arena: Allocator, id_text: []const u8, result: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_text, result });
}

fn rpcError(arena: Allocator, id: ?std.json.Value, code: i32, message: []const u8) Allocator.Error![]const u8 {
    return writeJson(arena, .{
        .jsonrpc = "2.0",
        .id = id orelse .null,
        .@"error" = .{ .code = code, .message = message },
    });
}

fn stringArray(arena: Allocator, value: ?std.json.Value) error{ Invalid, OutOfMemory }![]const []const u8 {
    const array = switch (value orelse return error.Invalid) {
        .array => |items| items.items,
        else => return error.Invalid,
    };
    const out = try arena.alloc([]const u8, array.len);
    for (array, 0..) |item, i| out[i] = switch (item) {
        .string => |text| text,
        else => return error.Invalid,
    };
    return out;
}

fn batchItems(arena: Allocator, value: ?std.json.Value) error{ Invalid, OutOfMemory }![]const runner_mod.BatchItem {
    const array = switch (value orelse return error.Invalid) {
        .array => |items| items.items,
        else => return error.Invalid,
    };
    const out = try arena.alloc(runner_mod.BatchItem, array.len);
    for (array, 0..) |item, i| out[i] = switch (item) {
        .string => |text| .{ .cmdline = text },
        .array => .{ .argv = try stringArray(arena, item) },
        else => return error.Invalid,
    };
    return out;
}

const OptionError = error{
    @"options must be an object",
    @"if_rev must be a non-negative integer",
    @"unsaved must be fail, save or discard",
    @"time must be ms or clock",
    @"flags must be booleans",
    @"cwd must be an absolute path",
};

fn parseOptions(value: ?std.json.Value) OptionError!runner_mod.Options {
    var opts: runner_mod.Options = .{};
    const object = switch (value orelse return opts) {
        .object => |map| map,
        .null => return opts,
        else => return error.@"options must be an object",
    };
    if (object.get("if_rev")) |v| switch (v) {
        .integer => |n| {
            if (n < 0) return error.@"if_rev must be a non-negative integer";
            opts.if_rev = @intCast(n);
        },
        .null => {},
        else => return error.@"if_rev must be a non-negative integer",
    };
    if (object.get("unsaved")) |v| {
        if (v != .string) return error.@"unsaved must be fail, save or discard";
        opts.unsaved = std.meta.stringToEnum(api.gui.UnsavedPolicy, v.string) orelse
            return error.@"unsaved must be fail, save or discard";
        if (opts.unsaved == .ask) return error.@"unsaved must be fail, save or discard";
    }
    if (object.get("time")) |v| {
        if (v != .string) return error.@"time must be ms or clock";
        opts.time_format = std.meta.stringToEnum(api.TimeFormat, v.string) orelse
            return error.@"time must be ms or clock";
    }
    if (object.get("cwd")) |v| {
        if (v != .string or !std.fs.path.isAbsolute(v.string)) return error.@"cwd must be an absolute path";
        opts.cwd = v.string;
    }
    inline for (.{ "dry_run", "diff", "interactive", "reveal", "quiet" }) |field| {
        if (object.get(field)) |v| {
            if (v != .bool) return error.@"flags must be booleans";
            @field(opts, field) = v.bool;
        }
    }
    return opts;
}

fn parseTopics(value: ?std.json.Value) error{Invalid}!Topics {
    var topics: Topics = .empty;
    const array = switch (value orelse return Topics.full) {
        .array => |items| items.items,
        else => return error.Invalid,
    };
    for (array) |item| {
        if (item != .string) return error.Invalid;
        if (std.mem.eql(u8, item.string, "all")) return Topics.full;
        topics.insert(std.meta.stringToEnum(Topic, item.string) orelse return error.Invalid);
    }
    return topics;
}

/// Creates the listening socket at `path` (mode 0600).
fn listenUnix(gpa: Allocator, path: []const u8) !c_int {
    var address: std.c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..path.len], path);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);

    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);
    // The registration checked that no live session owns the name.
    _ = std.c.unlink(path_z);
    if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.c.sockaddr.un)) != 0) return error.BindFailed;
    _ = std.c.chmod(path_z, 0o600);
    if (std.c.listen(fd, 16) != 0) return error.ListenFailed;
    return fd;
}

test "request options" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"if_rev\":3,\"unsaved\":\"discard\",\"time\":\"clock\",\"dry_run\":true}",
        .{},
    );
    const opts = try parseOptions(value);
    try std.testing.expectEqual(@as(?u64, 3), opts.if_rev);
    try std.testing.expectEqual(api.gui.UnsavedPolicy.discard, opts.unsaved);
    try std.testing.expectEqual(api.TimeFormat.clock, opts.time_format);
    try std.testing.expect(opts.dry_run);
    try std.testing.expect(!opts.reveal);

    const bad = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"unsaved\":\"ask\"}", .{});
    try std.testing.expectError(error.@"unsaved must be fail, save or discard", parseOptions(bad));
}

test "watch topics" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const some = try parseTopics(try std.json.parseFromSliceLeaky(std.json.Value, arena, "[\"subs\",\"log\"]", .{}));
    try std.testing.expect(some.contains(.subs));
    try std.testing.expect(some.contains(.log));
    try std.testing.expect(!some.contains(.playback));
    try std.testing.expect((try parseTopics(null)).contains(.session));
    try std.testing.expectError(error.Invalid, parseTopics(try std.json.parseFromSliceLeaky(std.json.Value, arena, "[\"nope\"]", .{})));
}
