//! View management and widget naming (port of `bubblesub/ui/views.py`).
//!
//! A *view* is a named combination of panel visibility (full / audio / video /
//! subs). `ViewManager` applies it, and stores/restores both the current view
//! and the per-widget visibility in the options
//! (`view.current` and `gui.visibility`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const cfg = @import("cfg");
const api = @import("api");

const gtk = @import("gtk.zig");
const c = gtk.c;

/// `View`.
pub const View = enum {
    full,
    audio,
    video,
    subs,

    /// `str(View.FULL)`.
    pub fn name(self: View) []const u8 {
        return switch (self) {
            .full => "full",
            .audio => "audio",
            .video => "video",
            .subs => "subs",
        };
    }

    pub fn fromName(text: []const u8) ?View {
        if (std.mem.eql(u8, text, "full")) return .full;
        if (std.mem.eql(u8, text, "audio")) return .audio;
        if (std.mem.eql(u8, text, "video")) return .video;
        if (std.mem.eql(u8, text, "subs")) return .subs;
        return null;
    }
};

/// `VIEW_WIDGET_VISIBILITY_MAP`: which target widgets a view shows.
pub const VisibilityRule = struct { target: api.TargetWidget, visible: bool };

pub fn visibilityRules(view: View) []const VisibilityRule {
    const spectrogram = api.TargetWidget.spectrogram;
    const video = api.TargetWidget.video_container;
    const audio_label = api.TargetWidget.status_audio_label;
    const frame_label = api.TargetWidget.status_frame_label;
    return switch (view) {
        .full => &.{
            .{ .target = spectrogram, .visible = true },
            .{ .target = video, .visible = true },
            .{ .target = audio_label, .visible = true },
            .{ .target = frame_label, .visible = true },
        },
        .audio => &.{
            .{ .target = spectrogram, .visible = true },
            .{ .target = video, .visible = false },
            .{ .target = audio_label, .visible = true },
            .{ .target = frame_label, .visible = false },
        },
        .video => &.{
            .{ .target = spectrogram, .visible = false },
            .{ .target = video, .visible = true },
            .{ .target = audio_label, .visible = false },
            .{ .target = frame_label, .visible = true },
        },
        .subs => &.{
            .{ .target = spectrogram, .visible = false },
            .{ .target = video, .visible = false },
            .{ .target = audio_label, .visible = false },
            .{ .target = frame_label, .visible = false },
        },
    };
}

/// `ViewManager`. The window (and the GUI implementation) call these; widget
/// lookup goes through the callback the window installs.
pub const ViewManager = struct {
    /// Looks a target widget up in the window; null when the panel is absent.
    find: *const fn (ctx: *anyopaque, target: api.TargetWidget) gtk.OptionalWidget,
    find_ctx: *anyopaque,
    current: View = .full,

    pub fn init(ctx: *anyopaque, find: *const fn (*anyopaque, api.TargetWidget) gtk.OptionalWidget) ViewManager {
        return .{ .find = find, .find_ctx = ctx };
    }

    /// `ViewManager.set_view`: no-op when the view is already active.
    pub fn setView(self: *ViewManager, view: View) void {
        if (self.current == view) return;
        self.runView(view);
    }

    fn runView(self: *ViewManager, view: View) void {
        self.current = view;
        for (visibilityRules(view)) |rule| {
            if (self.find(self.find_ctx, rule.target)) |widget| {
                gtk.setVisible(widget, rule.visible);
            }
        }
    }

    /// `ViewManager.restore_view`: reads `view.current`, then re-applies the
    /// stored per-widget visibility from `gui.visibility`.
    pub fn restoreView(self: *ViewManager, options: *cfg.Options) void {
        self.current = View.fromName(options.getString("view.current")) orelse .full;
        for (api.TargetWidget.all) |target| {
            const path = visibilityPath(target);
            const visibility = options.lookup(path) orelse continue;
            if (visibility.* != .boolean) continue;
            if (self.find(self.find_ctx, target)) |widget| {
                gtk.setVisible(widget, visibility.boolean);
            }
        }
    }

    /// `ViewManager.store_view`: writes `gui.visibility` for every widget
    /// whose parents are visible, plus `view.current`.
    pub fn storeView(self: *ViewManager, gpa: Allocator, options: *cfg.Options) Allocator.Error!void {
        var map: cfg.Value = .{ .map = .empty };
        errdefer map.deinit(gpa);

        for (api.TargetWidget.all) |target| {
            const widget = self.find(self.find_ctx, target) orelse continue;
            // `store_view` only records widgets whose whole parent chain is
            // visible, so a widget hidden because its container is hidden
            // keeps its own state.
            if (!parentsVisible(widget)) continue;
            try map.putString(gpa, target.name(), .{ .boolean = gtk.isVisible(widget) });
        }
        try options.put("gui.visibility", map);

        // `put` takes ownership of the string; the option tree frees it when
        // the value is replaced or the configuration goes away.
        const view_name = try gpa.dupe(u8, self.current.name());
        errdefer gpa.free(view_name);
        try options.put("view.current", .{ .string = view_name });
    }
};

