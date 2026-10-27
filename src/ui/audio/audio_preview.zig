//! Spectrogram (port of `bubblesub/ui/audio/audio_preview.py`).
//!
//! A `GtkDrawingArea` painting the FFT columns computed by [`SpectrumWorker`]
//! (a [`api.QueueWorker`]), the subtitle rectangles with their numbers and
//! (optionally) their text, the audio selection, the keyframe lines, the
//! playback position and the mouse marker. Mouse and wheel input start the
//! [`base.Drag`] modes of the original program.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const fmt = @import("fmt");
const media = @import("media");
const util = @import("util");
const ass = fmt.ass;
const ass_tags = @import("ass_tags");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const base = @import("base.zig");
const painter = @import("paint.zig");
const Notifier = @import("notifier.zig").Notifier;

const spectrogram = media.spectrogram;

/// The point size of the subtitle numbers (`QFont(self.font().family(), 10)`).
pub const number_font_points: f64 = 10;
/// `SubtitleRect.text_margin`.
pub const text_margin: f64 = 4;

// ---------------------------------------------------------------------------
// Spectrum cache
// ---------------------------------------------------------------------------

/// One spectrogram column: `(1 << DERIVATION_SIZE) + 1` intensity values,
/// low frequencies last (the Python `np.flip`).
pub const Column = [spectrogram.column_height]u8;

/// Thread-safe cache of columns keyed by block index (Python's `SortedDict`).
///
/// The keys are kept sorted so the paint code reproduces `bisect_left`: a
/// block that is still being computed is drawn with the nearest cache entry at
/// or below it.
pub const SpectrumCache = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    blocks: std.AutoHashMapUnmanaged(i64, *Column) = .empty,
    /// Sorted block indexes, ascending.
    keys: std.ArrayListUnmanaged(i64) = .empty,

    pub fn init(gpa: Allocator, io: Io) SpectrumCache {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *SpectrumCache) void {
        self.mutex.lockUncancelable(self.io);
        var it = self.blocks.valueIterator();
        while (it.next()) |column| self.gpa.destroy(column.*);
        self.blocks.deinit(self.gpa);
        self.keys.deinit(self.gpa);
        self.mutex.unlock(self.io);
        self.* = undefined;
    }

    pub fn clear(self: *SpectrumCache) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.blocks.valueIterator();
        while (it.next()) |column| self.gpa.destroy(column.*);
        self.blocks.clearRetainingCapacity();
        self.keys.clearRetainingCapacity();
    }

    pub fn has(self: *SpectrumCache, block_idx: i64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.blocks.contains(block_idx);
    }

    /// Stores a copy of `values` under `block_idx`, replacing an older entry.
    pub fn put(self: *SpectrumCache, block_idx: i64, values: *const Column) Allocator.Error!void {
        const column = try self.gpa.create(Column);
        column.* = values.*;
        errdefer self.gpa.destroy(column);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = try self.blocks.getOrPut(self.gpa, block_idx);
        if (entry.found_existing) {
            self.gpa.destroy(entry.value_ptr.*);
            entry.value_ptr.* = column;
            return;
        }
        entry.value_ptr.* = column;
        const index = lowerBound(self.keys.items, block_idx);
        self.keys.insert(self.gpa, index, block_idx) catch |err| {
            _ = self.blocks.remove(block_idx);
            return err;
        };
    }

    /// The column of `block_idx`, or the nearest cached column at or below it
    /// (`bisect_left`, clamped to the last key). Copies into `out` so the
    /// caller paints without holding the lock.
    pub fn lookup(self: *SpectrumCache, block_idx: i64, out: *Column) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.blocks.get(block_idx)) |column| {
            out.* = column.*;
            return true;
        }
        if (self.keys.items.len == 0) return false;
        var index = lowerBound(self.keys.items, block_idx);
        if (index == self.keys.items.len) index -= 1;
        const key = self.keys.items[index];
        if (self.blocks.get(key)) |column| {
            out.* = column.*;
            return true;
        }
        return false;
    }

    pub fn count(self: *SpectrumCache) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.blocks.count();
    }

    /// Sorted keys, copied into `out` (`out` is resized with the allocator of
    /// the cache).
    pub fn sortedKeys(self: *SpectrumCache, out: *std.ArrayListUnmanaged(i64)) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        out.clearRetainingCapacity();
        try out.appendSlice(self.gpa, self.keys.items);
    }
};

/// First index whose value is `>= value` (`bisect.bisect_left`).
pub fn lowerBound(items: []const i64, value: i64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid] < value) lo = mid + 1 else hi = mid;
    }
    return lo;
}

// ---------------------------------------------------------------------------
// Spectrum worker
// ---------------------------------------------------------------------------

/// One queued batch of block indexes, reversed like the Python
/// `schedule_task(reversed(chunk))`.
pub const Task = struct {
    blocks: [spectrogram.chunk_size]i64 = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const Task) []const i64 {
        return self.blocks[0..self.len];
    }
};

