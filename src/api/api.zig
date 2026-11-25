//! Core API: groups every sub-API (port of `bubblesub/api/api.py`).
//!
//! Wiring is identical to the Python constructor: loading subtitles unloads
//! every stream and loads the media paths remembered in the ASS file, and
//! `gui.terminated` unloads the streams and empties the command registry.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cfg = @import("cfg");
const util = @import("util");

const log_mod = @import("log.zig");
const subs_mod = @import("subs.zig");
const undo_mod = @import("undo.zig");
const threading_mod = @import("threading.zig");
const playback_mod = @import("playback.zig");
const audio_view_mod = @import("audio_view.zig");
const video_view_mod = @import("video_view.zig");
const gui_mod = @import("gui.zig");
const cmd_mod = @import("cmd.zig");
const SpellSession = @import("spell_session.zig").SpellSession;
const audio_mod = @import("audio.zig");
const video_mod = @import("video.zig");

pub const LogApi = log_mod.LogApi;
pub const LogLevel = log_mod.LogLevel;
pub const LogEntry = log_mod.LogEntry;
pub const SubtitlesApi = subs_mod.SubtitlesApi;
pub const SelectionChange = subs_mod.SelectionChange;
pub const UndoApi = undo_mod.UndoApi;
pub const ThreadingApi = threading_mod.ThreadingApi;
pub const QueueWorker = threading_mod.QueueWorker;
pub const PlaybackApi = playback_mod.PlaybackApi;
pub const PlaybackState = playback_mod.State;
pub const AudioViewApi = audio_view_mod.AudioViewApi;
pub const VideoViewApi = video_view_mod.VideoViewApi;
pub const GuiApi = gui_mod.GuiApi;
pub const TargetWidget = gui_mod.TargetWidget;
pub const View = gui_mod.View;
pub const ShowMode = gui_mod.ShowMode;
pub const MessageButton = gui_mod.MessageButton;
pub const FileFilter = gui_mod.FileFilter;
pub const TimeJumpRequest = gui_mod.TimeJumpRequest;
pub const TimeJumpResult = gui_mod.TimeJumpResult;
pub const ShiftRequest = gui_mod.ShiftRequest;
pub const CommandApi = cmd_mod.CommandApi;

/// Command line arguments (`__main__.py:parse_args`).
pub const CliArgs = struct {
    /// File to open at startup.
    file: ?[]const u8 = null,
    no_config: bool = false,
    no_video: bool = false,
    wipe_cache: bool = false,
    /// Run without GTK: the session is driven through `bubblesub-cli` only.
    headless: bool = false,
    /// Session name for the control socket (`null`: derived from the mode).
    name: ?[]const u8 = null,
    /// Headless only: leave the terminal session and log to a file.
    detach: bool = false,
    /// Do not load the video and audio files the subtitles remember.
    no_media: bool = false,
    /// Do not start the control server.
    no_control: bool = false,
};

/// How the program runs; reported by the `state` command.
pub const SessionMode = enum {
    /// Embedded without a frontend (tests, tools).
    none,
    gui,
    headless,

    pub fn name(self: SessionMode) []const u8 {
        return @tagName(self);
    }
};

/// The control session this process serves (see `src/control`).
pub const SessionInfo = struct {
    mode: SessionMode = .none,
    /// Name of the control socket; empty without a control server.
    name: []const u8 = "",
    pid: i64 = 0,
};

/// Everything `Api.init` needs.
pub const InitOptions = struct {
    gpa: Allocator,
    io: Io,
    args: CliArgs,
    cfg: *cfg.Config,
    /// UI: `g_idle_add`; tests: `util.QueueDispatcher`.
    dispatcher: util.Dispatcher,
    /// `$XDG_CACHE_HOME/bubblesub`; `null` disables caching.
    cache_dir: ?[]const u8,
};

