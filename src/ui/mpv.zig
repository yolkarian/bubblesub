//! libmpv player embedded in a `GtkGLArea` (port of `bubblesub/ui/mpv.py`).
//!
//! The player renders into the widget's framebuffer through the libmpv render
//! API: `realize` creates the render context (the GL context is current
//! there), the render-context update callback wakes the main loop which queues
//! a `render` signal, and `render` draws the current frame into the FBO GTK
//! gives us.
//!
//! mpv's own API is not thread safe from the GUI's point of view: the wakeup
//! callback may run on any mpv thread, so it only posts a main-loop closure
//! through [`Relay`]; the events themselves are drained with
//! `mpv_wait_event(…, 0)` on the main thread, which is where the API signals
//! (`api.playback`, `api.subs`, …) must be emitted.
//!
//! Media loading follows the original: every loaded video and audio stream is
//! handed to mpv as an *external file* and a `null://` playlist entry keeps the
//! player alive, then the track list decides which track is selected and
//! whether the frontend is ready. Subtitles are burnt in from a `memory://`
//! file that is re-added whenever the ASS data changed and the sync timer
//! (`video.subs_sync_interval`) fires.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;
const mpv = @import("c_mpv");
const App = @import("app.zig").App;

/// One entry of mpv's `track-list` property; only the fields the player reads
/// are decoded from the JSON.
pub const Track = struct {
    id: i64 = 0,
    type: []const u8 = "",
    @"external-filename": ?[]const u8 = null,
    filename: ?[]const u8 = null,
    selected: bool = false,
    external: bool = false,
};

/// Tracks selected for the current video/audio stream (`_on_track_list_ready`).
pub const Match = struct {
    vid: ?i64 = null,
    aid: ?i64 = null,
};

pub const SameFileFn = *const fn (ctx: *anyopaque, a: []const u8, b: []const u8) bool;

/// `_on_track_list_ready`: finds the mpv track that belongs to the current
/// video and audio stream. A stream without a matching track (or without a
/// stream at all) yields `null`.
pub fn matchTracks(
    tracks: []const Track,
    video_path: ?[]const u8,
    audio_path: ?[]const u8,
    ctx: *anyopaque,
    same_file: SameFileFn,
) Match {
    var result: Match = .{};
    for (tracks) |track| {
        const track_path = track.@"external-filename" orelse track.filename orelse continue;
        if (std.mem.eql(u8, track.type, "video")) {
            if (video_path) |path| {
                if (same_file(ctx, path, track_path)) result.vid = track.id;
            }
        } else if (std.mem.eql(u8, track.type, "audio")) {
            if (audio_path) |path| {
                if (same_file(ctx, path, track_path)) result.aid = track.id;
            }
        }
    }
    return result;
}

/// Parses the JSON of the `track-list` property.
pub fn parseTrackList(alloc: Allocator, json: []const u8) ![]Track {
    const parsed = try std.json.parseFromSlice([]Track, alloc, json, .{
        .ignore_unknown_fields = true,
    });
    return parsed.value;
}

/// `get_proc_addr`: resolves GL entry points for the render context.
fn getProcAddress(_: ?*anyopaque, name: [*c]const u8) callconv(.c) ?*anyopaque {
    if (builtin.os.tag == .macos) {
        // GDK's macOS backend drives CGL: the entry points are the exports
        // of OpenGL.framework (what mpv's Cocoa example resolves too).
        const framework = struct {
            var handle: ?*anyopaque = null;
        };
        if (framework.handle == null) {
            framework.handle = std.c.dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", .{ .LAZY = true });
        }
        return std.c.dlsym(framework.handle orelse return null, name);
    } else {
        if (c.epoxy_eglGetCurrentContext.?() != null) {
            return @ptrCast(@constCast(c.epoxy_eglGetProcAddress.?(name)));
        }
        return @ptrCast(@constCast(c.epoxy_glXGetProcAddressARB.?(name)));
    }
}

/// Whether a `GL_RENDERER` string names a software rasterizer: the names
/// mpv's own `is_software_gl` check looks for.
fn isSoftwareRenderer(renderer: []const u8) bool {
    const exact = [_][]const u8{ "Software Rasterizer", "Mesa X11", "Apple Software Renderer" };
    for (exact) |name| {
        if (std.mem.eql(u8, renderer, name)) return true;
    }
    return std.mem.indexOf(u8, renderer, "llvmpipe") != null or
        std.mem.indexOf(u8, renderer, "softpipe") != null;
}

