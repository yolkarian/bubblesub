//! Behaviour tests of the CmdMisc commands: every command runs through
//! `CommandApi.runCmdlineSync` on the shared [`Fixture`], with a scriptable GUI
//! standing in for the Qt dialogs and a temporary directory for the files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const media = @import("media");
const util = @import("util");

const cmd = @import("root.zig");
const test_util = @import("common/test_util.zig");

const Fixture = test_util.Fixture;
const testing = std.testing;

// ---------------------------------------------------------------------------
// A scriptable GUI: every dialog answer is a field, every call is recorded.
// ---------------------------------------------------------------------------

const RecordingGui = struct {
    gpa: Allocator = testing.allocator,
    visible: bool = true,

    /// `showWidget` calls.
    widget_modes: std.ArrayListUnmanaged(struct { widget: api.TargetWidget, mode: api.ShowMode }) = .empty,
    focused: ?api.TargetWidget = null,
    focus_select: bool = false,
    view: ?api.View = null,
    theme: ?[]u8 = null,
    box_answer: ?api.MessageButton = .discard,
    box_title: []const u8 = "",
    box_text: ?[]u8 = null,
    open_path: ?[]const u8 = null,
    save_path: ?[]const u8 = null,
    save_file_name: ?[]u8 = null,
    search_replace: ?bool = null,
    search_repeat_reverse: ?bool = null,
    clipboard: ?[]const u8 = null,
    dialogs: usize = 0,

    fn deinit(self: *RecordingGui) void {
        self.widget_modes.deinit(self.gpa);
        if (self.theme) |theme| self.gpa.free(theme);
        if (self.box_text) |text| self.gpa.free(text);
        if (self.save_file_name) |name| self.gpa.free(name);
        self.* = undefined;
    }

    fn impl(self: *RecordingGui) api.gui.Impl {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn cast(ctx: *anyopaque) *RecordingGui {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: api.gui.VTable = .{
        .isWidgetVisible = isWidgetVisible,
        .showWidget = showWidget,
        .focusWidget = focusWidget,
        .setView = setView,
        .setTheme = setTheme,
        .messageBox = messageBox,
        .openFile = openFile,
        .saveFile = saveFile,
        .askTime = askTime,
        .askNumber = askNumber,
        .showFileProperties = showDialog,
        .showStylesManager = showDialog,
        .showSpellCheck = showSpellCheck,
        .showSearch = showSearch,
        .searchRepeat = searchRepeat,
        .askShift = askShift,
        .askMovePosition = askMovePosition,
        .getClipboard = getClipboard,
        .setClipboard = setClipboard,
    };

    fn isWidgetVisible(ctx: *anyopaque, widget: api.TargetWidget) bool {
        _ = widget;
        return cast(ctx).visible;
    }

    fn showWidget(ctx: *anyopaque, widget: api.TargetWidget, mode: api.ShowMode) void {
        const self = cast(ctx);
        self.widget_modes.append(self.gpa, .{ .widget = widget, .mode = mode }) catch {};
        self.visible = mode.apply(self.visible);
    }

    fn focusWidget(ctx: *anyopaque, widget: api.TargetWidget, select: bool) void {
        const self = cast(ctx);
        self.focused = widget;
        self.focus_select = select;
    }

    fn setView(ctx: *anyopaque, view: api.View) void {
        cast(ctx).view = view;
    }

    fn setTheme(ctx: *anyopaque, name: []const u8) !void {
        const self = cast(ctx);
        if (self.theme) |old| self.gpa.free(old);
        self.theme = try self.gpa.dupe(u8, name);
    }

    fn messageBox(
        ctx: *anyopaque,
        title: []const u8,
        text: []const u8,
        buttons: []const api.MessageButton,
        default: api.MessageButton,
    ) ?api.MessageButton {
        _ = buttons;
        _ = default;
        const self = cast(ctx);
        self.box_title = title;
        if (self.box_text) |old| self.gpa.free(old);
        self.box_text = self.gpa.dupe(u8, text) catch null;
        return self.box_answer;
    }

    fn openFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
    ) ?[]u8 {
        _ = title;
        _ = filter;
        _ = directory;
        const self = cast(ctx);
        const path = self.open_path orelse return null;
        return gpa.dupe(u8, path) catch null;
    }

    fn saveFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        _ = title;
        _ = filter;
        _ = directory;
        const self = cast(ctx);
        if (self.save_file_name) |old| self.gpa.free(old);
        self.save_file_name = null;
        if (file_name) |name| self.save_file_name = self.gpa.dupe(u8, name) catch null;
        const path = self.save_path orelse return null;
        return gpa.dupe(u8, path) catch null;
    }

    fn askTime(ctx: *anyopaque, request: api.TimeJumpRequest) ?api.TimeJumpResult {
        _ = request;
        return switch (cast(ctx).box_answer orelse .cancel) {
            .yes, .ok => .{ .value = 0, .is_relative = true },
            else => null,
        };
    }

    fn askNumber(ctx: *anyopaque, title: []const u8, label: []const u8, min: i64, max: i64, value: i64) ?i64 {
        _ = ctx;
        _ = title;
        _ = label;
        _ = min;
        _ = max;
        return value;
    }

    fn showDialog(ctx: *anyopaque) !void {
        cast(ctx).dialogs += 1;
    }

    fn showSpellCheck(ctx: *anyopaque, language: []const u8) !void {
        _ = language;
        cast(ctx).dialogs += 1;
    }

    fn showSearch(ctx: *anyopaque, replace: bool) !void {
        const self = cast(ctx);
        self.search_replace = replace;
        self.dialogs += 1;
    }

    fn searchRepeat(ctx: *anyopaque, reverse: bool) !bool {
        const self = cast(ctx);
        self.search_repeat_reverse = reverse;
        return true;
    }

    fn askShift(ctx: *anyopaque, gpa: Allocator) ?api.ShiftRequest {
        _ = ctx;
        _ = gpa;
        return null;
    }

    fn askMovePosition(ctx: *anyopaque, indexes: []const usize) ?usize {
        _ = ctx;
        _ = indexes;
        return null;
    }

    fn getClipboard(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self = cast(ctx);
        const text = self.clipboard orelse return null;
        return gpa.dupe(u8, text) catch null;
    }

    fn setClipboard(ctx: *anyopaque, text: []const u8) void {
        _ = ctx;
        _ = text;
    }
};

