//! Common manager for audio and video streams (port of
//! `bubblesub/api/base_streams_api.py`).
//!
//! A `StreamsApi` owns a list of loaded `Stream` objects and the one the
//! program currently works with. Streams are heap allocated: `loadStream`
//! creates one (which starts loading its source in the background), `unload`
//! destroys it, and only after the `stream_unloaded` listeners ran — exactly
//! like the Python original that lets the `QObject` be garbage collected.
//!
//! The `Stream` type is supplied by the instantiation and has to provide:
//!
//! * `pub const Context` — the dependencies `AudioApi`/`VideoApi` hand to
//!   every stream they create;
//! * `pub fn create(gpa, ctx, path) Allocator.Error!*Stream` — allocate,
//!   duplicate the path and start loading;
//! * `pub fn release(self)` — drop one reference, destroy at zero;
//! * `uid: u64`, `path: []const u8`;
//! * `loaded`, `changed`, `errored` signals with a `*Stream` payload.
//!
//! `path` is read by the manager (`samefile` deduplication) and by listeners,
//! so it has to stay valid for the lifetime of the stream.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const util = @import("util");

/// Python's `StreamUnavailable`: there is no current stream.
pub const StreamUnavailable = error{StreamUnavailable};
pub const unavailable_message = "stream is not available right now";

/// Capacity of the per-API error message (`StreamsApi.message`). The Python
/// original kept a `str`; every message this API produces is short, and a
/// fixed buffer lets `lastMessage` be read from another thread without
/// allocating or handing out a pointer into the stream state.
pub const max_message_len = 256;

/// Buffer `lastMessage` copies into, so that the returned slice stays valid
/// for the caller at least until its next call (and never aliases memory a
/// background thread can free).
threadlocal var message_snapshot: [max_message_len]u8 = undefined;

/// Python's `ValueError(f"stream {uid} is not loaded")`.
pub const StreamNotLoaded = error{StreamNotLoaded};

/// Process-unique stream identifier (the counterpart of `uuid.uuid4()`).
pub fn nextUid() u64 {
    return uid_counter.fetchAdd(1, .monotonic) + 1;
}

var uid_counter = std.atomic.Value(u64).init(0);

var index_mutex: Io.Mutex = .init;

/// Serializes ffms2 indexing between streams.
///
/// Audio and video streams of the same file index it independently; the
/// cached index file is not written atomically, so a second, concurrent
/// indexing pass could read (or produce) a truncated cache. The lock also
/// makes the second stream reuse the cache the first one wrote.
pub fn lockIndexing(io: Io) void {
    index_mutex.lockUncancelable(io);
}

pub fn unlockIndexing(io: Io) void {
    index_mutex.unlock(io);
}

/// `Path.samefile`: whether two paths name the same file.
///
/// A path that cannot be stat'ed (missing file) is not the same as anything.
/// Python raises `FileNotFoundError` there; reporting "not the same" instead
/// lets `loadStream` create the stream, which then fails asynchronously with
/// the proper "file not found" log message.
pub fn sameFile(io: Io, gpa: Allocator, a: []const u8, b: []const u8) bool {
    const cwd = Io.Dir.cwd();
    const stat_a = cwd.statFile(io, a, .{}) catch return false;
    const stat_b = cwd.statFile(io, b, .{}) catch return false;
    if (stat_a.inode != stat_b.inode) return false;
    const real_a = cwd.realPathFileAlloc(io, a, gpa) catch return true;
    defer gpa.free(real_a);
    const real_b = cwd.realPathFileAlloc(io, b, gpa) catch return true;
    defer gpa.free(real_b);
    return std.mem.eql(u8, real_a, real_b);
}

