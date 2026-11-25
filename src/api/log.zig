//! Logging API (port of `bubblesub/api/log.py`).
//!
//! Messages carry a level, are echoed to stderr when the level is enabled in
//! the `basic.log_levels` option, and are broadcast through the `logged`
//! signal one line at a time. `log*` may be called from any thread: the echo
//! happens immediately (serialized by an internal mutex) and the signal
//! emission is marshalled to the main thread through the dispatcher, with the
//! text copied first so that the caller's buffer can go away.
//!
//! Unlike the Python original, which `print`ed to stdout, the echo goes to
//! stderr: `zig build test` uses stdout as the protocol channel of the test
//! runner (`--listen=-`), so anything written there corrupts the build's
//! communication and makes `zig build` hang. stderr is the conventional log
//! stream anyway, and both are the terminal for normal runs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cfg = @import("cfg");
const util = @import("util");

/// Message log level (`LogLevel` in Python; the values are the option names).
pub const LogLevel = enum(u8) {
    err,
    warning,
    info,
    debug,
    cmd_echo,

    /// Name as used by `basic.log_levels`.
    pub fn name(self: LogLevel) []const u8 {
        return switch (self) {
            .err => "error",
            .warning => "warning",
            .info => "info",
            .debug => "debug",
            .cmd_echo => "cmd-echo",
        };
    }

    /// The first letter of the name, used in the echo prefix.
    fn initial(self: LogLevel) u8 {
        return self.name()[0];
    }
};

/// One emitted log line. `text` is only valid while the signal is emitted.
pub const LogEntry = struct {
    level: LogLevel,
    text: []const u8,
};

/// Collects the lines logged on the main thread while it is installed as
/// `LogApi.capture`: the CLI returns them with the command's response.
/// Debug lines and command echoes are left out.
pub const Capture = struct {
    arena: Allocator,
    entries: std.ArrayList(LogEntry) = .empty,

    fn add(self: *Capture, level: LogLevel, text: []const u8) void {
        switch (level) {
            .debug, .cmd_echo => return,
            .err, .warning, .info => {},
        }
        const copy = self.arena.dupe(u8, text) catch return;
        self.entries.append(self.arena, .{ .level = level, .text = copy }) catch {};
    }
};

