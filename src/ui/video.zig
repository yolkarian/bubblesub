//! The video panel (port of `bubblesub/ui/video.py`).
//!
//! Left column: the view-mode buttons (reset, zoom, pan and the five subtitle
//! transform modes) above a vertical volume slider with a mute button. Right
//! column: the mpv preview ([`mpv.MpvWidget`]) above the playback strip (Play
//! and Pause buttons, the "Seek to selected subtitles" checkbox and the
//! playback speed spin).
//!
//! Mouse interaction on the preview follows `VideoMouseModeController`: the
//! active mode is one of the buttons, left-drag applies it, right-drag pans and
//! the wheel zooms (Ctrl/Shift pan along one axis). Subtitle modes rewrite
//! `\pos`, `\org`, `\fr`, `\fa` and `\fsc` tags of the selected events, with
//! undo captures on drag release and middle click.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");
const ass = fmt.ass;

const gtk = @import("gtk.zig");
const c = gtk.c;
const App = @import("app.zig").App;
const mpv_mod = @import("mpv.zig");

const EPSILON: f64 = 1e-7;

/// `VideoInteractionMode`.
pub const Mode = enum {
    zoom,
    pan,
    sub_position,
    sub_rotation,
    sub_rotation_origin,
    sub_shear,
    sub_scale,
};

/// `LOCK_X_AXIS_MODIFIER` (Shift) and `LOCK_Y_AXIS_MODIFIER` (Ctrl).
pub const LOCK_X_AXIS: c.GdkModifierType = c.GDK_SHIFT_MASK;
pub const LOCK_Y_AXIS: c.GdkModifierType = c.GDK_CONTROL_MASK;

// ---------------------------------------------------------------------------
// Pure helpers (unit tested without a display)
// ---------------------------------------------------------------------------

/// `clean_ass_tags`: joins `{a}{b}` tag groups into `{ab}` and drops empty
/// `{}` groups.
pub fn cleanAssTags(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '}' and i + 1 < text.len and text[i + 1] == '{') {
            i += 2;
            continue;
        }
        if (text[i] == '{' and i + 1 < text.len and text[i + 1] == '}') {
            i += 2;
            continue;
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Half of the ASS tags a subtitle transform mode maintains.
pub const PairKind = enum { position, origin };

/// The single-number tags (`\frX`, `\faX`, `\fscX`).
pub const ValueKind = enum { rotation, shear, scale };

/// The ASS axis of a value tag.
pub const Axis = enum { x, y, z };

fn axisName(axis: Axis) []const u8 {
    return switch (axis) {
        .x => "x",
        .y => "y",
        .z => "z",
    };
}

/// `\pos(` / `\org(`.
pub fn pairPrefix(kind: PairKind) []const u8 {
    return switch (kind) {
        .position => "\\pos(",
        .origin => "\\org(",
    };
}

/// The tag name used when writing a pair tag (`{\pos(…)}}`).
pub fn pairTagName(kind: PairKind) []const u8 {
    return switch (kind) {
        .position => "pos",
        .origin => "org",
    };
}

/// `_get_regex` of the value handlers.
pub fn valuePrefix(kind: ValueKind, axis: Axis) []const u8 {
    return switch (kind) {
        .rotation => switch (axis) {
            .x => "\\frx",
            .y => "\\fry",
            .z => "\\frz",
        },
        .shear => switch (axis) {
            .x => "\\fax",
            .y => "\\fay",
            .z => "\\faz",
        },
        .scale => switch (axis) {
            .x => "\\fscx",
            .y => "\\fscy",
            .z => "\\fscz",
        },
    };
}

/// Where one tag occurrence sits in the text.
pub const TagSpan = struct {
    start: usize,
    end: usize,
    x: ?f64 = null,
    y: ?f64 = null,
    value: ?f64 = null,
};

/// Finds the first `\pos(`/`\org(` tag and its coordinates.
pub fn findPairTag(text: []const u8, prefix: []const u8) ?TagSpan {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    var index = start + prefix.len;
    const x_value = parseNumber(text, &index) orelse return null;
    if (index >= text.len or text[index] != ',') return null;
    index += 1;
    const y_value = parseNumber(text, &index) orelse return null;
    if (index >= text.len or text[index] != ')') return null;
    return .{ .start = start, .end = index + 1, .x = x_value, .y = y_value };
}

/// Finds the first single-number tag (`\frx`, `\fax`, `\fscx`, …).
pub fn findValueTag(text: []const u8, prefix: []const u8) ?TagSpan {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    var index = start + prefix.len;
    const value = parseNumber(text, &index) orelse return null;
    return .{ .start = start, .end = index, .value = value };
}

/// Python's `float()` for the shapes the tag regexes accept: optional sign,
/// digits and dots. Advances `index` past the number.
fn parseNumber(text: []const u8, index: *usize) ?f64 {
    const start = index.*;
    var end = start;
    if (end < text.len and (text[end] == '-' or text[end] == '+')) end += 1;
    const digits_start = end;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) end += 1;
    if (end == digits_start) return null;
    const value = std.fmt.parseFloat(f64, text[start..end]) catch return null;
    index.* = end;
    return value;
}

/// Removes the tag span from `text` (Python's `regex.sub("", text)`).
fn cutSpan(gpa: Allocator, text: []const u8, span: TagSpan) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, text.len - (span.end - span.start));
    @memcpy(out[0..span.start], text[0..span.start]);
    @memcpy(out[span.start..], text[span.end..]);
    return out;
}

/// `regex.sub("", text)` for a pair tag.
fn removePairTag(gpa: Allocator, text: []const u8, kind: PairKind) Allocator.Error![]u8 {
    const span = findPairTag(text, pairPrefix(kind)) orelse return gpa.dupe(u8, text);
    return cutSpan(gpa, text, span);
}

/// `regex.sub("", text)` for a value tag.
fn removeValueTag(gpa: Allocator, text: []const u8, kind: ValueKind, axis: Axis) Allocator.Error![]u8 {
    const span = findValueTag(text, valuePrefix(kind, axis)) orelse return gpa.dupe(u8, text);
    return cutSpan(gpa, text, span);
}