/// Port of `SpectrumWorker`: computes the FFT columns of a batch of blocks on
/// its own thread.
pub const SpectrumWorker = struct {
    gpa: Allocator,
    api: *api.Api,
    cache: *SpectrumCache,
    notifier: *Notifier,

    /// FFTW plan for the spectrogram columns, planned on first use (the
    /// `pyfftw.FFTW` object the Python worker built in its constructor).
    workspace: ?spectrogram.Workspace = null,
    /// Native-format sample buffer for one FFT window.
    raw: []u8 = &.{},
    mono: []f32 = &.{},
    channels: u32 = 0,
    sample_format: ?media.SampleFormat = null,

    worker: api.QueueWorker(Task, *SpectrumWorker),

    pub fn init(gpa: Allocator, a: *api.Api, cache: *SpectrumCache, notifier: *Notifier) SpectrumWorker {
        return .{ .gpa = gpa, .api = a, .cache = cache, .notifier = notifier, .worker = undefined };
    }

    /// Starts the background thread.
    pub fn start(self: *SpectrumWorker) !void {
        self.worker.init(self.gpa, self.api.io, &self.api.log, self, processTask);
        try self.worker.start();
    }

    pub fn stop(self: *SpectrumWorker) void {
        self.worker.stop();
    }

    pub fn deinit(self: *SpectrumWorker) void {
        self.worker.deinit();
        self.freeBuffers();
        self.* = undefined;
    }

    /// Frees the scratch sample buffers and the FFT plan without touching the
    /// queue (tests that never started the thread still have to release
    /// them).
    pub fn freeBuffers(self: *SpectrumWorker) void {
        if (self.raw.len > 0) self.gpa.free(self.raw);
        if (self.mono.len > 0) self.gpa.free(self.mono);
        self.raw = &.{};
        self.mono = &.{};
        if (self.workspace) |*workspace| workspace.deinit();
        self.workspace = null;
    }

    pub fn schedule(self: *SpectrumWorker, blocks: []const i64) void {
        var offset: usize = 0;
        while (offset < blocks.len) : (offset += spectrogram.chunk_size) {
            const end = @min(blocks.len, offset + spectrogram.chunk_size);
            var task: Task = .{};
            var index: usize = 0;
            var src = end;
            while (src > offset) : (src -= 1) {
                task.blocks[index] = blocks[src - 1];
                index += 1;
            }
            task.len = index;
            _ = self.worker.schedule(task);
        }
    }

    pub fn clearTasks(self: *SpectrumWorker) void {
        self.worker.clearTasks();
    }

    /// `_process_task`.
    fn processTask(self: *SpectrumWorker, task: Task) anyerror!void {
        var anything_changed = false;
        for (task.slice()) |block_idx| {
            const maybe_column = try self.column(block_idx);
            if (maybe_column) |values| {
                try self.cache.put(block_idx, &values);
                anything_changed = true;
            }
        }
        if (anything_changed) self.notifier.post();
    }

    /// `_get_spectrogram_for_block_idx`: `null` when the streams are not
    /// available (Python returns `None` and keeps the rest of the chunk).
    ///
    /// Both streams are pinned for the whole computation: the manager owns the
    /// only other reference, so `unload-audio`/`reload` on the main thread
    /// would otherwise free the ffms2 source (and the sample buffer) while the
    /// worker thread is decoding from it.
    fn column(self: *SpectrumWorker, block_idx: i64) !?Column {
        const audio_stream = self.api.audio.acquireCurrent() catch return null;
        defer audio_stream.release();
        if (!audio_stream.isReady()) return null;

        const video_first_timecode: ?i64 = blk: {
            const video_stream = self.api.video.acquireCurrent() catch break :blk null;
            defer video_stream.release();
            const timecodes = video_stream.timecodes() catch break :blk null;
            if (timecodes.len == 0) break :blk null;
            break :blk timecodes[0];
        };

        const sample_rate = audio_stream.sampleRate() catch return null;
        const format = audio_stream.sampleFormat() catch return null;
        const channels = audio_stream.channelCount() catch return null;

        const first_sample = spectrogram.firstSample(block_idx, sample_rate, video_first_timecode);
        try self.ensureBuffers(channels, format);

        const frames = audio_stream.getSamplesRaw(first_sample, spectrogram.window_size, self.raw) catch |err| switch (err) {
            error.AudioStreamUnavailable => return null,
            else => return err,
        };

        const frame_bytes = format.byteSize() * @as(usize, @max(channels, 1));
        try spectrogram.toMono(
            format,
            @intCast(channels),
            self.raw[0 .. frames * frame_bytes],
            self.mono[0..spectrogram.window_size],
        );
        // Python reuses its input buffer, so a short block keeps the tail of
        // the previous one (`zero_pad = false`).
        const workspace = try self.ensureWorkspace();
        return try spectrogram.columnWithStaleTail(
            workspace,
            self.mono[0..frames],
            self.api.playback.getVolume(),
            false,
        );
    }

    /// The FFTW plan, created with `FFTW_MEASURE` the first time a column is
    /// requested (the Python worker planned in its constructor; planning is
    /// slow and its result only depends on the window length, so once is
    /// enough either way).
    fn ensureWorkspace(self: *SpectrumWorker) !*spectrogram.Workspace {
        if (self.workspace == null) {
            self.workspace = try spectrogram.Workspace.init();
        }
        return &self.workspace.?;
    }

    fn ensureBuffers(self: *SpectrumWorker, channels: u32, format: media.SampleFormat) !void {
        if (self.channels == channels and self.sample_format == format and self.raw.len > 0) return;
        if (self.raw.len > 0) self.gpa.free(self.raw);
        if (self.mono.len > 0) self.gpa.free(self.mono);
        self.raw = &.{};
        self.mono = &.{};

        const frame_bytes = format.byteSize() * @as(usize, @max(channels, 1));
        self.raw = try self.gpa.alloc(u8, frame_bytes * spectrogram.window_size);
        self.mono = try self.gpa.alloc(f32, spectrogram.window_size);
        self.channels = channels;
        self.sample_format = format;
    }
};

// ---------------------------------------------------------------------------
// Block schedule
// ---------------------------------------------------------------------------

/// `np.round(linspace(min_pts, max_pts, width) * sample_rate / 1000)
/// // 2**DERIVATION_DISTANCE`. Owned by the caller.
pub fn blockIdxRange(
    gpa: Allocator,
    min_pts: i64,
    max_pts: i64,
    width: usize,
    sample_rate: u32,
) Allocator.Error![]i64 {
    const out = try gpa.alloc(i64, width);
    errdefer gpa.free(out);
    if (width == 0) return out;
    const pts = try media.fft.linspace(gpa, @floatFromInt(min_pts), @floatFromInt(max_pts), width);
    defer gpa.free(pts);
    for (out, pts) |*slot, value| slot.* = spectrogram.blockIdxFromPts(@intFromFloat(value), sample_rate);
    return out;
}

// ---------------------------------------------------------------------------
// Subtitle rectangles
// ---------------------------------------------------------------------------

/// `SubtitleRect`: the geometry of one subtitle rectangle and its number
/// label, recomputed on every paint.
pub const SubtitleRect = struct {
    event: *ass.Event,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
    label_x1: f64,
    label_y1: f64,
    label_x2: f64,
    label_y2: f64,
    label_is_visible: bool,
    is_selected: bool,
    text: [16]u8 = @splat(0),
    text_len: usize = 0,
    text_width: f64 = 0,
    text_height: f64 = 0,

    /// `str(event.number)`.
    pub fn labelText(self: *const SubtitleRect) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn labelTextX(self: *const SubtitleRect) f64 {
        return self.label_x1 + text_margin;
    }

    pub fn labelTextY(self: *const SubtitleRect) f64 {
        return self.label_y1 + text_margin;
    }

    /// `SubtitleRect(painter, x1, y1, x2, y2, event, is_selected)`.
    pub fn init(
        event: *ass.Event,
        x1_in: f64,
        x2_in: f64,
        height: f64,
        text_width: f64,
        text_height: f64,
        is_selected: bool,
    ) SubtitleRect {
        const x1 = @min(x1_in, x2_in);
        const x2 = @max(x1_in, x2_in);
        var rect: SubtitleRect = .{
            .event = event,
            .x1 = x1,
            .y1 = 0,
            .x2 = x2,
            .y2 = height,
            .label_x1 = x1,
            .label_y1 = 0,
            .label_x2 = x1 + @min(x2 - x1, text_margin * 2 + text_width),
            .label_y2 = text_margin * 2 + text_height,
            .label_is_visible = (x2 - x1) >= 2 * text_margin + text_width,
            .is_selected = is_selected,
            .text_width = text_width,
            .text_height = text_height,
        };
        const number = std.fmt.bufPrint(&rect.text, "{d}", .{event.number()}) catch "";
        rect.text_len = number.len;
        return rect;
    }

    /// `label_x1 <= x <= label_x2 and label_y1 <= y <= label_y2`.
    pub fn containsLabel(self: *const SubtitleRect, x: f64, y: f64) bool {
        return self.label_x1 <= x and x <= self.label_x2 and
            self.label_y1 <= y and y <= self.label_y2;
    }
};

