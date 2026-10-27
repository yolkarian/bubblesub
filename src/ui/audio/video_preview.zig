//! Video band (port of `bubblesub/ui/audio/video_preview.py`).
//!
//! A 10 px strip showing one `BAND_RESOLUTION`-pixel-tall column per frame of
//! the current video stream. [`VideoBandWorker`] decodes the frames in the
//! background and stores them in a [`media.video_band.Cache`], which is
//! persisted through `api.cache` so reopening a file does not decode again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const media = @import("media");
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const base = @import("base.zig");
const paint = @import("paint.zig");
const Notifier = @import("notifier.zig").Notifier;

const video_band = media.video_band;

/// One queued batch of frame indexes (`chunks(not_cached_frames, CHUNK_SIZE)`).
///
/// The task owns a reference to the stream it decodes from: the manager only
/// keeps one reference per stream, so a task queued before `unloadStream`
/// would otherwise outlive the stream (and the worker thread would decode from
/// a freed ffms2 source). `processTask` releases it.
pub const Task = struct {
    stream: *api.VideoStream,
    frames: [video_band.chunk_size]usize = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const Task) []const usize {
        return self.frames[0..self.len];
    }
};

/// Port of `VideoBandWorker`: decodes band columns for one stream at a time and
/// caches them (`self.cache[stream.uid]`).
/// Reference counted band cache.
///
/// The cache outlives its map entry while the worker thread is still decoding
/// into it: `onStreamUnloaded` drops the map entry but the pixels are only
/// freed when the last task using them is done. Every read and write of the
/// pixels happens under the worker mutex.
pub const CacheEntry = struct {
    gpa: Allocator,
    cache: video_band.Cache,
    refs: std.atomic.Value(u32) = .init(1),

    pub fn retain(self: *CacheEntry) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *CacheEntry) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.cache.deinit();
        self.gpa.destroy(self);
    }
};