/// The fixture plus the recording GUI and the log lines the commands emit.
const Harness = struct {
    f: Fixture,
    gui: RecordingGui = .{},
    log: LogLines = .{},

    fn init(self: *Harness) !void {
        self.gui = .{};
        self.log = .{};
        try self.f.init();
        self.f.api.gui.setImpl(self.gui.impl());
        try self.f.api.log.logged.connect(testing.allocator, &self.log, LogLines.onEntry);
        try cmd.registerCore(&self.f.api);
    }

    fn deinit(self: *Harness) void {
        // Let the queued log lines and thread jobs of the media streams run
        // before the API they point at goes away.
        var passes: usize = 0;
        while (passes < 4) : (passes += 1) _ = self.f.queue.drain();
        self.f.api.cmd.setReloadHook(null);
        self.f.api.log.logged.disconnect(&self.log, LogLines.onEntry);
        self.f.api.gui.setImpl(null);
        self.log.deinit();
        self.f.deinit();
        self.gui.deinit();
    }

    /// Runs a command line, asserting that it ran without problems.
    fn run(self: *Harness, cmdline: []const u8) !void {
        const ok = try self.f.api.cmd.runCmdlineSync(cmdline);
        if (!ok) {
            std.debug.print("command failed: {s}\n", .{cmdline});
            return error.CommandFailed;
        }
    }

    /// Runs a command line built with `std.fmt.allocPrint`.
    fn runFmt(self: *Harness, comptime layout: []const u8, args: anytype) !void {
        const cmdline = try std.fmt.allocPrint(testing.allocator, layout, args);
        defer testing.allocator.free(cmdline);
        try self.run(cmdline);
    }

    /// Runs a generated command line that must fail.
    fn runFailingFmt(self: *Harness, comptime layout: []const u8, args: anytype) !void {
        const cmdline = try std.fmt.allocPrint(testing.allocator, layout, args);
        defer testing.allocator.free(cmdline);
        try self.runFailing(cmdline);
    }

    /// Runs a command line that is expected to fail (disabled or canceled).
    fn runFailing(self: *Harness, cmdline: []const u8) !void {
        const ok = try self.f.api.cmd.runCmdlineSync(cmdline);
        try testing.expect(!ok);
    }

    fn lastLogLine(self: *Harness) []const u8 {
        if (self.log.items.items.len == 0) return "";
        return self.log.items.items[self.log.items.items.len - 1].text;
    }

    fn hasLogLine(self: *Harness, level: api.LogLevel, text: []const u8) bool {
        for (self.log.items.items) |entry| {
            if (entry.level == level and std.mem.eql(u8, entry.text, text)) return true;
        }
        return false;
    }
};

const LogLines = struct {
    gpa: Allocator = testing.allocator,
    items: std.ArrayListUnmanaged(Entry) = .empty,

    const Entry = struct { level: api.LogLevel, text: []u8 };

    fn onEntry(self: *LogLines, entry: api.LogEntry) void {
        const text = self.gpa.dupe(u8, entry.text) catch return;
        self.items.append(self.gpa, .{ .level = entry.level, .text = text }) catch
            self.gpa.free(text);
    }

    fn deinit(self: *LogLines) void {
        for (self.items.items) |entry| self.gpa.free(entry.text);
        self.items.deinit(self.gpa);
    }
};

/// Records the playback requests a command makes.
const PlaybackRecorder = struct {
    seeks: std.ArrayListUnmanaged(api.SeekRequest) = .empty,
    plays: std.ArrayListUnmanaged(api.PlayRequest) = .empty,

    fn onSeek(self: *PlaybackRecorder, request: api.SeekRequest) void {
        self.seeks.append(testing.allocator, request) catch {};
    }

    fn onPlay(self: *PlaybackRecorder, request: api.PlayRequest) void {
        self.plays.append(testing.allocator, request) catch {};
    }

    fn deinit(self: *PlaybackRecorder) void {
        self.seeks.deinit(testing.allocator);
        self.plays.deinit(testing.allocator);
    }
};

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

/// Loads an empty subtitles file so `needs_save` is false, then fills it with
/// events covering `0..2000 ms`.
fn loadTimeline(h: *Harness, dir: []const u8) ![]u8 {
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "timeline.ass" });
    errdefer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data =
        \\[Script Info]
        \\ScriptType: v4.00+
        \\
        \\[V4+ Styles]
        \\Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        \\Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H20202020,&H7F202020,1,0,0,0,100,100,0,0,1,3,0,2,20,20,20,1
        \\
        \\[Events]
        \\Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
        \\Dialogue: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,one
        \\Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,two
        \\
        ,
    });
    try h.f.api.subs.loadAss(path);
    return path;
}

fn tmpDirPath(dir: Io.Dir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

/// Copies `src/media/testdata/sample.mkv` into `dir` and returns its absolute
/// path (owned by the caller).
fn copySample(dir: Io.Dir) ![]u8 {
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "src/media/testdata/sample.mkv",
        testing.allocator,
        .limited(1 << 22),
    );
    defer testing.allocator.free(data);
    try dir.writeFile(testing.io, .{ .sub_path = "sample.mkv", .data = data });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = try dir.realPath(testing.io, &buffer);
    const tail = try std.fmt.bufPrint(buffer[base..], "/sample.mkv", .{});
    return testing.allocator.dupe(u8, buffer[0 .. base + tail.len]);
}