// ---------------------------------------------------------------------------
// The widget
// ---------------------------------------------------------------------------

pub const AudioPreview = struct {
    app: *App,
    area: gtk.Widget,
    drag: base.Drag,

    cache: SpectrumCache,
    worker: SpectrumWorker,
    notifier: *Notifier,
    /// Whether the worker thread still runs (`shutdown` stops it once).
    worker_running: bool = false,
    /// True between `shutdown` and `destroy` — the notifier callback must not
    /// reschedule work then.
    shutting_down: bool = false,

    rects: std.ArrayListUnmanaged(SubtitleRect) = .empty,
    /// Pointer position in widget coordinates (`null` outside the widget).
    mouse_pos: ?struct { x: f64, y: f64 } = null,
    /// ARGB32 pixel buffer, `width * column_height` entries.
    pixels: []u32 = &.{},
    pixel_width: usize = 0,
    /// Width the block schedule was last computed for (`resizeEvent` in the
    /// Qt widget; GTK has no resize signal, so the paint detects it).
    scheduled_width: usize = 0,

    /// Key of the last painted state (`_last_paint_cache_key`).
    last_key: u64 = 0,
    /// Watch of `subs.events().changed`, connected on `subs.loaded`.
    watching_events: bool = false,

    const Self = @This();

    /// `AudioPreview(api, theme_mgr, parent)`.
    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const notifier = try Notifier.create(gpa, app.api.dispatcher);
        errdefer notifier.release();

        const area = c.gtk_drawing_area_new();
        c.gtk_widget_set_focusable(area, gtk.TRUE);
        c.gtk_widget_set_focus_on_click(area, gtk.TRUE);
        c.gtk_widget_set_hexpand(area, gtk.TRUE);
        c.gtk_widget_set_vexpand(area, gtk.TRUE);
        // `setMinimumHeight(int(SLIDER_SIZE * 1.5))`
        c.gtk_widget_set_size_request(area, -1, @intFromFloat(@as(f64, base.SLIDER_SIZE) * 1.5));
        gtk.setName(area, "audio-preview");

        self.* = .{
            .app = app,
            .area = area,
            .drag = base.Drag.init(gpa, app.api),
            .cache = SpectrumCache.init(gpa, app.io),
            .worker = undefined,
            .notifier = notifier,
        };
        self.worker = SpectrumWorker.init(gpa, app.api, &self.cache, notifier);
        try self.worker.start();
        self.worker_running = true;

        c.gtk_drawing_area_set_draw_func(@ptrCast(area), onDraw, self, null);
        self.installControllers();

        const a = app.api;
        try a.audio.stream_loaded.connect(gpa, self, onAudioStateChange);
        try a.audio.stream_unloaded.connect(gpa, self, onAudioStateChange);
        try a.audio.current_stream_switched.connect(gpa, self, onCurrentStreamSwitched);
        try a.audio_view.view_changed.connect(gpa, self, onViewChange);
        try a.audio_view.selection_changed.connect(gpa, self, repaintIfNeeded);
        try a.playback.current_pts_changed.connect(gpa, self, repaint);
        try a.subs.loaded.connect(gpa, self, onSubsLoad);
        try a.playback.volume_changed.connect(gpa, self, onVolumeChange);
        try a.gui.terminated.connect(gpa, self, shutdown);
        try notifier.signal.connect(gpa, self, onSpectrumUpdated);
        return self;
    }

    pub fn destroy(self: *Self) void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        a.audio.stream_loaded.disconnectAll(self);
        a.audio.stream_unloaded.disconnectAll(self);
        a.audio.current_stream_switched.disconnectAll(self);
        a.audio_view.view_changed.disconnectAll(self);
        a.audio_view.selection_changed.disconnectAll(self);
        a.playback.current_pts_changed.disconnectAll(self);
        a.subs.loaded.disconnectAll(self);
        a.playback.volume_changed.disconnectAll(self);
        a.gui.terminated.disconnectAll(self);
        self.detachEvents();

        self.shutdown();
        self.notifier.signal.disconnectAll(self);
        self.worker.deinit();
        self.cache.deinit();
        self.drag.deinit();
        self.rects.deinit(gpa);
        if (self.pixels.len > 0) gpa.free(self.pixels);
        self.notifier.release();

        gtk.detach(self.area);
        gpa.destroy(self);
    }

    pub fn widget(self: *Self) gtk.Widget {
        return self.area;
    }

    // -- painting ----------------------------------------------------------

    /// `repaint`: invalidates the whole widget.
    pub fn repaint(self: *Self) void {
        c.gtk_widget_queue_draw(self.area);
    }

    /// `repaint_if_needed`: repaints only when the paint cache key changed.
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
        hasher.update(std.mem.asBytes(&a.audio_view.selection_start));
        hasher.update(std.mem.asBytes(&a.audio_view.selection_end));
        hasher.update(std.mem.asBytes(&a.playback.current_pts));
        const volume = a.playback.getVolume();
        hasher.update(std.mem.asBytes(&volume));
        for (a.subs.events().slice()) |event| {
            hasher.update(std.mem.asBytes(&event.start));
            hasher.update(std.mem.asBytes(&event.end));
            hasher.update(event.text);
        }
        if (a.video.currentStream()) |stream| {
            hasher.update(std.mem.asBytes(&stream.uid));
        } else |_| {
            hasher.update(&[_]u8{0});
        }
        return hasher.final();
    }

    fn numberFont() painter.FontSpec {
        return .{ .family = "Sans", .points = number_font_points };
    }

    fn onDraw(area: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        _ = area;
        const self: *Self = @ptrCast(@alignCast(data.?));
        const context = cr orelse return;
        if (width <= 0 or height <= 0) return;
        self.paint(context, @intCast(width), @intCast(height));
    }

    fn paint(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        self.last_key = self.paintCacheKey();
        // `resizeEvent`: a new width needs a new set of blocks. Scheduling only
        // queues background work, so it is safe from the draw callback.
        if (width != self.scheduled_width) {
            self.scheduled_width = width;
            self.scheduleMissingColumns();
        }
        painter.setFont(self.app.gpa, cr, numberFont());
        self.recomputeRects(cr, width, height);
        self.drawSpectrogram(cr, width, height);
        self.drawSubtitleRects(cr);
        self.drawSelection(cr, width, height);
        self.drawFrame(cr, width, height, false);
        self.drawKeyframes(cr, width, height);
        self.drawVideoPos(cr, width, height);
        self.drawMouse(cr, width, height);
    }

    /// `_recompute_rects`.
    fn recomputeRects(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const gpa = self.app.gpa;
        self.rects.clearRetainingCapacity();

        const a = self.app.api;
        const view = &a.audio_view;
        const selection = a.subs.selectedIndexes();
        const cap_height = painter.capHeight(cr);

        for (a.subs.events().slice(), 0..) |event, index| {
            const x1 = @round(base.ptsToXLocal(event.start, width, view.view_start, view.viewSize()));
            const x2 = @round(base.ptsToXLocal(event.end, width, view.view_start, view.viewSize()));
            if (x2 < 0 or x1 >= @as(f64, @floatFromInt(width))) continue;

            const is_selected = std.mem.indexOfScalar(usize, selection, index) != null;
            var number_buf: [16]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buf, "{d}", .{event.number()}) catch "";
            const text_width = painter.textWidth(gpa, cr, number);

            self.rects.append(gpa, SubtitleRect.init(
                event,
                x1,
                x2,
                @floatFromInt(height),
                text_width,
                cap_height,
                is_selected,
            )) catch return;
        }
    }

    /// `_generate_color_table`: 256 blends from the window colour to the text
    /// colour, packed as `CAIRO_FORMAT_RGB24` pixels.
    fn colorTable(self: *Self) [256]u32 {
        const window_color = base.windowColor(self.area);
        const text_color = base.textColor(self.area);
        var table: [256]u32 = undefined;
        for (&table, 0..) |*entry, i| {
            const ratio = @as(f64, @floatFromInt(i)) / 255.0;
            entry.* = packRgb(.{
                .r = window_color.r * (1.0 - ratio) + text_color.r * ratio,
                .g = window_color.g * (1.0 - ratio) + text_color.g * ratio,
                .b = window_color.b * (1.0 - ratio) + text_color.b * ratio,
                .a = 1,
            });
        }
        return table;
    }

    /// `_draw_spectrogram`.
    fn drawSpectrogram(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        if (width == 0) return;
        const gpa = self.app.gpa;
        const a = self.app.api;

        const delay: i64 = blk: {
            const stream = a.audio.currentStream() catch break :blk 0;
            break :blk stream.delay();
        };
        const sample_rate: u32 = blk: {
            const stream = a.audio.currentStream() catch break :blk 0;
            break :blk stream.sampleRate() catch 0;
        };
        if (sample_rate == 0) return;

        const view = &a.audio_view;
        const min_pts = base.ptsFromXLocal(0, width, view.view_start, view.viewSize()) - delay;
        const max_pts = base.ptsFromXLocal(@floatFromInt(width -| 1), width, view.view_start, view.viewSize()) - delay;

        const blocks = blockIdxRange(gpa, min_pts, max_pts, width, sample_rate) catch return;
        defer gpa.free(blocks);

        if (self.pixel_width != width or self.pixels.len != width * spectrogram.column_height) {
            if (self.pixels.len > 0) gpa.free(self.pixels);
            self.pixels = gpa.alloc(u32, width * spectrogram.column_height) catch &.{};
            self.pixel_width = width;
        }
        if (self.pixels.len == 0) return;

        const table = self.colorTable();
        var column: Column = @splat(0);
        for (blocks, 0..) |block_idx, x| {
            const found = self.cache.lookup(block_idx, &column);
            for (0..spectrogram.column_height) |row| {
                self.pixels[row * width + x] = if (found) table[column[row]] else table[0];
            }
        }

        // cairo owns the surface storage; the column pixels are copied in.
        const surface = c.cairo_image_surface_create(
            c.CAIRO_FORMAT_RGB24,
            @intCast(width),
            @intCast(spectrogram.column_height),
        );
        if (surface == null) return;
        defer c.cairo_surface_destroy(surface);
        const data = c.cairo_image_surface_get_data(surface);
        if (data != null) {
            @memcpy(data[0 .. self.pixels.len * 4], std.mem.sliceAsBytes(self.pixels));
            c.cairo_surface_mark_dirty(surface);
        }

        c.cairo_save(cr);
        // `painter.scale(1, height / (pixels.shape[1] - 1))` then blit.
        const scale_y = @as(f64, @floatFromInt(height)) /
            @as(f64, @floatFromInt(spectrogram.column_height - 1));
        c.cairo_scale(cr, 1, scale_y);
        c.cairo_set_source_surface(cr, surface, 0, 0);
        c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_NEAREST);
        c.cairo_rectangle(cr, 0, 0, @floatFromInt(width), @floatFromInt(spectrogram.column_height));
        c.cairo_fill(cr);
        c.cairo_restore(cr);
        // Drop the pattern referencing the pixel buffer before the surface is
        // destroyed and the buffer reused by the next frame.
        c.cairo_set_source_rgba(cr, 0, 0, 0, 1);
    }

    /// `spectrogram/<prefix>-<part>` as a cairo colour.
    fn sprite(self: *Self, prefix: []const u8, part: []const u8) base.Rgba {
        var buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "spectrogram/{s}-{s}", .{ prefix, part }) catch return .{};
        return self.paletteNamed(name);
    }

    /// `_draw_subtitle_rects`.
    fn drawSubtitleRects(self: *Self, cr: *c.cairo_t) void {
        const gpa = self.app.gpa;
        painter.setFont(gpa, cr, numberFont());

        for (self.rects.items) |rect| {
            const prefix = if (rect.is_selected) "selected" else "unselected";

            if (rect.label_is_visible) {
                painter.drawRect(
                    cr,
                    rect.label_x1,
                    rect.label_y1,
                    rect.label_x2 - rect.label_x1,
                    rect.label_y2 - rect.label_y1,
                    self.sprite(prefix, "label-fill"),
                    self.sprite(prefix, "label-line"),
                );
            }

            painter.drawRect(
                cr,
                rect.x1,
                rect.y1,
                rect.x2 - rect.x1,
                rect.y2 - rect.y1,
                self.sprite(prefix, "sub-fill"),
                self.sprite(prefix, "sub-line"),
            );

            if (rect.label_is_visible) {
                base.setSource(cr, self.sprite(prefix, "label-text"));
                painter.drawText(gpa, cr, rect.labelTextX(), rect.labelTextY() + rect.text_height, rect.labelText());
            }
        }

        if (!self.app.cfg.opt.getBool("audio.show_text_on_spectrogram")) return;
        for (self.rects.items) |*rect| {
            if (!rect.label_is_visible) continue;
            const prefix = if (rect.is_selected) "selected" else "unselected";
            const plain = ass_tags.toPlaintext(gpa, rect.event.text) catch continue;
            defer gpa.free(plain);
            // `ass_to_plaintext(...).replace("\n", " ")`
            const replaced = std.mem.replaceOwned(u8, gpa, plain, "\n", " ") catch continue;
            defer gpa.free(replaced);

            base.setSource(cr, self.sprite(prefix, "sub-text"));
            painter.drawWrappedText(
                gpa,
                cr,
                replaced,
                rect.label_x2 + text_margin,
                rect.label_y1,
                rect.x2 - rect.label_x2 - text_margin * 2,
                rect.y2 - rect.label_y2,
            );
        }
    }

    /// `_draw_selection`.
    fn drawSelection(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const prefix = if (widgetHasFocus(self.area)) "focused-sel" else "unfocused-sel";
        const view = &self.app.api.audio_view;
        const x1 = @round(base.ptsToXLocal(view.selection_start, width, view.view_start, view.viewSize()));
        const x2 = @round(base.ptsToXLocal(view.selection_end, width, view.view_start, view.viewSize()));
        painter.drawRect(cr, x1, 0, x2 - x1, @floatFromInt(height), self.sprite(prefix, "fill"), self.sprite(prefix, "line"));
    }

    /// `_draw_frame`.
    fn drawFrame(self: *Self, cr: *c.cairo_t, width: usize, height: usize, bottom_line: bool) void {
        painter.drawRect(
            cr,
            0,
            0,
            @floatFromInt(width),
            @as(f64, @floatFromInt(height)) - bottomInset(bottom_line),
            null,
            base.textColor(self.area),
        );
    }

    /// `_draw_keyframes`.
    fn drawKeyframes(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const a = self.app.api;
        const stream = a.video.currentStream() catch return;
        const keyframes = stream.keyframes() catch return;
        const timecodes = stream.timecodes() catch return;
        const color = self.paletteNamed("spectrogram/keyframe");
        const view = &a.audio_view;

        for (keyframes) |keyframe| {
            if (keyframe >= timecodes.len) continue;
            const x = @round(base.ptsToXLocal(timecodes[keyframe], width, view.view_start, view.viewSize()));
            painter.drawLine(cr, color, x, 0, x, @floatFromInt(height));
        }
    }

    /// `_draw_video_pos`: the playback marker polygon.
    fn drawVideoPos(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const a = self.app.api;
        if (a.playback.currentPts() == 0) return;
        const view = &a.audio_view;
        const x = @round(base.ptsToXLocal(a.playback.currentPts(), width, view.view_start, view.viewSize()));
        const h: f64 = @floatFromInt(height);

        const marker_width: f64 = 7;
        const half = @floor(marker_width / 2);
        base.setSource(cr, self.paletteNamed("spectrogram/video-marker"));
        c.cairo_new_path(cr);
        c.cairo_move_to(cr, x - half, 0);
        c.cairo_line_to(cr, x + half, 0);
        c.cairo_line_to(cr, x + 1, half);
        c.cairo_line_to(cr, x + 1, h - 1);
        c.cairo_line_to(cr, x, h - 1);
        c.cairo_line_to(cr, x, half);
        c.cairo_close_path(cr);
        c.cairo_fill(cr);
    }

    /// `_draw_mouse`.
    fn drawMouse(self: *Self, cr: *c.cairo_t, width: usize, height: usize) void {
        const pos = self.mouse_pos orelse return;
        const a = self.app.api;
        const view = &a.audio_view;
        const pts = base.alignPtsToNearFrame(a, base.ptsFromXLocal(pos.x, width, view.view_start, view.viewSize()));
        const x = @round(base.ptsToXLocal(pts, width, view.view_start, view.viewSize()));
        painter.drawLine(cr, self.paletteNamed("spectrogram/mouse-marker"), x, 0, x, @floatFromInt(height));
    }

    // -- palette -----------------------------------------------------------

    fn paletteNamed(self: *Self, name: []const u8) base.Rgba {
        if (self.app.theme.color(name)) |color| return base.Rgba.fromColor(color);
        return .{ .r = 0, .g = 0, .b = 0, .a = 1 };
    }

    // -- scheduling --------------------------------------------------------

    /// `_schedule_current_audio_view`.
    fn scheduleCurrentAudioView(self: *Self) void {
        self.repaintIfNeeded();
        self.scheduleMissingColumns();
    }

    /// The queueing half of `_schedule_current_audio_view`.
    fn scheduleMissingColumns(self: *Self) void {
        if (self.shutting_down) return;
        const gpa = self.app.gpa;
        const a = self.app.api;
        const width: usize = @intCast(@max(1, c.gtk_widget_get_width(self.area)));
        self.scheduled_width = width;

        self.worker.clearTasks();

        const delay: i64 = blk: {
            const stream = a.audio.currentStream() catch break :blk 0;
            break :blk stream.delay();
        };
        const sample_rate: u32 = blk: {
            const stream = a.audio.currentStream() catch break :blk 0;
            break :blk stream.sampleRate() catch 0;
        };
        if (sample_rate == 0) return;

        const view = &a.audio_view;
        const min_pts = base.ptsFromXLocal(0, width, view.view_start, view.viewSize()) - delay;
        const max_pts = base.ptsFromXLocal(@floatFromInt(width * 2 - 1), width, view.view_start, view.viewSize()) - delay;

        const blocks = blockIdxRange(gpa, min_pts, max_pts, width, sample_rate) catch return;
        defer gpa.free(blocks);

        var missing: std.ArrayListUnmanaged(i64) = .empty;
        defer missing.deinit(gpa);
        var last: ?i64 = null;
        for (blocks) |block_idx| {
            if (last) |previous| {
                if (previous == block_idx) continue;
            }
            last = block_idx;
            if (self.cache.has(block_idx)) continue;
            missing.append(gpa, block_idx) catch return;
        }
        _ = self.worker.schedule(missing.items);
    }

    // -- signals -----------------------------------------------------------

    fn shutdown(self: *Self) void {
        if (!self.worker_running) return;
        self.worker_running = false;
        self.shutting_down = true;
        self.worker.stop();
    }

    fn onSpectrumUpdated(self: *Self) void {
        self.repaint();
    }

    fn onSubsLoad(self: *Self) void {
        if (self.watching_events) return;
        self.watching_events = true;
        self.app.api.subs.events().changed.connect(self.app.gpa, self, onEventsChanged) catch {
            self.watching_events = false;
        };
    }

    fn detachEvents(self: *Self) void {
        if (!self.watching_events) return;
        self.watching_events = false;
        self.app.api.subs.events().changed.disconnect(self, onEventsChanged);
    }

    fn onEventsChanged(self: *Self) void {
        self.repaintIfNeeded();
    }

    fn resetCache(self: *Self) void {
        self.cache.clear();
        self.scheduleCurrentAudioView();
    }

    fn onAudioStateChange(self: *Self, _: *api.AudioStream) void {
        self.resetCache();
    }

    fn onCurrentStreamSwitched(self: *Self, _: ?*api.AudioStream) void {
        self.resetCache();
    }

    fn onVolumeChange(self: *Self) void {
        self.resetCache();
    }

    fn onViewChange(self: *Self) void {
        self.scheduleCurrentAudioView();
    }

    // -- input -------------------------------------------------------------

    fn installControllers(self: *Self) void {
        const click = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(click), 0);
        c.gtk_event_controller_set_propagation_phase(@ptrCast(click), c.GTK_PHASE_BUBBLE);
        _ = gtk.connect(click, "pressed", onPressed, self);
        _ = gtk.connect(click, "released", onReleased, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(click));

        const motion = c.gtk_event_controller_motion_new();
        _ = gtk.connect(motion, "motion", onMotion, self);
        _ = gtk.connect(motion, "leave", onLeave, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(motion));

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        _ = gtk.connect(scroll, "scroll", onScroll, self);
        c.gtk_widget_add_controller(self.area, @ptrCast(scroll));
    }

    fn widthOf(self: *Self) usize {
        return @intCast(@max(1, c.gtk_widget_get_width(self.area)));
    }

    fn ptsFromX(self: *Self, x: f64) i64 {
        const view = &self.app.api.audio_view;
        return base.ptsFromXLocal(x, self.widthOf(), view.view_start, view.viewSize());
    }

    /// `mousePressEvent`.
    fn pressed(self: *Self, button: c.guint, x: f64, y: f64, state: c.GdkModifierType) void {
        const ctrl = (state & c.GDK_CONTROL_MASK) != 0;
        const shift = (state & c.GDK_SHIFT_MASK) != 0;
        const is_left = button == 1;
        const is_right = button == 3;
        const is_middle = button == 2;

        if (is_left and !shift and !ctrl) {
            for (self.rects.items) |rect| {
                if (rect.containsLabel(x, y)) {
                    self.app.api.subs.setSelectedIndexes(&.{rect.event.index}) catch {};
                    return;
                }
            }
        }

        const pts = self.ptsFromX(x);
        if (is_left) {
            const mode: base.DragMode = if (shift)
                .subtitle_start
            else if (ctrl)
                .new_subtitle_start
            else
                .selection_start;
            self.drag.begin(mode, pts);
            self.drag.apply(pts);
        } else if (is_right) {
            const mode: base.DragMode = if (shift)
                .subtitle_end
            else if (ctrl)
                .new_subtitle_end
            else
                .selection_end;
            self.drag.begin(mode, pts);
            self.drag.apply(pts);
        } else if (is_middle) {
            self.drag.begin(if (ctrl) .subtitle_split else .video_position, pts);
            self.drag.apply(pts);
            self.drag.end();
        }
        self.updateCursor(state);
        self.repaint();
    }

    fn released(self: *Self) void {
        self.drag.end();
        self.updateCursor(0);
        self.repaint();
    }

    /// `mouseMoveEvent`.
    fn moved(self: *Self, x: f64, y: f64, state: c.GdkModifierType) void {
        self.mouse_pos = .{ .x = x, .y = y };
        if (self.drag.mode != null) {
            setCursorName(self.area, "ew-resize");
            self.drag.apply(self.ptsFromX(x));
        }
        self.updateCursor(state);
        self.repaint();
    }

    fn left(self: *Self) void {
        self.mouse_pos = null;
        if (self.drag.mode == null) setCursorName(self.area, "crosshair");
        self.repaint();
    }

    /// `_update_cursor`.
    fn updateCursor(self: *Self, state: c.GdkModifierType) void {
        if (self.drag.mode != null) return;
        const shift = state & c.GDK_SHIFT_MASK != 0;
        const ctrl = state & c.GDK_CONTROL_MASK != 0;
        if (shift) {
            setCursorName(self.area, "col-resize");
        } else if (ctrl) {
            setCursorName(self.area, "ew-resize");
        } else if (self.mouse_pos) |pos| {
            var over_label = false;
            for (self.rects.items) |rect| {
                if (rect.containsLabel(pos.x, pos.y)) {
                    over_label = true;
                    break;
                }
            }
            setCursorName(self.area, if (over_label) "pointer" else "crosshair");
        } else {
            setCursorName(self.area, "crosshair");
        }
    }

    /// `wheelEvent`: Ctrl zooms around the pointer, otherwise scrolls.
    fn wheel(self: *Self, dy: f64, x: f64, state: c.GdkModifierType) void {
        if (dy == 0) return;
        if (state & c.GDK_CONTROL_MASK != 0) {
            const fraction = x / @as(f64, @floatFromInt(self.widthOf()));
            base.zoomByWheel(self.app.api, dy, fraction);
        } else {
            base.scrollByWheel(self.app.api, dy);
        }
    }
};