/// `{{\pos(x,y)}}` / `{{\org(x,y)}}`.
fn pairTag(gpa: Allocator, kind: PairKind, x: f64, y: f64) Allocator.Error![]u8 {
    return gpa.print("{{\\{s}({d:.2},{d:.2})}}", .{ pairTagName(kind), x, y });
}

/// `{{\frx45.0}}` / `{{\fax1.00}}` / `{{\fscx100.00}}`.
fn valueTag(gpa: Allocator, kind: ValueKind, axis: Axis, value: f64) Allocator.Error![]u8 {
    const name = switch (kind) {
        .rotation => "fr",
        .shear => "fa",
        .scale => "fsc",
    };
    return switch (kind) {
        .rotation => gpa.print("{{\\{s}{s}{d:.1}}}", .{ name, axisName(axis), value }),
        .shear, .scale => gpa.print("{{\\{s}{s}{d:.2}}}", .{ name, axisName(axis), value }),
    };
}

/// Prepends `tag` to `text` and joins adjacent tag groups (`_get_ass_tag` +
/// `clean_ass_tags`).
fn prependTag(gpa: Allocator, text: []const u8, tag: []const u8) Allocator.Error![]u8 {
    const combined = try std.mem.concat(gpa, u8, &.{ tag, text });
    defer gpa.free(combined);
    return cleanAssTags(gpa, combined);
}

/// Mouse→video coordinate mapper (`MousePosCalculator`).
pub const MousePosCalculator = struct {
    display_width: f64 = 1,
    display_height: f64 = 1,

    pub const Point = struct { x: f64, y: f64 };

    pub fn displayPos(self: MousePosCalculator, x: f64, y: f64) Point {
        return .{ .x = x / self.display_width, .y = y / self.display_height };
    }

    /// `get_video_pos`: the video frame coordinates under the cursor, or null
    /// when there is no video or the frame has degenerated.
    pub fn videoPos(
        self: MousePosCalculator,
        a: *api.Api,
        x: f64,
        y: f64,
    ) ?Point {
        const stream = a.video.currentStream() catch return null;
        const video_w: f64 = @floatFromInt(stream.width() catch return null);
        const video_h: f64 = @floatFromInt(stream.height() catch return null);
        if (video_w <= 0 or video_h <= 0) return null;

        const view = &a.video_view;
        const display_w = self.display_width;
        const display_h = self.display_height;
        if (display_w <= 0 or display_h <= 0) return null;

        const display_ar = display_w / display_h;
        const video_ar = video_w / video_h;
        const scale = if (display_ar > video_ar)
            display_h / video_h
        else
            display_w / video_w;

        var scaled_video_w = video_w * scale;
        var scaled_video_h = video_h * scale;
        scaled_video_w *= std.math.pow(f64, 2, view.zoom);
        scaled_video_h *= std.math.pow(f64, 2, view.zoom);
        var scaled_video_x = (display_w - scaled_video_w) / 2;
        var scaled_video_y = (display_h - scaled_video_h) / 2;
        scaled_video_x += view.panX() * scaled_video_w;
        scaled_video_y += view.panY() * scaled_video_h;

        if (scaled_video_w < EPSILON or scaled_video_h < EPSILON) return null;

        return .{
            .x = (x - scaled_video_x) * video_w / scaled_video_w,
            .y = (y - scaled_video_y) * video_h / scaled_video_h,
        };
    }
};

/// `_get_axis` of `SubRotationHandler`: Shift selects y, Ctrl x, else z.
pub fn rotationAxis(modifiers: c.GdkModifierType) Axis {
    if (modifiers & c.GDK_SHIFT_MASK != 0) return .y;
    if (modifiers & c.GDK_CONTROL_MASK != 0) return .x;
    return .z;
}

/// The mode a mode-button index toggles (`VideoModeButtons` order).
pub fn modeAt(index: usize) ?Mode {
    return switch (index) {
        0 => .zoom,
        1 => .pan,
        2 => .sub_position,
        3 => .sub_rotation,
        4 => .sub_rotation_origin,
        5 => .sub_shear,
        6 => .sub_scale,
        else => null,
    };
}

pub fn modeIndex(mode: Mode) usize {
    return switch (mode) {
        .zoom => 0,
        .pan => 1,
        .sub_position => 2,
        .sub_rotation => 3,
        .sub_rotation_origin => 4,
        .sub_shear => 5,
        .sub_scale => 6,
    };
}

