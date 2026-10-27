//! Status bar (port of `bubblesub/ui/statusbar.py`).
//!
//! Three labels on the right: the subtitle selection, the current video
//! position and the distance of the audio selection to the selected subtitle.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;
const App = @import("app.zig").App;

/// `StatusBar`.
pub const StatusBar = struct {
    app: *App,
    /// `status` — the bar itself.
    widget: gtk.Widget,
    subs_label: gtk.Widget,
    video_frame_label: gtk.Widget,
    audio_selection_label: gtk.Widget,

    pub fn create(app: *App) !*StatusBar {
        const gpa = app.gpa;
        const self = try gpa.create(StatusBar);
        errdefer gpa.destroy(self);
        self.* = .{
            .app = app,
            .widget = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 4),
            .subs_label = gtk.label(""),
            .video_frame_label = gtk.label(""),
            .audio_selection_label = gtk.label(""),
        };
        c.gtk_widget_set_name(self.widget, "status");
        // The labels sit on the right, like the permanent widgets of a
        // `QStatusBar`.
        const spacer = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 0);
        c.gtk_widget_set_hexpand(spacer, gtk.TRUE);
        gtk.boxAppend(self.widget, spacer);
        gtk.boxAppend(self.widget, self.subs_label);
        gtk.boxAppend(self.widget, self.video_frame_label);
        gtk.boxAppend(self.widget, self.audio_selection_label);
        c.gtk_widget_set_name(self.video_frame_label, "status-frame-label");
        c.gtk_widget_set_name(self.audio_selection_label, "status-audio-label");
        c.gtk_widget_set_margin_start(self.widget, 2);
        c.gtk_widget_set_margin_end(self.widget, 2);
        c.gtk_widget_set_margin_top(self.widget, 1);
        c.gtk_widget_set_margin_bottom(self.widget, 1);

        try app.api.subs.selection_changed.connect(gpa, self, onSubsSelectionChanged);
        try app.api.playback.current_pts_changed.connect(gpa, self, onCurrentPtsChanged);
        try app.api.audio_view.selection_changed.connect(gpa, self, onAudioSelectionChanged);

        self.refreshSubsSelection();
        self.refreshCurrentPts();

        return self;
    }

    pub fn destroy(self: *StatusBar) void {
        const gpa = self.app.gpa;
        self.app.api.subs.selection_changed.disconnectAll(self);
        self.app.api.playback.current_pts_changed.disconnectAll(self);
        self.app.api.audio_view.selection_changed.disconnectAll(self);
        if (c.gtk_widget_get_parent(self.widget) != null) c.gtk_widget_unparent(self.widget);
        gpa.destroy(self);
    }

    pub fn root(self: *StatusBar) gtk.Widget {
        return self.widget;
    }

    /// `StatusBar.targetWidget`.
    pub fn targetWidget(self: *StatusBar, target: api.TargetWidget) ?gtk.Widget {
        return switch (target) {
            .status => self.widget,
            .status_frame_label => self.video_frame_label,
            .status_audio_label => self.audio_selection_label,
            else => null,
        };
    }

    /// `StatusBar._on_subs_selection_change`.
    fn refreshSubsSelection(self: *StatusBar) void {
        const gpa = self.app.gpa;
        const selected = self.app.api.subs.selectedIndexes();
        const total = self.app.api.subs.events().len();

        var buf: std.Io.Writer.Allocating = .init(gpa);
        defer buf.deinit();
        const w = &buf.writer;

        if (selected.len == 0) {
            w.print("Subtitles: -/{d} (-%)", .{total}) catch return;
        } else if (selected.len == 1) {
            const idx = selected[0];
            const percent: f64 = if (total == 0) 0 else @as(f64, @floatFromInt(idx)) / @as(f64, @floatFromInt(total)) * 100;
            w.print("Subtitles: {d}/{d} (", .{ idx + 1, total }) catch return;
            w.print("{d:.1}", .{percent}) catch return;
            w.writeAll("%)") catch return;
        } else {
            // Collapse consecutive indexes into `a..b` ranges.
            var ranges: std.ArrayList([2]usize) = .empty;
            defer ranges.deinit(gpa);
            for (selected) |idx| {
                if (ranges.items.len > 0 and ranges.items[ranges.items.len - 1][1] == idx - 1) {
                    ranges.items[ranges.items.len - 1][1] = idx;
                } else {
                    ranges.append(gpa, .{ idx, idx }) catch return;
                }
            }
            w.writeAll("Subtitles: ") catch return;
            for (ranges.items, 0..) |range, i| {
                if (i > 0) w.writeAll(",") catch return;
                if (range[0] != range[1]) {
                    w.print("{d}..{d}", .{ range[0] + 1, range[1] + 1 }) catch return;
                } else {
                    w.print("{d}", .{range[0] + 1}) catch return;
                }
            }
            const percent: f64 = if (total == 0) 0 else @as(f64, @floatFromInt(selected.len)) / @as(f64, @floatFromInt(total)) * 100;
            w.print("/{d} ({d}, ", .{ total, selected.len }) catch return;
            w.print("{d:.1}", .{percent}) catch return;
            w.writeAll("%)") catch return;
        }
        gtk.setLabelText(self.subs_label, buf.written());
    }

    /// `StatusBar._on_current_pts_change`.
    fn refreshCurrentPts(self: *StatusBar) void {
        const gpa = self.app.gpa;
        const current = self.app.api.playback.current_pts;
        const max = @max(1, self.app.api.playback.maxPts());
        const percent = @as(f64, @floatFromInt(current)) / @as(f64, @floatFromInt(max)) * 100;

        var buf: std.Io.Writer.Allocating = .init(gpa);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("Video frame: ") catch return;
        util.time.msToStr(w, current) catch return;
        w.writeAll(" (") catch return;
        w.print("{d:.1}", .{percent}) catch return;
        w.writeAll("%)") catch return;
        gtk.setLabelText(self.video_frame_label, buf.written());
    }

    /// `StatusBar._on_audio_selection_change`.
    fn refreshAudioSelection(self: *StatusBar) void {
        const gpa = self.app.gpa;
        const selected = self.app.api.subs.selectedEvents(gpa) catch return;
        defer gpa.free(selected);
        // The Python code returns early, leaving the previous text in place.
        if (selected.len != 1) return;
        const sub = selected[0];

        const start_delta = self.app.api.audio_view.selection_start - sub.start;
        const end_delta = self.app.api.audio_view.selection_end - sub.end;

        var buf: std.Io.Writer.Allocating = .init(gpa);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("Audio selection: ") catch return;
        formatMsDelta(w, start_delta) catch return;
        w.writeAll(" / ") catch return;
        formatMsDelta(w, end_delta) catch return;
        w.writeAll(" (duration: ") catch return;
        util.time.msToStr(w, self.app.api.audio_view.selectionSize()) catch return;
        w.writeAll(")") catch return;
        gtk.setLabelText(self.audio_selection_label, buf.written());
    }
};