/// `1 if bottom_line else 0` of `_draw_frame`.
fn bottomInset(bottom_line: bool) f64 {
    return if (bottom_line) 1.0 else 0.0;
}

/// `QColor` → `0x00RRGGBB` for a `CAIRO_FORMAT_RGB24` surface.
pub fn packRgb(color: base.Rgba) u32 {
    const r: u32 = @intFromFloat(@round(std.math.clamp(color.r, 0, 1) * 255.0));
    const g: u32 = @intFromFloat(@round(std.math.clamp(color.g, 0, 1) * 255.0));
    const b: u32 = @intFromFloat(@round(std.math.clamp(color.b, 0, 1) * 255.0));
    return (r << 16) | (g << 8) | b;
}

/// Whether `widget`, one of its children or one of its ancestors owns the
/// keyboard focus (`self.parent().hasFocus()` for the selection colours: the
/// focused widget may be the drawing area or the panel that contains it).
pub fn widgetHasFocus(widget: gtk.Widget) bool {
    const root = c.gtk_widget_get_root(widget);
    if (root == null) return false;
    // Focus inside the widget or below it.
    var current: gtk.Widget = @ptrCast(c.gtk_root_get_focus(@ptrCast(root)));
    while (current != null) {
        if (current == widget) return true;
        const parent = c.gtk_widget_get_parent(current);
        current = if (parent == null) null else @ptrCast(parent);
    }
    // Focus on one of the widget's ancestors (the panel or its splitter).
    var ancestor = widget;
    while (true) {
        const parent = c.gtk_widget_get_parent(ancestor);
        if (parent == null) return false;
        ancestor = @ptrCast(parent);
        if (c.gtk_widget_has_focus(ancestor) != 0) return true;
    }
}