/// One drag mode's persistent state (`*VideoMouseHandler` fields).
pub const Handler = struct {
    mode: Mode = .zoom,
    initial_value_x: f64 = 0,
    initial_value_y: f64 = 0,
    initial_angle: f64 = 0,
    initial_display_x: f64 = 0,
    initial_display_y: f64 = 0,
    initial_zoom: f64 = 0,
    initial_pan_x: f64 = 0,
    initial_pan_y: f64 = 0,

    /// `default_scale`.
    pub fn defaultScale(self: Handler) f64 {
        return switch (self.mode) {
            .sub_shear => 2.0,
            .sub_scale => 100.0,
            else => 1.0,
        };
    }

    /// `default_initial_value_x`/`_y`.
    pub fn defaultInitialValue(self: Handler) f64 {
        return if (self.mode == .sub_scale) 100.0 else 0.0;
    }

    /// The pair tag an absolute-position mode maintains.
    pub fn pairKind(self: Handler) ?PairKind {
        return switch (self.mode) {
            .sub_position => .position,
            .sub_rotation_origin => .origin,
            else => null,
        };
    }

    /// The value tag a relative mode maintains.
    pub fn valueKind(self: Handler) ?ValueKind {
        return switch (self.mode) {
            .sub_rotation => .rotation,
            .sub_shear => .shear,
            .sub_scale => .scale,
            else => null,
        };
    }

    /// Initializes the fields a drag starts from (`on_drag_start`).
    pub fn beginDrag(self: *Handler, video: *Video, x: f64, y: f64, modifiers: c.GdkModifierType) void {
        const a = video.app.api;
        self.initial_value_x = self.defaultInitialValue();
        self.initial_value_y = self.defaultInitialValue();
        self.initial_angle = 0;

        switch (self.mode) {
            .zoom => self.initial_zoom = a.video_view.zoom,
            .pan => {
                self.initial_pan_x = a.video_view.panX();
                self.initial_pan_y = a.video_view.panY();
            },
            .sub_position, .sub_rotation_origin => {},
            .sub_rotation => {
                const selection = a.subs.selectedIndexes();
                if (selection.len > 0) {
                    const text = a.subs.events().get(selection[0]).text;
                    const axis = rotationAxis(modifiers);
                    if (findValueTag(text, valuePrefix(.rotation, axis))) |span| {
                        self.initial_angle = span.value orelse 0;
                    }
                }
            },
            .sub_shear, .sub_scale => {
                const selection = a.subs.selectedIndexes();
                if (selection.len > 0) {
                    const text = a.subs.events().get(selection[0]).text;
                    const kind = self.valueKind().?;
                    if (findValueTag(text, valuePrefix(kind, .x))) |span| {
                        self.initial_value_x = span.value orelse self.initial_value_x;
                    }
                    if (findValueTag(text, valuePrefix(kind, .y))) |span| {
                        self.initial_value_y = span.value orelse self.initial_value_y;
                    }
                }
            },
        }

        const pos = video.calc.displayPos(x, y);
        self.initial_display_x = pos.x;
        self.initial_display_y = pos.y;
    }
};

// ---------------------------------------------------------------------------
// The panel
// ---------------------------------------------------------------------------

/// `VideoPlaybackButtons`.
const PlaybackButtons = struct {
    widget: gtk.Widget,
    play_btn: gtk.Widget,
    pause_btn: gtk.Widget,
    sync_checkbox: gtk.Widget,
    speed_spin: gtk.Widget,
    /// Guards the widget↔api echo loops.
    updating: bool = false,
};

/// `VideoVolumeControl`.
const VolumeControl = struct {
    widget: gtk.Widget,
    slider: gtk.Widget,
    mute_btn: gtk.Widget,
    updating: bool = false,
};

/// `VideoModeButtons`: one action button plus seven exclusive mode toggles.
const ModeButtons = struct {
    widget: gtk.Widget,
    reset_btn: gtk.Widget,
    buttons: [7]?gtk.Widget = @splat(null),
    updating: bool = false,
};