pub const VideoBandWorker = struct {
    gpa: Allocator,
    io: Io,
    api: *api.Api,
    cache_dir: ?[]const u8,

    mutex: Io.Mutex = .init,
    /// Per-stream pixel caches, keyed by stream uid. The map owns one
    /// reference per entry.
    caches: std.AutoHashMapUnmanaged(u64, *CacheEntry) = .empty,
    /// The stream the queued tasks belong to (Python re-read it per task).
    worker: api.QueueWorker(Task, *VideoBandWorker),
    notifier: *Notifier,
    /// Number of tasks the worker thread finished (diagnostics and tests: the
    /// thread has no other observable completion signal).
    processed: std.atomic.Value(u32) = .init(0),

    pub fn init(
        gpa: Allocator,
        io: Io,
        a: *api.Api,
        cache_dir: ?[]const u8,
        notifier: *Notifier,
    ) VideoBandWorker {
        return .{
            .gpa = gpa,
            .io = io,
            .api = a,
            .cache_dir = cache_dir,
            .notifier = notifier,
            .worker = undefined,
        };
    }

    /// Wires the queue; `start` also runs its thread. Tests that drive
    /// `processTask` by hand call this instead (the queue has to be
    /// initialized before tasks may be scheduled).
    pub fn prepare(self: *VideoBandWorker) void {
        self.worker.init(self.gpa, self.io, &self.api.log, self, processTask);
        self.worker.drop = dropTask;
    }

    pub fn start(self: *VideoBandWorker) !void {
        self.prepare();
        try self.worker.start();
    }

    pub fn stop(self: *VideoBandWorker) void {
        self.worker.stop();
    }

    pub fn deinit(self: *VideoBandWorker) void {
        self.worker.deinit();
        var it = self.caches.valueIterator();
        while (it.next()) |entry| entry.*.release();
        self.caches.deinit(self.gpa);
        self.* = undefined;
    }

    /// `_on_video_stream_load`: adopts the cached band (or an empty one) and
    /// queues every frame that still needs decoding.
    pub fn onStreamLoaded(self: *VideoBandWorker, stream: *api.VideoStream) void {
        const timecodes = stream.timecodes() catch return;
        const frame_count = timecodes.len;

        const cache_ptr = self.loadCache(stream, frame_count) catch |err| {
            self.api.log.err("cannot cache the video band: {s}", .{@errorName(err)});
            return;
        };

        const uncached = cache_ptr.cache.uncachedFrames(self.gpa) catch return;
        defer self.gpa.free(uncached);

        var offset: usize = 0;
        while (offset < uncached.len) : (offset += video_band.chunk_size) {
            const end = @min(uncached.len, offset + video_band.chunk_size);
            var task: Task = .{ .stream = stream };
            @memcpy(task.frames[0 .. end - offset], uncached[offset..end]);
            task.len = end - offset;
            // The task keeps the stream alive until `processTask` ran; a task
            // that could not be queued drops its reference again.
            stream.retain();
            if (!self.worker.schedule(task)) stream.release();
        }

        // `stream_loaded` handlers repaint: the band now has a cache.
        self.notifier.post();
    }

    /// `_on_video_stream_unload`.
    pub fn onStreamUnloaded(self: *VideoBandWorker, stream: *api.VideoStream) void {
        self.worker.clearTasks();
        self.saveAndDrop(stream);
        self.notifier.post();
    }

    fn loadCache(self: *VideoBandWorker, stream: *api.VideoStream, frame_count: usize) !*CacheEntry {
        const entry = try self.gpa.create(CacheEntry);
        errdefer self.gpa.destroy(entry);
        // The map owns the initial reference; `refs`/`gpa` must be set before
        // anything can release the entry.
        entry.* = .{ .gpa = self.gpa, .cache = undefined };

        var loaded_cache: ?video_band.Cache = null;
        if (self.cache_dir) |dir| {
            const name = self.cacheName(stream) catch null;
            defer if (name) |value| self.gpa.free(value);
            if (name) |value| {
                if (api.cache.load(self.gpa, self.io, dir, value) catch null) |bytes| {
                    defer self.gpa.free(bytes);
                    loaded_cache = decodeCache(self.gpa, bytes, frame_count) catch null;
                }
            }
        }

        if (loaded_cache) |value| {
            entry.cache = value;
        } else {
            entry.cache = try video_band.Cache.init(self.gpa, frame_count);
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = try self.caches.getOrPut(self.gpa, stream.uid);
        if (slot.found_existing) slot.value_ptr.*.release();
        slot.value_ptr.* = entry;
        return entry;
    }

    fn saveAndDrop(self: *VideoBandWorker, stream: *api.VideoStream) void {
        const name = self.cacheName(stream) catch null;
        defer if (name) |value| self.gpa.free(value);

        self.mutex.lockUncancelable(self.io);
        const maybe_cache = self.caches.fetchRemove(stream.uid);
        self.mutex.unlock(self.io);
        const entry = if (maybe_cache) |removed| removed.value else return;

        if (name) |value| {
            if (self.cache_dir) |dir| {
                self.mutex.lockUncancelable(self.io);
                const encoded = encodeCache(self.gpa, &entry.cache);
                self.mutex.unlock(self.io);
                const bytes = encoded catch |err| {
                    self.api.log.err("cannot encode the video band cache: {s}", .{@errorName(err)});
                    entry.release();
                    return;
                };
                defer self.gpa.free(bytes);
                api.cache.save(self.io, dir, value, bytes) catch |err| {
                    self.api.log.err("cannot store the video band cache: {s}", .{@errorName(err)});
                };
            }
        }
        // Tasks still decoding into the cache keep it alive; the map reference
        // is gone, so this may be the last one.
        entry.release();
    }

    /// `sanitize_file_name(path) + f"-{size}-video-band"`.
    fn cacheName(self: *VideoBandWorker, stream: *api.VideoStream) ![]u8 {
        const size: u64 = blk: {
            const stat = Io.Dir.cwd().statFile(self.io, stream.path, .{}) catch break :blk 0;
            break :blk stat.size;
        };
        const sanitized = try util.sanitizeFileName(self.gpa, stream.path);
        defer self.gpa.free(sanitized);
        return self.gpa.print("{s}-{d}-video-band", .{ sanitized, size });
    }

    /// Whether a band cache exists for `stream` (diagnostics and tests).
    pub fn hasCache(self: *VideoBandWorker, stream: *api.VideoStream) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.caches.contains(stream.uid);
    }

    /// `_draw_video_band`'s blit, executed under the cache lock so the worker
    /// thread cannot rewrite a column mid-copy (and so the cache cannot be
    /// freed while it is read).
    pub fn blitBand(self: *VideoBandWorker, stream: *api.VideoStream, pixels: []u8, width: usize, frame_indexes: []const i64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = self.caches.get(stream.uid) orelse return;
        video_band.blit(pixels, width, frame_indexes, &entry.cache);
    }

    /// `_process_task`: `stream.get_frame(frame_idx, 1, BAND_RESOLUTION)` per
    /// frame; failures are skipped, exactly like the Python `if frame is None`.
    ///
    /// The task owns a reference to `task.stream` (see `Task`), so the stream
    /// cannot be destroyed while this runs; the cache entry is pinned the same
    /// way, because `onStreamUnloaded` drops it from the map on the main thread
    /// as soon as the user unloads the stream.
    fn processTask(self: *VideoBandWorker, task: Task) anyerror!void {
        const stream = task.stream;
        defer {
            _ = self.processed.fetchAdd(1, .monotonic);
        }
        defer stream.release();

        self.mutex.lockUncancelable(self.io);
        const maybe_entry = self.caches.get(stream.uid);
        if (maybe_entry) |entry| entry.retain();
        self.mutex.unlock(self.io);
        const entry = maybe_entry orelse return;
        defer entry.release();

        var column: [video_band.column_bytes]u8 = @splat(0);
        var changed = false;
        for (task.slice()) |frame_idx| {
            stream.getFrame(@intCast(frame_idx), 1, video_band.band_resolution, &column) catch continue;
            // Copy under the lock: the widget paints from the same cache, and
            // `saveAndDrop` may encode it.
            self.mutex.lockUncancelable(self.io);
            const dst = entry.cache.columnMut(@intCast(frame_idx));
            if (dst) |slice| @memcpy(slice, &column);
            self.mutex.unlock(self.io);
            if (dst == null) continue;
            changed = true;
        }
        if (!changed) return;

        self.notifier.post();
        const name = self.cacheName(stream) catch return;
        defer self.gpa.free(name);
        if (self.cache_dir) |dir| {
            self.mutex.lockUncancelable(self.io);
            const bytes = encodeCache(self.gpa, &entry.cache) catch {
                self.mutex.unlock(self.io);
                return;
            };
            self.mutex.unlock(self.io);
            defer self.gpa.free(bytes);
            api.cache.save(self.io, dir, name, bytes) catch |err| {
                self.api.log.err("cannot store the video band cache: {s}", .{@errorName(err)});
            };
        }
    }

    /// Drop hook of the queue: a task that is thrown away without being
    /// processed still owns its stream reference.
    fn dropTask(_: *VideoBandWorker, task: Task) void {
        task.stream.release();
    }
};