fn setCursorName(widget: gtk.Widget, name: []const u8) void {
    const z = std.heap.c_allocator.dupeSentinel(u8, name, 0) catch return;
    defer std.heap.c_allocator.free(z);
    c.gtk_widget_set_cursor_from_name(widget, z.ptr);
}

fn onPressed(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    const self: *AudioPreview = @ptrCast(@alignCast(data.?));
    const button = c.gtk_gesture_single_get_current_button(@ptrCast(gesture));
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(gesture));
    self.pressed(button, x, y, state);
    _ = c.gtk_gesture_set_state(@ptrCast(gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
}

fn onReleased(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = gesture;
    _ = n_press;
    _ = x;
    _ = y;
    const self: *AudioPreview = @ptrCast(@alignCast(data.?));
    self.released();
}

fn onMotion(controller: ?*c.GtkEventControllerMotion, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    const self: *AudioPreview = @ptrCast(@alignCast(data.?));
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(controller));
    self.moved(x, y, state);
}

fn onLeave(controller: ?*c.GtkEventControllerMotion, data: ?*anyopaque) callconv(.c) void {
    _ = controller;
    const self: *AudioPreview = @ptrCast(@alignCast(data.?));
    self.left();
}

fn onScroll(controller: ?*c.GtkEventControllerScroll, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    _ = dx;
    const self: *AudioPreview = @ptrCast(@alignCast(data.?));
    const event = c.gtk_event_controller_get_current_event(@ptrCast(controller));
    var x: f64 = 0;
    var y: f64 = 0;
    _ = c.gdk_event_get_position(event, &x, &y);
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(controller));
    self.wheel(dy, x, state);
    return gtk.TRUE;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    config: @import("cfg").Config,
    queue: util.QueueDispatcher,
    api: api.Api,

    fn init(self: *Fixture) !void {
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
    }

    fn deinit(self: *Fixture) void {
        self.api.deinit();
        self.queue.deinit();
        self.config.deinit();
    }
};