pub const Video = struct {
    app: *App,
    /// The `video-container` target: everything the panel draws.
    widget: gtk.Widget,
    /// The `video-controller` target (the mode button bar).
    controller: gtk.Widget,
    /// The `video-volume` target.
    volume_widget: gtk.Widget,
    preview: *mpv_mod.MpvWidget,
    playback: PlaybackButtons,
    volume: VolumeControl,
    modes: ModeButtons,

    mode: ?Mode = null,
    dragging: DragButton = .none,
    calc: MousePosCalculator = .{},
    handler: Handler = .{},

    const Self = @This();

    pub const DragButton = enum { none, left, right };

    /// `Video(api, theme_mgr, parent)`.
    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const preview = try mpv_mod.MpvWidget.create(app);
        errdefer preview.destroy();

        const controller = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2);
        gtk.setName(controller, "video-controller");
        c.gtk_widget_set_valign(controller, c.GTK_ALIGN_START);

        const volume = buildVolumeControl(app);
        errdefer if (c.gtk_widget_get_parent(volume.widget) != null) c.gtk_widget_unparent(volume.widget);

        const playback = buildPlaybackButtons(app);
        errdefer if (c.gtk_widget_get_parent(playback.widget) != null) c.gtk_widget_unparent(playback.widget);

        const container = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        gtk.setName(container, "video-container");
        c.gtk_widget_set_hexpand(container, gtk.TRUE);
        c.gtk_widget_set_vexpand(container, gtk.TRUE);

        self.* = .{
            .app = app,
            .widget = container,
            .controller = controller,
            .volume_widget = volume.widget,
            .preview = preview,
            .playback = playback,
            .volume = volume,
            .modes = .{ .widget = controller, .reset_btn = controller },
        };
        self.modes = buildModeButtons(app, self, controller);

        const left = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
        const right = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
        c.gtk_widget_set_hexpand(right, gtk.TRUE);
        c.gtk_widget_set_vexpand(right, gtk.TRUE);

        gtk.boxAppend(left, self.modes.widget);
        gtk.boxAppend(left, self.volume.widget);
        gtk.boxAppend(right, preview.widget());
        gtk.boxAppend(right, self.playback.widget);
        gtk.boxAppend(container, left);
        gtk.boxAppend(container, right);

        installPreviewInput(self);
        try connectSignals(self);

        // Initial state, like the `_on_*_change` calls at the end of the
        // Python constructors.
        self.refreshPause();
        self.refreshPlaybackSpeed();
        self.refreshVolume();
        self.refreshMute();
        return self;
    }

    pub fn destroy(self: *Self) void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        a.playback.pause_changed.disconnectAll(self);
        a.playback.playback_speed_changed.disconnectAll(self);
        a.playback.volume_changed.disconnectAll(self);
        a.playback.mute_changed.disconnectAll(self);

        // The preview is a child of the container: detach it first so its
        // widget does not die with the root box.
        self.preview.destroy();
        if (c.gtk_widget_get_parent(self.widget) != null) c.gtk_widget_unparent(self.widget);
        gpa.destroy(self);
    }

    pub fn root(self: *Self) gtk.Widget {
        return self.widget;
    }

    pub fn targetWidget(self: *Self, target: api.TargetWidget) ?gtk.Widget {
        return switch (target) {
            .video_container => self.widget,
            .video_controller => self.controller,
            .video_volume => self.volume_widget,
            else => null,
        };
    }

    // -- playback strip ----------------------------------------------------

    fn onPauseChanged(self: *Self, _: bool) void {
        self.refreshPause();
    }

    fn onPlaybackSpeedChanged(self: *Self) void {
        self.refreshPlaybackSpeed();
    }

    fn onVolumeChanged(self: *Self) void {
        self.refreshVolume();
    }

    fn onMuteChanged(self: *Self) void {
        self.refreshMute();
    }

    /// `_on_video_pause_change`.
    fn refreshPause(self: *Self) void {
        const paused = self.app.api.playback.isPaused();
        self.playback.updating = true;
        defer self.playback.updating = false;
        c.gtk_toggle_button_set_active(@ptrCast(@alignCast(self.playback.play_btn)), if (paused) gtk.FALSE else gtk.TRUE);
        c.gtk_toggle_button_set_active(@ptrCast(@alignCast(self.playback.pause_btn)), if (paused) gtk.TRUE else gtk.FALSE);
    }

    /// `_on_video_playback_speed_change`.
    fn refreshPlaybackSpeed(self: *Self) void {
        self.playback.updating = true;
        defer self.playback.updating = false;
        c.gtk_spin_button_set_value(
            @ptrCast(@alignCast(self.playback.speed_spin)),
            self.app.api.playback.playbackSpeed(),
        );
    }

    /// `_on_video_volume_change`: `floor(float(volume))`.
    fn refreshVolume(self: *Self) void {
        self.volume.updating = true;
        defer self.volume.updating = false;
        c.gtk_range_set_value(
            @ptrCast(@alignCast(self.volume.slider)),
            @floor(self.app.api.playback.getVolume()),
        );
    }

    /// `_on_video_mute_change`.
    fn refreshMute(self: *Self) void {
        const muted = self.app.api.playback.isMuted();
        self.volume.updating = true;
        defer self.volume.updating = false;
        c.gtk_toggle_button_set_active(@ptrCast(@alignCast(self.volume.mute_btn)), if (muted) gtk.TRUE else gtk.FALSE);
        setImageIcon(
            self.app.gpa,
            c.gtk_button_get_child(@ptrCast(@alignCast(self.volume.mute_btn))),
            if (muted) "audio-volume-muted-symbolic" else "audio-volume-high-symbolic",
        );
    }

    // -- modes -------------------------------------------------------------

    /// The `mode` setter of `VideoMouseModeController`.
    fn setMode(self: *Self, mode: ?Mode) void {
        if (mode == self.mode) return;
        self.mode = mode;
        if (mode) |value| {
            self.handler = .{ .mode = value };
        }
        self.syncModeButtons();
        setCursor(self.preview.widget(), if (mode == null) "default" else "crosshair");
    }

    fn syncModeButtons(self: *Self) void {
        self.modes.updating = true;
        defer self.modes.updating = false;
        for (self.modes.buttons, 0..) |maybe_button, i| {
            const button = maybe_button orelse continue;
            const button_mode = modeAt(i) orelse continue;
            c.gtk_toggle_button_set_active(
                @ptrCast(@alignCast(button)),
                if (self.mode != null and self.mode.? == button_mode) gtk.TRUE else gtk.FALSE,
            );
        }
    }

    /// `_on_reset_btn_click`.
    fn resetView(self: *Self) void {
        self.app.api.video_view.resetView();
    }

    // -- mouse -------------------------------------------------------------

    fn onWheel(self: *Self, dy: f64, modifiers: c.GdkModifierType) void {
        const view = &self.app.api.video_view;
        if (modifiers & LOCK_Y_AXIS != 0) {
            view.setPanX(view.panX() + dy / 15.0 / 100.0);
        } else if (modifiers & LOCK_X_AXIS != 0) {
            view.setPanY(view.panY() + dy / 15.0 / 100.0);
        } else {
            view.setZoom(view.zoom + dy / 15.0 / 100.0);
        }
    }

    fn onMousePress(self: *Self, button: c.guint, x: f64, y: f64, modifiers: c.GdkModifierType) void {
        if (button == 2) {
            if (self.mode) |mode| self.middleClick(mode, modifiers);
            return;
        }
        self.dragging = if (button == 1) .left else if (button == 3) .right else .none;
        if (button == 1) {
            if (self.mode != null) {
                self.handler.beginDrag(self, x, y, modifiers);
                self.dragMove(x, y, modifiers);
            }
        }
        if (button == 3) {
            self.handler.initial_pan_x = self.app.api.video_view.panX();
            self.handler.initial_pan_y = self.app.api.video_view.panY();
            const pos = self.calc.displayPos(x, y);
            self.handler.initial_display_x = pos.x;
            self.handler.initial_display_y = pos.y;
            self.dragMovePan(x, y);
        }
    }

    fn onMouseMove(self: *Self, x: f64, y: f64, modifiers: c.GdkModifierType) void {
        switch (self.dragging) {
            .none => {},
            .left => {
                if (self.mode != null) self.dragMove(x, y, modifiers);
            },
            .right => self.dragMovePan(x, y),
        }
    }

    fn onMouseRelease(self: *Self, x: f64, y: f64, modifiers: c.GdkModifierType) void {
        switch (self.dragging) {
            .none => {},
            .left => {
                if (self.mode) |mode| {
                    // Absolute position and relative axis handlers push undo.
                    switch (mode) {
                        .zoom, .pan => {},
                        else => _ = self.app.api.undo.push(),
                    }
                }
            },
            .right => _ = self.app.api.undo.push(),
        }
        self.dragging = .none;
        _ = x;
        _ = y;
        _ = modifiers;
    }

    fn dragMovePan(self: *Self, x: f64, y: f64) void {
        const view = &self.app.api.video_view;
        const pos = self.calc.displayPos(x, y);
        const factor = std.math.pow(f64, 2, view.zoom);
        view.setPanX(self.handler.initial_pan_x + (pos.x - self.handler.initial_display_x) / factor);
        view.setPanY(self.handler.initial_pan_y + (pos.y - self.handler.initial_display_y) / factor);
    }

    /// `on_drag_move` of the active handler.
    fn dragMove(self: *Self, x: f64, y: f64, modifiers: c.GdkModifierType) void {
        const gpa = self.app.gpa;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const a = self.app.api;

        switch (self.mode orelse return) {
            .zoom => {
                const pos = self.calc.displayPos(x, y);
                a.video_view.setZoom(self.handler.initial_zoom + pos.x - self.handler.initial_display_x);
            },
            .pan => self.dragMovePan(x, y),
            .sub_position, .sub_rotation_origin => {
                const kind = self.handler.pairKind().?;
                const video_pos = self.calc.videoPos(a, x, y) orelse return;
                const events = selectedEvents(self, alloc) orelse return;
                for (events) |event| {
                    var new_x = video_pos.x;
                    var new_y = video_pos.y;
                    if (findPairTag(event.text, pairPrefix(kind))) |span| {
                        if (modifiers & LOCK_X_AXIS != 0) {
                            new_x = span.x orelse 0;
                        } else if (modifiers & LOCK_Y_AXIS != 0) {
                            new_y = span.y orelse 0;
                        }
                    }
                    const tag = pairTag(alloc, kind, new_x, new_y) catch continue;
                    const text = prependTag(alloc, event.text, tag) catch continue;
                    event.setText(text) catch {};
                }
            },
            .sub_rotation => {
                const events = selectedEvents(self, alloc) orelse return;
                const axis = rotationAxis(modifiers);
                const pos = self.calc.displayPos(x, y);
                const factor = std.math.pow(f64, 2, a.video_view.zoom);
                const angle = self.handler.initial_angle + (pos.x - self.handler.initial_display_x) * 360.0 / factor;
                for (events) |event| {
                    const cut = removeValueTag(alloc, event.text, .rotation, axis) catch continue;
                    const tag = valueTag(alloc, .rotation, axis, angle) catch continue;
                    const text = prependTag(alloc, cut, tag) catch continue;
                    event.setText(text) catch {};
                }
            },
            .sub_shear, .sub_scale => {
                const events = selectedEvents(self, alloc) orelse return;
                const kind = self.handler.valueKind().?;
                const default_scale = self.handler.defaultScale();
                const pos = self.calc.displayPos(x, y);
                const factor = std.math.pow(f64, default_scale, a.video_view.zoom);
                const value_x = self.handler.initial_value_x +
                    (pos.x - self.handler.initial_display_x) * 2 * default_scale / factor;
                const value_y = self.handler.initial_value_y +
                    (pos.y - self.handler.initial_display_y) * 2 * default_scale / factor;

                for (events) |event| {
                    var text: []const u8 = event.text;
                    if (modifiers & LOCK_X_AXIS == 0) {
                        const cut = removeValueTag(alloc, text, kind, .x) catch continue;
                        const tag = valueTag(alloc, kind, .x, value_x) catch continue;
                        text = prependTag(alloc, cut, tag) catch continue;
                    }
                    if (modifiers & LOCK_Y_AXIS == 0) {
                        const cut = removeValueTag(alloc, text, kind, .y) catch continue;
                        const tag = valueTag(alloc, kind, .y, value_y) catch continue;
                        text = prependTag(alloc, cut, tag) catch continue;
                    }
                    const cleaned = cleanAssTags(alloc, text) catch continue;
                    event.setText(cleaned) catch {};
                }
            },
        }
    }

    /// `on_middle_click`: applies the mode's "reset" action.
    fn middleClick(self: *Self, mode: Mode, modifiers: c.GdkModifierType) void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();

        switch (mode) {
            .zoom => a.video_view.setZoom(0),
            .pan => a.video_view.setPan(.{}),
            .sub_position, .sub_rotation_origin => {
                var capture = a.undo.capture();
                defer _ = capture.end();
                const events = selectedEvents(self, alloc) orelse return;
                const kind = self.handler.pairKind() orelse .position;
                for (events) |event| {
                    const cut = removePairTag(alloc, event.text, kind) catch continue;
                    const cleaned = cleanAssTags(alloc, cut) catch continue;
                    event.setText(cleaned) catch {};
                }
            },
            .sub_rotation => {
                var capture = a.undo.capture();
                defer _ = capture.end();
                const events = selectedEvents(self, alloc) orelse return;
                const axis = rotationAxis(modifiers);
                for (events) |event| {
                    const cut = removeValueTag(alloc, event.text, .rotation, axis) catch continue;
                    const cleaned = cleanAssTags(alloc, cut) catch continue;
                    event.setText(cleaned) catch {};
                }
            },
            .sub_shear, .sub_scale => {
                var capture = a.undo.capture();
                defer _ = capture.end();
                const events = selectedEvents(self, alloc) orelse return;
                const kind = self.handler.valueKind() orelse return;
                for (events) |event| {
                    const cut_x = removeValueTag(alloc, event.text, kind, .x) catch continue;
                    const cut_xy = removeValueTag(alloc, cut_x, kind, .y) catch continue;
                    const cleaned = cleanAssTags(alloc, cut_xy) catch continue;
                    event.setText(cleaned) catch {};
                }
            },
        }
    }
};