/// Serialized band cache: `frame_count` (`u64` LE) followed by the pixels.
fn encodeCache(gpa: Allocator, cache: *const video_band.Cache) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, 8 + cache.pixels.len);
    std.mem.writeInt(u64, out[0..8], @intCast(cache.frame_count), .little);
    @memcpy(out[8..], cache.pixels);
    return out;
}

/// Inverse of `encodeCache`; a mismatched frame count is a cache miss.
fn decodeCache(gpa: Allocator, bytes: []const u8, frame_count: usize) !video_band.Cache {
    if (bytes.len < 8) return error.Corrupt;
    const stored = std.mem.readInt(u64, bytes[0..8], .little);
    if (stored != frame_count) return error.Corrupt;
    const expected = frame_count * video_band.column_bytes;
    if (bytes.len - 8 != expected) return error.Corrupt;
    const cache = try video_band.Cache.init(gpa, frame_count);
    @memcpy(cache.pixels, bytes[8..]);
    return cache;
}

// ---------------------------------------------------------------------------
// The widget
// ---------------------------------------------------------------------------

pub const VideoPreview = struct {
    app: *App,
    area: gtk.Widget,
    worker: VideoBandWorker,
    notifier: *Notifier,
    worker_running: bool = false,

    /// Source band pixels, `width * BAND_RESOLUTION` RGB triples (the layout
    /// `video_band.blit` writes).
    pixels: []u8 = &.{},
    /// The same pixels expanded to `CAIRO_FORMAT_RGB24` (`u32` per pixel):
    /// cairo has no 24-bit RGB surface, so the Qt `Format_RGB888` image is
    /// widened before it is blitted.
    argb: []u32 = &.{},
    pixel_width: usize = 0,

    last_key: u64 = 0,
    const Self = @This();

    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const notifier = try Notifier.create(gpa, app.api.dispatcher);
        errdefer notifier.release();

        const area = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(area, -1, @intCast(video_band.video_band_size));
        c.gtk_widget_set_hexpand(area, gtk.TRUE);
        // `setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)`
        c.gtk_widget_set_vexpand(area, gtk.FALSE);
        gtk.setName(area, "video-preview");

        self.* = .{
            .app = app,
            .area = area,
            .worker = VideoBandWorker.init(gpa, app.io, app.api, app.api.cache_dir, notifier),
            .notifier = notifier,
        };
        try self.worker.start();
        self.worker_running = true;

        c.gtk_drawing_area_set_draw_func(@ptrCast(area), onDraw, self, null);

        const a = app.api;
        try a.video.stream_loaded.connect(gpa, self, onStreamLoaded);
        try a.video.stream_unloaded.connect(gpa, self, onStreamUnloaded);
        try a.video.current_stream_switched.connect(gpa, self, onCurrentStreamSwitched);
        try a.audio_view.view_changed.connect(gpa, self, repaintIfNeeded);
        try a.gui.terminated.connect(gpa, self, shutdown);
        try notifier.signal.connect(gpa, self, repaint);
        return self;
    }

    pub fn destroy(self: *Self) void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        a.video.stream_loaded.disconnectAll(self);
        a.video.stream_unloaded.disconnectAll(self);
        a.video.current_stream_switched.disconnectAll(self);
        a.audio_view.view_changed.disconnectAll(self);
        a.gui.terminated.disconnectAll(self);

        self.shutdown();
        self.notifier.signal.disconnectAll(self);
        self.worker.deinit();
        self.notifier.release();
        if (self.pixels.len > 0) gpa.free(self.pixels);
        if (self.argb.len > 0) gpa.free(self.argb);
        gtk.detach(self.area);
        gpa.destroy(self);
    }

    pub fn widget(self: *Self) gtk.Widget {
        return self.area;
    }

    pub fn repaint(self: *Self) void {
        c.gtk_widget_queue_draw(self.area);
    }

    pub fn repaintIfNeeded(self: *Self) void {
        const key = self.paintCacheKey();
        if (key != self.last_key) {
            self.last_key = key;
            self.repaint();
        }
    }

    fn paintCacheKey(self: *Self) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const a = self.app.api;
        hasher.update(std.mem.asBytes(&a.audio_view.view_start));
        hasher.update(std.mem.asBytes(&a.audio_view.view_end));
        if (a.video.currentStream()) |stream| {
            hasher.update(std.mem.asBytes(&stream.uid));
        } else |_| {
            hasher.update(&[_]u8{0});
        }
        return hasher.final();
    }

    fn onDraw(area: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        _ = area;
        const self: *Self = @ptrCast(@alignCast(data.?));
        const context = cr orelse return;
        if (width <= 0 or height <= 0) return;
        self.last_key = self.paintCacheKey();
        self.drawBand(context, @intCast(width), @intCast(height));
        paint.drawRect(context, 0, 0, @floatFromInt(width), @floatFromInt(height), null, base.textColor(self.area));
    }

    /// `_draw_video_band`.
    fn drawBand(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        const stream = a.video.currentStream() catch return;
        const timecodes = stream.timecodes() catch return;

        if (self.pixel_width != width or self.pixels.len != width * video_band.column_bytes) {
            if (self.pixels.len > 0) gpa.free(self.pixels);
            if (self.argb.len > 0) gpa.free(self.argb);
            self.pixels = gpa.alloc(u8, width * video_band.column_bytes) catch &.{};
            self.argb = gpa.alloc(u32, width * video_band.band_resolution) catch &.{};
            self.pixel_width = width;
            if (self.pixels.len > 0) @memset(self.pixels, 0);
            if (self.argb.len > 0) @memset(self.argb, 0);
        }
        if (self.pixels.len == 0 or self.argb.len != width * video_band.band_resolution) return;

        const view = &a.audio_view;
        const min_pts = base.ptsFromXLocal(0, width, view.view_start, view.viewSize());
        const max_pts = base.ptsFromXLocal(@floatFromInt(width -| 1), width, view.view_start, view.viewSize());

        const frame_indexes = video_band.frameIdxRange(gpa, timecodes, min_pts, max_pts, width) catch return;
        defer gpa.free(frame_indexes);

        // Reset the reused buffer so frames without a cached column stay black.
        @memset(self.pixels, 0);
        self.worker.blitBand(stream, self.pixels, width, frame_indexes);

        for (self.argb, 0..) |*dst, index| {
            const src = index * 3;
            dst.* = (@as(u32, self.pixels[src]) << 16) |
                (@as(u32, self.pixels[src + 1]) << 8) |
                @as(u32, self.pixels[src + 2]);
        }

        // cairo owns the surface storage; the band pixels are copied in. (A
        // `create_for_data` surface cannot outlive a repaint: the pattern kept
        // by the context references the buffer, which is resized on resize.)
        const image = c.cairo_image_surface_create(
            c.CAIRO_FORMAT_RGB24,
            @intCast(width),
            @intCast(video_band.band_resolution),
        );
        if (image == null) return;
        defer c.cairo_surface_destroy(image);
        const data = c.cairo_image_surface_get_data(image);
        if (data != null) {
            @memcpy(data[0 .. self.argb.len * 4], std.mem.sliceAsBytes(self.argb));
            c.cairo_surface_mark_dirty(image);
        }

        c.cairo_save(cr);
        const scale_y = @as(f64, @floatFromInt(height)) /
            @as(f64, @floatFromInt(video_band.band_resolution - 1));
        c.cairo_scale(cr, 1, scale_y);
        c.cairo_set_source_surface(cr, image, 0, 0);
        c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_NEAREST);
        c.cairo_rectangle(cr, 0, 0, @floatFromInt(width), @floatFromInt(video_band.band_resolution));
        c.cairo_fill(cr);
        c.cairo_restore(cr);
        // Drop the pattern that references `self.argb`: the surface is
        // destroyed at the end of this function and the buffer is reused by the
        // next frame.
        c.cairo_set_source_rgba(cr, 0, 0, 0, 1);
    }

    // -- signals -----------------------------------------------------------

    fn shutdown(self: *Self) void {
        if (!self.worker_running) return;
        self.worker_running = false;
        self.worker.stop();
    }

    fn onCurrentStreamSwitched(self: *Self, _: ?*api.VideoStream) void {
        self.repaintIfNeeded();
    }

    fn onStreamLoaded(self: *Self, stream: *api.VideoStream) void {
        self.worker.onStreamLoaded(stream);
    }

    fn onStreamUnloaded(self: *Self, stream: *api.VideoStream) void {
        self.worker.onStreamUnloaded(stream);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "cache serialization round trips" {
    const gpa = testing.allocator;
    var cache = try video_band.Cache.init(gpa, 3);
    defer cache.deinit();
    const first = cache.columnMut(1).?;
    first[0] = 0xAB;
    first[video_band.column_bytes - 1] = 0xCD;

    const bytes = try encodeCache(gpa, &cache);
    defer gpa.free(bytes);

    var restored = try decodeCache(gpa, bytes, 3);
    defer restored.deinit();
    try testing.expectEqualSlices(u8, cache.pixels, restored.pixels);
    try testing.expectEqualSlices(u8, first, restored.column(1).?);
    try testing.expect(restored.isCached(1));
    try testing.expect(!restored.isCached(0));

    // A stale frame count or a truncated payload is a cache miss.
    try testing.expectError(error.Corrupt, decodeCache(gpa, bytes, 2));
    try testing.expectError(error.Corrupt, decodeCache(gpa, bytes[0 .. bytes.len - 1], 3));
    try testing.expectError(error.Corrupt, decodeCache(gpa, "abc", 0));
}

test "an empty band cache is entirely uncached" {
    const gpa = testing.allocator;
    var cache = try video_band.Cache.init(gpa, 4);
    defer cache.deinit();
    const uncached = try cache.uncachedFrames(gpa);
    defer gpa.free(uncached);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, uncached);
}