test "block index range follows linspace" {
    const gpa = testing.allocator;
    // 0…2000 ms at 44100 Hz over 5 columns.
    const blocks = try blockIdxRange(gpa, 0, 2000, 5, 44100);
    defer gpa.free(blocks);
    try testing.expectEqual(@as(usize, 5), blocks.len);
    try testing.expectEqual(@as(i64, 0), blocks[0]);
    // 500 ms = 22050 samples -> round -> 22050 // 64 = 344
    try testing.expectEqual(@as(i64, 344), blocks[1]);
    // 2000 ms = 88200 samples -> // 64 = 1378
    try testing.expectEqual(@as(i64, 1378), blocks[4]);

    // Zero width is allowed (no columns).
    const empty = try blockIdxRange(gpa, 0, 0, 0, 44100);
    defer gpa.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "spectrum cache keeps keys sorted and falls back like bisect" {
    const gpa = testing.allocator;
    var cache = SpectrumCache.init(gpa, testing.io);
    defer cache.deinit();

    var column: Column = @splat(0);
    column[0] = 1;
    try cache.put(10, &column);
    column[0] = 2;
    try cache.put(2, &column);
    column[0] = 3;
    try cache.put(7, &column);

    try testing.expectEqual(@as(usize, 3), cache.count());
    var keys: std.ArrayListUnmanaged(i64) = .empty;
    defer keys.deinit(gpa);
    try cache.sortedKeys(&keys);
    try testing.expectEqualSlices(i64, &.{ 2, 7, 10 }, keys.items);

    var out: Column = @splat(0);
    try testing.expect(cache.lookup(7, &out));
    try testing.expectEqual(@as(u8, 3), out[0]);

    // 8 is not cached: bisect_left gives 10 (the next key up), like Python.
    try testing.expect(cache.lookup(8, &out));
    try testing.expectEqual(@as(u8, 1), out[0]);
    // Below every key: the first one.
    try testing.expect(cache.lookup(-5, &out));
    try testing.expectEqual(@as(u8, 2), out[0]);
    // Above every key: clamped to the last one.
    try testing.expect(cache.lookup(100, &out));
    try testing.expectEqual(@as(u8, 1), out[0]);

    // Replacing a block updates the value without duplicating the key.
    column[0] = 9;
    try cache.put(7, &column);
    try testing.expectEqual(@as(usize, 3), cache.count());
    try testing.expect(cache.lookup(7, &out));
    try testing.expectEqual(@as(u8, 9), out[0]);

    cache.clear();
    try testing.expectEqual(@as(usize, 0), cache.count());
    try testing.expect(!cache.lookup(7, &out));

    cache.deinit();
    cache = SpectrumCache.init(gpa, testing.io);
    try testing.expect(!cache.lookup(0, &out));
}

test "subtitle rectangles size their label from the text" {
    const event = try ass.Event.create(testing.allocator, .{ .start = 0, .end = 100, .text = "hello" });
    defer event.destroy();

    // Text 20 px wide, cap height 8, margin 4: label is 28 px wide and 16 tall.
    const rect = SubtitleRect.init(event, 100, 200, 50, 20, 8, false);
    try testing.expectEqual(@as(f64, 100), rect.x1);
    try testing.expectEqual(@as(f64, 200), rect.x2);
    try testing.expectEqual(@as(f64, 128), rect.label_x2);
    try testing.expectEqual(@as(f64, 16), rect.label_y2);
    try testing.expect(rect.label_is_visible);
    try testing.expectEqualStrings("1", rect.labelText());
    try testing.expectEqual(@as(f64, 104), rect.labelTextX());
    try testing.expectEqual(@as(f64, 4), rect.labelTextY());

    // A label wider than the rectangle is clipped and hidden.
    const narrow = SubtitleRect.init(event, 100, 110, 50, 20, 8, true);
    try testing.expectEqual(@as(f64, 110), narrow.label_x2);
    try testing.expect(!narrow.label_is_visible);
    try testing.expect(narrow.is_selected);
    // Even a clipped label is a click target (the Python code checks the
    // label rectangle, not `label_is_visible`).
    try testing.expect(narrow.containsLabel(105, 2));
    try testing.expect(!narrow.containsLabel(105, 40));

    // Swapped coordinates are ordered.
    const swapped = SubtitleRect.init(event, 200, 100, 50, 5, 5, false);
    try testing.expectEqual(@as(f64, 100), swapped.x1);
    try testing.expectEqual(@as(f64, 200), swapped.x2);
}

test "rgb packing matches cairo's byte order" {
    try testing.expectEqual(@as(u32, 0x00112233), packRgb(.{
        .r = @as(f64, 0x11) / 255.0,
        .g = @as(f64, 0x22) / 255.0,
        .b = @as(f64, 0x33) / 255.0,
    }));
    try testing.expectEqual(@as(u32, 0), packRgb(.{ .r = 0, .g = 0, .b = 0 }));
    try testing.expectEqual(@as(u32, 0x00FFFFFF), packRgb(.{ .r = 1, .g = 1, .b = 1 }));
}

/// The spectrogram worker over a real `Api`: the queue is driven by hand (the
/// tests call `processTask`) and the dispatcher is drained manually.
const WorkerFixture = struct {
    config: @import("cfg").Config,
    queue: util.QueueDispatcher,
    api: api.Api,
    cache: SpectrumCache,
    notifier: *Notifier = undefined,
    worker: SpectrumWorker = undefined,

    fn init(self: *WorkerFixture) !void {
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
        self.cache = SpectrumCache.init(testing.allocator, testing.io);
        self.notifier = try Notifier.create(testing.allocator, self.queue.dispatcher());
        self.worker = SpectrumWorker.init(testing.allocator, &self.api, &self.cache, self.notifier);
        // `start` also spawns the thread; the tests drive `processTask` by
        // hand instead (a fixed interleaving is what makes the race
        // reproducible).
        self.worker.worker.init(testing.allocator, testing.io, &self.api.log, &self.worker, SpectrumWorker.processTask);
    }
    /// Loads the committed media sample into the audio API and drains the
    /// dispatcher until the stream finished loading.
    fn loadAudioSample(self: *WorkerFixture) !*api.AudioStream {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const data = try Io.Dir.cwd().readFileAlloc(testing.io, "src/media/testdata/sample.mkv", testing.allocator, .limited(1 << 22));
        defer testing.allocator.free(data);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "sample.mkv", .data = data });
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const base_len = try tmp.dir.realPath(testing.io, &buffer);
        const relative = try std.fmt.bufPrint(buffer[base_len..], "/sample.mkv", .{});
        const path = try testing.allocator.dupe(u8, buffer[0 .. base_len + relative.len]);
        defer testing.allocator.free(path);

        _ = try self.api.audio.loadStream(path, true);
        const stream = self.api.audio.currentStream() catch return error.LoadFailed;
        const started = Io.Timestamp.now(testing.io, .awake);
        while (!stream.isReady() and !stream.hasFailed()) {
            _ = self.queue.drain();
            if (started.durationTo(Io.Timestamp.now(testing.io, .awake)).toSeconds() > 20) {
                return error.TimedOut;
            }
            Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        if (!stream.isReady()) return error.LoadFailed;
        return stream;
    }

    fn deinit(self: *WorkerFixture) void {
        self.worker.worker.deinit();
        self.worker.freeBuffers();
        // The worker posted repaint notifications: run them so the notifier
        // drops the references they own.
        _ = self.queue.drain();
        self.notifier.release();
        self.cache.deinit();
        self.api.deinit();
        self.queue.deinit();
        self.config.deinit();
    }
};