/// Waits (with a deadline) until `stream` finished loading.
fn waitLoaded(h: *Harness, stream: anytype) !void {
    var tries: usize = 0;
    while (tries < 10_000) : (tries += 1) {
        _ = h.f.queue.drain();
        if (stream.isReady() or stream.hasFailed()) return;
        Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return error.LoadTimeout;
}

// ---------------------------------------------------------------------------
// Audio view and selection
// ---------------------------------------------------------------------------

test "audio view and selection commands move the spectrogram" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const timeline = try loadTimeline(&h, dir);
    defer testing.allocator.free(timeline);

    const view = &h.f.api.audio_view;
    try testing.expectEqual(@as(i64, 2000), view.max);

    // The whole timeline is shown after loading.
    try testing.expectEqual(@as(i64, 0), view.view_start);
    try testing.expectEqual(@as(i64, 2000), view.view_end);

    // `audio-set-view -s 500ms -e 1500ms` narrows the window.
    try h.run("audio-set-view -s 500ms -e 1500ms --no-align");
    try testing.expectEqual(@as(i64, 500), view.view_start);
    try testing.expectEqual(@as(i64, 1500), view.view_end);

    // The `spectrogram-set-view` alias behaves the same.
    try h.run("spectrogram-set-view -e 1000ms --no-align");
    try testing.expectEqual(@as(i64, 500), view.view_start);
    try testing.expectEqual(@as(i64, 1000), view.view_end);

    // `audio-set-sel -s 0ms -e 250ms` sets the selection.
    try h.run("audio-set-sel -s 0ms -e 250ms --no-align");
    try testing.expectEqual(@as(i64, 0), view.selection_start);
    try testing.expectEqual(@as(i64, 250), view.selection_end);
    try h.run("audio-set-selection -e 500ms --no-align");
    try testing.expectEqual(@as(i64, 500), view.selection_end);

    // A reversed range is ordered; values outside the timeline are clipped.
    try h.run("audio-set-sel -s 1900ms -e 5000ms --no-align");
    try testing.expectEqual(@as(i64, 1900), view.selection_start);
    try testing.expectEqual(@as(i64, 2000), view.selection_end);

    // Zooming halves the window around its middle.
    view.view(0, 2000);
    try h.run("audio-zoom-view -d 0.5");
    try testing.expectEqual(@as(i64, 1000), view.viewSize());

    // Scrolling moves the window without resizing it.
    const before_size = view.viewSize();
    try h.run("audio-scroll-view -d 0.25");
    try testing.expectEqual(before_size, view.viewSize());
    try h.run("spectrogram-scroll-view -d=-0.25");

    // The commands are disabled while the spectrogram is hidden.
    h.gui.visible = false;
    try h.runFailing("audio-set-sel -s 0ms");
    try h.runFailing("audio-scroll-view -d 0.1");
    try h.runFailing("audio-zoom-view -d 1.1");
}

test "audio view commands report syntax errors" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    // The spectrogram is visible, so the command runs and fails on the
    // expression.
    try h.runFailing("audio-set-view -s bogus");
    try testing.expect(h.hasLogLine(.err, "problem running audio-set-view -s bogus:"));

    // `audio-set-view` does not require the spectrogram.
    h.gui.visible = false;
    try testing.expect(try h.f.api.cmd.runCmdlineSync("audio-set-view -s 1s"));
}

// ---------------------------------------------------------------------------
// Playback: seek, play-region, pause, mute, volume, speed
// ---------------------------------------------------------------------------

test "seek and play-region emit playback requests" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.f.api.playback.setState(.ready);

    var recorder: PlaybackRecorder = .{};
    defer recorder.deinit();
    try h.f.api.playback.request_seek.connect(testing.allocator, &recorder, PlaybackRecorder.onSeek);
    defer h.f.api.playback.request_seek.disconnect(&recorder, PlaybackRecorder.onSeek);
    try h.f.api.playback.request_playback.connect(testing.allocator, &recorder, PlaybackRecorder.onPlay);
    defer h.f.api.playback.request_playback.disconnect(&recorder, PlaybackRecorder.onPlay);

    try h.run("seek -p 1s");
    try testing.expectEqual(@as(usize, 1), recorder.seeks.items.len);
    try testing.expectEqual(@as(i64, 1000), recorder.seeks.items[0].pts);
    try testing.expect(!recorder.seeks.items[0].precise);
    // A plain `seek` unpauses: argparse gives `pause` the `False` default of
    // the `-P` action.
    try testing.expect(!h.f.api.playback.isPaused());

    try h.run("seek -p 2s --precise -P");
    try testing.expectEqual(@as(i64, 2000), recorder.seeks.items[1].pts);
    try testing.expect(recorder.seeks.items[1].precise);
    try testing.expect(h.f.api.playback.isPaused());

    try h.run("seek -p 3s -U");
    try testing.expectEqual(@as(i64, 3000), recorder.seeks.items[2].pts);
    try testing.expect(!h.f.api.playback.isPaused());

    // Seeking to the current position emits nothing.
    h.f.api.playback.current_pts = 3000;
    try h.run("seek -p 3s");
    try testing.expectEqual(@as(usize, 3), recorder.seeks.items.len);
    // Unary `-` is relative to the current position.
    try h.run("seek -p=-1s");
    try testing.expectEqual(@as(i64, 2000), recorder.seeks.items[3].pts);
    // Absolute zero clamps negative targets to zero.
    try h.run("seek -p 0ms");
    try testing.expectEqual(@as(i64, 0), recorder.seeks.items[4].pts);

    // `play-region` plays the given range, or just the start without `-e`.
    try h.run("play-region -s 1s -e 2s");
    try testing.expectEqual(@as(usize, 1), recorder.plays.items.len);
    try testing.expectEqual(@as(i64, 1000), recorder.plays.items[0].start);
    try testing.expectEqual(@as(?i64, 2000), recorder.plays.items[0].end);

    // Without `-s` the region starts at `cf`, the current frame.
    try h.run("play-region -e 3s");
    try testing.expectEqual(@as(i64, 3000), recorder.plays.items[1].start);
    try testing.expectEqual(@as(?i64, 3000), recorder.plays.items[1].end);

    // Disabled while the playback frontend is not ready.
    h.f.api.playback.setState(.not_ready);
    try h.runFailing("seek -p 1s");
    try h.runFailing("play-region -s 1s");
}