/// The player widget (`MpvWidget`).
pub const MpvWidget = struct {
    app: *App,
    area: gtk.Widget,
    relay: *Relay,
    handle: ?*mpv.mpv_handle = null,
    render_ctx: ?*mpv.mpv_render_context = null,

    /// `QTimer` re-adding the burnt-in subtitles.
    timer_id: c.guint = 0,
    /// `_need_subs_refresh`.
    need_subs_refresh: bool = false,
    /// `self._end`: stop playback at this PTS (null = to the end).
    end_pts: ?i64 = null,

    /// Whether the subtitle change listeners are connected.
    watching_subs: bool = false,
    /// Guards the `pause` property echo while applying a pause request.
    syncing_pause: bool = false,
    /// Track selection we last pushed into mpv (`self.mpv.vid`/`aid`).
    current_vid: ?i64 = null,
    current_aid: ?i64 = null,
    current_delay: f64 = 0,

    /// Set when the widget stopped running (no pumping, no rendering).
    destroyed: bool = false,
    /// Set once `destroy` freed the widget itself.
    finalized: bool = false,

    const Self = @This();

    /// `MpvWidget.__init__`.
    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const relay = try Relay.create(gpa);
        errdefer relay.release();

        const area = c.gtk_gl_area_new();
        gtk.setName(area, "video-preview");
        c.gtk_widget_set_hexpand(area, gtk.TRUE);
        c.gtk_widget_set_vexpand(area, gtk.TRUE);

        self.* = .{ .app = app, .area = area, .relay = relay };
        relay.widget = self;

        // `locale.setlocale(locale.LC_NUMERIC, "C")`: mpv parses numbers with
        // the C locale, and `mpv_create` refuses any other. The category comes
        // from the platform's <locale.h>: `std.c.LC` has glibc's numbers, and
        // on macOS its `NUMERIC` is LC_COLLATE.
        _ = c.setlocale(c.LC_NUMERIC, "C");

        self.handle = mpv.mpv_create();
        if (self.handle == null) return error.OutOfMemory;
        errdefer mpv.mpv_terminate_destroy(self.handle);

        self.setOptions();
        if (mpv.mpv_initialize(self.handle) < 0) return error.MpvInitFailed;

        _ = mpv.mpv_request_log_messages(self.handle, "warn");
        mpv.mpv_set_wakeup_callback(self.handle, onWakeup, relay);

        _ = mpv.mpv_observe_property(self.handle, 0, "time-pos", mpv.MPV_FORMAT_DOUBLE);
        _ = mpv.mpv_observe_property(self.handle, 0, "track-list", mpv.MPV_FORMAT_NODE);
        _ = mpv.mpv_observe_property(self.handle, 0, "pause", mpv.MPV_FORMAT_FLAG);

        _ = gtk.connect(area, "realize", onRealize, self);
        _ = gtk.connect(area, "unrealize", onUnrealize, self);
        _ = gtk.connect(area, "render", onRender, self);

        // The periodic subtitle refresh; started in the constructor like the
        // Python timer.
        const interval = app.cfg.opt.getInt("video.subs_sync_interval");
        self.timer_id = c.g_timeout_add(@intCast(std.math.clamp(interval, 1, std.math.maxInt(i32))), onSyncTimer, self);

        try self.connectSignals();
        return self;
    }

    /// The mpv options of `MpvWidget.__init__`.
    fn setOptions(self: *Self) void {
        const pairs = [_][2][]const u8{
            .{ "quiet", "no" },
            .{ "terminal", "no" },
            .{ "msg-level", "all=warn" },
            .{ "osc", "no" },
            .{ "osd-bar", "no" },
            .{ "input-cursor", "no" },
            .{ "input-vo-keyboard", "no" },
            .{ "input-default-bindings", "no" },
            .{ "ytdl", "no" },
            .{ "sub-auto", "no" },
            .{ "audio-file-auto", "no" },
            .{ "vo", if (self.app.api.args.no_video) "null" else "libmpv" },
            .{ "hwdec", "no" },
            .{ "pause", "yes" },
            .{ "idle", "yes" },
            .{ "blend-subtitles", "video" },
            .{ "video-sync", "display-vdrop" },
            .{ "keepaspect", "yes" },
            .{ "stop-playback-on-init-failure", "no" },
            .{ "keep-open", "yes" },
            .{ "track-auto-selection", "no" },
            // Containers without an audio device keep playing silently.
            .{ "audio-fallback-to-null", "yes" },
        };
        for (pairs) |pair| {
            const name = gtk.dupeZ(self.app.gpa, pair[0]) catch return;
            defer self.app.gpa.free(name);
            const value = gtk.dupeZ(self.app.gpa, pair[1]) catch return;
            defer self.app.gpa.free(value);
            _ = mpv.mpv_set_option_string(self.handle, name.ptr, value.ptr);
        }
    }

    fn connectSignals(self: *Self) !void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        try a.subs.loaded.connect(gpa, self, Self.onSubsLoad);
        errdefer a.subs.loaded.disconnect(self, Self.onSubsLoad);

        try a.video.stream_created.connect(gpa, self, Self.onVideoStreamChange);
        try a.video.stream_unloaded.connect(gpa, self, Self.onVideoStreamChange);
        try a.video.current_stream_switched.connect(gpa, self, Self.onVideoStreamSwitched);
        try a.audio.stream_created.connect(gpa, self, Self.onAudioStreamChange);
        try a.audio.stream_unloaded.connect(gpa, self, Self.onAudioStreamChange);
        try a.audio.current_stream_switched.connect(gpa, self, Self.onAudioStreamSwitched);

        try a.playback.request_seek.connect(gpa, self, Self.onRequestSeek);
        try a.playback.request_playback.connect(gpa, self, Self.onRequestPlayback);
        try a.playback.playback_speed_changed.connect(gpa, self, Self.onPlaybackSpeedChange);
        try a.playback.volume_changed.connect(gpa, self, Self.onVolumeChange);
        try a.playback.mute_changed.connect(gpa, self, Self.onMuteChange);
        try a.playback.pause_changed.connect(gpa, self, Self.onPauseChange);
        try a.video_view.zoom_changed.connect(gpa, self, Self.onZoomChange);
        try a.video_view.pan_changed.connect(gpa, self, Self.onPanChange);
        try a.gui.terminated.connect(gpa, self, Self.onTerminated);
    }

    fn disconnectSignals(self: *Self) void {
        const a = self.app.api;
        a.subs.loaded.disconnectAll(self);
        a.video.stream_created.disconnectAll(self);
        a.video.stream_unloaded.disconnectAll(self);
        a.video.current_stream_switched.disconnectAll(self);
        a.audio.stream_created.disconnectAll(self);
        a.audio.stream_unloaded.disconnectAll(self);
        a.audio.current_stream_switched.disconnectAll(self);
        a.playback.request_seek.disconnectAll(self);
        a.playback.request_playback.disconnectAll(self);
        a.playback.playback_speed_changed.disconnectAll(self);
        a.playback.volume_changed.disconnectAll(self);
        a.playback.mute_changed.disconnectAll(self);
        a.playback.pause_changed.disconnectAll(self);
        a.video_view.zoom_changed.disconnectAll(self);
        a.video_view.pan_changed.disconnectAll(self);
        a.gui.terminated.disconnectAll(self);
        self.detachSubs();
    }

    pub fn widget(self: *Self) gtk.Widget {
        return self.area;
    }

    /// `closeEvent`/`shutdown`: stops the timer, the renderer and the player.
    ///
    /// Every resource is released exactly once, and each step is independently
    /// idempotent: `shutdown` (on `gui.terminated`) already stops the timer and
    /// the render context, and the widget teardown that follows must still run
    /// `mpv_terminate_destroy` and free the relay. The Python original leaked
    /// the player on the normal quit path for the same reason — its
    /// `_destroyed` flag made `shutdown` skip `deleteLater`.
    pub fn destroy(self: *Self) void {
        if (self.finalized) return;
        self.finalized = true;
        self.destroyed = true;

        self.stopTimer();
        self.disconnectSignals();
        self.relay.widget = null;
        self.releasePlayer();

        gtk.detach(self.area);
        self.relay.release();
        self.app.gpa.destroy(self);
    }

    /// `shutdown`: stops the timer and the mpv render context (the player
    /// itself stays alive until `destroy`, because the GL area may still be
    /// unrealized/finalized afterwards).
    pub fn shutdown(self: *Self) void {
        self.destroyed = true;
        self.stopTimer();
        if (self.render_ctx) |ctx| {
            mpv.mpv_render_context_set_update_callback(ctx, null, null);
        }
        self.freeRenderContext();
    }

    fn stopTimer(self: *Self) void {
        if (self.timer_id == 0) return;
        _ = c.g_source_remove(self.timer_id);
        self.timer_id = 0;
    }

    /// Detaches every mpv callback then destroys the handle
    /// (`mpv_terminate_destroy` waits for mpv's threads, so it must run after
    /// the callbacks can no longer fire into the widget).
    fn releasePlayer(self: *Self) void {
        const handle = self.handle orelse return;
        mpv.mpv_set_wakeup_callback(handle, null, null);
        if (self.render_ctx) |ctx| {
            mpv.mpv_render_context_set_update_callback(ctx, null, null);
        }
        self.freeRenderContext();
        self.handle = null;
        mpv.mpv_terminate_destroy(handle);
    }

    // -- GL ----------------------------------------------------------------

    fn onRealize(area: *c.GtkGLArea, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.destroyed or self.handle == null) return;
        c.gtk_gl_area_make_current(area);
        if (c.gtk_gl_area_get_error(area) != null) {
            self.app.api.log.warn("playback: cannot create the OpenGL context", .{});
            return;
        }
        if (self.render_ctx != null) return;
        self.adaptToRenderer();

        var gl_init = mpv.mpv_opengl_init_params{
            .get_proc_address = getProcAddress,
            .get_proc_address_ctx = null,
        };
        var params = [_]mpv.mpv_render_param{
            .{ .type = mpv.MPV_RENDER_PARAM_API_TYPE, .data = @ptrCast(@constCast(mpv.MPV_RENDER_API_TYPE_OPENGL)) },
            .{ .type = mpv.MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, .data = &gl_init },
            .{ .type = 0, .data = null },
        };
        var ctx: ?*mpv.mpv_render_context = null;
        const rc = mpv.mpv_render_context_create(&ctx, self.handle, &params);
        if (rc < 0 or ctx == null) {
            self.app.api.log.warn("playback: cannot create the mpv render context: {s}", .{
                std.mem.span(mpv.mpv_error_string(rc)),
            });
            return;
        }
        self.render_ctx = ctx;
        mpv.mpv_render_context_set_update_callback(ctx, onRenderUpdate, self.relay);
        self.relay.post(.render);
    }

    /// Picks the scalers for the GL implementation of the context that is
    /// current. On a software rasterizer (no GPU: virtual machines, Xvfb,
    /// remote sessions), mpv's default filter-LUT scalers (`lanczos`, and
    /// `cscale` inheriting it) are too slow, and Mesa's llvmpipe renders them
    /// black at random — mpv 0.40 alone shows the same with `--no-config`,
    /// while bilinear (and softpipe) never does. Bilinear is what mpv's own
    /// `fast` profile uses.
    fn adaptToRenderer(self: *Self) void {
        const raw = c.glGetString(c.GL_RENDERER);
        if (raw == null) return;
        const renderer = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (!isSoftwareRenderer(renderer)) return;
        self.app.api.log.info("playback: software OpenGL ({s}), using bilinear scaling", .{renderer});
        for ([_][*:0]const u8{ "scale", "cscale", "dscale" }) |name| {
            _ = mpv.mpv_set_property_string(self.handle, name, "bilinear");
        }
    }

    fn onUnrealize(area: *c.GtkGLArea, data: ?*anyopaque) callconv(.c) void {
        _ = area;
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.destroyed) return;
        if (self.render_ctx) |ctx| {
            mpv.mpv_render_context_set_update_callback(ctx, null, null);
        }
        self.freeRenderContext();
    }

    fn freeRenderContext(self: *Self) void {
        const ctx = self.render_ctx orelse return;
        self.render_ctx = null;
        if (!self.destroyed and c.gtk_widget_get_realized(self.area) != 0) {
            c.gtk_gl_area_make_current(@ptrCast(@alignCast(self.area)));
        }
        mpv.mpv_render_context_free(ctx);
    }

    fn onRender(area: *c.GtkGLArea, _: ?*c.GdkGLContext, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const ctx = self.render_ctx orelse return gtk.FALSE;
        if (self.destroyed) return gtk.FALSE;

        var fbo: c.GLint = 0;
        c.glGetIntegerv(c.GL_FRAMEBUFFER_BINDING, &fbo);
        const scale = @max(1, c.gtk_widget_get_scale_factor(@ptrCast(area)));
        var target = mpv.mpv_opengl_fbo{
            .fbo = fbo,
            .w = c.gtk_widget_get_width(@ptrCast(area)) * scale,
            .h = c.gtk_widget_get_height(@ptrCast(area)) * scale,
            .internal_format = 0,
        };
        var flip: c_int = 1;
        var params = [_]mpv.mpv_render_param{
            .{ .type = mpv.MPV_RENDER_PARAM_OPENGL_FBO, .data = &target },
            .{ .type = mpv.MPV_RENDER_PARAM_FLIP_Y, .data = &flip },
            .{ .type = 0, .data = null },
        };
        _ = mpv.mpv_render_context_render(ctx, &params);
        mpv.mpv_render_context_report_swap(ctx);
        return gtk.TRUE;
    }

    fn onRenderUpdate(data: ?*anyopaque) callconv(.c) void {
        const relay: *Relay = @ptrCast(@alignCast(data.?));
        relay.post(.render);
    }

    /// Runs on the main thread: asks mpv whether a new frame is ready and
    /// schedules a redraw.
    fn queueRender(self: *Self) void {
        if (self.destroyed) return;
        const ctx = self.render_ctx orelse return;
        _ = mpv.mpv_render_context_update(ctx);
        c.gtk_gl_area_queue_render(@ptrCast(@alignCast(self.area)));
    }

    // -- mpv event loop ----------------------------------------------------

    fn onWakeup(data: ?*anyopaque) callconv(.c) void {
        const relay: *Relay = @ptrCast(@alignCast(data.?));
        relay.post(.events);
    }

    /// Drains the pending mpv events on the main thread.
    fn pump(self: *Self) void {
        if (self.destroyed) return;
        const handle = self.handle orelse return;
        while (true) {
            const event = mpv.mpv_wait_event(handle, 0);
            const id = event.*.event_id;
            if (id == mpv.MPV_EVENT_NONE) break;
            switch (id) {
                mpv.MPV_EVENT_PROPERTY_CHANGE => self.onPropertyChange(event),
                mpv.MPV_EVENT_FILE_LOADED => self.onFileLoaded(),
                mpv.MPV_EVENT_END_FILE, mpv.MPV_EVENT_IDLE => self.onFileUnloaded(),
                mpv.MPV_EVENT_LOG_MESSAGE => self.onLogMessage(event),
                else => {},
            }
        }
    }

    fn onPropertyChange(self: *Self, event: [*c]mpv.mpv_event) void {
        if (event.*.data == null) return;
        const prop: *mpv.mpv_event_property = @ptrCast(@alignCast(event.*.data.?));
        if (prop.name == null) return;
        const name = std.mem.span(prop.name);

        if (std.mem.eql(u8, name, "time-pos")) {
            var value: f64 = 0;
            if (prop.format == mpv.MPV_FORMAT_DOUBLE and prop.data != null) {
                const ptr: *const f64 = @ptrCast(@alignCast(prop.data.?));
                value = ptr.*;
            }
            self.onTimePos(value);
        } else if (std.mem.eql(u8, name, "pause")) {
            if (prop.format != mpv.MPV_FORMAT_FLAG or prop.data == null) return;
            const ptr: *const c_int = @ptrCast(@alignCast(prop.data.?));
            self.onMpvPause(ptr.* != 0);
        } else if (std.mem.eql(u8, name, "track-list")) {
            self.applyTrackList();
        }
    }

    fn onLogMessage(self: *Self, event: [*c]mpv.mpv_event) void {
        if (event.*.data == null) return;
        const message: *mpv.mpv_event_log_message = @ptrCast(@alignCast(event.*.data.?));
        if (message.prefix == null or message.text == null) return;
        var text: []const u8 = std.mem.span(message.text);
        while (text.len > 0 and (text[text.len - 1] == '\n' or text[text.len - 1] == '\r')) {
            text = text[0 .. text.len - 1];
        }
        self.app.api.log.debug("[mpv/{s}] {s}", .{ std.mem.span(message.prefix), text });
    }

    // -- state -------------------------------------------------------------

    fn onSubsLoad(self: *Self) void {
        if (self.watching_subs) return;
        const gpa = self.app.gpa;
        const subs = &self.app.api.subs;
        subs.scriptInfo().changed.connect(gpa, self, Self.onSubsChange) catch return;
        subs.events().changed.connect(gpa, self, Self.onSubsChange) catch return;
        subs.styles().changed.connect(gpa, self, Self.onSubsChange) catch return;
        self.watching_subs = true;
    }

    fn detachSubs(self: *Self) void {
        if (!self.watching_subs) return;
        self.watching_subs = false;
        const subs = &self.app.api.subs;
        subs.scriptInfo().changed.disconnect(self, Self.onSubsChange);
        subs.events().changed.disconnect(self, Self.onSubsChange);
        subs.styles().changed.disconnect(self, Self.onSubsChange);
    }

    fn onSubsChange(self: *Self) void {
        self.need_subs_refresh = true;
    }

    /// `_on_video_state_change`: reload every external file and keep the
    /// subtitles on the new media too.
    fn onVideoStreamChange(self: *Self, _: *api.VideoStream) void {
        self.syncMedia();
        self.need_subs_refresh = true;
    }

    fn onVideoStreamSwitched(self: *Self, _: ?*api.VideoStream) void {
        self.syncMedia();
        self.need_subs_refresh = true;
    }

    /// `_on_audio_state_change` — audio does not touch the subtitles.
    fn onAudioStreamChange(self: *Self, _: *api.AudioStream) void {
        self.syncMedia();
    }

    fn onAudioStreamSwitched(self: *Self, _: ?*api.AudioStream) void {
        self.syncMedia();
    }

    fn syncMedia(self: *Self) void {
        if (self.destroyed or self.handle == null) return;
        self.setPauseProperty(true);
        self.setExternalFiles();
        var cmd = [_:null]?[*:0]const u8{ "loadfile", "null://", null };
        _ = mpv.mpv_command(self.handle, @ptrCast(&cmd));

        if (self.externalFileCount() == 0) {
            self.app.api.playback.setState(.not_ready);
        } else {
            self.app.api.playback.setState(.loading);
        }
        self.current_vid = null;
        self.current_aid = null;
    }

    fn externalFilePaths(self: *Self) [][]const u8 {
        const gpa = self.app.gpa;
        var paths: std.ArrayList([]const u8) = .empty;
        const a = self.app.api;
        for (a.video.streams()) |stream| {
            if (!containsPath(paths.items, stream.path)) paths.append(gpa, stream.path) catch break;
        }
        for (a.audio.streams()) |stream| {
            if (!containsPath(paths.items, stream.path)) paths.append(gpa, stream.path) catch break;
        }
        return paths.toOwnedSlice(gpa) catch &[_][]const u8{};
    }

    fn externalFileCount(self: *Self) usize {
        const a = self.app.api;
        return a.video.streams().len + a.audio.streams().len;
    }

    /// `self.mpv.external_files = [...]`: a list-typed option, set as a node
    /// array.
    fn setExternalFiles(self: *Self) void {
        const gpa = self.app.gpa;
        const paths = self.externalFilePaths();
        defer gpa.free(paths);

        const name = gtk.dupeZ(gpa, "external-files") catch return;
        defer gpa.free(name);

        if (paths.len == 0) {
            // mpv dereferences the list even when it is empty: a null
            // `u.list` crashes inside `mpv_set_property`.
            var empty_list = mpv.mpv_node_list{ .num = 0, .values = null, .keys = null };
            var empty_node = mpv.mpv_node{ .format = mpv.MPV_FORMAT_NODE_ARRAY, .u = .{ .list = &empty_list } };
            _ = mpv.mpv_set_property(self.handle, name.ptr, mpv.MPV_FORMAT_NODE, &empty_node);
            return;
        }

        const values = gpa.alloc(mpv.mpv_node, paths.len) catch return;
        defer gpa.free(values);
        const storage = gpa.alloc([:0]u8, paths.len) catch return;
        defer {
            for (storage) |item| gpa.free(item);
            gpa.free(storage);
        }
        defer {
            var list = mpv.mpv_node_list{ .num = @intCast(paths.len), .values = values.ptr, .keys = null };
            var node = mpv.mpv_node{ .format = mpv.MPV_FORMAT_NODE_ARRAY, .u = .{ .list = &list } };
            _ = mpv.mpv_set_property(self.handle, name.ptr, mpv.MPV_FORMAT_NODE, &node);
        }
        for (paths, 0..) |path, i| {
            storage[i] = gtk.dupeZ(gpa, path) catch return;
            values[i] = .{ .format = mpv.MPV_FORMAT_STRING, .u = .{ .string = storage[i].ptr } };
        }
    }

    fn onFileLoaded(self: *Self) void {
        self.app.api.playback.setState(.ready);
        self.need_subs_refresh = true;
    }

    fn onFileUnloaded(self: *Self) void {
        self.app.api.playback.setState(.not_ready);
    }

    fn onTimePos(self: *Self, value: f64) void {
        const pts: i64 = @intFromFloat(@round(value * 1000.0));
        self.app.api.playback.receiveCurrentPtsChange(pts);
        if (self.end_pts) |end| {
            if (pts >= end) self.setPauseProperty(true);
        }
    }

    fn onMpvPause(self: *Self, is_paused: bool) void {
        if (self.syncing_pause) return;
        self.app.api.playback.setPaused(is_paused);
    }

    /// `_on_track_list_ready`: picks the mpv tracks matching the current
    /// streams, keeps `vid`/`aid`/`audio-delay` in sync and decides whether
    /// the frontend is ready.
    fn applyTrackList(self: *Self) void {
        const gpa = self.app.gpa;
        const handle = self.handle orelse return;

        const json_ptr = mpv.mpv_get_property_string(handle, "track-list");
        if (json_ptr == null) return;
        defer mpv.mpv_free(json_ptr);
        const json = std.mem.span(json_ptr);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const tracks = parseTrackList(arena.allocator(), json) catch return;

        const a = self.app.api;
        const current_video = a.video.currentStream() catch null;
        const current_audio = a.audio.currentStream() catch null;
        const match = matchTracks(
            tracks,
            if (current_video) |stream| stream.path else null,
            if (current_audio) |stream| stream.path else null,
            self,
            sameFileThunk,
        );

        if (match.vid != self.current_vid) {
            self.current_vid = match.vid;
            if (match.vid) |vid| {
                self.setPropInt("vid", vid);
            } else {
                self.setPropStr("vid", "no");
            }
            if (match.vid) |vid| {
                a.log.debug("playback: changing vid to {d}", .{vid});
            } else {
                a.log.debug("playback: changing vid to none", .{});
            }
        }

        if (match.aid != self.current_aid) {
            self.current_aid = match.aid;
            if (match.aid) |aid| {
                self.setPropInt("aid", aid);
            } else {
                self.setPropStr("aid", "no");
            }
            if (match.aid) |aid| {
                a.log.debug("playback: changing aid to {d}", .{aid});
            } else {
                a.log.debug("playback: changing aid to none", .{});
            }
        }

        const delay: f64 = if (current_audio) |stream|
            @as(f64, @floatFromInt(stream.delay())) / 1000.0
        else
            0;
        if (delay != self.current_delay) {
            self.current_delay = delay;
            self.setPropF64("audio-delay", delay);
        }

        if (match.vid != null or match.aid != null) {
            a.playback.setState(.ready);
        } else {
            a.playback.setState(.not_ready);
        }
    }

    fn sameFileThunk(ctx: *anyopaque, a: []const u8, b: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return api.base_streams.sameFile(self.app.io, self.app.gpa, a, b);
    }

    // -- subtitle refresh --------------------------------------------------

    fn onSyncTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.destroyed) return gtk.SOURCE_REMOVE;
        if (self.need_subs_refresh) self.refreshSubs();
        return gtk.SOURCE_CONTINUE;
    }

    /// `_refresh_subs`: replaces the burnt-in subtitles with the current ASS
    /// data.
    fn refreshSubs(self: *Self) void {
        const a = self.app.api;
        if (!a.playback.isReady()) return;
        const handle = self.handle orelse return;

        if (self.hasSubtitleTrack()) {
            var remove = [_:null]?[*:0]const u8{ "sub-remove", null };
            _ = mpv.mpv_command(handle, @ptrCast(&remove));
        }

        const text = a.subs.assToOwnedString(self.app.gpa) catch return;
        defer self.app.gpa.free(text);
        const url = self.app.gpa.allocSentinel(u8, "memory://".len + text.len, 0) catch return;
        defer self.app.gpa.free(url);
        @memcpy(url[0.."memory://".len], "memory://");
        @memcpy(url["memory://".len..], text);

        var add = [_:null]?[*:0]const u8{ "sub-add", url.ptr, "select", null };
        _ = mpv.mpv_command(handle, @ptrCast(&add));
        self.need_subs_refresh = false;
    }

    fn hasSubtitleTrack(self: *Self) bool {
        const handle = self.handle orelse return false;
        const value = mpv.mpv_get_property_string(handle, "sid");
        if (value == null) return false;
        defer mpv.mpv_free(value);
        const text = std.mem.span(value);
        return text.len > 0 and !std.mem.eql(u8, text, "no") and !std.mem.eql(u8, text, "auto");
    }

    // -- playback requests -------------------------------------------------

    fn onRequestSeek(self: *Self, request: api.SeekRequest) void {
        self.setEnd(null); // mpv refuses to seek beyond --end
        const gpa = self.app.gpa;
        const time = util.msToStrAlloc(gpa, request.pts) catch return;
        defer gpa.free(time);
        const timez = gtk.dupeZ(gpa, time) catch return;
        defer gpa.free(timez);
        var cmd = [_:null]?[*:0]const u8{ "seek", timez.ptr, "absolute", "exact", null };
        _ = mpv.mpv_command(self.handle, @ptrCast(&cmd));
    }

    fn onRequestPlayback(self: *Self, request: api.PlayRequest) void {
        const gpa = self.app.gpa;
        const time = util.msToStrAlloc(gpa, request.start) catch return;
        defer gpa.free(time);
        const timez = gtk.dupeZ(gpa, time) catch return;
        defer gpa.free(timez);
        var seek = [_:null]?[*:0]const u8{ "seek", timez.ptr, "absolute", null };
        _ = mpv.mpv_command(self.handle, @ptrCast(&seek));
        // Unpause first: `setPauseProperty` also updates `api.playback`, whose
        // `pause_changed` handler clears the region end (`_on_pause_change` in
        // Python). The end must therefore be installed after the unpause, or
        // the region would play to the end of the file.
        self.setPauseProperty(false);
        self.setEnd(request.end);
    }

    fn setEnd(self: *Self, end: ?i64) void {
        if (!self.app.api.playback.isReady()) return;
        self.end_pts = end;
    }

    fn onPlaybackSpeedChange(self: *Self) void {
        self.setPropF64("speed", self.app.api.playback.playbackSpeed());
    }

    fn onVolumeChange(self: *Self) void {
        self.setPropF64("volume", self.app.api.playback.getVolume());
    }

    fn onMuteChange(self: *Self) void {
        self.setPropFlag("mute", self.app.api.playback.isMuted());
    }

    fn onPauseChange(self: *Self, is_paused: bool) void {
        self.setEnd(null);
        self.setPauseProperty(is_paused);
    }

    fn onZoomChange(self: *Self) void {
        // Ignore errors coming from extreme values.
        const zoom = self.app.api.video_view.zoom;
        if (zoom > 100 or zoom < -100) return;
        self.setPropF64("video-zoom", zoom);
    }

    fn onPanChange(self: *Self) void {
        const view = &self.app.api.video_view;
        if (!std.math.isFinite(view.panX()) or !std.math.isFinite(view.panY())) return;
        self.setPropF64("video-pan-x", view.panX());
        self.setPropF64("video-pan-y", view.panY());
    }

    fn onTerminated(self: *Self) void {
        self.shutdown();
    }

    // -- small wrappers over the mpv property API --------------------------

    fn setPauseProperty(self: *Self, is_paused: bool) void {
        self.syncing_pause = true;
        defer self.syncing_pause = false;
        self.setPropFlag("pause", is_paused);
        self.app.api.playback.setPaused(is_paused);
    }

    fn setPropStr(self: *Self, name: [*:0]const u8, value: []const u8) void {
        const handle = self.handle orelse return;
        const z = gtk.dupeZ(self.app.gpa, value) catch return;
        defer self.app.gpa.free(z);
        _ = mpv.mpv_set_property_string(handle, name, z.ptr);
    }

    fn setPropInt(self: *Self, name: [*:0]const u8, value: i64) void {
        const handle = self.handle orelse return;
        var buffer: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch return;
        const z = gtk.dupeZ(self.app.gpa, text) catch return;
        defer self.app.gpa.free(z);
        _ = mpv.mpv_set_property_string(handle, name, z.ptr);
    }

    fn setPropF64(self: *Self, name: [*:0]const u8, value: f64) void {
        const handle = self.handle orelse return;
        var buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch return;
        const z = gtk.dupeZ(self.app.gpa, text) catch return;
        defer self.app.gpa.free(z);
        _ = mpv.mpv_set_property_string(handle, name, z.ptr);
    }

    fn setPropFlag(self: *Self, name: [*:0]const u8, value: bool) void {
        const handle = self.handle orelse return;
        _ = mpv.mpv_set_property_string(handle, name, if (value) "yes" else "no");
    }
};