/// `gui.visibility.<name>` for a target widget.
pub fn visibilityPath(target: api.TargetWidget) []const u8 {
    return switch (target) {
        .note_editor => "gui.visibility.note-editor",
        .video_container => "gui.visibility.video-container",
        .video_controller => "gui.visibility.video-controller",
        .video_volume => "gui.visibility.video-volume",
        .status => "gui.visibility.status",
        .status_frame_label => "gui.visibility.status-frame-label",
        .status_audio_label => "gui.visibility.status-audio-label",
        .text_editor => "gui.visibility.text-editor",
        .style_editor => "gui.visibility.style-editor",
        .actor_editor => "gui.visibility.actor-editor",
        .layer_editor => "gui.visibility.layer-editor",
        .margin_left_editor => "gui.visibility.margin-left-editor",
        .margin_right_editor => "gui.visibility.margin-right-editor",
        .margin_vertical_editor => "gui.visibility.margin-vertical-editor",
        .start_time_editor => "gui.visibility.start-time-editor",
        .end_time_editor => "gui.visibility.end-time-editor",
        .duration_editor => "gui.visibility.duration-editor",
        .comment_checkbox => "gui.visibility.comment-checkbox",
        .subtitles_grid => "gui.visibility.subtitles-grid",
        .spectrogram => "gui.visibility.spectrogram",
        .console_container => "gui.visibility.console-container",
        .console_window => "gui.visibility.console-window",
        .console_input => "gui.visibility.console-input",
    };
}

/// True when every ancestor of `widget` is visible (the widget's own flag is
/// not considered — that is what `store_view` needs).
fn parentsVisible(widget: gtk.Widget) bool {
    var current = c.gtk_widget_get_parent(widget);
    while (current != null) {
        if (c.gtk_widget_get_visible(current) == 0) return false;
        current = c.gtk_widget_get_parent(current);
    }
    return true;
}

const testing = std.testing;

test "view names round trip" {
    for ([_]View{ .full, .audio, .video, .subs }) |view| {
        try testing.expectEqual(view, View.fromName(view.name()).?);
    }
    try testing.expectEqual(@as(?View, null), View.fromName("nope"));
}

test "visibility rules follow ui/views.py" {
    try testing.expectEqual(@as(usize, 4), visibilityRules(.full).len);

    var spectrogram_visible: bool = false;
    var frame_visible: bool = false;
    for (visibilityRules(.audio)) |rule| {
        if (rule.target == .spectrogram) spectrogram_visible = rule.visible;
        if (rule.target == .status_frame_label) frame_visible = rule.visible;
    }
    try testing.expect(spectrogram_visible);
    try testing.expect(!frame_visible);

    for (visibilityRules(.subs)) |rule| {
        try testing.expect(!rule.visible);
    }
}

test "visibility option paths" {
    try testing.expectEqualStrings("gui.visibility.console-container", visibilityPath(.console_container));
    try testing.expectEqualStrings("gui.visibility.status-frame-label", visibilityPath(.status_frame_label));
    try testing.expectEqualStrings("gui.visibility.subtitles-grid", visibilityPath(.subtitles_grid));
}