test "pause, mute, volume and playback speed follow the expressions" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const playback = &h.f.api.playback;

    // `pause` needs a ready frontend.
    try h.runFailing("pause toggle");
    playback.setState(.ready);

    try testing.expect(playback.isPaused());
    try h.run("pause toggle");
    try testing.expect(!playback.isPaused());
    try h.run("pause yes");
    try testing.expect(playback.isPaused());
    try h.run("pause 0");
    try testing.expect(!playback.isPaused());
    try h.run("pause enable");
    try testing.expect(playback.isPaused());

    // `mute` works without a frontend.
    try testing.expect(!playback.isMuted());
    try h.run("mute toggle");
    try testing.expect(playback.isMuted());
    try h.run("mute off");
    try testing.expect(!playback.isMuted());
    try h.run("mute y");
    try testing.expect(playback.isMuted());

    // A bad operation is rejected by the parser.
    try testing.expectError(error.BadInvocation, h.f.api.cmd.runCmdlineSync("mute maybe"));

    // `set-volume` evaluates the expression with the current value.
    try testing.expectEqual(@as(f64, 100), playback.getVolume());
    try h.run("set-volume {}-40");
    try testing.expectEqual(@as(f64, 60), playback.getVolume());
    try h.run("set-volume {}/3");
    try testing.expectEqual(@as(f64, 20), playback.getVolume());
    try h.run("set-volume {}+1000");
    try testing.expectEqual(@as(f64, 200), playback.getVolume()); // clamped

    // `set-playback-speed` does the same and clamps to 0.1…10.
    try testing.expectEqual(@as(f64, 1), playback.playbackSpeed());
    try h.run("set-playback-speed {}-0.5");
    try testing.expectEqual(@as(f64, 0.5), playback.playbackSpeed());
    try h.run("set-playback-speed {}+0.1");
    try testing.expectEqual(@as(f64, 0.6), playback.playbackSpeed());
    try h.run("set-playback-speed 100");
    try testing.expectEqual(@as(f64, 10), playback.playbackSpeed());
    try h.run("set-playback-speed 0");
    try testing.expectEqual(@as(f64, 0.1), playback.playbackSpeed());

    try h.runFailing("set-volume {}+");
    try h.runFailing("set-playback-speed nope");
}

test "video pan and zoom evaluate their expressions" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const view = &h.f.api.video_view;

    try h.run("video-zoom {}+2");
    try testing.expectEqual(@as(f64, 2), view.zoom);
    try h.run("video-zoom {}/2");
    try testing.expectEqual(@as(f64, 1), view.zoom);

    try h.run("video-pan {}+0.5 {}-0.25");
    try testing.expectEqual(@as(f64, 0.5), view.panX());
    try testing.expectEqual(@as(f64, -0.25), view.panY());

    // Hidden video container: both commands are unavailable.
    h.gui.visible = false;
    try h.runFailing("video-zoom {}+1");
    try h.runFailing("video-pan {} {}");
}

// ---------------------------------------------------------------------------
// Widgets, views, themes, quit, noop, reload-cmds
// ---------------------------------------------------------------------------

test "widget, view and theme commands talk to the GUI" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    // The recording GUI reports every widget as visible.
    try h.run("focus-widget text-editor -s");
    try testing.expectEqual(api.TargetWidget.text_editor, h.gui.focused.?);
    try testing.expect(h.gui.focus_select);

    // An unknown widget is a parse error (argparse choices).
    try testing.expectError(error.BadInvocation, h.f.api.cmd.runCmdlineSync("focus-widget notes-editor"));

    try h.run("show-widget status");
    try testing.expectEqual(@as(usize, 1), h.gui.widget_modes.items.len);
    try testing.expectEqual(api.ShowMode.toggle, h.gui.widget_modes.items[0].mode);
    try h.run("show-widget status -m hide");
    try testing.expectEqual(api.ShowMode.hide, h.gui.widget_modes.items[1].mode);

    try h.run("show-view audio");
    try testing.expectEqual(api.View.audio, h.gui.view.?);
    try h.run("show-view subs");
    try testing.expectEqual(api.View.subs, h.gui.view.?);

    try h.run("set-theme dark");
    try testing.expectEqualStrings("dark", h.gui.theme.?);
    try h.run("set-theme system-light");
    try testing.expectEqualStrings("system-light", h.gui.theme.?);

    // `quit` raises the application-level request, confirmed: the command
    // itself dealt with the (absent) unsaved changes.
    var quit_requests: usize = 0;
    const Counter = struct {
        fn onQuit(counter: *usize, request: api.gui.QuitRequest) void {
            if (request.confirmed) counter.* += 1;
        }
    };
    try h.f.api.gui.request_quit.connect(testing.allocator, &quit_requests, Counter.onQuit);
    defer h.f.api.gui.request_quit.disconnect(&quit_requests, Counter.onQuit);
    try h.run("quit");
    try testing.expectEqual(@as(usize, 1), quit_requests);

    // `noop` is silent and does nothing.
    try h.run("noop");
    try testing.expect(!h.hasLogLine(.cmd_echo, "noop"));
}

test "reload-cmds re-registers the core commands" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const Hook = struct {
        fn reload(ctx: *anyopaque) anyerror!void {
            const a: *api.Api = @ptrCast(@alignCast(ctx));
            try cmd.registerCore(a);
        }
    };
    h.f.api.cmd.setReloadHook(.{ .ctx = &h.f.api, .call = Hook.reload });

    try testing.expect(h.f.api.cmd.get("noop") != null);
    try h.run("reload-cmds");
    try testing.expect(h.f.api.cmd.get("noop") != null);
    try h.run("help");
}

// ---------------------------------------------------------------------------
// Undo and redo
// ---------------------------------------------------------------------------

