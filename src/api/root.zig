//! The `api` module: program state (subtitles, undo, playback, GUI hooks),
//! logging, background work scheduling and the media caches.
//!
//! Mirrors the Python package layout:
//!
//! | Zig file | Python module |
//! |---|---|
//! | `api.zig` | `api/api.py` |
//! | `log.zig` | `api/log.py` |
//! | `subs.zig` | `api/subs.py` |
//! | `undo.zig` | `api/undo.py` |
//! | `threading.zig` | `api/threading.py` |
//! | `playback.zig` | `api/playback.py` |
//! | `audio_view.zig` | `api/audio_view.py` |
//! | `video_view.zig` | `api/video_view.py` |
//! | `gui.zig` | `api/gui.py` + the GUI halves of `cmd/*.py` |
//! | `cache.zig` | `cache.py` |
//! | `base_streams.zig`, `audio.zig`, `video.zig`, `audio_stream.zig`, `video_stream.zig` | `api/base_streams_api.py`, `api/audio.py`, `api/video.py`, … |
//! | `cmd.zig` | `api/cmd.py` |
//!
//! Everything here runs on the main thread unless stated otherwise; background
//! work goes through [`ThreadingApi`] and results come back via
//! [`util.Dispatcher`].

const std = @import("std");

pub const api = @import("api.zig");
pub const log = @import("log.zig");
pub const subs = @import("subs.zig");
pub const undo = @import("undo.zig");
pub const threading = @import("threading.zig");
pub const playback = @import("playback.zig");
pub const audio_view = @import("audio_view.zig");
pub const video_view = @import("video_view.zig");
pub const gui = @import("gui.zig");
pub const cache = @import("cache.zig");
pub const cmd = @import("cmd.zig");

pub const base_streams = @import("base_streams.zig");
pub const audio = @import("audio.zig");
pub const video = @import("video.zig");
pub const audio_stream = @import("audio_stream.zig");
pub const video_stream = @import("video_stream.zig");

/// The core API object (`bubblesub.api.Api`).
pub const Api = api.Api;
pub const InitOptions = api.InitOptions;
pub const CliArgs = api.CliArgs;
pub const SessionMode = api.SessionMode;
pub const SessionInfo = api.SessionInfo;
pub const SpellSession = @import("spell_session.zig").SpellSession;

pub const LogApi = log.LogApi;
pub const LogLevel = log.LogLevel;
pub const LogEntry = log.LogEntry;

pub const SubtitlesApi = subs.SubtitlesApi;
pub const SelectionChange = subs.SelectionChange;

pub const UndoApi = undo.UndoApi;
pub const ThreadingApi = threading.ThreadingApi;
pub const QueueWorker = threading.QueueWorker;

pub const PlaybackApi = playback.PlaybackApi;
pub const PlaybackState = playback.State;
pub const SeekRequest = playback.SeekRequest;
pub const PlayRequest = playback.PlayRequest;

pub const AudioViewApi = audio_view.AudioViewApi;
pub const VideoViewApi = video_view.VideoViewApi;
pub const Pan = video_view.Pan;

pub const GuiApi = gui.GuiApi;
pub const TargetWidget = gui.TargetWidget;
pub const View = gui.View;
pub const ShowMode = gui.ShowMode;
pub const MessageButton = gui.MessageButton;
pub const FileFilter = gui.FileFilter;
pub const TimeJumpRequest = gui.TimeJumpRequest;
pub const TimeJumpResult = gui.TimeJumpResult;
pub const ShiftRequest = gui.ShiftRequest;

pub const CommandApi = cmd.CommandApi;

// The command vocabulary, so `src/cmd/**` can spell it as `api.Command`,
// `api.Context`, … without reaching into `api.cmd`.
pub const Command = cmd.Command;
pub const ArgSpec = cmd.ArgSpec;
pub const ArgGroup = cmd.ArgGroup;
pub const ArgAction = cmd.ArgAction;
pub const Origin = cmd.Origin;
pub const Context = cmd.Context;
pub const ParsedArgs = cmd.ParsedArgs;
pub const Invocation = cmd.Invocation;
pub const Value = cmd.Value;
pub const ValueType = cmd.ValueType;
pub const Category = cmd.Category;
pub const Kind = cmd.Kind;
pub const Example = cmd.Example;
pub const TimeFormat = cmd.TimeFormat;
pub const Status = cmd.Status;
pub const Outcome = cmd.Outcome;
pub const InvocationOrigin = cmd.InvocationOrigin;
pub const RunOptions = cmd.RunOptions;
pub const ParseFailure = cmd.ParseFailure;
pub const writeTimeValue = cmd.writeTimeValue;

// Errors of the command layer (`api.CommandCanceled`, …).
pub const CommandError = cmd.CommandError;
pub const CommandCanceled = cmd.CommandCanceled;
pub const CommandUnavailable = cmd.CommandUnavailable;
pub const CommandNotFound = cmd.CommandNotFound;
pub const BadInvocation = cmd.BadInvocation;

pub const AudioApi = audio.AudioApi;
pub const VideoApi = video.VideoApi;
pub const AudioStream = audio.AudioStream;
pub const VideoStream = video.VideoStream;

test {
    std.testing.refAllDecls(@This());
    _ = @import("api.zig");
    _ = @import("log.zig");
    _ = @import("subs.zig");
    _ = @import("undo.zig");
    _ = @import("threading.zig");
    _ = @import("playback.zig");
    _ = @import("audio_view.zig");
    _ = @import("video_view.zig");
    _ = @import("gui.zig");
    _ = @import("cache.zig");
    _ = @import("base_streams.zig");
    _ = @import("audio.zig");
    _ = @import("video.zig");
}