/// The selected events as an arena-allocated slice; `null` when nothing is
/// selected (`on_drag_move` returns early in that case).
fn selectedEvents(video: *Video, alloc: Allocator) ?[]*ass.Event {
    const a = video.app.api;
    const selection = a.subs.selectedIndexes();
    if (selection.len == 0) return null;
    const events = alloc.alloc(*ass.Event, selection.len) catch return null;
    for (selection, 0..) |index, i| {
        events[i] = a.subs.events().get(index);
    }
    return events;
}

// ---------------------------------------------------------------------------
// Widget construction
// ---------------------------------------------------------------------------

/// `gtk_button_set_child` + a themed icon, with the string freed right away.
fn setImageIcon(gpa: Allocator, image: ?*c.GtkWidget, name: []const u8) void {
    if (image == null) return;
    const z = gtk.dupeZ(gpa, name) catch return;
    defer gpa.free(z);
    c.gtk_image_set_from_icon_name(@ptrCast(image), z.ptr);
}

/// `gtk_image_new_from_icon_name` with a temporary string.
fn imageFromIcon(gpa: Allocator, name: []const u8) gtk.Widget {
    const z = gtk.dupeZ(gpa, name) catch return gtk.label("");
    defer gpa.free(z);
    return c.gtk_image_new_from_icon_name(z.ptr);
}