test "undo and redo restore the audio selection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const timeline = try loadTimeline(&h, dir);
    defer testing.allocator.free(timeline);

    // Loading the file pushed the initial state.
    try testing.expect(!h.f.api.undo.hasUndo());
    try h.runFailing("undo");

    // An undoable subtitle edit: the audio selection is not part of the undo
    // state, so it would not create a stack entry.
    const first = h.f.api.subs.events().get(0);
    try testing.expectEqualStrings("one", first.text);
    {
        var capture = h.f.api.undo.capture();
        defer _ = capture.end();
        try first.setText("changed");
    }
    try testing.expect(h.f.api.undo.hasUndo());

    try h.run("undo");
    try testing.expectEqualStrings("one", h.f.api.subs.events().get(0).text);
    try testing.expect(h.f.api.undo.hasRedo());

    try h.run("redo");
    try testing.expectEqualStrings("changed", h.f.api.subs.events().get(0).text);
}

// ---------------------------------------------------------------------------
// File operations
// ---------------------------------------------------------------------------

test "new, open, save, save-as and reopen work on real files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const first = try loadTimeline(&h, dir);
    defer testing.allocator.free(first);
    try testing.expectEqual(@as(usize, 2), h.f.api.subs.events().len());
    try testing.expectEqualStrings(first, h.f.api.subs.path.?);

    // `new` unloads the file without asking (nothing to save).
    try h.run("new");
    try testing.expectEqual(@as(?[]const u8, null), h.f.api.subs.path);
    try testing.expectEqual(@as(usize, 0), h.f.api.subs.events().len());

    // `open -p` loads a file and logs it.
    try h.runFmt("open -p {s}", .{first});
    try testing.expectEqualStrings(first, h.f.api.subs.path.?);
    const opened_line = try std.fmt.allocPrint(testing.allocator, "opened {s}", .{first});
    defer testing.allocator.free(opened_line);
    try testing.expect(h.hasLogLine(.info, opened_line));

    // `open` with a missing path reports the Python message.
    try h.runFailing("open -p /definitely/not/here.ass");
    try testing.expect(h.hasLogLine(.err, "file \"/definitely/not/here.ass\" does not exist"));

    // `save` writes to the known path.
    try h.f.api.subs.events().get(0).setText("changed");
    try h.run("save");
    const saved_first = try std.fmt.allocPrint(testing.allocator, "saved subtitles to {s}", .{first});
    defer testing.allocator.free(saved_first);
    try testing.expect(h.hasLogLine(.info, saved_first));

    // `save-as -p` writes elsewhere and remembers the new path.
    const second = try std.fs.path.join(testing.allocator, &.{ dir, "copy.ass" });
    defer testing.allocator.free(second);
    try h.runFmt("save-as -p {s}", .{second});
    try testing.expectEqualStrings(second, h.f.api.subs.path.?);
    try tmp.dir.access(testing.io, "copy.ass", .{});
    const saved_second = try std.fmt.allocPrint(testing.allocator, "saved subtitles to {s}", .{second});
    defer testing.allocator.free(saved_second);
    try testing.expect(h.hasLogLine(.info, saved_second));

    // `reopen` (and its `reload` alias) reloads from disk; the text written by
    // `save` survives.
    try h.run("reopen");
    const reloaded = try std.fmt.allocPrint(testing.allocator, "reloaded {s}", .{second});
    defer testing.allocator.free(reloaded);
    try testing.expect(h.hasLogLine(.info, reloaded));
    try testing.expectEqualStrings("changed", h.f.api.subs.events().get(0).text);
    try h.run("reload");
    try testing.expectEqualStrings("changed", h.f.api.subs.events().get(0).text);

    // `reopen` is disabled without a path.
    try h.run("new");
    try h.runFailing("reopen");
}

test "save asks for a path when the file was never saved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const target = try std.fs.path.join(testing.allocator, &.{ dir, "prompted.ass" });
    defer testing.allocator.free(target);

    // Nothing to save yet: the save dialog is dismissed, so `save` cancels.
    h.gui.save_path = null;
    try h.runFailing("save");
    try testing.expect(h.hasLogLine(.warning, "canceled"));

    h.gui.save_path = target;
    try h.run("save");
    try tmp.dir.access(testing.io, "prompted.ass", .{});
    try testing.expectEqualStrings(target, h.f.api.subs.path.?);
}

// ---------------------------------------------------------------------------
// Media streams
// ---------------------------------------------------------------------------

test "video streams load, list, switch, cycle and unload" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const sample = try copySample(tmp.dir);
    defer testing.allocator.free(sample);

    // Without a stream, `list-video` warns.
    try h.run("list-video");
    try testing.expect(h.hasLogLine(.warning, "no loaded video streams"));

    // `load-video` loads the sample, then asks whether to use it as audio.
    h.gui.box_answer = .yes;
    try h.runFmt("load-video -p {s}", .{sample});
    try testing.expectEqual(@as(usize, 1), h.f.api.video.streams().len);
    try testing.expect(h.f.api.video.hasCurrentStream());
    try testing.expectEqual(@as(usize, 1), h.f.api.audio.streams().len);
    try testing.expectEqualStrings(
        "Do you want to use this video file as the audio source?",
        h.gui.box_text.?,
    );

    const video = h.f.api.video.currentStream() catch unreachable;
    try waitLoaded(&h, video);
    try testing.expect(video.isReady());

    // The path is remembered in the ASS file.
    const video_paths = try h.f.api.subs.rememberedVideoPaths(testing.allocator);
    defer api.SubtitlesApi.freePaths(testing.allocator, video_paths);
    try testing.expectEqual(@as(usize, 1), video_paths.len);

    // Loading the same file twice is a no-op.
    try h.runFmt("load-video -p {s}", .{sample});
    try testing.expectEqual(@as(usize, 1), h.f.api.video.streams().len);

    // `list-video` marks the current stream.
    try h.run("list-video");
    const expected_line = try tryVideoLine(h.f.api.video.streams()[0], 0, true);
    defer testing.allocator.free(expected_line);
    try testing.expect(h.hasLogLine(.info, expected_line));
    // `list-audio` prints the delay.
    try h.run("list-audio");

    // `set-audio-delay` applies to the current audio stream.
    try h.run("set-audio-delay 250");
    try testing.expectEqual(@as(i64, 250), (h.f.api.audio.currentStream() catch unreachable).delay());
    try h.run("set-audio-delay -100");
    try testing.expectEqual(@as(i64, -100), (h.f.api.audio.currentStream() catch unreachable).delay());

    // `switch-video` and `switch-audio` validate the index.
    try h.run("switch-video 0");
    try h.runFailing("switch-video 5");
    try h.run("switch-audio 0");
    try h.runFailing("switch-audio 5");

    // Cycling with a single stream keeps it.
    try h.run("cycle-video");
    try h.run("cycle-audio");
    try testing.expectEqualStrings(sample, (h.f.api.video.currentStream() catch unreachable).path);

    try h.run("unload-video");
    try testing.expectEqual(@as(usize, 0), h.f.api.video.streams().len);
    try h.run("list-video");
    try h.run("unload-audio");
    try testing.expectEqual(@as(usize, 0), h.f.api.audio.streams().len);
    try h.runFailing("set-audio-delay 100");
}