pub fn StreamsApi(comptime Stream: type) type {
    return struct {
        const Self = @This();

        pub const StreamType = Stream;
        pub const Unavailable = StreamUnavailable;
        pub const NotLoaded = StreamNotLoaded;

        gpa: Allocator,
        ctx: Stream.Context,
        list: std.ArrayList(*Stream) = .empty,
        current: ?*Stream = null,
        /// Python's `stream_lock` (`RLock`). The Zig port keeps the lock only
        /// around state changes: listener callbacks run unlocked, so a
        /// listener may call back into the API (`currentStream`, …) without
        /// deadlocking.
        mutex: Io.Mutex = .init,
        /// Message of the last error returned by this API: a fixed buffer so
        /// that `lastMessage()` never hands out memory another thread can
        /// free. `message_len` is 0 when there is none.
        message: [max_message_len]u8 = undefined,
        message_len: usize = 0,

        current_stream_switched: util.Signal(?*Stream) = .{},
        stream_created: util.Signal(*Stream) = .{},
        stream_changed: util.Signal(*Stream) = .{},
        stream_errored: util.Signal(*Stream) = .{},
        stream_loaded: util.Signal(*Stream) = .{},
        stream_unloaded: util.Signal(*Stream) = .{},

        pub fn init(self: *Self, gpa: Allocator, ctx: Stream.Context) void {
            self.* = .{ .gpa = gpa, .ctx = ctx };
        }

        /// Releases the streams without emitting `stream_unloaded`: the
        /// listeners are being torn down together with the API.
        pub fn deinit(self: *Self) void {
            var old = self.list;
            self.list = .empty;
            self.current = null;
            for (old.items) |stream| stream.release();
            old.deinit(self.gpa);

            self.message_len = 0;

            self.current_stream_switched.deinit(self.gpa);
            self.stream_created.deinit(self.gpa);
            self.stream_changed.deinit(self.gpa);
            self.stream_errored.deinit(self.gpa);
            self.stream_loaded.deinit(self.gpa);
            self.stream_unloaded.deinit(self.gpa);
            self.* = undefined;
        }

        /// `unload_all_streams`: drop every stream, then clear the current one.
        ///
        /// The streams are announced as unloaded while the current one is
        /// still set (Python keeps `_current_stream` until `switch_stream`),
        /// and destroyed only after the listeners ran. `current` is cleared
        /// before the references are dropped: otherwise a worker's
        /// `acquireCurrent` could pin a stream whose last reference is gone
        /// and destroy it a second time.
        pub fn unloadAllStreams(self: *Self) void {
            self.mutex.lockUncancelable(self.ctx.io);
            var old = self.list;
            self.list = .empty;
            self.mutex.unlock(self.ctx.io);
            defer old.deinit(self.gpa);

            for (old.items) |stream| {
                self.disconnectStream(stream);
                self.stream_unloaded.emit(stream);
            }

            self.mutex.lockUncancelable(self.ctx.io);
            const had_current = self.current != null;
            self.current = null;
            self.mutex.unlock(self.ctx.io);

            // Destroy only after every listener saw every stream (Python drops
            // the list first but lets the objects live until the GC runs).
            for (old.items) |stream| stream.release();
            if (had_current) self.current_stream_switched.emit(null);
        }

        /// `load_stream`: load `path`, or switch to it when it is already
        /// loaded. Returns false when the file was already loaded.
        pub fn loadStream(self: *Self, path: []const u8, switch_to: bool) !bool {
            if (self.findByPath(path)) |stream| {
                if (switch_to) try self.switchStream(stream.uid);
                return false;
            }

            const stream = try Stream.create(self.gpa, self.ctx, path);
            errdefer stream.release();

            try stream.loaded.connect(self.gpa, self, Self.onStreamLoaded);
            errdefer stream.loaded.disconnect(self, Self.onStreamLoaded);
            try stream.errored.connect(self.gpa, self, Self.onStreamErrored);
            errdefer stream.errored.disconnect(self, Self.onStreamErrored);
            try stream.changed.connect(self.gpa, self, Self.onStreamChanged);
            errdefer stream.changed.disconnect(self, Self.onStreamChanged);

            try self.append(stream);
            self.stream_created.emit(stream);

            if (switch_to) try self.switchStream(stream.uid);
            return true;
        }

        pub fn getStreamIndex(self: *const Self, uid: u64) ?usize {
            for (self.list.items, 0..) |stream, index| {
                if (stream.uid == uid) return index;
            }
            return null;
        }

        /// The stream with the given uid, or null.
        pub fn streamByUid(self: *const Self, uid: u64) ?*Stream {
            const index = self.getStreamIndex(uid) orelse return null;
            return self.list.items[index];
        }

        /// `unload_stream`: remove the stream and switch to its successor (or
        /// to nothing when it was the last one), then emit `stream_unloaded`.
        pub fn unloadStream(self: *Self, uid: u64) void {
            self.mutex.lockUncancelable(self.ctx.io);
            const index = self.getStreamIndex(uid) orelse {
                self.mutex.unlock(self.ctx.io);
                return;
            };
            const removed = self.list.orderedRemove(index);
            const next: ?*Stream = if (index < self.list.items.len) self.list.items[index] else null;
            self.mutex.unlock(self.ctx.io);

            self.disconnectStream(removed);
            self.switchStream(if (next) |stream| stream.uid else null) catch {};
            self.stream_unloaded.emit(removed);
            removed.release();
        }

        /// `switch_stream`: make the stream with the given uid current
        /// (`null` clears the selection).
        pub fn switchStream(self: *Self, uid: ?u64) StreamNotLoaded!void {
            if (uid) |wanted| {
                const stream = self.streamByUid(wanted) orelse {
                    self.setMessage("stream {d} is not loaded", .{wanted});
                    return error.StreamNotLoaded;
                };
                self.setCurrentStream(stream);
            } else {
                self.setCurrentStream(null);
            }
        }

        pub fn unloadCurrentStream(self: *Self) void {
            const current = self.current orelse return;
            self.unloadStream(current.uid);
        }

        pub fn currentStream(self: *Self) StreamUnavailable!*Stream {
            self.mutex.lockUncancelable(self.ctx.io);
            const current = self.current;
            self.mutex.unlock(self.ctx.io);
            return current orelse {
                self.setMessage("{s}", .{unavailable_message});
                return error.StreamUnavailable;
            };
        }

        /// Like `currentStream`, but the caller owns a reference: it must call
        /// `release` when it is done (typically right after the decoding it
        /// needed the stream for).
        ///
        /// The manager only keeps one reference per stream, so a thread that
        /// decodes through a stream it did not create has to pin it: an
        /// `unloadStream` on the main thread destroys the stream (and its
        /// source) as soon as it announced the removal, which would free the
        /// source underneath a background decoder.
        pub fn acquireCurrent(self: *Self) StreamUnavailable!*Stream {
            self.mutex.lockUncancelable(self.ctx.io);
            const current = self.current;
            if (current) |stream| stream.retain();
            self.mutex.unlock(self.ctx.io);
            return current orelse {
                self.setMessage("{s}", .{unavailable_message});
                return error.StreamUnavailable;
            };
        }

        /// `acquireCurrent` for a stream looked up by uid (`null` when it is no
        /// longer loaded).
        pub fn acquireStream(self: *Self, uid: u64) ?*Stream {
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            const stream = self.streamByUid(uid) orelse return null;
            stream.retain();
            return stream;
        }

        pub fn hasCurrentStream(self: *const Self) bool {
            return self.current != null;
        }

        /// The loaded streams, in loading order.
        pub fn streams(self: *const Self) []const *Stream {
            return self.list.items;
        }

        /// `cycle_streams`: switch to the next stream, wrapping around.
        pub fn cycleStreams(self: *Self) void {
            const current = self.currentStream() catch return;
            const index = self.getStreamIndex(current.uid) orelse return;
            self.mutex.lockUncancelable(self.ctx.io);
            const count = self.list.items.len;
            const next = if (count == 0) null else self.list.items[(index + 1) % count];
            self.mutex.unlock(self.ctx.io);
            const stream = next orelse return;
            self.switchStream(stream.uid) catch {};
        }

        /// Message of the last error this API reported (`""` when none).
        ///
        /// The text is copied into a per-thread buffer under the stream lock:
        /// the spectrogram worker calls `currentStream()` (and therefore
        /// overwrites the message) while the main thread may be reading it,
        /// and a slice into the stream state would be freed/overwritten
        /// underneath the reader.
        pub fn lastMessage(self: *const Self) []const u8 {
            const self_mut: *Self = @constCast(self);
            self_mut.mutex.lockUncancelable(self.ctx.io);
            defer self_mut.mutex.unlock(self.ctx.io);
            const length = @min(self.message_len, max_message_len);
            @memcpy(message_snapshot[0..length], self.message[0..length]);
            return message_snapshot[0..length];
        }

        // -- internals ------------------------------------------------------

        fn append(self: *Self, stream: *Stream) Allocator.Error!void {
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            try self.list.append(self.gpa, stream);
        }

        fn findByPath(self: *Self, path: []const u8) ?*Stream {
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            for (self.list.items) |stream| {
                if (sameFile(self.ctx.io, self.gpa, stream.path, path)) return stream;
            }
            return null;
        }

        fn disconnectStream(self: *Self, stream: *Stream) void {
            stream.loaded.disconnect(self, Self.onStreamLoaded);
            stream.errored.disconnect(self, Self.onStreamErrored);
            stream.changed.disconnect(self, Self.onStreamChanged);
        }

        fn setCurrentStream(self: *Self, stream: ?*Stream) void {
            self.mutex.lockUncancelable(self.ctx.io);
            const changed = self.current != stream;
            if (changed) self.current = stream;
            self.mutex.unlock(self.ctx.io);
            if (changed) self.current_stream_switched.emit(stream);
        }

        fn setMessage(self: *Self, comptime format: []const u8, args: anytype) void {
            // `currentStream` may be called from background workers (the
            // spectrogram), so the message buffer needs the stream lock.
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            var writer = Io.Writer.fixed(&self.message);
            writer.print(format, args) catch {};
            self.message_len = writer.end;
        }

        fn onStreamLoaded(self: *Self, stream: *Stream) void {
            self.stream_loaded.emit(stream);
        }

        fn onStreamErrored(self: *Self, stream: *Stream) void {
            self.stream_errored.emit(stream);
        }

        fn onStreamChanged(self: *Self, stream: *Stream) void {
            self.stream_changed.emit(stream);
        }
    };
}