fn setTooltip(gpa: Allocator, widget: gtk.Widget, text: []const u8) void {
    const z = gtk.dupeZ(gpa, text) catch return;
    defer gpa.free(z);
    c.gtk_widget_set_tooltip_text(widget, z.ptr);
}

fn setCursor(widget: gtk.Widget, name: []const u8) void {
    const z = gtk.dupeZ(std.heap.c_allocator, name) catch return;
    defer std.heap.c_allocator.free(z);
    c.gtk_widget_set_cursor_from_name(widget, z.ptr);
}

fn buildPlaybackButtons(app: *App) PlaybackButtons {
    const gpa = app.gpa;
    const widget = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    gtk.setName(widget, "video-playback-buttons");

    const play_btn = c.gtk_toggle_button_new();
    {
        const content = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        gtk.boxAppend(content, imageFromIcon(gpa, "media-playback-start-symbolic"));
        gtk.boxAppend(content, gtk.label("Play"));
        c.gtk_button_set_child(@ptrCast(play_btn), content);
    }
    const pause_btn = c.gtk_toggle_button_new();
    {
        const content = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        gtk.boxAppend(content, imageFromIcon(gpa, "media-playback-pause-symbolic"));
        gtk.boxAppend(content, gtk.label("Pause"));
        c.gtk_button_set_child(@ptrCast(pause_btn), content);
    }

    const sync_checkbox = gtk.checkButton("Seek to selected subtitles");
    c.gtk_check_button_set_active(
        @ptrCast(@alignCast(sync_checkbox)),
        if (app.api.cfg.opt.getBool("video.sync_pos_to_selection")) gtk.TRUE else gtk.FALSE,
    );

    const label = gtk.label("Playback speed:");
    const speed_spin = c.gtk_spin_button_new_with_range(
        api.playback.MIN_PLAYBACK_SPEED,
        api.playback.MAX_PLAYBACK_SPEED,
        0.1,
    );
    c.gtk_spin_button_set_digits(@ptrCast(@alignCast(speed_spin)), 2);

    const spacer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_hexpand(spacer, gtk.TRUE);

    gtk.boxAppend(widget, play_btn);
    gtk.boxAppend(widget, pause_btn);
    gtk.boxAppend(widget, spacer);
    gtk.boxAppend(widget, sync_checkbox);
    gtk.boxAppend(widget, label);
    gtk.boxAppend(widget, speed_spin);

    return .{
        .widget = widget,
        .play_btn = play_btn,
        .pause_btn = pause_btn,
        .sync_checkbox = sync_checkbox,
        .speed_spin = speed_spin,
    };
}

fn buildVolumeControl(app: *App) VolumeControl {
    const gpa = app.gpa;
    const widget = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    gtk.setName(widget, "video-volume");
    c.gtk_widget_set_valign(widget, c.GTK_ALIGN_START);

    // `QSlider(Qt.Vertical)` with 0..200.
    const slider = c.gtk_scale_new_with_range(
        c.GTK_ORIENTATION_VERTICAL,
        api.playback.MIN_VOLUME,
        api.playback.MAX_VOLUME,
        1,
    );
    c.gtk_range_set_inverted(@ptrCast(@alignCast(slider)), gtk.TRUE);
    c.gtk_range_set_value(@ptrCast(@alignCast(slider)), app.api.playback.getVolume());
    c.gtk_scale_set_draw_value(@ptrCast(@alignCast(slider)), gtk.FALSE);
    setTooltip(gpa, slider, "Volume");
    c.gtk_widget_set_vexpand(slider, gtk.TRUE);
    c.gtk_widget_set_size_request(slider, 24, 120);

    const mute_btn = c.gtk_toggle_button_new();
    c.gtk_button_set_child(@ptrCast(@alignCast(mute_btn)), imageFromIcon(gpa, "audio-volume-high-symbolic"));
    setTooltip(gpa, mute_btn, "Mute");
    c.gtk_widget_set_halign(mute_btn, c.GTK_ALIGN_CENTER);

    gtk.boxAppend(widget, slider);
    gtk.boxAppend(widget, mute_btn);
    return .{ .widget = widget, .slider = slider, .mute_btn = mute_btn };
}

fn buildModeButtons(app: *App, video: *Video, container: gtk.Widget) ModeButtons {
    const gpa = app.gpa;
    var result = ModeButtons{ .widget = container, .reset_btn = container };

    const reset_btn = buttonFromIcon(gpa, "zoom-original-symbolic");
    setTooltip(gpa, reset_btn, "Reset video view");
    c.gtk_widget_set_focusable(reset_btn, gtk.FALSE);
    gtk.boxAppend(container, reset_btn);
    result.reset_btn = reset_btn;
    _ = gtk.connect(reset_btn, "clicked", onResetClicked, video);

    // `addSeparator()`
    gtk.boxAppend(container, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));

    const specs = [_]struct { icon: []const u8, tooltip: []const u8, mode: Mode }{
        .{ .icon = "zoom-in-symbolic", .tooltip = "Zoom video", .mode = .zoom },
        .{ .icon = "view-fullscreen-symbolic", .tooltip = "Pan video", .mode = .pan },
        .{ .icon = "object-select-symbolic", .tooltip = "Move selected subtitles", .mode = .sub_position },
        .{ .icon = "object-rotate-left-symbolic", .tooltip = "Rotate selected subtitles", .mode = .sub_rotation },
        .{ .icon = "mark-location-symbolic", .tooltip = "Set rotation origin for selected subtitles", .mode = .sub_rotation_origin },
        .{ .icon = "object-flip-horizontal-symbolic", .tooltip = "Shear selected subtitles", .mode = .sub_shear },
        .{ .icon = "zoom-fit-best-symbolic", .tooltip = "Scale selected subtitles", .mode = .sub_scale },
    };
    for (specs) |spec| {
        const button = c.gtk_toggle_button_new();
        c.gtk_button_set_child(@ptrCast(@alignCast(button)), imageFromIcon(gpa, spec.icon));
        setTooltip(gpa, button, spec.tooltip);
        c.gtk_widget_set_focusable(button, gtk.FALSE);
        _ = gtk.connect(button, "toggled", onModeButtonToggled, video);
        gtk.boxAppend(container, button);
        result.buttons[modeIndex(spec.mode)] = button;
    }
    return result;
}