/// The line `list-video` logs for `stream`.
fn tryVideoLine(stream: *api.VideoStream, index: usize, current: bool) ![]u8 {
    const marker: []const u8 = if (current) "X" else " ";
    return std.fmt.allocPrint(
        testing.allocator,
        "{s} {d}. {d} {s} ",
        .{ marker, index, stream.uid, stream.path },
    );
}

test "load-video without the audio prompt only loads the video" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const sample = try copySample(tmp.dir);
    defer testing.allocator.free(sample);

    h.gui.box_answer = .no;
    try h.runFmt("load-video -p {s}", .{sample});
    try testing.expectEqual(@as(usize, 1), h.f.api.video.streams().len);
    try testing.expectEqual(@as(usize, 0), h.f.api.audio.streams().len);
    try waitLoaded(&h, h.f.api.video.streams()[0]);

    // `load-audio` adds the audio side separately.
    try h.runFmt("load-audio -p {s}", .{sample});
    try testing.expectEqual(@as(usize, 1), h.f.api.audio.streams().len);
    try waitLoaded(&h, h.f.api.audio.streams()[0]);
}

test "save-audio-sample writes a WAV file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const sample = try copySample(tmp.dir);
    defer testing.allocator.free(sample);

    // Disabled without an audio stream.
    try h.runFailingFmt("save-audio-sample -p {s}/empty.wav", .{dir});

    try h.runFmt("load-audio -p {s}", .{sample});
    const audio = h.f.api.audio.currentStream() catch unreachable;
    try waitLoaded(&h, audio);
    try testing.expect(audio.isReady());

    const target = try std.fs.path.join(testing.allocator, &.{ dir, "sample.wav" });
    defer testing.allocator.free(target);
    try h.runFmt("save-audio-sample -s 0ms -e 1s -p {s}", .{target});
    try tmp.dir.access(testing.io, "sample.wav", .{});
    const audio_saved = try std.fmt.allocPrint(testing.allocator, "saved audio sample to {s}", .{target});
    defer testing.allocator.free(audio_saved);
    try testing.expect(h.hasLogLine(.info, audio_saved));

    const bytes = try tmp.dir.readFileAlloc(testing.io, "sample.wav", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len > 44);
    try testing.expectEqualStrings("RIFF", bytes[0..4]);
    try testing.expectEqualStrings("WAVE", bytes[8..12]);
}

test "save-screenshot writes a PNG file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const sample = try copySample(tmp.dir);
    defer testing.allocator.free(sample);

    // Disabled without a video stream.
    try h.runFailingFmt("save-screenshot -p {s}/empty.png", .{dir});

    try h.runFmt("load-video -p {s}", .{sample});
    const video = h.f.api.video.currentStream() catch unreachable;
    try waitLoaded(&h, video);
    try testing.expect(video.isReady());

    const target = try std.fs.path.join(testing.allocator, &.{ dir, "shot.png" });
    defer testing.allocator.free(target);
    try h.runFmt("save-screenshot --pts 0ms -p {s}", .{target});
    try tmp.dir.access(testing.io, "shot.png", .{});
    const shot_saved = try std.fmt.allocPrint(testing.allocator, "saved screenshot to {s}", .{target});
    defer testing.allocator.free(shot_saved);
    try testing.expect(h.hasLogLine(.info, shot_saved));

    // A scaled screenshot keeps the aspect ratio.
    const small = try std.fs.path.join(testing.allocator, &.{ dir, "small.png" });
    defer testing.allocator.free(small);
    try h.runFmt("save-screenshot --pts 0ms --width 32 -p {s}", .{small});
    const bytes = try tmp.dir.readFileAlloc(testing.io, "small.png", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    // PNG signature followed by the IHDR width/height (big endian).
    try testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a }, bytes[0..8]);
    try testing.expectEqual(@as(u32, 32), std.mem.readInt(u32, bytes[16..20], .big));
    try testing.expectEqual(@as(u32, 24), std.mem.readInt(u32, bytes[20..24], .big));
}