test "the spectrogram worker survives an unload in the middle of a block" {
    // W2: `column()` used the manager's stream pointers without a reference.
    // `unload-audio`/`reload` on the main thread destroys the AudioStream (its
    // ffms2 source included) while the worker thread decodes, and the old code
    // then read freed memory. With the pinned reference the decode either
    // completes or reports "unavailable" — never touches freed state.
    var f: WorkerFixture = undefined;
    try f.init();
    defer f.deinit();

    const stream = try f.loadAudioSample();
    try testing.expect(stream.isReady());
    const uid = stream.uid;

    // Take the reference the task would use, then unload the stream: exactly
    // the window between "the worker looked the stream up" and "the main
    // thread dropped it".
    const pinned = try f.api.audio.acquireCurrent();
    f.api.audio.unloadStream(uid);
    try testing.expect(!f.api.audio.hasCurrentStream());

    // The pinned stream is still decodable (its source is alive), which is
    // what the worker needs; the manager's lookup now fails cleanly.
    try testing.expect(pinned.isReady());
    try testing.expectEqual(@as(u32, 44100), try pinned.sampleRate());
    try testing.expectError(error.StreamUnavailable, f.api.audio.acquireCurrent());
    pinned.release();

    // Without a stream the next column is simply skipped, like the Python
    // `except ResourceUnavailable: return None`.
    var task: Task = .{};
    task.blocks[0] = 0;
    task.len = 1;
    try f.worker.processTask(task);
    try testing.expectEqual(@as(usize, 0), f.cache.count());
}