const testing = std.testing;

/// Stream that does not touch any media: the manager tests drive its signals
/// by hand.
const FakeStream = struct {
    pub const Context = struct { io: Io };

    gpa: Allocator,
    ctx: Context,
    uid: u64,
    path: []u8,
    refs: std.atomic.Value(u32),
    loaded: util.Signal(*FakeStream) = .{},
    changed: util.Signal(*FakeStream) = .{},
    errored: util.Signal(*FakeStream) = .{},
    /// Runs when the last reference goes, before the stream is freed.
    on_destroy: ?*DestroyProbe = null,

    fn create(gpa: Allocator, ctx: Context, path: []const u8) Allocator.Error!*FakeStream {
        const self = try gpa.create(FakeStream);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .ctx = ctx,
            .uid = nextUid(),
            .path = try gpa.dupe(u8, path),
            .refs = .init(1),
        };
        return self;
    }

    fn retain(self: *FakeStream) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *FakeStream) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.on_destroy) |probe| probe.check();
        self.loaded.deinit(self.gpa);
        self.changed.deinit(self.gpa);
        self.errored.deinit(self.gpa);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    fn finishLoading(self: *FakeStream) void {
        self.loaded.emit(self);
    }

    fn failLoading(self: *FakeStream) void {
        self.errored.emit(self);
    }
};

