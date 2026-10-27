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
pub const VideoBandWorker = struct {
    gpa: Allocator,
    io: Io,
    api: *api.Api,
    cache_dir: ?[]const u8,

    mutex: Io.Mutex = .init,
    /// Per-stream pixel caches, keyed by stream uid.
    caches: std.AutoHashMapUnmanaged(u64, *video_band.Cache) = .empty,
    /// The stream the queued tasks belong to (Python re-read it per task).
    worker: api.QueueWorker(Task, *VideoBandWorker),
    notifier: *Notifier,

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

    pub fn start(self: *VideoBandWorker) !void {
        self.worker.init(self.gpa, self.io, &self.api.log, self, processTask);
        try self.worker.start();
    }

    pub fn stop(self: *VideoBandWorker) void {
        self.worker.stop();
    }

    pub fn deinit(self: *VideoBandWorker) void {
        self.worker.deinit();
        var it = self.caches.valueIterator();
        while (it.next()) |cache| {
            cache.*.deinit();
            self.gpa.destroy(cache.*);
        }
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

        const uncached = cache_ptr.uncachedFrames(self.gpa) catch return;
        defer self.gpa.free(uncached);

        var offset: usize = 0;
        while (offset < uncached.len) : (offset += video_band.chunk_size) {
            const end = @min(uncached.len, offset + video_band.chunk_size);
            var task: Task = .{ .stream = stream };
            @memcpy(task.frames[0 .. end - offset], uncached[offset..end]);
            task.len = end - offset;
            self.worker.schedule(task);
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

    fn loadCache(self: *VideoBandWorker, stream: *api.VideoStream, frame_count: usize) !*video_band.Cache {
        const cache = try self.gpa.create(video_band.Cache);
        errdefer self.gpa.destroy(cache);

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
            cache.* = value;
        } else {
            cache.* = try video_band.Cache.init(self.gpa, frame_count);
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = try self.caches.getOrPut(self.gpa, stream.uid);
        if (entry.found_existing) {
            entry.value_ptr.*.deinit();
            self.gpa.destroy(entry.value_ptr.*);
        }
        entry.value_ptr.* = cache;
        return cache;
    }

    fn saveAndDrop(self: *VideoBandWorker, stream: *api.VideoStream) void {
        const name = self.cacheName(stream) catch null;
        defer if (name) |value| self.gpa.free(value);

        self.mutex.lockUncancelable(self.io);
        const maybe_cache = self.caches.fetchRemove(stream.uid);
        self.mutex.unlock(self.io);
        const entry = maybe_cache orelse return;

        if (name) |value| {
            if (self.cache_dir) |dir| {
                const bytes = encodeCache(self.gpa, entry.value) catch &.{};
                defer self.gpa.free(bytes);
                api.cache.save(self.io, dir, value, bytes) catch |err| {
                    self.api.log.err("cannot store the video band cache: {s}", .{@errorName(err)});
                };
            }
        }
        entry.value.deinit();
        self.gpa.destroy(entry.value);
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

    /// The cache of `stream`, or `null` when it is not loaded.
    pub fn cacheFor(self: *VideoBandWorker, stream: *api.VideoStream) ?*video_band.Cache {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.caches.get(stream.uid);
    }

    /// `_process_task`: `stream.get_frame(frame_idx, 1, BAND_RESOLUTION)` per
    /// frame; failures are skipped, exactly like the Python `if frame is None`.
    fn processTask(self: *VideoBandWorker, task: Task) anyerror!void {
        const stream = task.stream;

        self.mutex.lockUncancelable(self.io);
        const maybe_cache = self.caches.get(stream.uid);
        self.mutex.unlock(self.io);
        const cache = maybe_cache orelse return;

        var changed = false;
        for (task.slice()) |frame_idx| {
            const column = cache.columnMut(@intCast(frame_idx)) orelse continue;
            stream.getFrame(@intCast(frame_idx), 1, video_band.band_resolution, column) catch continue;
            changed = true;
        }
        if (!changed) return;

        self.notifier.post();
        const name = self.cacheName(stream) catch return;
        defer self.gpa.free(name);
        if (self.cache_dir) |dir| {
            self.mutex.lockUncancelable(self.io);
            const bytes = encodeCache(self.gpa, cache) catch {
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
        if (c.gtk_widget_get_parent(self.area) != null) c.gtk_widget_unparent(self.area);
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
        const cache = self.worker.cacheFor(stream);
        video_band.blit(self.pixels, width, frame_indexes, cache);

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