/// The logging API.
pub const LogApi = struct {
    gpa: Allocator,
    io: Io,
    cfg: *cfg.Config,
    dispatcher: util.Dispatcher,
    logged: util.Signal(LogEntry) = .{},
    /// Id of the thread that owns the program state.
    main_thread: std.Thread.Id,
    /// Serializes the echo across threads.
    print_mutex: Io.Mutex = .init,
    /// Off-thread lines handed to the dispatcher and not delivered yet
    /// (`guarded` by `pending_mutex`). Freed in [`deinit`]: at quit the main
    /// loop stops before the queued tasks run, and nothing else owns their
    /// copies.
    pending: std.ArrayListUnmanaged([]u8) = .empty,
    pending_mutex: Io.Mutex = .init,
    /// Collector of the command run in progress (main thread only).
    capture: ?*Capture = null,

    pub fn init(self: *LogApi, gpa: Allocator, io: Io, config: *cfg.Config, dispatcher: util.Dispatcher) void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .cfg = config,
            .dispatcher = dispatcher,
            .main_thread = std.Thread.getCurrentId(),
        };
    }

    pub fn deinit(self: *LogApi) void {
        self.discardPending();
        self.pending.deinit(self.gpa);
        self.logged.deinit(self.gpa);
        self.* = undefined;
    }

    /// Frees the off-thread lines that never reached the main thread (the
    /// program is shutting down; the dispatcher's tasks will not run).
    fn discardPending(self: *LogApi) void {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);
        for (self.pending.items) |text| self.gpa.free(text);
        self.pending.clearRetainingCapacity();
    }

    /// Records `text` as queued for the main thread; `false` when there is no
    /// room (the caller then frees it).
    fn trackPending(self: *LogApi, text: []u8) bool {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);
        self.pending.append(self.gpa, text) catch return false;
        return true;
    }

    /// Drops `text` from the queued lines (it is about to be emitted).
    fn untrackPending(self: *LogApi, text: []const u8) void {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);
        for (self.pending.items, 0..) |candidate, i| {
            if (candidate.ptr == text.ptr) {
                _ = self.pending.swapRemove(i);
                return;
            }
        }
    }

    pub fn debug(self: *LogApi, comptime fmt: []const u8, args: anytype) void {
        self.print(.debug, fmt, args);
    }

    pub fn info(self: *LogApi, comptime fmt: []const u8, args: anytype) void {
        self.print(.info, fmt, args);
    }

    pub fn warn(self: *LogApi, comptime fmt: []const u8, args: anytype) void {
        self.print(.warning, fmt, args);
    }

    pub fn err(self: *LogApi, comptime fmt: []const u8, args: anytype) void {
        self.print(.err, fmt, args);
    }

    pub fn commandEcho(self: *LogApi, comptime fmt: []const u8, args: anytype) void {
        self.print(.cmd_echo, fmt, args);
    }

    /// Formats a message and logs it. The temporary string is freed before
    /// returning, so the emitted `text` always points into an owned copy.
    fn print(self: *LogApi, level: LogLevel, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.gpa, fmt, args) catch {
            // Without memory there is nothing to report with; keep going.
            return;
        };
        defer self.gpa.free(text);
        self.log(level, text);
    }

    /// Logs a message: echoes it to stderr (per `basic.log_levels`) and emits
    /// `logged` for every line of `text` after stripping trailing newlines.
    pub fn log(self: *LogApi, level: LogLevel, text: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, text, "\n");
        const enabled = self.levelEnabled(level);
        const on_main_thread = std.Thread.getCurrentId() == self.main_thread;

        var lines = std.mem.splitScalar(u8, trimmed, '\n');
        while (lines.next()) |line| {
            if (enabled) self.echo(level, line);

            if (on_main_thread) {
                self.logged.emit(.{ .level = level, .text = line });
                if (self.capture) |collector| collector.add(level, line);
            } else {
                const owned = self.gpa.dupe(u8, line) catch continue;
                if (!self.trackPending(owned)) {
                    self.gpa.free(owned);
                    continue;
                }
                self.dispatcher.call(self.gpa, LogApi.emitOwned, .{ self, level, owned }) catch {
                    self.untrackPending(owned);
                    self.gpa.free(owned);
                };
            }
        }
    }

    /// Whether `level` is listed in the `basic.log_levels` configuration.
    pub fn levelEnabled(self: *LogApi, level: LogLevel) bool {
        const value = self.cfg.opt.lookup("basic.log_levels") orelse return false;
        switch (value.*) {
            .list => |list| for (list.items) |item| {
                if (item != .string) continue;
                if (std.mem.eql(u8, item.string, level.name())) return true;
            },
            else => {},
        }
        return false;
    }

    /// Signal sink for lines logged from other threads; runs on the main
    /// thread through the dispatcher and frees the copied line.
    fn emitOwned(self: *LogApi, level: LogLevel, text: []u8) void {
        self.untrackPending(text);
        defer self.gpa.free(text);
        self.logged.emit(.{ .level = level, .text = text });
    }

    /// `print(f"{datetime.datetime.now()} [{level.name.lower()[0]}] {line}")`,
    /// written to stderr.
    fn echo(self: *LogApi, level: LogLevel, line: []const u8) void {
        self.print_mutex.lockUncancelable(self.io);
        defer self.print_mutex.unlock(self.io);

        var buffer: [4096]u8 = undefined;
        // stderr, not stdout: see the module doc comment (build protocol).
        // Streaming mode: a positional writer starts at offset 0 on every
        // call, so with stderr redirected to a file each line would
        // overwrite the previous ones.
        var file_writer = Io.File.stderr().writerStreaming(self.io, &buffer);
        const w = &file_writer.interface;
        writeTimestamp(w, Io.Timestamp.now(self.io, .real)) catch {};
        w.print(" [{c}] {s}\n", .{ level.initial(), line }) catch {};
        w.flush() catch {};
    }
};

/// Writes `str(datetime.datetime.now())`: `YYYY-MM-DD HH:MM:SS.ffffff`.
fn writeTimestamp(w: *Io.Writer, timestamp: Io.Timestamp) Io.Writer.Error!void {
    const nanoseconds_per_second = std.time.ns_per_s;
    const seconds: u64 = @intCast(@divFloor(timestamp.nanoseconds, nanoseconds_per_second));
    const subsec_nanos: u64 = @intCast(@mod(timestamp.nanoseconds, nanoseconds_per_second));

    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();

    try w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        subsec_nanos / std.time.ns_per_us,
    });
}

const testing = std.testing;
const QueueDispatcher = util.QueueDispatcher;

const Collector = struct {
    entries: std.ArrayList(LogEntryCopy) = .empty,
    gpa: Allocator = testing.allocator,

    const LogEntryCopy = struct { level: LogLevel, text: []u8 };

    fn onEntry(self: *Collector, entry: LogEntry) void {
        const text = self.gpa.dupe(u8, entry.text) catch return;
        self.entries.append(self.gpa, .{ .level = entry.level, .text = text }) catch {
            self.gpa.free(text);
        };
    }

    fn deinit(self: *Collector) void {
        for (self.entries.items) |entry| self.gpa.free(entry.text);
        self.entries.deinit(self.gpa);
    }
};

fn testConfig() !cfg.Config {
    return cfg.Config.init(testing.allocator, testing.io);
}