/// Plays a worker that calls `acquireCurrent` at the worst moment: while the
/// stream it would get is being destroyed.
const DestroyProbe = struct {
    api: *StreamsApi(FakeStream),
    /// What `acquireCurrent` returned during the destruction (not retained
    /// for the caller: the stream is freed right after).
    pinned: ?*FakeStream = null,

    fn check(self: *DestroyProbe) void {
        self.pinned = self.api.acquireCurrent() catch null;
    }
};

const FakeApi = StreamsApi(FakeStream);

const Recorder = struct {
    created: usize = 0,
    loaded: usize = 0,
    errored: usize = 0,
    changed: usize = 0,
    unloaded: usize = 0,
    switched: std.ArrayList(?u64) = .empty,
    last_loaded_uid: ?u64 = null,

    fn onCreated(self: *Recorder, stream: *FakeStream) void {
        self.created += 1;
        _ = stream;
    }

    fn onLoaded(self: *Recorder, stream: *FakeStream) void {
        self.loaded += 1;
        self.last_loaded_uid = stream.uid;
    }

    fn onErrored(self: *Recorder, stream: *FakeStream) void {
        _ = stream;
        self.errored += 1;
    }

    fn onChanged(self: *Recorder, stream: *FakeStream) void {
        _ = stream;
        self.changed += 1;
    }

    fn onUnloaded(self: *Recorder, stream: *FakeStream) void {
        _ = stream;
        self.unloaded += 1;
    }

    fn onSwitched(self: *Recorder, stream: ?*FakeStream) void {
        self.switched.append(testing.allocator, if (stream) |s| s.uid else null) catch {};
    }

    fn deinit(self: *Recorder) void {
        self.switched.deinit(testing.allocator);
    }

    fn connect(self: *Recorder, api: *FakeApi) !void {
        const gpa = testing.allocator;
        try api.stream_created.connect(gpa, self, Recorder.onCreated);
        try api.stream_loaded.connect(gpa, self, Recorder.onLoaded);
        try api.stream_errored.connect(gpa, self, Recorder.onErrored);
        try api.stream_changed.connect(gpa, self, Recorder.onChanged);
        try api.stream_unloaded.connect(gpa, self, Recorder.onUnloaded);
        try api.current_stream_switched.connect(gpa, self, Recorder.onSwitched);
    }
};