/// `format_ms_delta`: a Unicode minus for negative deltas, `+` for the rest.
fn formatMsDelta(w: *std.Io.Writer, delta: i64) std.Io.Writer.Error!void {
    const sign = if (delta >= 0) "+" else "\u{2212}";
    try w.writeAll(sign);
    const abs: i64 = if (delta == std.math.minInt(i64))
        std.math.maxInt(i64)
    else if (delta < 0) -delta else delta;
    try util.time.msToStr(w, abs);
}

fn onSubsSelectionChanged(ctx: *StatusBar, _: api.SelectionChange) void {
    ctx.refreshSubsSelection();
}

fn onCurrentPtsChanged(ctx: *StatusBar) void {
    ctx.refreshCurrentPts();
}

fn onAudioSelectionChanged(ctx: *StatusBar) void {
    ctx.refreshAudioSelection();
}

const testing = std.testing;

test "ms delta formatting" {
    var buf: [64]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    try formatMsDelta(&w, 1234);
    try testing.expectEqualStrings("+00:00:01.234", w.buffered());

    w = .fixed(&buf);
    try formatMsDelta(&w, -500);
    try testing.expectEqualStrings("\u{2212}00:00:00.500", w.buffered());

    w = .fixed(&buf);
    try formatMsDelta(&w, 0);
    try testing.expectEqualStrings("+00:00:00.000", w.buffered());
}

test "range collapsing used by the subtitle label" {
    const gpa = testing.allocator;
    const selected = [_]usize{ 0, 1, 2, 5, 7, 8 };
    var ranges: std.ArrayList([2]usize) = .empty;
    defer ranges.deinit(gpa);
    for (selected) |idx| {
        if (ranges.items.len > 0 and ranges.items[ranges.items.len - 1][1] == idx - 1) {
            ranges.items[ranges.items.len - 1][1] = idx;
        } else {
            try ranges.append(gpa, .{ idx, idx });
        }
    }
    try testing.expectEqual(@as(usize, 3), ranges.items.len);
    try testing.expectEqual([2]usize{ 0, 2 }, ranges.items[0]);
    try testing.expectEqual([2]usize{ 5, 5 }, ranges.items[1]);
    try testing.expectEqual([2]usize{ 7, 8 }, ranges.items[2]);
}