test "level names match the option values" {
    try testing.expectEqualStrings("error", LogLevel.err.name());
    try testing.expectEqualStrings("warning", LogLevel.warning.name());
    try testing.expectEqualStrings("info", LogLevel.info.name());
    try testing.expectEqualStrings("debug", LogLevel.debug.name());
    try testing.expectEqualStrings("cmd-echo", LogLevel.cmd_echo.name());
}

test "log splits lines, strips trailing newlines and emits every line" {
    var config = try testConfig();
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());
    defer log_api.deinit();

    var collector: Collector = .{};
    defer collector.deinit();
    try log_api.logged.connect(testing.allocator, &collector, Collector.onEntry);

    log_api.log(.info, "one\ntwo\n\n");
    try testing.expectEqual(@as(usize, 2), collector.entries.items.len);
    try testing.expectEqualStrings("one", collector.entries.items[0].text);
    try testing.expectEqualStrings("two", collector.entries.items[1].text);
    try testing.expectEqual(LogLevel.info, collector.entries.items[0].level);

    // An empty message is one empty line (Python's "".split("\n")).
    log_api.log(.err, "");
    try testing.expectEqual(@as(usize, 3), collector.entries.items.len);
    try testing.expectEqualStrings("", collector.entries.items[2].text);
    try testing.expectEqual(LogLevel.err, collector.entries.items[2].level);
}

test "level filtering follows basic.log_levels" {
    var config = try testConfig();
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());
    defer log_api.deinit();

    // Built-in options: error, warning, info, cmd-echo.
    try testing.expect(log_api.levelEnabled(.err));
    try testing.expect(log_api.levelEnabled(.warning));
    try testing.expect(log_api.levelEnabled(.info));
    try testing.expect(!log_api.levelEnabled(.debug));
    try testing.expect(log_api.levelEnabled(.cmd_echo));

    try config.opt.put("basic.log_levels", .{ .list = blk: {
        var list: cfg.yaml.Value.List = .empty;
        try list.append(testing.allocator, try cfg.yaml.initString(testing.allocator, "debug"));
        break :blk list;
    } });
    try testing.expect(!log_api.levelEnabled(.err));
    try testing.expect(log_api.levelEnabled(.debug));
}

test "logging from another thread is marshalled through the dispatcher" {
    var config = try testConfig();
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());
    defer log_api.deinit();

    var collector: Collector = .{};
    defer collector.deinit();
    try log_api.logged.connect(testing.allocator, &collector, Collector.onEntry);

    const Worker = struct {
        fn work(target: *LogApi) void {
            var buffer: [32]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "off-thread", .{}) catch unreachable;
            target.log(.warning, message);
            // Scribble over the buffer: the emitted text must be a copy.
            @memset(&buffer, 'x');
        }
    };

    const thread = try std.Thread.spawn(.{}, Worker.work, .{&log_api});
    thread.join();

    // Nothing was delivered on the worker thread.
    try testing.expectEqual(@as(usize, 0), collector.entries.items.len);
    try testing.expectEqual(@as(usize, 1), queue.drain());
    try testing.expectEqual(@as(usize, 1), collector.entries.items.len);
    try testing.expectEqualStrings("off-thread", collector.entries.items[0].text);
    try testing.expectEqual(LogLevel.warning, collector.entries.items[0].level);
}

test "queued off-thread lines are freed when the API is destroyed" {
    var config = try testConfig();
    defer config.deinit();
    var queue: QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var log_api: LogApi = undefined;
    log_api.init(testing.allocator, testing.io, &config, queue.dispatcher());

    var collector: Collector = .{};
    defer collector.deinit();
    try log_api.logged.connect(testing.allocator, &collector, Collector.onEntry);

    // Lines a worker thread queued for the main loop, exactly as `log` records
    // them; at quit the loop stops before the dispatcher runs them, and the
    // copies have no other owner. `deinit` must free them (the testing
    // allocator reports a leak if it does not).
    const first = try testing.allocator.dupe(u8, "queued at quit");
    try testing.expect(log_api.trackPending(first));
    const second = try testing.allocator.dupe(u8, "also queued");
    try testing.expect(log_api.trackPending(second));
    // A delivered line is untracked, so it is not freed twice.
    const delivered = try testing.allocator.dupe(u8, "delivered");
    try testing.expect(log_api.trackPending(delivered));
    log_api.emitOwned(.info, delivered);

    try testing.expectEqual(@as(usize, 2), log_api.pending.items.len);
    try testing.expectEqual(@as(usize, 1), collector.entries.items.len);

    log_api.deinit();
}

test "timestamp formatting looks like datetime.now()" {
    var buffer: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buffer);
    // 2020-02-29 13:14:15.123456 UTC
    const seconds: i96 = 1582982055;
    try writeTimestamp(&w, .{ .nanoseconds = seconds * std.time.ns_per_s + 123456000 });
    try testing.expectEqualStrings("2020-02-29 13:14:15.123456", w.buffered());
}