fn containsPath(items: []const []const u8, path: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, path)) return true;
    }
    return false;
}

/// Refcounted bridge between mpv's threads and the GLib main loop.
///
/// The wakeup and render-update callbacks run on arbitrary mpv threads; they
/// may only queue main-loop closures, never touch the widget. The relay
/// outlives the widget: closures that are still queued when the widget goes
/// away find `widget == null` and do nothing.
pub const Relay = struct {
    gpa: Allocator,
    /// Only read and written on the main thread.
    widget: ?*MpvWidget = null,
    refs: std.atomic.Value(u32) = .init(1),
    events_pending: std.atomic.Value(bool) = .init(false),
    render_pending: std.atomic.Value(bool) = .init(false),

    const Self = @This();

    pub const Action = enum { events, render };

    const Closure = struct {
        gpa: Allocator,
        relay: *Self,
        action: Action,
        ran: bool = false,
    };

    pub fn create(gpa: Allocator) Allocator.Error!*Self {
        const self = try gpa.create(Self);
        self.* = .{ .gpa = gpa };
        return self;
    }

    fn retain(self: *Self) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Self) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.gpa.destroy(self);
    }

    fn pendingFlag(self: *Self, action: Action) *std.atomic.Value(bool) {
        return if (action == .events) &self.events_pending else &self.render_pending;
    }

    /// Thread-safe; coalesces bursts of notifications into one closure.
    pub fn post(self: *Self, action: Action) void {
        const flag = self.pendingFlag(action);
        if (flag.swap(true, .acq_rel)) return;
        const closure = self.gpa.create(Closure) catch {
            flag.store(false, .release);
            return;
        };
        closure.* = .{ .gpa = self.gpa, .relay = self, .action = action };
        self.retain();
        _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT, run, closure, destroyNotify);
    }

    fn run(data: ?*anyopaque) callconv(.c) c.gboolean {
        const closure: *Closure = @ptrCast(@alignCast(data.?));
        closure.ran = true;
        const self = closure.relay;
        defer self.release();
        self.pendingFlag(closure.action).store(false, .release);
        if (self.widget) |widget| {
            switch (closure.action) {
                .events => widget.pump(),
                .render => widget.queueRender(),
            }
        }
        return gtk.SOURCE_REMOVE;
    }

    fn destroyNotify(data: ?*anyopaque) callconv(.c) void {
        const closure: *Closure = @ptrCast(@alignCast(data.?));
        // `run` has already released the relay reference it owned, so the
        // relay may be gone here; the allocator is captured in the closure.
        if (!closure.ran) {
            closure.relay.pendingFlag(closure.action).store(false, .release);
            closure.relay.release();
        }
        closure.gpa.destroy(closure);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The resource bookkeeping of `MpvWidget.destroy`/`shutdown`, without GTK or
/// libmpv: it mirrors the two functions' guards so the "release everything
/// exactly once" contract is testable headless.
const TeardownState = struct {
    timer_id: c.guint = 1,
    handle: bool = true,
    render_ctx: bool = true,
    relay: bool = true,
    destroyed: bool = false,
    finalized: bool = false,

    timers_stopped: usize = 0,
    players_terminated: usize = 0,
    render_contexts_freed: usize = 0,
    relays_released: usize = 0,

    fn shutdown(self: *TeardownState) void {
        self.destroyed = true;
        self.stopTimer();
        self.freeRenderContext();
    }

    fn destroy(self: *TeardownState) void {
        if (self.finalized) return;
        self.finalized = true;
        self.destroyed = true;
        self.stopTimer();
        self.freeRenderContext();
        if (self.handle) {
            self.handle = false;
            self.players_terminated += 1;
        }
        if (self.relay) {
            self.relay = false;
            self.relays_released += 1;
        }
    }

    fn stopTimer(self: *TeardownState) void {
        if (self.timer_id == 0) return;
        self.timer_id = 0;
        self.timers_stopped += 1;
    }

    fn freeRenderContext(self: *TeardownState) void {
        if (!self.render_ctx) return;
        self.render_ctx = false;
        self.render_contexts_freed += 1;
    }
};

fn equalPaths(_: *anyopaque, a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "track list parsing keeps the fields the player needs" {
    const json =
        \\[{"id":1,"type":"video","external":true,"selected":true,
        \\  "external-filename":"/media/a.mkv","codec":"h264","demux-w":640},
        \\ {"id":2,"type":"audio","external":true,"selected":false,
        \\  "external-filename":"/media/b.flac"},
        \\ {"id":3,"type":"sub","external":false}]
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tracks = try parseTrackList(arena.allocator(), json);
    try testing.expectEqual(@as(usize, 3), tracks.len);
    try testing.expectEqual(@as(i64, 1), tracks[0].id);
    try testing.expectEqualStrings("video", tracks[0].type);
    try testing.expectEqualStrings("/media/a.mkv", tracks[0].@"external-filename".?);
    try testing.expect(tracks[0].selected);
    try testing.expectEqual(@as(?[]const u8, null), tracks[2].@"external-filename");
}

test "software rasterizers are told apart from GPU renderers" {
    try testing.expect(isSoftwareRenderer("llvmpipe (LLVM 19.1.7, 256 bits)"));
    try testing.expect(isSoftwareRenderer("softpipe"));
    try testing.expect(isSoftwareRenderer("Apple Software Renderer"));
    try testing.expect(isSoftwareRenderer("Mesa X11"));
    try testing.expect(!isSoftwareRenderer("Apple M2"));
    try testing.expect(!isSoftwareRenderer("Mesa Intel(R) Graphics (LNL)"));
    try testing.expect(!isSoftwareRenderer("NVIDIA GeForce RTX 3060/PCIe/SSE2"));
    // A GPU whose name merely starts like a software one.
    try testing.expect(!isSoftwareRenderer("Mesa X11 accelerated"));
}

test "track matching follows Path.samefile" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tracks = try parseTrackList(arena.allocator(),
        \\[{"id":7,"type":"video","external-filename":"a.mkv"},
        \\ {"id":4,"type":"audio","external-filename":"b.wav"},
        \\ {"id":9,"type":"video","external-filename":"other.mkv"}]
    );
    var marker: u8 = 0;
    const exact = matchTracks(tracks, "a.mkv", "b.wav", &marker, equalPaths);
    try testing.expectEqual(@as(?i64, 7), exact.vid);
    try testing.expectEqual(@as(?i64, 4), exact.aid);

    const missing = matchTracks(tracks, "nope.mkv", null, &marker, equalPaths);
    try testing.expectEqual(@as(?i64, null), missing.vid);
    try testing.expectEqual(@as(?i64, null), missing.aid);

    // No current streams at all.
    const none = matchTracks(tracks, null, null, &marker, equalPaths);
    try testing.expectEqual(@as(?i64, null), none.vid);
    try testing.expectEqual(@as(?i64, null), none.aid);
}

test "shutdown and destroy release each mpv resource exactly once" {
    // W4: `onTerminated` used to set `destroyed`, which made `destroy` return
    // early — on the normal quit path the render context and the mpv handle
    // were never freed (10 leak reports per run, plus a leaked relay). The
    // teardown is covered without a display by counting the steps.
    var state: TeardownState = .{};
    // `shutdown` runs twice (the widget reacts to `gui.terminated` and the
    // widget teardown calls it again): the timer and the render context are
    // released once.
    state.shutdown();
    state.shutdown();
    try testing.expectEqual(@as(usize, 1), state.timers_stopped);
    try testing.expectEqual(@as(usize, 1), state.render_contexts_freed);
    try testing.expectEqual(@as(usize, 0), state.players_terminated);

    // `destroy` still terminates the player and frees the relay exactly once,
    // even after the shutdown, and a second call is a no-op.
    state.destroy();
    try testing.expectEqual(@as(usize, 1), state.timers_stopped);
    try testing.expectEqual(@as(usize, 1), state.render_contexts_freed);
    try testing.expectEqual(@as(usize, 1), state.players_terminated);
    try testing.expectEqual(@as(usize, 1), state.relays_released);
    state.destroy();
    try testing.expectEqual(@as(usize, 1), state.players_terminated);
    try testing.expectEqual(@as(usize, 1), state.relays_released);
}

test "destroy without a shutdown still terminates the player" {
    // The error paths (`Video.create` fails after the widget exists) never saw
    // `gui.terminated`.
    var state: TeardownState = .{};
    state.destroy();
    try testing.expectEqual(@as(usize, 1), state.timers_stopped);
    try testing.expectEqual(@as(usize, 1), state.render_contexts_freed);
    try testing.expectEqual(@as(usize, 1), state.players_terminated);
    try testing.expectEqual(@as(usize, 1), state.relays_released);
}

test "the relay coalesces posts and survives its widget" {
    const gpa = testing.allocator;
    const relay = try Relay.create(gpa);
    defer relay.release();

    try testing.expect(relay.widget == null);
    relay.post(.events);
    relay.post(.events);
    relay.post(.render);
    try testing.expect(relay.events_pending.load(.acquire));
    try testing.expect(relay.render_pending.load(.acquire));

    // No widget: the queued closures run, find nothing to do and release
    // their references (the relay survives with only the caller's reference).
    while (c.g_main_context_iteration(null, 0) != 0) {}
    try testing.expect(!relay.events_pending.load(.acquire));
    try testing.expect(!relay.render_pending.load(.acquire));
    try testing.expectEqual(@as(u32, 1), relay.refs.load(.acquire));
}