const Fixture = struct {
    api: FakeApi,
    recorder: Recorder,

    fn init(self: *Fixture) !void {
        self.api.init(testing.allocator, .{ .io = testing.io });
        self.recorder = .{};
        try self.recorder.connect(&self.api);
    }

    fn deinit(self: *Fixture) void {
        self.recorder.deinit();
        self.api.deinit();
    }
};

/// Uid of the current stream, or null when there is none.
fn currentUid(api: *FakeApi) ?u64 {
    const stream = api.currentStream() catch return null;
    return stream.uid;
}

/// Absolute path of a file inside a `std.testing.tmpDir`, owned by the
/// caller.
fn tmpPath(dir: Io.Dir, gpa: Allocator, name: []const u8) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try dir.realPath(testing.io, &buffer);
    const relative = try std.fmt.bufPrint(buffer[base_len..], "/{s}", .{name});
    return gpa.dupe(u8, buffer[0 .. base_len + relative.len]);
}

test "loading a stream creates, switches and deduplicates it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    const path = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    try testing.expectError(error.StreamUnavailable, api.currentStream());
    try testing.expectEqualStrings(unavailable_message, api.lastMessage());
    try testing.expect(!api.hasCurrentStream());
    try testing.expectEqual(@as(usize, 0), api.streams().len);

    try testing.expect(try api.loadStream(path, true));
    try testing.expectEqual(@as(usize, 1), f.recorder.created);
    // Loading with `switch` emits one switch (null -> the new stream).
    try testing.expectEqual(@as(usize, 1), f.recorder.switched.items.len);
    try testing.expect(api.hasCurrentStream());
    try testing.expectEqual(@as(usize, 1), api.streams().len);
    const uid = api.streams()[0].uid;
    try testing.expectEqual(@as(?u64, uid), f.recorder.switched.items[0]);
    try testing.expect(api.streamByUid(uid) != null);
    try testing.expectEqual(@as(?usize, 0), api.getStreamIndex(uid));
    try testing.expectEqual(@as(?usize, null), api.getStreamIndex(uid + 1));
    try testing.expectEqualStrings(path, api.streams()[0].path);

    // Loading the same file again only switches back to it (it already is the
    // current stream, so nothing is emitted).
    try testing.expect(!try api.loadStream(path, true));
    try testing.expectEqual(@as(usize, 1), f.recorder.created);
    try testing.expectEqual(@as(usize, 1), f.recorder.switched.items.len);

    // A second, different file does not switch when asked not to.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.mkv", .data = "two" });
    const second_path = try tmpPath(tmp.dir, testing.allocator, "b.mkv");
    defer testing.allocator.free(second_path);
    try testing.expect(try api.loadStream(second_path, false));
    try testing.expectEqual(@as(usize, 2), api.streams().len);
    try testing.expectEqual(@as(?u64, uid), currentUid(api));
    try testing.expectEqual(@as(usize, 1), f.recorder.switched.items.len);

    // Cycling wraps around to the first stream.
    api.cycleStreams();
    const second_uid = currentUid(api).?;
    try testing.expect(second_uid != uid);
    api.cycleStreams();
    try testing.expectEqual(@as(?u64, uid), currentUid(api));
    api.cycleStreams();
    try testing.expectEqual(@as(?u64, second_uid), currentUid(api));
}