test "the spectrogram worker pins both streams while computing a column" {
    // The video stream is pinned too: `column()` reads its first timecode to
    // align the FFT window, and `unload` frees the timecode array.
    var f: WorkerFixture = undefined;
    try f.init();
    defer f.deinit();

    const audio = try f.loadAudioSample();
    try testing.expect(audio.isReady());

    var task: Task = .{};
    task.blocks[0] = 0;
    task.blocks[1] = 1;
    task.len = 2;
    try f.worker.processTask(task);
    try testing.expectEqual(@as(usize, 2), f.cache.count());

    // Unloading the audio stream while the same blocks are recomputed leaves
    // the cache untouched (the worker returns null instead of crashing).
    const uid = audio.uid;
    f.api.audio.unloadStream(uid);
    f.cache.clear();
    try f.worker.processTask(task);
    try testing.expectEqual(@as(usize, 0), f.cache.count());
}

test "spectrogram work interleaved with unload/reload does not crash" {
    // The `reload` loop of the crash report, with the queue driven by hand so
    // the unload lands in the middle of every computation.
    var f: WorkerFixture = undefined;
    try f.init();
    defer f.deinit();

    var round: usize = 0;
    while (round < 10) : (round += 1) {
        const stream = try f.loadAudioSample();
        const uid = stream.uid;

        var task: Task = .{};
        task.blocks[0] = @intCast(round);
        task.blocks[1] = @intCast(round + 1);
        task.len = 2;

        // Unload first, then compute: the worker sees no current stream.
        f.api.audio.unloadStream(uid);
        try f.worker.processTask(task);

        // Load again and compute once with a live stream.
        const reloaded = try f.loadAudioSample();
        try f.worker.processTask(task);
        try testing.expect(reloaded.isReady());
        f.api.audio.unloadStream(reloaded.uid);
        f.cache.clear();
    }

    try testing.expectEqual(@as(usize, 0), f.api.audio.streams().len);
}