/// `gtk_button_new_from_icon_name` copies its argument, so the temporary
/// NUL-terminated copy is freed right after the call.
fn buttonFromIcon(gpa: Allocator, name: []const u8) gtk.Widget {
    const z = gtk.dupeZ(gpa, name) catch return gtk.label("");
    defer gpa.free(z);
    return c.gtk_button_new_from_icon_name(z.ptr);
}

fn onResetClicked(button: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    _ = button;
    const self: *Video = @ptrCast(@alignCast(data.?));
    self.resetView();
}

fn onModeButtonToggled(button: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    if (self.modes.updating) return;
    const active = c.gtk_toggle_button_get_active(button) != 0;
    const sender: *c.GtkWidget = @ptrCast(button);
    for (self.modes.buttons, 0..) |maybe_button, i| {
        const candidate = maybe_button orelse continue;
        if (candidate != sender) continue;
        if (!active) {
            if (self.mode) |mode| {
                if (modeIndex(mode) == i) self.setMode(null);
            }
            return;
        }
        if (modeAt(i)) |mode| self.setMode(mode);
        return;
    }
}

fn installPreviewInput(self: *Video) void {
    const area = self.preview.widget();

    const click = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(click), 0);
    _ = gtk.connect(click, "pressed", onPreviewPressed, self);
    _ = gtk.connect(click, "released", onPreviewReleased, self);
    c.gtk_widget_add_controller(area, @ptrCast(click));

    const motion = c.gtk_event_controller_motion_new();
    _ = gtk.connect(motion, "motion", onPreviewMotion, self);
    c.gtk_widget_add_controller(area, @ptrCast(motion));

    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    _ = gtk.connect(scroll, "scroll", onPreviewScroll, self);
    c.gtk_widget_add_controller(area, @ptrCast(scroll));

    // The calculator tracks the preview size (`resizeEvent`).
    _ = gtk.connect(area, "resize", onPreviewResize, self);
}

fn onPreviewResize(area: ?*c.GtkWidget, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    _ = area;
    const self: *Video = @ptrCast(@alignCast(data.?));
    self.calc.display_width = @floatFromInt(@max(1, width));
    self.calc.display_height = @floatFromInt(@max(1, height));
}

fn onPreviewPressed(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    const self: *Video = @ptrCast(@alignCast(data.?));
    const modifiers = c.gtk_event_controller_get_current_event_state(@ptrCast(gesture));
    self.onMousePress(c.gtk_gesture_single_get_current_button(@ptrCast(gesture)), x, y, modifiers);
}

fn onPreviewReleased(gesture: ?*c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    _ = n_press;
    const self: *Video = @ptrCast(@alignCast(data.?));
    const modifiers = c.gtk_event_controller_get_current_event_state(@ptrCast(gesture));
    self.onMouseRelease(x, y, modifiers);
}

fn onPreviewMotion(controller: ?*c.GtkEventControllerMotion, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    const modifiers = c.gtk_event_controller_get_current_event_state(@ptrCast(controller));
    self.onMouseMove(x, y, modifiers);
}

fn onPreviewScroll(controller: ?*c.GtkEventControllerScroll, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    _ = dx;
    const self: *Video = @ptrCast(@alignCast(data.?));
    const modifiers = c.gtk_event_controller_get_current_event_state(@ptrCast(controller));
    self.onWheel(dy, modifiers);
    return gtk.TRUE;
}

fn connectSignals(self: *Video) !void {
    const gpa = self.app.gpa;
    const a = self.app.api;
    try a.playback.pause_changed.connect(gpa, self, Video.onPauseChanged);
    try a.playback.playback_speed_changed.connect(gpa, self, Video.onPlaybackSpeedChanged);
    try a.playback.volume_changed.connect(gpa, self, Video.onVolumeChanged);
    try a.playback.mute_changed.connect(gpa, self, Video.onMuteChanged);

    _ = gtk.connect(self.playback.play_btn, "toggled", onPlayToggled, self);
    _ = gtk.connect(self.playback.pause_btn, "toggled", onPauseToggled, self);
    _ = gtk.connect(self.playback.speed_spin, "value-changed", onSpeedChanged, self);
    _ = gtk.connect(self.playback.sync_checkbox, "toggled", onSyncToggled, self);
    _ = gtk.connect(self.volume.slider, "value-changed", onVolumeSliderChanged, self);
    _ = gtk.connect(self.volume.mute_btn, "toggled", onMuteToggled, self);
}

fn onPlayToggled(button: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    if (self.playback.updating) return;
    if (c.gtk_toggle_button_get_active(button) == 0) return;
    self.app.api.playback.setPaused(false);
    self.refreshPause();
}

fn onPauseToggled(button: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    if (self.playback.updating) return;
    if (c.gtk_toggle_button_get_active(button) == 0) return;
    self.app.api.playback.setPaused(true);
    self.refreshPause();
}

fn onSpeedChanged(spin: ?*c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    if (self.playback.updating) return;
    self.app.api.playback.setPlaybackSpeed(c.gtk_spin_button_get_value(spin));
    self.refreshPlaybackSpeed();
}

/// `_on_sync_video_pos_checkbox_click`.
fn onSyncToggled(checkbox: ?*c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    const active = c.gtk_check_button_get_active(checkbox) != 0;
    self.app.cfg.opt.set("video.sync_pos_to_selection", .{ .boolean = active }) catch {};
}