test "audio-levels, audio-speech, sub-check-timing and render-audio run end to end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer testing.allocator.free(dir);

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const sample = try copySample(tmp.dir);
    defer testing.allocator.free(sample);

    // Unavailable before audio is loaded.
    try h.runFailing("audio-speech -s 0ms -e +1s");
    try h.runFailingFmt("render-audio -s 0ms -e +1s -p {s}/none.png", .{dir});
    try h.runFailing("sub-check-timing");

    try h.runFmt("load-video -p {s} --audio", .{sample});
    const video = h.f.api.video.currentStream() catch unreachable;
    const audio = h.f.api.audio.currentStream() catch unreachable;
    try waitLoaded(&h, video);
    try waitLoaded(&h, audio);

    try h.run("sub-insert --at 100ms --duration 700ms --text Hello");

    // Both -s/-e (+N relative) and --from/--to work across audio commands.
    try h.run("audio-levels -s 0ms -e +500ms --step 50ms --channel mix");
    try h.run("audio-levels --from 0ms --to +500ms --step 50ms --channel auto");
    try h.run("audio-speech -s 0ms -e +1s --channel auto --noise");
    try h.run("audio-speech --from 0ms --to +1s --channel center --threshold 4");
    try h.run("sub-check-timing --all --channel auto");

    // Validation errors on bad arguments.
    try testing.expectError(error.BadInvocation, h.f.api.cmd.runCmdlineSync("audio-speech -s 0ms -e +1s --channel invalid"));
    try h.runFailingFmt("render-audio -s 0ms -e +50ms -p {s}/short.png", .{dir});
    try h.runFailingFmt("render-audio -s 0ms -e +61s -p {s}/long.png", .{dir});

    const png_path = try std.fs.path.join(testing.allocator, &.{ dir, "audio.png" });
    defer testing.allocator.free(png_path);
    try h.runFmt("render-audio -s 0ms -e +1s --width 600 --speech --mark 500 -p {s}", .{png_path});
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.lastLogLine(), .{});
        defer parsed.deinit();
    }

    const bytes = try tmp.dir.readFileAlloc(testing.io, "audio.png", testing.allocator, .limited(1 << 22));
    defer testing.allocator.free(bytes);
    const img = try media.png.decode(testing.allocator, bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 600), img.width);
    try testing.expect(img.height > 400);

    // Regression check: cyan --mark line at 500 ms (x = 300) stays visible
    // even at the bottom speech lane (drawn after stretches, never buried).
    const mark_x: usize = 300;
    const bottom_y: usize = img.height - 6;
    const off = (bottom_y * img.width + mark_x) * img.channels;
    try testing.expectEqual(@as(u8, 0), img.pixels[off]);
    try testing.expectEqual(@as(u8, 240), img.pixels[off + 1]);
    try testing.expectEqual(@as(u8, 240), img.pixels[off + 2]);

    // Regression test for duplicate `"kind"` JSON key when a window contains an
    // unvoiced centre-dominant vocal burst (`U1` anchor): 2 s stereo WAV with
    // identical L=R noise burst (high mid/side center_ratio, unvoiced).
    const vocal_wav = try writeStereoVocalWav(tmp.dir, dir);
    defer testing.allocator.free(vocal_wav);
    try h.runFmt("load-audio -p {s}", .{vocal_wav});
    const vocal_audio = h.f.api.audio.currentStream() catch unreachable;
    try waitLoaded(&h, vocal_audio);
    const vocal_png = try std.fs.path.join(testing.allocator, &.{ dir, "vocal.png" });
    defer testing.allocator.free(vocal_png);
    try h.runFmt("render-audio -s 0ms -e +2s --width 600 --speech -p {s}", .{vocal_png});
    const parsed_vocal = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.lastLogLine(), .{});
    defer parsed_vocal.deinit();
    const anchors = parsed_vocal.value.object.get("anchors").?.array.items;
    var saw_vocal_anchor = false;
    for (anchors) |item| {
        if (std.mem.eql(u8, item.object.get("kind").?.string, "vocal")) saw_vocal_anchor = true;
    }
    try testing.expect(saw_vocal_anchor);
}

/// Writes a 2 s 16 kHz stereo 16-bit WAV with quiet background and a loud
/// centre-panned (L == R) unvoiced vocal-band burst at 0.8..1.2 s.
fn writeStereoVocalWav(tmp_dir: Io.Dir, dir: []const u8) ![]u8 {
    const rate: u32 = 16000;
    const frames: usize = rate * 2;
    const data_bytes: u32 = @intCast(frames * 2 * 2);
    const total = 44 + data_bytes;
    const buf = try testing.allocator.alloc(u8, total);
    defer testing.allocator.free(buf);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], total - 8, .little);
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, buf[22..24], 2, .little); // stereo
    std.mem.writeInt(u32, buf[24..28], rate, .little);
    std.mem.writeInt(u32, buf[28..32], rate * 4, .little);
    std.mem.writeInt(u16, buf[32..34], 4, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_bytes, .little);

    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    var bp = media.speech.Bandpass.init(rate);
    for (0..frames) |n| {
        const bg_l = (rng.float(f32) * 2 - 1) * 0.002;
        const bg_r = (rng.float(f32) * 2 - 1) * 0.002;
        var burst: f32 = 0;
        if (n >= rate * 60 / 100 and n < rate * 90 / 100) {
            // Modulated envelope so the burst passes the syllabic modulation gate.
            const env: f32 = if ((n / (rate / 20)) % 2 == 0) 0.50 else 0.12;
            burst = bp.step((rng.float(f32) * 2 - 1) * env);
        }
        const l: i16 = @intFromFloat(std.math.clamp(bg_l + burst, -1.0, 1.0) * 32000.0);
        const r: i16 = @intFromFloat(std.math.clamp(bg_r + burst, -1.0, 1.0) * 32000.0);
        const off = 44 + n * 4;
        std.mem.writeInt(i16, buf[off..][0..2], l, .little);
        std.mem.writeInt(i16, buf[off + 2 ..][0..2], r, .little);
    }
    try tmp_dir.writeFile(testing.io, .{ .sub_path = "vocal.wav", .data = buf });
    return std.fs.path.join(testing.allocator, &.{ dir, "vocal.wav" });
}

// ---------------------------------------------------------------------------
// Help and the dialogs
// ---------------------------------------------------------------------------