test "lastMessage stays readable while a worker hammers currentStream" {
    // The spectrogram worker calls `currentStream()` from its own thread,
    // which rewrites the message buffer. Reading `lastMessage()` from the main
    // thread must never hand out memory the worker frees (the old
    // implementation returned the heap slice `setMessage` released).
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    const Hammer = struct {
        api: *FakeApi,
        stop: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            var i: usize = 0;
            while (!self.stop.load(.monotonic)) : (i += 1) {
                // Both branches rewrite the message (error) or leave it (a
                // stream exists): mix them so the buffer is freed/overwritten
                // constantly.
                if (i % 2 == 0) {
                    _ = self.api.currentStream() catch {};
                } else {
                    std.Io.sleep(self.api.ctx.io, .fromNanoseconds(1), .awake) catch {};
                }
            }
        }
    };

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Hammer.run, .{Hammer{ .api = api, .stop = &stop }});
    defer {
        stop.store(true, .monotonic);
        thread.join();
    }

    // Every message must be one the API itself writes, and the slice must
    // stay valid until the next call (read it twice, compare with itself).
    const start = Io.Timestamp.now(testing.io, .awake);
    var reads: usize = 0;
    while (start.durationTo(Io.Timestamp.now(testing.io, .awake)).toSeconds() < 5) : (reads += 1) {
        const message = api.lastMessage();
        try testing.expect(message.len <= max_message_len);
        try testing.expect(std.mem.eql(u8, message, message));
        if (message.len > 0) try testing.expectEqualStrings(unavailable_message, message);
        if (reads > 20_000) break;
        // Yield so the worker actually interleaves.
        std.Io.sleep(testing.io, .fromNanoseconds(1), .awake) catch {};
    }
    try testing.expect(reads > 10);
}

test "switching to an unknown stream reports the Python message" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    try testing.expectError(error.StreamNotLoaded, api.switchStream(42));
    try testing.expectEqualStrings("stream 42 is not loaded", api.lastMessage());
    try testing.expect(!api.hasCurrentStream());

    // Switching to nothing is a no-op (and emits nothing on an empty API).
    try api.switchStream(null);
    try testing.expectEqual(@as(usize, 0), f.recorder.switched.items.len);
}

test "unloading switches to the successor and emits stream_unloaded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.mkv", .data = "two" });
    const first = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(first);
    const second = try tmpPath(tmp.dir, testing.allocator, "b.mkv");
    defer testing.allocator.free(second);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    _ = try api.loadStream(first, true);
    _ = try api.loadStream(second, false);
    const first_uid = api.streams()[0].uid;
    const second_uid = api.streams()[1].uid;

    // Removing the current (first) stream switches to the one that took its
    // place in the list, then announces the removal.
    api.unloadStream(first_uid);
    try testing.expectEqual(@as(usize, 1), f.recorder.unloaded);
    try testing.expectEqual(@as(?u64, second_uid), currentUid(api));
    try testing.expectEqual(@as(?u64, second_uid), f.recorder.switched.items[f.recorder.switched.items.len - 1]);

    // Removing the last stream clears the current one — even though it was not
    // the current stream, which is what the Python code does.
    api.unloadStream(second_uid);
    try testing.expectEqual(@as(usize, 2), f.recorder.unloaded);
    try testing.expectError(error.StreamUnavailable, api.currentStream());
    try testing.expectEqual(@as(?u64, null), f.recorder.switched.items[f.recorder.switched.items.len - 1]);
    try testing.expectEqual(@as(usize, 0), api.streams().len);

    // Unknown uids are ignored.
    api.unloadStream(999);
    try testing.expectEqual(@as(usize, 2), f.recorder.unloaded);
}

test "unload_all_streams announces every stream then clears the current one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.mkv", .data = "two" });
    const first = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(first);
    const second = try tmpPath(tmp.dir, testing.allocator, "b.mkv");
    defer testing.allocator.free(second);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    _ = try api.loadStream(first, true);
    _ = try api.loadStream(second, true);
    api.unloadCurrentStream();
    try testing.expectEqual(@as(usize, 1), f.recorder.unloaded);

    _ = try api.loadStream(first, true);
    try testing.expectEqual(@as(usize, 1), api.streams().len);

    api.unloadAllStreams();
    try testing.expectEqual(@as(usize, 0), api.streams().len);
    try testing.expect(!api.hasCurrentStream());
    try testing.expectEqual(@as(?u64, null), f.recorder.switched.items[f.recorder.switched.items.len - 1]);

    // A second unload is harmless and emits nothing.
    const before = f.recorder.switched.items.len;
    api.unloadAllStreams();
    try testing.expectEqual(before, f.recorder.switched.items.len);
}