/// Core class grouping all descendant APIs.
///
/// Sub-APIs keep pointers into the object, so an `Api` must not move after
/// `init` (allocate it on the heap or in a long-lived frame).
pub const Api = struct {
    gpa: Allocator,
    io: Io,
    args: CliArgs,
    cfg: *cfg.Config,
    dispatcher: util.Dispatcher,
    cache_dir: ?[]const u8,

    log: LogApi,
    subs: SubtitlesApi,
    undo: UndoApi,
    threading: ThreadingApi,
    video: video_mod.VideoApi,
    audio: audio_mod.AudioApi,
    playback: PlaybackApi,
    audio_view: AudioViewApi,
    video_view: VideoViewApi,
    gui: GuiApi,
    cmd: cmd_mod.CommandApi,
    /// Filled in by the program once its control server runs; the strings
    /// are owned by the program.
    session: SessionInfo = .{},
    /// The spell checker of the spell commands, kept for the session.
    spell: SpellSession,

    /// Initializes every sub-API in place. `self` must be `undefined` or
    /// uninitialized; call `deinit` to release everything.
    pub fn init(self: *Api, opts: InitOptions) !void {
        self.* = .{
            .gpa = opts.gpa,
            .io = opts.io,
            .args = opts.args,
            .cfg = opts.cfg,
            .dispatcher = opts.dispatcher,
            .cache_dir = opts.cache_dir,
            .log = undefined,
            .subs = undefined,
            .undo = undefined,
            .threading = undefined,
            .video = undefined,
            .audio = undefined,
            .playback = undefined,
            .audio_view = undefined,
            .video_view = undefined,
            .gui = undefined,
            .cmd = undefined,
            .spell = .{ .gpa = opts.gpa },
        };

        self.log.init(self.gpa, self.io, self.cfg, self.dispatcher);
        errdefer self.log.deinit();

        try self.subs.init(self.gpa, self.io, self.cfg);
        errdefer self.subs.deinit();

        try self.undo.init(self.gpa, self.cfg, &self.subs);
        errdefer self.undo.deinit();

        self.threading.init(self.gpa, self.io, &self.log, self.dispatcher);
        errdefer self.threading.deinit();

        self.video.init(self.gpa, .{
            .io = self.io,
            .log = &self.log,
            .threading = &self.threading,
            .subs = &self.subs,
            .cache_dir = self.cache_dir,
        });
        errdefer self.video.deinit();

        self.audio.init(self.gpa, .{
            .io = self.io,
            .log = &self.log,
            .threading = &self.threading,
            .cache_dir = self.cache_dir,
        });
        errdefer self.audio.deinit();

        self.playback.init(&self.log, &self.subs, &self.video, &self.audio);
        errdefer self.playback.deinit();

        try self.audio_view.init(&self.subs, &self.audio, &self.video);
        errdefer self.audio_view.deinit();

        try self.video_view.init(&self.subs);
        errdefer self.video_view.deinit();

        self.gui.init(self.gpa, &self.log, &self.subs, &self.undo);
        errdefer self.gui.deinit();

        try self.cmd.init(self.gpa, self.io, self, &self.log);
        errdefer self.cmd.deinit();

        // api.py wiring.
        try self.gui.terminated.connect(self.gpa, &self.audio, audio_mod.AudioApi.unloadAllStreams);
        errdefer self.gui.terminated.disconnect(&self.audio, audio_mod.AudioApi.unloadAllStreams);
        try self.gui.terminated.connect(self.gpa, &self.video, video_mod.VideoApi.unloadAllStreams);
        errdefer self.gui.terminated.disconnect(&self.video, video_mod.VideoApi.unloadAllStreams);
        try self.gui.terminated.connect(self.gpa, &self.cmd, cmd_mod.CommandApi.unload);
        errdefer self.gui.terminated.disconnect(&self.cmd, cmd_mod.CommandApi.unload);
        try self.subs.loaded.connect(self.gpa, self, Api.onSubsLoad);
        errdefer self.subs.loaded.disconnect(self, Api.onSubsLoad);
    }

    /// Unloads the streams, stops the workers and frees everything.
    pub fn deinit(self: *Api) void {
        // The UI does this on `gui.terminated`; doing it here as well makes
        // teardown complete even when the GUI never got that far.
        self.video.unloadAllStreams();
        self.audio.unloadAllStreams();

        self.subs.loaded.disconnect(self, Api.onSubsLoad);
        self.gui.terminated.disconnect(&self.cmd, cmd_mod.CommandApi.unload);
        self.gui.terminated.disconnect(&self.video, video_mod.VideoApi.unloadAllStreams);
        self.gui.terminated.disconnect(&self.audio, audio_mod.AudioApi.unloadAllStreams);

        self.cmd.deinit();
        self.spell.deinit();
        self.gui.deinit();
        self.video_view.deinit();
        self.audio_view.deinit();
        self.playback.deinit();
        self.audio.deinit();
        self.video.deinit();
        self.threading.deinit();
        self.undo.deinit();
        self.subs.deinit();
        self.log.deinit();
        self.* = undefined;
    }

    /// `Api._on_subs_load`: drop the old streams, then load the media paths
    /// remembered in the freshly loaded file (video first, switching to the
    /// first one unless `--no-video` was given).
    fn onSubsLoad(self: *Api) void {
        self.video.unloadAllStreams();
        self.audio.unloadAllStreams();

        if (self.args.no_media) return;
        if (!self.args.no_video) {
            const paths = self.subs.rememberedVideoPaths(self.gpa) catch return;
            defer SubtitlesApi.freePaths(self.gpa, paths);
            for (paths, 0..) |path, i| {
                _ = self.video.loadStream(path, i == 0) catch |err| {
                    self.log.err("cannot load video file {s}: {s}", .{ path, @errorName(err) });
                };
            }
        }

        const audio_paths = self.subs.rememberedAudioPaths(self.gpa) catch return;
        defer SubtitlesApi.freePaths(self.gpa, audio_paths);
        for (audio_paths, 0..) |path, i| {
            _ = self.audio.loadStream(path, i == 0) catch |err| {
                self.log.err("cannot load audio file {s}: {s}", .{ path, @errorName(err) });
            };
        }
    }
};