/// Absolute path of a file inside a `std.testing.tmpDir`, owned by the caller.
fn fixturePath(dir: Io.Dir, gpa: Allocator, name: []const u8) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try dir.realPath(testing.io, &buffer);
    const relative = try std.fmt.bufPrint(buffer[base_len..], "/{s}", .{name});
    return gpa.dupe(u8, buffer[0 .. base_len + relative.len]);
}

/// Everything a `VideoBandWorker` needs: an `Api` with a real `VideoApi`
/// (the worker decodes through `api.VideoStream.getFrame`) and a dispatcher
/// the test drives by hand.
const BandFixture = struct {
    config: @import("cfg").Config,
    queue: util.QueueDispatcher,
    api: api.Api,
    notifier: *Notifier = undefined,
    worker: VideoBandWorker = undefined,
    worker_started: bool = false,

    fn init(self: *BandFixture) !void {
        self.config = try @import("cfg").Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        try self.api.init(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .args = .{},
            .cfg = &self.config,
            .dispatcher = self.queue.dispatcher(),
            .cache_dir = null,
        });
        errdefer self.api.deinit();
        self.notifier = try Notifier.create(testing.allocator, self.queue.dispatcher());
        self.worker = VideoBandWorker.init(testing.allocator, testing.io, &self.api, null, self.notifier);
    }

    /// Starts the worker thread (the tests that only drive `processTask` by
    /// hand do not).
    fn start(self: *BandFixture) !void {
        try self.worker.start();
        self.worker_started = true;
    }

    /// Initializes the queue without running its thread.
    fn prepare(self: *BandFixture) void {
        self.worker.prepare();
    }

    /// Connects the worker to the stream signals, like `VideoPreview.create`.
    fn connect(self: *BandFixture) !void {
        try self.api.video.stream_loaded.connect(testing.allocator, &self.worker, VideoBandWorker.onStreamLoaded);
        try self.api.video.stream_unloaded.connect(testing.allocator, &self.worker, VideoBandWorker.onStreamUnloaded);
    }

    fn disconnect(self: *BandFixture) void {
        self.api.video.stream_loaded.disconnect(&self.worker, VideoBandWorker.onStreamLoaded);
        self.api.video.stream_unloaded.disconnect(&self.worker, VideoBandWorker.onStreamUnloaded);
    }

    fn deinit(self: *BandFixture) void {
        if (self.worker_started) self.worker.stop();
        self.worker.deinit();
        // The worker posted repaint notifications: run them so the notifier
        // drops the references they own.
        _ = self.queue.drain();
        self.notifier.release();
        self.api.deinit();
        self.queue.deinit();
        self.config.deinit();
    }

    /// Loads the committed media sample into the video API and drains the
    /// dispatcher until the stream finished loading.
    fn loadSample(self: *BandFixture) !*api.VideoStream {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const data = try Io.Dir.cwd().readFileAlloc(testing.io, "src/media/testdata/sample.mkv", testing.allocator, .limited(1 << 22));
        defer testing.allocator.free(data);
        const path = try fixturePath(tmp.dir, testing.allocator, "sample.mkv");
        defer testing.allocator.free(path);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = data });

        _ = try self.api.video.loadStream(path, true);
        const stream = self.api.video.currentStream() catch return error.LoadFailed;
        try self.waitUntil(stream, 20);
        return stream;
    }

    fn waitUntil(self: *BandFixture, stream: *api.VideoStream, seconds: u32) !void {
        const started = Io.Timestamp.now(testing.io, .awake);
        while (!stream.isReady() and !stream.hasFailed()) {
            _ = self.queue.drain();
            if (started.durationTo(Io.Timestamp.now(testing.io, .awake)).toSeconds() > seconds) {
                return error.TimedOut;
            }
            Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
    }
};

