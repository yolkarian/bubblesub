//! The audio panel (port of `bubblesub/ui/audio/main.py`).
//!
//! A vertical splitter with two halves: the timeline above the spectrogram, and
//! the video band above the slider. The splitter position lives in
//! `gui.splitters.audio`. The panel also ported the "auto view" behaviour of
//! the original: selecting subtitles in the grid scrolls (and optionally
//! selects) the matching audio range.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const ass = fmt.ass;
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const base = @import("base.zig");
const AudioPreview = @import("audio_preview.zig").AudioPreview;
const AudioTimeline = @import("audio_timeline.zig").AudioTimeline;
const AudioSlider = @import("audio_slider.zig").AudioSlider;
const VideoPreview = @import("video_preview.zig").VideoPreview;

/// `AutoSelectionStyle`.
pub const AutoSelectionStyle = enum {
    disabled,
    dynamic,
    constant,

    pub fn fromName(text: []const u8) ?AutoSelectionStyle {
        if (std.mem.eql(u8, text, "none")) return .disabled;
        if (std.mem.eql(u8, text, "dynamic")) return .dynamic;
        if (std.mem.eql(u8, text, "constant")) return .constant;
        return null;
    }

    pub fn name(self: AutoSelectionStyle) []const u8 {
        return switch (self) {
            .disabled => "none",
            .dynamic => "dynamic",
            .constant => "constant",
        };
    }
};

/// The range `_sync_selection` computes for the current subtitle selection:
/// the new viewport (or `null` when the style keeps the view) and the
/// selection it applies when `audio.auto_sel_subtitle` is on.
pub const AutoView = struct {
    view: ?struct { start: i64, end: i64 } = null,
    selection: ?struct { start: i64, end: i64 } = null,
};

/// The pure part of `Audio._sync_selection`.
///
/// `first_start`/`last_end` are the start of the first and the end of the last
/// selected subtitle.
pub fn computeAutoView(
    style: AutoSelectionStyle,
    first_start: i64,
    last_end: i64,
    lead_in: i64,
    lead_out: i64,
    view_min: i64,
    view_max: i64,
    auto_sel_subtitle: bool,
) AutoView {
    var result: AutoView = .{};
    if (auto_sel_subtitle) result.selection = .{ .start = first_start, .end = last_end };

    switch (style) {
        .disabled => {},
        .dynamic => {
            var view_start = first_start - lead_in;
            var view_end = last_end + lead_out;

            if (view_end - view_start > view_max) {
                const center = @divFloor(view_start + view_end, 2);
                view_start = center - @divFloor(view_max, 2);
                view_end = center + @divFloor(view_max, 2);
            }
            if (view_end - view_start < view_min) {
                const center = @divFloor(view_start + view_end, 2);
                view_start = center - @divFloor(view_min, 2);
                view_end = center + @divFloor(view_min, 2);
            }
            result.view = .{ .start = view_start, .end = view_end };
        },
        .constant => {
            const center = @divFloor(first_start + last_end, 2);
            result.view = .{
                .start = center - @divFloor(view_max, 2),
                .end = center + @divFloor(view_max, 2),
            };
        },
    }
    return result;
}