const testing = std.testing;

test "api initializes every sub-api and tears down cleanly" {
    var config = try cfg.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var queue: util.QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var api: Api = undefined;
    try api.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .args = .{},
        .cfg = &config,
        .dispatcher = queue.dispatcher(),
        .cache_dir = null,
    });
    defer api.deinit();

    try testing.expect(api.subs.events().len() == 0);
    try testing.expect(!api.playback.isReady());
    try testing.expect(!api.gui.isWidgetVisible(.status));
    try testing.expectEqual(@as(i64, 0), api.audio_view.size());
    try testing.expectEqual(@as(f64, 0), api.video_view.zoom);
}

test "loading subtitles unloads the streams and emits through the wiring" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const dir = try testing.allocator.dupe(u8, buffer[0..len]);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "plain.ass" });
    defer testing.allocator.free(path);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "plain.ass",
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
        \\Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Hello
        \\
        ,
    });

    var config = try cfg.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var queue: util.QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var api: Api = undefined;
    try api.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .args = .{ .no_video = true },
        .cfg = &config,
        .dispatcher = queue.dispatcher(),
        .cache_dir = null,
    });
    defer api.deinit();

    try api.subs.loadAss(path);
    try testing.expectEqual(@as(usize, 1), api.subs.events().len());
    try testing.expect(api.subs.hasSelection() == false);

    // The view extended to the event thanks to the signals.
    try testing.expectEqual(@as(i64, 2000), api.audio_view.max);

    // Unloading goes back to an empty buffer.
    try api.subs.unload();
    try testing.expectEqual(@as(i64, 0), api.audio_view.max);
}