test "a band task keeps its stream alive past an unload" {
    // `unload-audio`/`reload` (and quitting) drop the stream while the band
    // thread may still be decoding from it. Before the fix the task held a raw
    // pointer the manager freed, so `processTask` decoded from (and wrote into
    // memory owned by) destroyed objects.
    var f: BandFixture = undefined;
    try f.init();
    defer f.deinit();
    f.prepare();
    try f.connect();
    defer f.disconnect();

    const stream = try f.loadSample();
    try testing.expect(stream.isReady());
    try testing.expect(f.worker.hasCache(stream));

    // A task the worker thread already picked up (the race window). The queue
    // still holds the real tasks for the whole sample.
    var task: Task = .{ .stream = stream };
    task.frames[0] = 0;
    task.len = 1;
    stream.retain();
    const queued = f.worker.worker.pendingCount();
    try testing.expect(queued > 0);

    // Unload: drops the queued tasks (releasing their references), the cache,
    // and finally the manager's own reference. Only `task` pins the stream.
    const uid = stream.uid;
    f.api.video.unloadStream(uid);
    try testing.expectEqual(@as(usize, 0), f.worker.worker.pendingCount());
    try testing.expect(!f.worker.hasCache(stream));
    try testing.expect(!f.api.video.hasCurrentStream());
    try testing.expectEqual(@as(u32, 1), stream.refs.load(.acquire));

    // The in-flight task still runs to completion: the stream is alive, and
    // since its cache is gone the decode is skipped instead of writing into
    // freed pixels.
    try f.worker.processTask(task);
    try testing.expectEqual(@as(u32, 1), f.worker.processed.load(.acquire));
    // `processTask` released the task's reference; the stream is freed here
    // (the testing allocator fails the test on a leak).
}