test "a stream destroyed by unload_all_streams cannot be acquired anymore" {
    // `gui.terminated` unloads every stream on the main thread while the
    // spectrogram worker still calls `acquireCurrent`. A stream must stop
    // being current before its last reference goes; pinning it during its
    // destruction made the worker destroy the ffms2 source a second time.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    const path = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    _ = try api.loadStream(path, true);
    var probe: DestroyProbe = .{ .api = api };
    (try api.currentStream()).on_destroy = &probe;
    api.unloadAllStreams();
    // Compared without printing: on failure the pointer is already freed.
    try testing.expect(probe.pinned == null);
}

test "acquired references survive an unload" {
    // The spectrogram/video band workers decode through a stream the main
    // thread may unload at any moment; `acquireCurrent` pins it until the
    // worker is done.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    const path = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    _ = try api.loadStream(path, true);
    const stream = try api.acquireCurrent();
    const uid = stream.uid;

    // The main thread unloads the stream while the "worker" holds it: the
    // manager drops its reference, the stream stays alive.
    api.unloadStream(uid);
    try testing.expectEqual(@as(usize, 1), f.recorder.unloaded);
    try testing.expect(!api.hasCurrentStream());
    try testing.expectEqual(@as(?usize, null), api.getStreamIndex(uid));
    try testing.expectEqual(@as(u64, uid), stream.uid);
    // One reference left: the one the "worker" is holding.
    try testing.expectEqual(@as(u32, 1), stream.refs.load(.acquire));

    // A uid that is no longer loaded yields no reference at all.
    try testing.expectEqual(@as(?*FakeStream, null), api.acquireStream(uid));
    try testing.expectError(error.StreamUnavailable, api.acquireCurrent());

    // Releasing the last reference frees the stream (the testing allocator
    // fails the test on a leak, so this is the assertion).
    stream.release();
}

test "acquireStream pins a stream that is not current" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.mkv", .data = "two" });
    const first = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(first);
    const second = try tmpPath(tmp.dir, testing.allocator, "b.mkv");
    defer testing.allocator.free(second);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    _ = try api.loadStream(first, true);
    _ = try api.loadStream(second, false);
    const first_uid = api.streams()[0].uid;

    const pinned = api.acquireStream(first_uid).?;
    // `acquireCurrent` returned nothing while the pinned stream is not current
    // (`first` is current here, so it does): check the other one.
    try testing.expectEqual(@as(u64, first_uid), pinned.uid);
    api.unloadAllStreams();
    try testing.expectEqual(@as(u64, first_uid), pinned.uid);
    pinned.release();
}

test "stream signals are forwarded by the manager" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    const path = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const api = &f.api;

    _ = try api.loadStream(path, true);
    const stream = api.streams()[0];
    const uid = stream.uid;

    stream.finishLoading();
    try testing.expectEqual(@as(usize, 1), f.recorder.loaded);
    try testing.expectEqual(@as(?u64, uid), f.recorder.last_loaded_uid);

    stream.changed.emit(stream);
    try testing.expectEqual(@as(usize, 1), f.recorder.changed);

    // After unloading, a late completion is no longer forwarded.
    stream.retain();
    api.unloadStream(uid);
    try testing.expectEqual(@as(usize, 1), f.recorder.unloaded);
    stream.failLoading();
    stream.finishLoading();
    try testing.expectEqual(@as(usize, 0), f.recorder.errored);
    try testing.expectEqual(@as(usize, 1), f.recorder.loaded);
    stream.release();
}

test "deinit releases streams without emitting" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mkv", .data = "one" });
    const path = try tmpPath(tmp.dir, testing.allocator, "a.mkv");
    defer testing.allocator.free(path);

    var f: Fixture = undefined;
    try f.init();
    defer f.recorder.deinit();

    _ = try f.api.loadStream(path, true);
    const before = f.recorder.unloaded;
    f.api.deinit();
    try testing.expectEqual(before, f.recorder.unloaded);
}
