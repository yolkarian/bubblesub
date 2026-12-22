//! The `cmd` module: every built-in command of the editor (port of
//! `bubblesub/cmd/**/*.py`).
//!
//! `main.zig` registers the commands through [`registerCore`], which
//! `CommandApi.reloadCommands` calls whenever the command list is rebuilt
//! (startup and `reload-cmds`); [`all`] is the deterministic list of every
//! built-in command in the order the original `COMMANDS` lists were collected.
//!
//! Module layout mirrors the Python package: one file per `cmd/*.py`, with the
//! shared argument types in `common/`.

const std = @import("std");
const api = @import("api");

pub const common = @import("common/root.zig");

/// One command declaration (see `api/cmd.zig`); the alias keeps the command
/// files short.
pub const Command = api.Command;
pub const Context = api.Context;

/// Every built-in command, in registration order.
///
/// Commands are added as their modules land; the list order is the order the
/// Python plugin loader produced (directory order of `bubblesub/cmd/`), which
/// only affects the console completion order, never command resolution.
pub const all: []const *const Command = &all_commands;

// Command modules owned by the CmdSubs agent (each line:
// `pub const <file> = @import("<file>.zig");`).
pub const sub_util = @import("sub_util.zig");
pub const sub_clipboard = @import("sub_clipboard.zig");
pub const sub_clone = @import("sub_clone.zig");
pub const sub_delete = @import("sub_delete.zig");
pub const sub_insert = @import("sub_insert.zig");
pub const sub_merge = @import("sub_merge.zig");
pub const sub_move = @import("sub_move.zig");
pub const sub_select = @import("sub_select.zig");
pub const sub_set = @import("sub_set.zig");
pub const sub_shift = @import("sub_shift.zig");
pub const sub_sort = @import("sub_sort.zig");
pub const sub_split = @import("sub_split.zig");
pub const sub_stretch = @import("sub_stretch.zig");
pub const karaoke = @import("karaoke.zig");

// Command modules owned by the CmdMisc agent (each line:
// `pub const <file> = @import("<file>.zig");`).
pub const audio_scroll_view = @import("audio_scroll_view.zig");
pub const audio_set_sel = @import("audio_set_sel.zig");
pub const audio_set_view = @import("audio_set_view.zig");
pub const audio_zoom_view = @import("audio_zoom_view.zig");
pub const file_ops = @import("file_ops.zig");
pub const file_properties = @import("file_properties.zig");
pub const focus_widget = @import("focus_widget.zig");
pub const help = @import("help.zig");
pub const mute = @import("mute.zig");
pub const noop = @import("noop.zig");
pub const pause = @import("pause.zig");
pub const play_region = @import("play_region.zig");
pub const quit = @import("quit.zig");
pub const reload_cmds = @import("reload_cmds.zig");
pub const save_audio_sample = @import("save_audio_sample.zig");
pub const save_screenshot = @import("save_screenshot.zig");
pub const search = @import("search.zig");
pub const seek = @import("seek.zig");
pub const set_palette = @import("set_palette.zig");
pub const set_playback_speed = @import("set_playback_speed.zig");
pub const set_volume = @import("set_volume.zig");
pub const show_view = @import("show_view.zig");
pub const show_widget = @import("show_widget.zig");
pub const spellcheck = @import("spellcheck.zig");
pub const styles_manager = @import("styles_manager.zig");
pub const undo = @import("undo.zig");
pub const video_pan = @import("video_pan.zig");
pub const video_zoom = @import("video_zoom.zig");
pub const query = @import("query.zig");
pub const styles = @import("styles.zig");
pub const info = @import("info.zig");
pub const sub_find = @import("sub_find.zig");
pub const spelling = @import("spelling.zig");
pub const sub_tag = @import("sub_tag.zig");
pub const option = @import("option.zig");
pub const video_info = @import("video_info.zig");
pub const audio_analysis = @import("audio_analysis.zig");
pub const render_audio = @import("render_audio.zig");
pub const render_video = @import("render_video.zig");
pub const misc_util = @import("misc_util.zig");
pub const search_regex = @import("search_regex.zig");
pub const doc = @import("doc.zig");

/// Concatenation of the `commands` list of every module. Each agent splices
/// its modules into its own list only.
const subs_commands = sub_clipboard.commands ++
    sub_clone.commands ++
    sub_delete.commands ++
    sub_insert.commands ++
    karaoke.commands ++
    sub_merge.commands ++
    sub_move.commands ++
    sub_select.commands ++
    sub_set.commands ++
    sub_shift.commands ++
    sub_sort.commands ++
    sub_split.commands ++
    sub_stretch.commands;
const misc_commands = audio_scroll_view.commands ++
    audio_set_sel.commands ++
    audio_set_view.commands ++
    audio_zoom_view.commands ++
    file_ops.commands ++
    file_properties.commands ++
    focus_widget.commands ++
    help.commands ++
    mute.commands ++
    noop.commands ++
    pause.commands ++
    play_region.commands ++
    query.commands ++
    styles.commands ++
    info.commands ++
    sub_find.commands ++
    spelling.commands ++
    sub_tag.commands ++
    option.commands ++
    video_info.commands ++
    audio_analysis.commands ++
    render_audio.commands ++
    render_video.commands ++
    quit.commands ++
    reload_cmds.commands ++
    save_audio_sample.commands ++
    save_screenshot.commands ++
    search.commands ++
    seek.commands ++
    set_palette.commands ++
    set_playback_speed.commands ++
    set_volume.commands ++
    show_view.commands ++
    show_widget.commands ++
    spellcheck.commands ++
    styles_manager.commands ++
    undo.commands ++
    video_pan.commands ++
    video_zoom.commands;
const all_commands = misc_commands ++ subs_commands;

/// Registers every built-in command as a core command
/// (`CommandApi._load_module` for the bundled modules).
pub fn registerCore(a: *api.Api) !void {
    for (all) |command| try a.cmd.register(command, .core);
}

test {
    std.testing.refAllDecls(@This());
    _ = common;
    _ = @import("conventions_test.zig");
    _ = @import("misc_test.zig");
}