fn onVolumeSliderChanged(range: ?*c.GtkRange, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    if (self.volume.updating) return;
    self.app.api.playback.setVolume(c.gtk_range_get_value(range));
}

/// `_on_mute_checkbox_click`.
fn onMuteToggled(button: ?*c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Video = @ptrCast(@alignCast(data.?));
    if (self.volume.updating) return;
    self.app.api.playback.setMuted(c.gtk_toggle_button_get_active(button) != 0);
    self.refreshMute();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "clean_ass_tags joins and drops empty tag groups" {
    const got = try cleanAssTags(testing.allocator, "{\\pos(1,2)}{\\frz3}text{}more");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("{\\pos(1,2)\\frz3}textmore", got);

    const untouched = try cleanAssTags(testing.allocator, "plain text");
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings("plain text", untouched);
}

test "pair tags are found and removed" {
    const span = findPairTag("{\\pos(12.50,-3)}hello", "\\pos(").?;
    try testing.expectEqual(@as(f64, 12.5), span.x.?);
    try testing.expectEqual(@as(f64, -3), span.y.?);
    const cut = try cutSpan(testing.allocator, "{\\pos(12.50,-3)}hello", span);
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings("{}hello", cut);
    try testing.expect(findPairTag("{\\pos(1,2,3)}x", "\\pos(") == null);
    try testing.expect(findPairTag("no tag here", "\\org(") == null);

    // The regex only covers the tag itself; the empty `{}` left behind is
    // removed by `clean_ass_tags`, exactly like the Python code.
    const removed = try removePairTag(testing.allocator, "a{\\org(1,2)}b", .origin);
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("a{}b", removed);
    const cleaned = try cleanAssTags(testing.allocator, removed);
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("ab", cleaned);
}

test "value tags are found with their initial value" {
    const span = findValueTag("{\\frx45.5}hi", "\\frx").?;
    try testing.expectEqual(@as(f64, 45.5), span.value.?);
    try testing.expect(findValueTag("{\\fry1}", "\\frx") == null);
    const shear = findValueTag("{\\fax-2.25}x", "\\fax").?;
    try testing.expectEqual(@as(f64, -2.25), shear.value.?);

    const removed = try removeValueTag(testing.allocator, "a{\\fscy200}b", .scale, .y);
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("a{}b", removed);
    const cleaned = try cleanAssTags(testing.allocator, removed);
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("ab", cleaned);
}

test "tag text matches the Python formatting" {
    const gpa = testing.allocator;

    const pos = try pairTag(gpa, .position, 12.5, -3);
    defer gpa.free(pos);
    try testing.expectEqualStrings("{\\pos(12.50,-3.00)}", pos);

    const origin = try pairTag(gpa, .origin, 1, 2);
    defer gpa.free(origin);
    try testing.expectEqualStrings("{\\org(1.00,2.00)}", origin);

    const rotation = try valueTag(gpa, .rotation, .z, 45);
    defer gpa.free(rotation);
    try testing.expectEqualStrings("{\\frz45.0}", rotation);

    const shear = try valueTag(gpa, .shear, .x, 1.5);
    defer gpa.free(shear);
    try testing.expectEqualStrings("{\\fax1.50}", shear);

    const scale = try valueTag(gpa, .scale, .y, 100);
    defer gpa.free(scale);
    try testing.expectEqualStrings("{\\fscy100.00}", scale);
}

test "prepend joins adjacent tag groups" {
    const got = try prependTag(testing.allocator, "{\\b1}text", "{\\pos(1.00,2.00)}");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("{\\pos(1.00,2.00)\\b1}text", got);
}

test "the mouse position calculator maps through the display" {
    const calc: MousePosCalculator = .{ .display_width = 400, .display_height = 300 };
    const display = calc.displayPos(200, 150);
    try testing.expectEqual(@as(f64, 0.5), display.x);
    try testing.expectEqual(@as(f64, 0.5), display.y);
}

test "the defaults of the relative handlers" {
    const shear: Handler = .{ .mode = .sub_shear };
    try testing.expectEqual(@as(f64, 0), shear.defaultInitialValue());
    try testing.expectEqual(@as(f64, 2), shear.defaultScale());
    const scale: Handler = .{ .mode = .sub_scale };
    try testing.expectEqual(@as(f64, 100), scale.defaultInitialValue());
    try testing.expectEqual(@as(f64, 100), scale.defaultScale());
    const rotation: Handler = .{ .mode = .sub_rotation };
    try testing.expectEqual(@as(f64, 1), rotation.defaultScale());
    try testing.expect(rotation.pairKind() == null);
    try testing.expectEqual(ValueKind.rotation, rotation.valueKind().?);
}

test "rotation picks its axis from the modifiers" {
    try testing.expectEqual(Axis.z, rotationAxis(0));
    try testing.expectEqual(Axis.x, rotationAxis(c.GDK_CONTROL_MASK));
    try testing.expectEqual(Axis.y, rotationAxis(c.GDK_SHIFT_MASK));
    try testing.expectEqualStrings("\\frz", valuePrefix(.rotation, .z));
    try testing.expectEqualStrings("\\fry", valuePrefix(.rotation, .y));
    try testing.expectEqualStrings("\\frx", valuePrefix(.rotation, .x));
}

test "tag prefixes match the Python regexes" {
    try testing.expectEqualStrings("\\pos(", pairPrefix(.position));
    try testing.expectEqualStrings("\\org(", pairPrefix(.origin));
    try testing.expectEqualStrings("\\fax", valuePrefix(.shear, .x));
    try testing.expectEqualStrings("\\fay", valuePrefix(.shear, .y));
    try testing.expectEqualStrings("\\fscx", valuePrefix(.scale, .x));
    try testing.expectEqualStrings("\\fscy", valuePrefix(.scale, .y));
}

test "mode buttons map to the Python order" {
    for (0..7) |i| {
        const mode = modeAt(i).?;
        try testing.expectEqual(i, modeIndex(mode));
    }
    try testing.expect(modeAt(7) == null);
}