/// The `Audio` panel.
pub const Audio = struct {
    app: *App,
    /// `spectrogram` — the outer vertical splitter.
    splitter: *c.GtkPaned,
    preview: *AudioPreview,
    timeline: *AudioTimeline,
    slider: *AudioSlider,
    video_preview: *VideoPreview,

    /// Whether the item/selection listeners of `subs.loaded` are connected.
    watching_selection: bool = false,

    const Self = @This();

    /// `Audio(api, theme_mgr, parent)`.
    pub fn create(app: *App) !*Self {
        const gpa = app.gpa;
        const self = try gpa.create(Self);
        errdefer gpa.destroy(self);

        const timeline = try AudioTimeline.create(app);
        errdefer timeline.destroy();
        const preview = try AudioPreview.create(app);
        errdefer preview.destroy();
        const video_preview = try VideoPreview.create(app);
        errdefer video_preview.destroy();
        const slider = try AudioSlider.create(app);
        errdefer slider.destroy();

        const top_part = gtk.box(c.GTK_ORIENTATION_VERTICAL, 0);
        gtk.boxAppend(top_part, timeline.widget());
        gtk.boxAppend(top_part, preview.widget());
        c.gtk_widget_set_vexpand(preview.widget(), gtk.TRUE);

        const bottom_part = gtk.box(c.GTK_ORIENTATION_VERTICAL, 0);
        gtk.boxAppend(bottom_part, video_preview.widget());
        gtk.boxAppend(bottom_part, slider.widget());
        c.gtk_widget_set_vexpand(bottom_part, gtk.FALSE);

        // `QSplitter(Qt.Vertical)` with `setStretchFactor(0, 3)` and
        // `setStretchFactor(1, 1)`; the stretch factors become the resize
        // roles (the top half absorbs the extra space).
        const splitter: *c.GtkPaned = @ptrCast(@alignCast(c.gtk_paned_new(c.GTK_ORIENTATION_VERTICAL)));
        c.gtk_paned_set_start_child(splitter, top_part);
        c.gtk_paned_set_end_child(splitter, bottom_part);
        c.gtk_paned_set_resize_start_child(splitter, gtk.TRUE);
        c.gtk_paned_set_shrink_start_child(splitter, gtk.FALSE);
        c.gtk_paned_set_resize_end_child(splitter, gtk.FALSE);
        c.gtk_paned_set_shrink_end_child(splitter, gtk.TRUE);
        // `setHandleWidth(0)`
        c.gtk_paned_set_wide_handle(splitter, gtk.FALSE);
        gtk.setName(@ptrCast(@alignCast(splitter)), "spectrogram");
        c.gtk_widget_set_focusable(@ptrCast(@alignCast(splitter)), gtk.TRUE);
        c.gtk_widget_set_vexpand(@ptrCast(@alignCast(splitter)), gtk.TRUE);
        c.gtk_widget_set_hexpand(@ptrCast(@alignCast(splitter)), gtk.TRUE);

        self.* = .{
            .app = app,
            .splitter = splitter,
            .preview = preview,
            .timeline = timeline,
            .slider = slider,
            .video_preview = video_preview,
        };

        app.api.subs.loaded.connect(gpa, self, onSubsLoad) catch |err| {
            self.destroy();
            return err;
        };
        return self;
    }

    pub fn destroy(self: *Self) void {
        const gpa = self.app.gpa;
        self.app.api.subs.loaded.disconnectAll(self);
        self.detachEvents();
        self.preview.destroy();
        self.timeline.destroy();
        self.slider.destroy();
        self.video_preview.destroy();
        if (c.gtk_widget_get_parent(@ptrCast(@alignCast(self.splitter))) != null) {
            c.gtk_widget_unparent(@ptrCast(@alignCast(self.splitter)));
        }
        gpa.destroy(self);
    }

    pub fn root(self: *Self) gtk.Widget {
        return @ptrCast(@alignCast(self.splitter));
    }

    /// `Audio` is the widget of the `spectrogram` target (the view manager
    /// shows and hides it, and `focus-widget spectrogram` focuses it).
    pub fn targetWidget(self: *Self, target: api.TargetWidget) ?gtk.Widget {
        return switch (target) {
            .spectrogram => self.root(),
            else => null,
        };
    }

    // -- auto view ---------------------------------------------------------

    fn onSubsLoad(self: *Self) void {
        if (self.watching_selection) return;
        const gpa = self.app.gpa;
        const events = self.app.api.subs.events();
        events.items_removed.connect(gpa, self, onItemsRemoved) catch return;
        events.items_inserted.connect(gpa, self, onItemsInserted) catch return;
        self.app.api.subs.selection_changed.connect(gpa, self, onSelectionChanged) catch return;
        self.watching_selection = true;
    }

    fn detachEvents(self: *Self) void {
        if (!self.watching_selection) return;
        self.watching_selection = false;
        const events = self.app.api.subs.events();
        events.items_removed.disconnect(self, onItemsRemoved);
        events.items_inserted.disconnect(self, onItemsInserted);
        self.app.api.subs.selection_changed.disconnect(self, onSelectionChanged);
    }

    fn onItemsRemoved(self: *Self, _: ass.Range) void {
        self.syncSelection();
    }

    fn onItemsInserted(self: *Self, _: ass.Range) void {
        self.syncSelection();
    }

    fn onSelectionChanged(self: *Self, _: api.SelectionChange) void {
        self.syncSelection();
    }

    /// `_sync_selection`: keeps the viewport (and optionally the selection) on
    /// the selected subtitles.
    pub fn syncSelection(self: *Self) void {
        const a = self.app.api;
        if (!a.subs.hasSelection()) {
            a.audio_view.unselect();
            return;
        }

        const selected = a.subs.selectedEvents(self.app.gpa) catch return;
        defer self.app.gpa.free(selected);
        if (selected.len == 0) return;

        const opt = &self.app.cfg.opt;
        const style = AutoSelectionStyle.fromName(opt.getString("audio.auto_view_style")) orelse .disabled;
        // The Python code reads `auto_view_min` from `auto_view_max` (a bug
        // kept in the port so the behaviour matches).
        const view_min = opt.getInt("audio.auto_view_max");
        const view_max = opt.getInt("audio.auto_view_max");

        const first_start = selected[0].start;
        const last_end = selected[selected.len - 1].end;
        const result = computeAutoView(
            style,
            first_start,
            last_end,
            opt.getInt("audio.auto_view_lead_in"),
            opt.getInt("audio.auto_view_lead_out"),
            view_min,
            view_max,
            opt.getBool("audio.auto_sel_subtitle"),
        );

        if (result.view) |view| a.audio_view.view(view.start, view.end);
        if (result.selection) |selection| a.audio_view.select(selection.start, selection.end);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the disabled style leaves the viewport alone" {
    const result = computeAutoView(.disabled, 1000, 3000, 10_000, 10_000, 10_000, 30_000, false);
    try testing.expect(result.view == null);
    try testing.expect(result.selection == null);
}

test "the disabled style still syncs the audio selection" {
    const result = computeAutoView(.disabled, 1000, 3000, 10_000, 10_000, 10_000, 30_000, true);
    try testing.expect(result.view == null);
    try testing.expectEqual(@as(i64, 1000), result.selection.?.start);
    try testing.expectEqual(@as(i64, 3000), result.selection.?.end);
}

test "the dynamic style pads and clamps the viewport" {
    // A short subtitle: the 10 s lead-in/out makes it 21 s, which is under the
    // 30 s maximum and over the 10 s minimum.
    const short = computeAutoView(.dynamic, 5000, 6000, 10_000, 10_000, 10_000, 30_000, false);
    try testing.expectEqual(@as(i64, -5000), short.view.?.start);
    try testing.expectEqual(@as(i64, 16000), short.view.?.end);

    // A long subtitle is clamped to the maximum, centred on the middle.
    const long = computeAutoView(.dynamic, 1000, 100_000, 10_000, 10_000, 10_000, 30_000, false);
    try testing.expectEqual(@as(i64, 35500), long.view.?.start);
    try testing.expectEqual(@as(i64, 65500), long.view.?.end);

    // A very short subtitle is grown to the minimum, which the Python code
    // reads from `auto_view_max` (so the window is always exactly 30 s wide).
    const tiny = computeAutoView(.dynamic, 5000, 5200, 0, 0, 30_000, 30_000, false);
    try testing.expectEqual(@as(i64, 30000), tiny.view.?.end - tiny.view.?.start);
    try testing.expectEqual(@as(i64, -9900), tiny.view.?.start);
    try testing.expectEqual(@as(i64, 20100), tiny.view.?.end);
}

test "the constant style centres on the selection" {
    const result = computeAutoView(.constant, 10_000, 20_000, 10_000, 10_000, 10_000, 30_000, true);
    try testing.expectEqual(@as(i64, 0), result.view.?.start);
    try testing.expectEqual(@as(i64, 30000), result.view.?.end);
    try testing.expectEqual(@as(i64, 10_000), result.selection.?.start);
    try testing.expectEqual(@as(i64, 20_000), result.selection.?.end);
}

test "auto selection style names round trip" {
    for ([_]AutoSelectionStyle{ .disabled, .dynamic, .constant }) |style| {
        try testing.expectEqual(style, AutoSelectionStyle.fromName(style.name()).?);
    }
    try testing.expectEqual(@as(?AutoSelectionStyle, null), AutoSelectionStyle.fromName("bogus"));
}

test {
    // `root.zig` references this file; the sibling modules are pulled in here
    // so their tests run as part of the `ui` module.
    testing.refAllDecls(@This());
    _ = @import("base.zig");
    _ = @import("paint.zig");
    _ = @import("notifier.zig");
    _ = @import("audio_preview.zig");
    _ = @import("audio_timeline.zig");
    _ = @import("audio_slider.zig");
    _ = @import("video_preview.zig");
}