test "help lists the commands and explains a single one" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    try h.run("help");
    try testing.expect(h.hasLogLine(.info, "available core commands:"));
    try testing.expect(h.hasLogLine(.info, "- help: lists available commands"));
    try testing.expect(h.hasLogLine(.info, "- noop: does nothing"));
    // No user commands were registered.
    var has_user_section = false;
    for (h.log.items.items) |entry| {
        if (std.mem.eql(u8, entry.text, "available user commands:")) has_user_section = true;
    }
    try testing.expect(!has_user_section);

    h.log.deinit();
    h.log = .{};

    try h.run("help audio-set-sel");
    try testing.expect(h.hasLogLine(.info, "audio-set-sel"));
    try testing.expect(h.hasLogLine(.info, "(aliases: audio-set-selection, spectrogram-set-sel, spectrogram-set-selection)"));
    try testing.expect(h.hasLogLine(.info, "Sets the spectrogram selection."));
    try testing.expect(h.hasLogLine(.info, ""));
    try testing.expect(h.hasLogLine(.info, "Usage: audio-set-sel [-s|--start=…] [-e|--end=…] [--no-align]"));

    h.log.deinit();
    h.log = .{};
    try h.run("help noop");
    try testing.expect(h.hasLogLine(.info, "Does nothing."));

    // An unknown command is an error, not a crash.
    try h.run("help nope");
    try testing.expect(h.hasLogLine(.err, "no command named \"nope\""));
}

test "dialog commands delegate to the GUI" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    try h.run("file-properties");
    try h.run("manage-styles");
    try testing.expectEqual(@as(usize, 2), h.gui.dialogs);

    // `spell-check` needs a selection.
    try h.runFailing("spell-check");
    try h.f.api.subs.setSelectedIndexes(&.{});

    try h.run("search");
    try testing.expectEqual(@as(?bool, false), h.gui.search_replace);
    try h.run("search-and-replace");
    try testing.expectEqual(@as(?bool, true), h.gui.search_replace);

    // `search-repeat` needs a search history; the parser enforces the group.
    try h.runFailing("search-repeat --above");
    try testing.expectError(error.BadInvocation, h.f.api.cmd.runCmdlineSync("search-repeat"));

    // With a history entry it repeats the search in the given direction.
    const history_value = h.f.api.cfg.opt.lookup("search.history").?;
    history_value.* = try cfg.yaml.parse(
        testing.allocator,
        "- x\n",
        null,
    );

    try h.run("search-repeat --above");
    try testing.expectEqual(@as(?bool, true), h.gui.search_repeat_reverse);
    try h.run("search-again --below");
    try testing.expectEqual(@as(?bool, false), h.gui.search_repeat_reverse);
}

test "stream index parsing rejects non-numbers" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.runFailing("switch-video abc");
    try h.runFailing("switch-audio -1");
    try h.runFailing("set-audio-delay abc");
}

test "video-cuts, render-video and sub-check-timing --video run end to end" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);

    // Without video loaded, video commands and `--video` fail cleanly.
    try h.runFailing("video-cuts");
    try h.runFailingFmt("render-video -s 0ms -e +1s -p {s}/none.png", .{dir});

    const sample = try copySample(tmp.dir);
    defer testing.allocator.free(sample);
    try h.runFmt("load-video -p {s} --audio", .{sample});
    const video = h.f.api.video.currentStream() catch unreachable;
    const audio = h.f.api.audio.currentStream() catch unreachable;
    try waitLoaded(&h, video);
    try waitLoaded(&h, audio);

    try h.run("sub-insert --at 100ms --duration 800ms --text 'First line'");
    try h.run("sub-insert --at 1000ms --duration 800ms --text 'Second line'");

    // `video-cuts` succeeds and populates the session cut cache.
    try h.run("video-cuts -s 0ms -e +1800ms");
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.lastLogLine(), .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("cuts") != null);
        try testing.expect(parsed.value.object.get("fps").?.float > 20.0);
    }
    // Second narrower call hits the session cache.
    try h.run("video-cuts -s 200ms -e +800ms");

    // Validation errors on bad arguments.
    try h.runFailing("video-cuts -s 1000ms -e 500ms");
    try h.runFailing("video-cuts --threshold 0.99");
    try h.runFailingFmt("render-video -s 0ms -e +50ms -p {s}/short.png", .{dir});
    try h.runFailingFmt("render-video -s 0ms -e +61s -p {s}/long.png", .{dir});
    try h.runFailingFmt("render-video -s 0ms -e +1s --crop 0.1,0.2 -p {s}/badcrop.png", .{dir});

    // Full-frame contact sheet: 4×2 of 160×120 (sample.mkv is 64×48 = 4:3).
    const strip_path = try std.fs.path.join(testing.allocator, &.{ dir, "strip.png" });
    defer testing.allocator.free(strip_path);
    try h.runFmt("render-video -s 0ms -e +1500ms --frames 8 --cols 4 --tile-width 160 -p {s}", .{strip_path});
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.lastLogLine(), .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(usize, 8), parsed.value.object.get("tiles").?.array.items.len);
        try testing.expect(parsed.value.object.get("motion_boxes") != null);
    }
    {
        const bytes = try tmp.dir.readFileAlloc(testing.io, "strip.png", testing.allocator, .limited(1 << 22));
        defer testing.allocator.free(bytes);
        const img = try media.png.decode(testing.allocator, bytes);
        defer img.deinit(testing.allocator);
        // 4 * 160 + 3 * 2 = 646, 2 * 120 + 1 * 2 = 242.
        try testing.expectEqual(@as(u32, 646), img.width);
        try testing.expectEqual(@as(u32, 242), img.height);
    }

    // Native-resolution `--crop` + explicit `--times`.
    const crop_path = try std.fs.path.join(testing.allocator, &.{ dir, "crop.png" });
    defer testing.allocator.free(crop_path);
    try h.runFmt("render-video --times 100,500,900,1300 --cols 2 --tile-width 160 --crop 0.2,0.2,0.5,0.5 -p {s}", .{crop_path});
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.lastLogLine(), .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(usize, 4), parsed.value.object.get("tiles").?.array.items.len);
        try testing.expect(parsed.value.object.get("crop") != null);
    }

    // `sub-check-timing --video` adds `video_cuts` alongside audio timing checks.
    try h.run("sub-check-timing --all --video");
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, h.lastLogLine(), .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("video_cuts") != null);
        try testing.expectEqual(@as(usize, 2), parsed.value.object.get("lines").?.array.items.len);
    }
}