test "a pinned band cache survives being dropped from the map" {
    // W1b: `processTask` writes into the cache after releasing the queue
    // mutex, while `onStreamUnloaded` may remove (and destroy) it.
    var f: BandFixture = undefined;
    try f.init();
    defer f.deinit();
    f.prepare();
    try f.connect();
    defer f.disconnect();

    const stream = try f.loadSample();
    try testing.expect(f.worker.hasCache(stream));

    // Pin the entry the way `processTask` does, then unload the stream.
    const entry = f.worker.caches.get(stream.uid).?;
    entry.retain();
    const uid = stream.uid;
    f.api.video.unloadStream(uid);
    try testing.expect(!f.worker.hasCache(stream));

    // The pixels are still the pinned ones (the map reference is gone, the
    // entry is not freed yet).
    try testing.expectEqual(@as(usize, 48 * video_band.column_bytes), entry.cache.pixels.len);
    const column = entry.cache.columnMut(0).?;
    column[0] = 0x7F;

    // Release order does not matter: the last reference frees the entry.
    entry.release();
}

test "loading and unloading while the band worker decodes does not crash" {
    // The end-to-end interleaving the user hits with `reload`/`unload-audio`:
    // a running worker thread, tasks queued for the whole sample, and the
    // stream dropped from under them. Repeated because the race window moves.
    var f: BandFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    try f.connect();
    defer f.disconnect();

    var round: usize = 0;
    while (round < 100) : (round += 1) {
        const stream = try f.loadSample();
        try testing.expect(f.worker.hasCache(stream));
        const uid = stream.uid;

        // Vary the moment of the unload: before the worker picked up the
        // first task, in the middle of a decode, or after a few frames.
        Io.sleep(testing.io, .fromMilliseconds(@intCast(round % 4)), .awake) catch {};
        f.api.video.unloadStream(uid);
        try testing.expect(!f.api.video.hasCurrentStream());
    }

    // Every stream is gone and every reference was dropped (the testing
    // allocator reports a leak otherwise).
    try testing.expectEqual(@as(usize, 0), f.api.video.streams().len);
}
