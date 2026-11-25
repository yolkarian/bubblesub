//! GUI API (port of `bubblesub/api/gui.py` plus the GUI-facing parts of the
//! commands).
//!
//! The GUI implements [`GuiApi.VTable`] and installs it with
//! `api.gui.impl = .{ .ctx = ..., .vtable = ... }`. Commands never touch the
//! vtable directly: every entry has a wrapper here that behaves sensibly
//! without an implementation (false / null / no-op, or `error.GuiUnavailable`
//! for the command dialogs).
//!
//! Dialog functions are modal in the original (`async_dialog_exec` spins a
//! nested event loop); the Zig wrappers return the answer directly and `null`
//! for "canceled".

const std = @import("std");
const Allocator = std.mem.Allocator;

const util = @import("util");
const LogApi = @import("log.zig").LogApi;
const SubtitlesApi = @import("subs.zig").SubtitlesApi;
const UndoApi = @import("undo.zig").UndoApi;

/// Error returned when a GUI-only operation is invoked without a GUI
/// (the command runner reports it as unavailable).
pub const GuiUnavailable = error{GuiUnavailable};

/// Widgets a command can show, hide or focus (`ui/views.py:TargetWidget`).
pub const TargetWidget = enum {
    note_editor,
    video_container,
    video_controller,
    video_volume,
    status,
    status_frame_label,
    status_audio_label,
    text_editor,
    style_editor,
    actor_editor,
    layer_editor,
    margin_left_editor,
    margin_right_editor,
    margin_vertical_editor,
    start_time_editor,
    end_time_editor,
    duration_editor,
    comment_checkbox,
    subtitles_grid,
    spectrogram,
    console_container,
    console_window,
    console_input,

    /// Object name of the widget in the GUI (`str(TargetWidget.X)`).
    pub fn name(self: TargetWidget) []const u8 {
        return switch (self) {
            .note_editor => "note-editor",
            .video_container => "video-container",
            .video_controller => "video-controller",
            .video_volume => "video-volume",
            .status => "status",
            .status_frame_label => "status-frame-label",
            .status_audio_label => "status-audio-label",
            .text_editor => "text-editor",
            .style_editor => "style-editor",
            .actor_editor => "actor-editor",
            .layer_editor => "layer-editor",
            .margin_left_editor => "margin-left-editor",
            .margin_right_editor => "margin-right-editor",
            .margin_vertical_editor => "margin-vertical-editor",
            .start_time_editor => "start-time-editor",
            .end_time_editor => "end-time-editor",
            .duration_editor => "duration-editor",
            .comment_checkbox => "comment-checkbox",
            .subtitles_grid => "subtitles-grid",
            .spectrogram => "spectrogram",
            .console_container => "console-container",
            .console_window => "console-window",
            .console_input => "console-input",
        };
    }

    /// Parses a widget name; `null` when it names no widget.
    pub fn fromName(text: []const u8) ?TargetWidget {
        for (all) |widget| {
            if (std.mem.eql(u8, text, widget.name())) return widget;
        }
        return null;
    }

    /// Every widget, in declaration order (`list(TargetWidget)`).
    pub const all = [_]TargetWidget{
        .note_editor,
        .video_container,
        .video_controller,
        .video_volume,
        .status,
        .status_frame_label,
        .status_audio_label,
        .text_editor,
        .style_editor,
        .actor_editor,
        .layer_editor,
        .margin_left_editor,
        .margin_right_editor,
        .margin_vertical_editor,
        .start_time_editor,
        .end_time_editor,
        .duration_editor,
        .comment_checkbox,
        .subtitles_grid,
        .spectrogram,
        .console_container,
        .console_window,
        .console_input,
    };
};

/// Layouts the main window can switch to (`ui/views.py:View`).
pub const View = enum {
    full,
    audio,
    video,
    subs,

    pub fn name(self: View) []const u8 {
        return switch (self) {
            .full => "full",
            .audio => "audio",
            .video => "video",
            .subs => "subs",
        };
    }

    pub fn fromName(text: []const u8) ?View {
        inline for (@typeInfo(View).@"enum".field_names) |field_name| {
            const value: View = @fromBackingInt(@intCast(comptime @backingInt(@field(View, field_name))));
            if (std.mem.eql(u8, text, value.name())) return value;
        }
        return null;
    }
};

/// Whether to show, hide or flip the visibility of a widget.
pub const ShowMode = enum {
    show,
    hide,
    toggle,

    pub fn name(self: ShowMode) []const u8 {
        return switch (self) {
            .show => "show",
            .hide => "hide",
            .toggle => "toggle",
        };
    }

    pub fn fromName(text: []const u8) ?ShowMode {
        inline for (@typeInfo(ShowMode).@"enum".field_names) |field_name| {
            const value: ShowMode = @fromBackingInt(@intCast(comptime @backingInt(@field(ShowMode, field_name))));
            if (std.mem.eql(u8, text, value.name())) return value;
        }
        return null;
    }

    /// Applies the mode to the current visibility (`BooleanOperation.apply`).
    pub fn apply(self: ShowMode, current: bool) bool {
        return switch (self) {
            .show => true,
            .hide => false,
            .toggle => !current,
        };
    }
};

/// Buttons of a message box (`QMessageBox.StandardButton` subset).
pub const MessageButton = enum {
    ok,
    cancel,
    yes,
    no,
    save,
    discard,

    pub fn name(self: MessageButton) []const u8 {
        return switch (self) {
            .ok => "ok",
            .cancel => "cancel",
            .yes => "yes",
            .no => "no",
            .save => "save",
            .discard => "discard",
        };
    }
};

/// A file dialog filter (`ui/util.py:SUBS_FILE_FILTER` and friends).
pub const FileFilter = struct {
    name: []const u8,
    patterns: []const []const u8,

    /// The `QFileDialog` filter string, e.g.
    /// `"Advanced Substation Alpha (*.ass)"`.
    pub fn toString(self: FileFilter, gpa: Allocator) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        aw.writer.print("{s} (", .{self.name}) catch return error.OutOfMemory;
        for (self.patterns, 0..) |pattern, i| {
            if (i != 0) aw.writer.writeByte(' ') catch return error.OutOfMemory;
            aw.writer.writeAll(pattern) catch return error.OutOfMemory;
        }
        aw.writer.writeByte(')') catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    /// `"Advanced Substation Alpha (*.ass)"`.
    pub const SUBS_FILE_FILTER: FileFilter = .{
        .name = "Advanced Substation Alpha",
        .patterns = &.{"*.ass"},
    };

    /// `"Video filters (*.avi *.mkv *.webm *.mp4);;All files (*.*)"` is built
    /// from two filters joined by `;;`.
    pub const VIDEO_FILE_FILTER: FileFilter = .{
        .name = "Video filters",
        .patterns = &.{ "*.avi", "*.mkv", "*.webm", "*.mp4" },
    };

    /// `AUDIO_FILE_FILTER`.
    pub const AUDIO_FILE_FILTER: FileFilter = .{
        .name = "Audio filters",
        .patterns = &.{ "*.wav", "*.mp3", "*.flac", "*.avi", "*.mkv", "*.webm", "*.mp4" },
    };

    /// `All files (*.*)` — the fallback of `save_dialog`.
    pub const ALL_FILE_FILTER: FileFilter = .{
        .name = "All files",
        .patterns = &.{"*.*"},
    };
};

/// Arguments of the time jump dialog (`ui/util.py:time_jump_dialog`).
pub const TimeJumpRequest = struct {
    /// Initial value in milliseconds.
    value: i64 = 0,
    /// Whether the "relative" radio button starts selected.
    relative_checked: bool = true,
    /// Whether the radio buttons are shown at all.
    show_radio: bool = true,
};

/// Answer of the time jump dialog: the value in milliseconds and whether it is
/// relative to the subtitles.
pub const TimeJumpResult = struct {
    value: i64,
    is_relative: bool,
};

/// Result of the time jump dialog used by `sub-shift`
/// (`cmd/sub_shift.py:_get_delta`): the amount to shift by and whether it is
/// absolute.
pub const ShiftRequest = TimeJumpResult;

/// Whether dialogs and prompts may be shown for the running command.
pub const PromptPolicy = enum {
    /// A person is at the GUI: prompts are shown.
    interactive,
    /// The command was sent by the CLI: prompts are refused and recorded in
    /// `GuiApi.suppressed`, which the CLI reports as a missing argument.
    non_interactive,
};

/// What `confirmUnsavedChanges` does when the document has unsaved changes.
pub const UnsavedPolicy = enum {
    /// Ask with a dialog (GUI) or proceed (no GUI implementation).
    ask,
    /// Refuse: the CLI default.
    fail,
    /// Save to the current path first.
    save,
    discard,
};

/// A value prompt a command wanted to show.
pub const Prompt = enum {
    open_file,
    save_file,
    /// `--unsaved save` on a document that has no file name yet.
    save_unnamed,
    time,
    number,
    shift,
    move_position,
};

/// A dialog-only feature a command wanted to open.
pub const Dialog = enum { file_properties, styles_manager, spell_check, search, search_and_replace };

/// The first prompt or dialog refused under the non-interactive policy, or
/// the unsaved changes a command was not allowed to lose.
pub const Suppressed = union(enum) {
    prompt: Prompt,
    dialog: Dialog,
    unsaved_changes,
};

/// Payload of `request_quit`.
pub const QuitRequest = struct {
    /// Unsaved changes were already dealt with; close without asking again.
    confirmed: bool,
};

/// The GUI implementation: a context pointer and its vtable.
pub const Impl = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
};

/// Functions the GUI provides. Every entry is called on the main thread.
pub const VTable = struct {
    isWidgetVisible: *const fn (ctx: *anyopaque, widget: TargetWidget) bool,
    showWidget: *const fn (ctx: *anyopaque, widget: TargetWidget, mode: ShowMode) void,
    focusWidget: *const fn (ctx: *anyopaque, widget: TargetWidget, select: bool) void,
    setView: *const fn (ctx: *anyopaque, view: View) void,
    setTheme: *const fn (ctx: *anyopaque, name: []const u8) anyerror!void,
    /// Modal message box; `default` is the focused button. `null` = closed
    /// without a choice.
    messageBox: *const fn (
        ctx: *anyopaque,
        title: []const u8,
        text: []const u8,
        buttons: []const MessageButton,
        default: MessageButton,
    ) ?MessageButton,
    /// Modal open dialog; the returned path is owned by `gpa`.
    openFile: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?FileFilter,
        directory: ?[]const u8,
    ) ?[]u8,
    /// Modal save dialog; the returned path is owned by `gpa`.
    saveFile: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8,
    askTime: *const fn (ctx: *anyopaque, request: TimeJumpRequest) ?TimeJumpResult,
    askNumber: *const fn (
        ctx: *anyopaque,
        title: []const u8,
        label: []const u8,
        min: i64,
        max: i64,
        value: i64,
    ) ?i64,
    // Command dialogs implemented by the GUI (the GUI half of cmd/<name>.py).
    showFileProperties: *const fn (ctx: *anyopaque) anyerror!void,
    showStylesManager: *const fn (ctx: *anyopaque) anyerror!void,
    showSpellCheck: *const fn (ctx: *anyopaque, language: []const u8) anyerror!void,
    showSearch: *const fn (ctx: *anyopaque, replace: bool) anyerror!void,
    /// Repeats the last search; `false` when there was no match.
    searchRepeat: *const fn (ctx: *anyopaque, reverse: bool) anyerror!bool,
    /// `cmd/sub_shift.py` dialog.
    askShift: *const fn (ctx: *anyopaque, gpa: Allocator) ?ShiftRequest,
    /// `cmd/sub_move.py` --gui dialog; the returned index is 0-based.
    askMovePosition: *const fn (ctx: *anyopaque, indexes: []const usize) ?usize,
    // Binding addendum.
    getClipboard: *const fn (ctx: *anyopaque, gpa: Allocator) ?[]u8,
    setClipboard: *const fn (ctx: *anyopaque, text: []const u8) void,
};

/// The GUI API.
pub const GuiApi = struct {
    gpa: Allocator,
    log: *LogApi,
    subs: *SubtitlesApi,
    undo: *UndoApi,
    impl: ?Impl = null,
    last_directory: ?[]u8 = null,

    terminated: util.Signal(void) = .{},
    request_quit: util.Signal(QuitRequest) = .{},
    request_begin_update: util.Signal(void) = .{},
    request_end_update: util.Signal(void) = .{},

    /// See [`PromptPolicy`]; the CLI runner switches it for its commands.
    policy: PromptPolicy = .interactive,
    unsaved: UnsavedPolicy = .ask,
    /// Set by the first refused prompt of the current command.
    suppressed: ?Suppressed = null,

    pub fn init(self: *GuiApi, gpa: Allocator, log: *LogApi, subs: *SubtitlesApi, undo: *UndoApi) void {
        self.* = .{ .gpa = gpa, .log = log, .subs = subs, .undo = undo };
    }

    pub fn deinit(self: *GuiApi) void {
        self.terminated.deinit(self.gpa);
        self.request_quit.deinit(self.gpa);
        self.request_begin_update.deinit(self.gpa);
        self.request_end_update.deinit(self.gpa);
        if (self.last_directory) |dir| self.gpa.free(dir);
        self.last_directory = null;
        self.* = undefined;
    }

    /// Installs (or removes, with `null`) the GUI implementation.
    pub fn setImpl(self: *GuiApi, impl: ?Impl) void {
        self.impl = impl;
    }

    /// Asks the application to exit (`quit`); the GUI closes the main window
    /// and the headless session stops its loop in response to `request_quit`.
    pub fn quit(self: *GuiApi, request: QuitRequest) void {
        self.request_quit.emit(request);
    }

    /// Records the first refused prompt of the current command.
    fn suppress(self: *GuiApi, what: Suppressed) void {
        if (self.suppressed == null) self.suppressed = what;
    }

    fn interactive(self: *const GuiApi) bool {
        return self.policy == .interactive;
    }

    /// Broadcasts that the main window is closing (`gui.terminated`).
    pub fn terminate(self: *GuiApi) void {
        self.terminated.emit({});
    }

    // -- widgets ------------------------------------------------------------

    /// Whether `widget` is visible; false without a GUI (`is_widget_visible`).
    pub fn isWidgetVisible(self: *GuiApi, widget: TargetWidget) bool {
        const impl = self.impl orelse return false;
        return impl.vtable.isWidgetVisible(impl.ctx, widget);
    }

    /// Shows/hides/toggles a widget; no-op without a GUI.
    pub fn showWidget(self: *GuiApi, widget: TargetWidget, mode: ShowMode) void {
        const impl = self.impl orelse return;
        impl.vtable.showWidget(impl.ctx, widget, mode);
    }

    /// Focuses a widget (optionally selecting its text); no-op without a GUI.
    pub fn focusWidget(self: *GuiApi, widget: TargetWidget, select: bool) void {
        const impl = self.impl orelse return;
        impl.vtable.focusWidget(impl.ctx, widget, select);
    }

    /// Switches the main window layout; no-op without a GUI.
    pub fn setView(self: *GuiApi, view: View) void {
        const impl = self.impl orelse return;
        impl.vtable.setView(impl.ctx, view);
    }

    /// Applies a theme; `error.GuiUnavailable` without a GUI.
    pub fn setTheme(self: *GuiApi, name: []const u8) !void {
        const impl = self.impl orelse return error.GuiUnavailable;
        try impl.vtable.setTheme(impl.ctx, name);
    }

    // -- dialogs ------------------------------------------------------------

    /// Shows a modal message box; `null` without a GUI or when dismissed.
    /// Without a person at the GUI the default button is the answer.
    pub fn messageBox(
        self: *GuiApi,
        title: []const u8,
        text: []const u8,
        buttons: []const MessageButton,
        default: MessageButton,
    ) ?MessageButton {
        if (!self.interactive()) return default;
        const impl = self.impl orelse return null;
        return impl.vtable.messageBox(impl.ctx, title, text, buttons, default);
    }

    /// Shows a modal open dialog; the result is owned by `gpa`.
    pub fn openFile(
        self: *GuiApi,
        gpa: Allocator,
        title: []const u8,
        filter: ?FileFilter,
        directory: ?[]const u8,
    ) ?[]u8 {
        if (!self.interactive()) {
            self.suppress(.{ .prompt = .open_file });
            return null;
        }
        const impl = self.impl orelse return null;
        return impl.vtable.openFile(impl.ctx, gpa, title, filter, directory);
    }

    /// Shows a modal save dialog; the result is owned by `gpa`.
    pub fn saveFile(
        self: *GuiApi,
        gpa: Allocator,
        title: []const u8,
        filter: ?FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        if (!self.interactive()) {
            self.suppress(.{ .prompt = .save_file });
            return null;
        }
        const impl = self.impl orelse return null;
        return impl.vtable.saveFile(impl.ctx, gpa, title, filter, directory, file_name);
    }

    /// Shows the time jump dialog; `null` = canceled.
    pub fn askTime(self: *GuiApi, request: TimeJumpRequest) ?TimeJumpResult {
        if (!self.interactive()) {
            self.suppress(.{ .prompt = .time });
            return null;
        }
        const impl = self.impl orelse return null;
        return impl.vtable.askTime(impl.ctx, request);
    }

    /// Shows an integer input dialog; `null` = canceled.
    pub fn askNumber(
        self: *GuiApi,
        title: []const u8,
        label: []const u8,
        min: i64,
        max: i64,
        value: i64,
    ) ?i64 {
        if (!self.interactive()) {
            self.suppress(.{ .prompt = .number });
            return null;
        }
        const impl = self.impl orelse return null;
        return impl.vtable.askNumber(impl.ctx, title, label, min, max, value);
    }

    /// Shows the file properties dialog (`cmd/file_properties.py`).
    pub fn showFileProperties(self: *GuiApi) !void {
        if (!self.interactive()) return self.refuseDialog(.file_properties);
        const impl = self.impl orelse return error.GuiUnavailable;
        try impl.vtable.showFileProperties(impl.ctx);
    }

    /// Shows the styles manager (`cmd/styles_manager.py`).
    pub fn showStylesManager(self: *GuiApi) !void {
        if (!self.interactive()) return self.refuseDialog(.styles_manager);
        const impl = self.impl orelse return error.GuiUnavailable;
        try impl.vtable.showStylesManager(impl.ctx);
    }

    /// Shows the spell check dialog (`cmd/spellcheck.py`).
    pub fn showSpellCheck(self: *GuiApi, language: []const u8) !void {
        if (!self.interactive()) return self.refuseDialog(.spell_check);
        const impl = self.impl orelse return error.GuiUnavailable;
        try impl.vtable.showSpellCheck(impl.ctx, language);
    }

    /// Shows the search/replace dialog (`cmd/search.py`).
    pub fn showSearch(self: *GuiApi, replace: bool) !void {
        if (!self.interactive()) return self.refuseDialog(if (replace) .search_and_replace else .search);
        const impl = self.impl orelse return error.GuiUnavailable;
        try impl.vtable.showSearch(impl.ctx, replace);
    }

    fn refuseDialog(self: *GuiApi, dialog: Dialog) error{GuiUnavailable} {
        self.suppress(.{ .dialog = dialog });
        return error.GuiUnavailable;
    }

    /// Whether a GUI implementation is installed (`set_main_window` ran).
    pub fn hasImpl(self: *const GuiApi) bool {
        return self.impl != null;
    }

    /// Repeats the last search; `false` when nothing was found.
    pub fn searchRepeat(self: *GuiApi, reverse: bool) !bool {
        const impl = self.impl orelse return error.GuiUnavailable;
        return impl.vtable.searchRepeat(impl.ctx, reverse);
    }

    /// `sub-shift` amount dialog; `null` = canceled.
    pub fn askShift(self: *GuiApi, gpa: Allocator) ?ShiftRequest {
        if (!self.interactive()) {
            self.suppress(.{ .prompt = .shift });
            return null;
        }
        const impl = self.impl orelse return null;
        return impl.vtable.askShift(impl.ctx, gpa);
    }

    /// `sub-move --gui` target line dialog; `null` = canceled.
    pub fn askMovePosition(self: *GuiApi, indexes: []const usize) ?usize {
        if (!self.interactive()) {
            self.suppress(.{ .prompt = .move_position });
            return null;
        }
        const impl = self.impl orelse return null;
        return impl.vtable.askMovePosition(impl.ctx, indexes);
    }

    // -- clipboard ----------------------------------------------------------

    /// Reads the clipboard text; the result is owned by `gpa`.
    pub fn getClipboard(self: *GuiApi, gpa: Allocator) ?[]u8 {
        const impl = self.impl orelse return null;
        return impl.vtable.getClipboard(impl.ctx, gpa);
    }

    /// Writes the clipboard text; no-op without a GUI.
    pub fn setClipboard(self: *GuiApi, text: []const u8) void {
        const impl = self.impl orelse return;
        impl.vtable.setClipboard(impl.ctx, text);
    }

    // -- application level --------------------------------------------------

    /// Asks the user to save unsaved changes before a destructive operation.
    /// Returns whether it is okay to proceed (`confirm_unsaved_changes`);
    /// [`unsaved`] decides without asking.
    pub fn confirmUnsavedChanges(self: *GuiApi) !bool {
        if (!self.undo.needsSave()) return true;
        switch (self.unsaved) {
            .discard => return true,
            .fail => {
                self.suppress(.unsaved_changes);
                return false;
            },
            .save => {
                const path = self.subs.path orelse {
                    // Saving a file that was never saved needs a path.
                    self.suppress(.{ .prompt = .save_unnamed });
                    return false;
                };
                // `saveAss` replaces `subs.path`, which frees `path`.
                const owned = try self.gpa.dupe(u8, path);
                defer self.gpa.free(owned);
                try self.subs.saveAss(owned, true);
                return true;
            },
            .ask => {},
        }
        if (!self.interactive()) {
            self.suppress(.unsaved_changes);
            return false;
        }
        if (self.impl == null) return true; // GUI was not created yet
        const doc_path = self.subs.path;
        const doc_name = if (doc_path) |path| std.fs.path.basename(path) else "Untitled";

        const text = try std.fmt.allocPrint(
            self.gpa,
            "Do you wish to save changes to \"{s}\"?",
            .{doc_name},
        );
        defer self.gpa.free(text);

        const response = self.messageBox(
            "Question",
            text,
            &[_]MessageButton{ .save, .discard, .cancel },
            .save,
        ) orelse return false;

        switch (response) {
            .save => {
                // `saveAss` replaces `subs.path`, which frees the slice
                // `doc_path` points at; work on an owned copy.
                var picked: ?[]u8 = null;
                defer if (picked) |path| self.gpa.free(path);
                const path = if (doc_path) |existing| blk: {
                    picked = try self.gpa.dupe(u8, existing);
                    break :blk picked.?;
                } else blk: {
                    const dir = try self.getDialogDir(self.gpa);
                    defer self.gpa.free(dir);
                    picked = self.saveFile(
                        self.gpa,
                        "Save File",
                        .SUBS_FILE_FILTER,
                        dir,
                        null,
                    ) orelse return false;
                    break :blk picked.?;
                };
                try self.subs.saveAss(path, true);
                return true;
            },
            .discard => return true,
            else => return false,
        }
    }

    // -- paths --------------------------------------------------------------

    /// Default directory of the file dialogs: the last used one, the directory
    /// of the loaded file, or the current directory (`get_dialog_dir`).
    /// The result is owned by `gpa`.
    pub fn getDialogDir(self: *GuiApi, gpa: Allocator) ![]u8 {
        if (self.last_directory) |dir| return gpa.dupe(u8, dir);
        if (self.subs.path) |path| {
            const parent = std.fs.path.dirname(path) orelse ".";
            return gpa.dupe(u8, parent);
        }
        const cwd = try std.process.currentPathAlloc(self.subs.io, gpa);
        defer gpa.free(cwd);
        return gpa.dupe(u8, cwd);
    }

    /// Remembers the directory the user last picked a file in.
    pub fn setLastDirectory(self: *GuiApi, dir: []const u8) Allocator.Error!void {
        const owned = try self.gpa.dupe(u8, dir);
        if (self.last_directory) |old| self.gpa.free(old);
        self.last_directory = owned;
    }

    // -- update throttling --------------------------------------------------

    /// Starts a batch of GUI updates (`request_begin_update`).
    pub fn beginUpdate(self: *GuiApi) void {
        self.request_begin_update.emit({});
    }

    /// Ends a batch of GUI updates (`request_end_update`).
    pub fn endUpdate(self: *GuiApi) void {
        self.request_end_update.emit({});
    }
};

const testing = std.testing;
const cfg_mod = @import("cfg");

/// A GUI implementation recording every call, used by the tests.
const FakeGui = struct {
    ctx: *anyopaque = undefined,
    visible: bool = true,
    focus: ?TargetWidget = null,
    focus_select: bool = false,
    view: ?View = null,
    theme: ?[]const u8 = null,
    box_answer: ?MessageButton = .save,
    box_title: []const u8 = "",
    box_text: []const u8 = "",
    box_text_owned: ?[]u8 = null,
    box_buttons: [8]MessageButton = undefined,
    box_button_count: usize = 0,
    open_path: ?[]const u8 = null,
    save_path: ?[]const u8 = null,
    save_file_name: ?[]const u8 = null,
    shift: ?ShiftRequest = null,
    move_position: ?usize = null,
    clipboard: ?[]const u8 = null,
    clipboard_written: ?[]const u8 = null,
    gpa: Allocator = testing.allocator,

    const vtable: VTable = .{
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
        .showFileProperties = showFileProperties,
        .showStylesManager = showStylesManager,
        .showSpellCheck = showSpellCheck,
        .showSearch = showSearch,
        .searchRepeat = searchRepeat,
        .askShift = askShift,
        .askMovePosition = askMovePosition,
        .getClipboard = getClipboard,
        .setClipboard = setClipboard,
    };

    fn impl(self: *FakeGui) Impl {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn isWidgetVisible(ctx: *anyopaque, widget: TargetWidget) bool {
        _ = widget;
        return @as(*FakeGui, @ptrCast(@alignCast(ctx))).visible;
    }
    fn showWidget(ctx: *anyopaque, widget: TargetWidget, mode: ShowMode) void {
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        self.visible = mode.apply(self.visible);
        _ = widget;
    }
    fn focusWidget(ctx: *anyopaque, widget: TargetWidget, select: bool) void {
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        self.focus = widget;
        self.focus_select = select;
    }
    fn setView(ctx: *anyopaque, view: View) void {
        @as(*FakeGui, @ptrCast(@alignCast(ctx))).view = view;
    }
    fn setTheme(ctx: *anyopaque, name: []const u8) !void {
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        self.theme = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
    }
    fn messageBox(
        ctx: *anyopaque,
        title: []const u8,
        text: []const u8,
        buttons: []const MessageButton,
        default: MessageButton,
    ) ?MessageButton {
        _ = default;
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        if (self.box_text_owned) |old| self.gpa.free(old);
        self.box_title = title;
        if (self.gpa.dupe(u8, text)) |copy| {
            self.box_text = copy;
            self.box_text_owned = copy;
        } else |_| {
            self.box_text = "";
            self.box_text_owned = null;
        }
        self.box_button_count = @min(buttons.len, self.box_buttons.len);
        @memcpy(self.box_buttons[0..self.box_button_count], buttons[0..self.box_button_count]);
        return self.box_answer;
    }
    fn openFile(ctx: *anyopaque, gpa: Allocator, title: []const u8, filter: ?FileFilter, directory: ?[]const u8) ?[]u8 {
        _ = title;
        _ = filter;
        _ = directory;
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        const path = self.open_path orelse return null;
        return gpa.dupe(u8, path) catch null;
    }
    fn saveFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        _ = title;
        _ = filter;
        _ = directory;
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        if (file_name) |name| self.save_file_name = self.gpa.dupe(u8, name) catch null;
        const path = self.save_path orelse return null;
        return gpa.dupe(u8, path) catch null;
    }
    fn askTime(ctx: *anyopaque, request: TimeJumpRequest) ?TimeJumpResult {
        _ = request;
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        return self.shift;
    }
    fn askNumber(ctx: *anyopaque, title: []const u8, label: []const u8, min: i64, max: i64, value: i64) ?i64 {
        _ = @as(*FakeGui, @ptrCast(@alignCast(ctx)));
        _ = title;
        _ = label;
        _ = min;
        _ = max;
        return value;
    }
    fn showFileProperties(ctx: *anyopaque) !void {
        _ = @as(*FakeGui, @ptrCast(@alignCast(ctx)));
    }
    fn showStylesManager(ctx: *anyopaque) !void {
        _ = @as(*FakeGui, @ptrCast(@alignCast(ctx)));
    }
    fn showSpellCheck(ctx: *anyopaque, language: []const u8) !void {
        _ = @as(*FakeGui, @ptrCast(@alignCast(ctx)));
        _ = language;
    }
    fn showSearch(ctx: *anyopaque, replace: bool) !void {
        _ = @as(*FakeGui, @ptrCast(@alignCast(ctx)));
        _ = replace;
    }
    fn searchRepeat(ctx: *anyopaque, reverse: bool) !bool {
        _ = @as(*FakeGui, @ptrCast(@alignCast(ctx)));
        _ = reverse;
        return false;
    }
    fn askShift(ctx: *anyopaque, gpa: Allocator) ?ShiftRequest {
        _ = gpa;
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        return self.shift;
    }
    fn askMovePosition(ctx: *anyopaque, indexes: []const usize) ?usize {
        _ = indexes;
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        return self.move_position;
    }
    fn getClipboard(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        const text = self.clipboard orelse return null;
        return gpa.dupe(u8, text) catch null;
    }
    fn setClipboard(ctx: *anyopaque, text: []const u8) void {
        const self: *FakeGui = @ptrCast(@alignCast(ctx));
        if (self.clipboard_written) |old| self.gpa.free(old);
        self.clipboard_written = self.gpa.dupe(u8, text) catch null;
    }

    fn deinit(self: *FakeGui) void {
        if (self.box_text_owned) |text| self.gpa.free(text);
        if (self.theme) |theme| self.gpa.free(theme);
        if (self.clipboard_written) |text| self.gpa.free(text);
        if (self.save_file_name) |name| self.gpa.free(name);
    }
};

const Fixture = struct {
    config: cfg_mod.Config,
    queue: util.QueueDispatcher,
    log: LogApi,
    subs: SubtitlesApi,
    undo: UndoApi,
    gui: GuiApi,

    fn init(self: *Fixture) !void {
        self.config = try cfg_mod.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        self.log.init(testing.allocator, testing.io, &self.config, self.queue.dispatcher());
        errdefer self.log.deinit();
        try self.subs.init(testing.allocator, testing.io, &self.config);
        errdefer self.subs.deinit();
        try self.undo.init(testing.allocator, &self.config, &self.subs);
        errdefer self.undo.deinit();
        self.gui.init(testing.allocator, &self.log, &self.subs, &self.undo);
    }

    fn deinit(self: *Fixture) void {
        self.gui.deinit();
        self.undo.deinit();
        self.subs.deinit();
        self.log.deinit();
        self.queue.deinit();
        self.config.deinit();
    }
};

test "widget and view names round trip" {
    try testing.expectEqualStrings("note-editor", TargetWidget.note_editor.name());
    try testing.expectEqualStrings("console-input", TargetWidget.console_input.name());
    try testing.expectEqual(TargetWidget.subtitles_grid, TargetWidget.fromName("subtitles-grid").?);
    try testing.expectEqual(@as(?TargetWidget, null), TargetWidget.fromName("nope"));
    try testing.expectEqual(@as(usize, 23), TargetWidget.all.len);

    try testing.expectEqualStrings("full", View.full.name());
    try testing.expectEqualStrings("audio", View.audio.name());
    try testing.expectEqual(View.video, View.fromName("video").?);
    try testing.expectEqual(@as(?View, null), View.fromName("everything"));

    try testing.expectEqualStrings("toggle", ShowMode.toggle.name());
    try testing.expectEqual(ShowMode.hide, ShowMode.fromName("hide").?);
    try testing.expect(ShowMode.toggle.apply(false));
    try testing.expect(!ShowMode.toggle.apply(true));
    try testing.expect(ShowMode.show.apply(false));
    try testing.expect(!ShowMode.hide.apply(true));
}

test "file filters render like the Qt filter strings" {
    const subs_filter = try FileFilter.SUBS_FILE_FILTER.toString(testing.allocator);
    defer testing.allocator.free(subs_filter);
    try testing.expectEqualStrings("Advanced Substation Alpha (*.ass)", subs_filter);

    const video_filter = try FileFilter.VIDEO_FILE_FILTER.toString(testing.allocator);
    defer testing.allocator.free(video_filter);
    try testing.expectEqualStrings("Video filters (*.avi *.mkv *.webm *.mp4)", video_filter);

    const all_filter = try FileFilter.ALL_FILE_FILTER.toString(testing.allocator);
    defer testing.allocator.free(all_filter);
    try testing.expectEqualStrings("All files (*.*)", all_filter);
}

test "wrappers are inert without an implementation" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gui = &f.gui;

    try testing.expect(!gui.isWidgetVisible(.status));
    gui.showWidget(.status, .show);
    gui.focusWidget(.status, true);
    gui.setView(.audio);
    try testing.expectError(error.GuiUnavailable, gui.setTheme("dark"));
    try testing.expectEqual(@as(?MessageButton, null), gui.messageBox("t", "x", &.{.ok}, .ok));
    try testing.expectEqual(@as(?[]u8, null), gui.openFile(testing.allocator, "t", null, null));
    try testing.expectEqual(@as(?[]u8, null), gui.saveFile(testing.allocator, "t", null, null, null));
    try testing.expectEqual(@as(?TimeJumpResult, null), gui.askTime(.{}));
    try testing.expectEqual(@as(?i64, null), gui.askNumber("t", "l", 0, 10, 5));
    try testing.expectError(error.GuiUnavailable, gui.showFileProperties());
    try testing.expectError(error.GuiUnavailable, gui.showStylesManager());
    try testing.expectError(error.GuiUnavailable, gui.showSpellCheck("en"));
    try testing.expectError(error.GuiUnavailable, gui.showSearch(false));
    try testing.expectError(error.GuiUnavailable, gui.searchRepeat(true));
    try testing.expectEqual(@as(?ShiftRequest, null), gui.askShift(testing.allocator));
    try testing.expectEqual(@as(?usize, null), gui.askMovePosition(&.{}));
    try testing.expectEqual(@as(?[]u8, null), gui.getClipboard(testing.allocator));
    gui.setClipboard("ignored");
    // No GUI yet: proceed.
    try testing.expect(try gui.confirmUnsavedChanges());
}

test "wrappers pass through to the implementation" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gui = &f.gui;

    var fake: FakeGui = .{};
    defer fake.deinit();
    gui.setImpl(fake.impl());

    try testing.expect(gui.isWidgetVisible(.status));
    gui.showWidget(.status, .hide);
    try testing.expect(!fake.visible);
    gui.showWidget(.status, .toggle);
    try testing.expect(fake.visible);

    gui.focusWidget(.text_editor, true);
    try testing.expectEqual(TargetWidget.text_editor, fake.focus.?);
    try testing.expect(fake.focus_select);

    gui.setView(.video);
    try testing.expectEqual(View.video, fake.view.?);

    try gui.setTheme("dark");
    try testing.expectEqualStrings("dark", fake.theme.?);

    fake.clipboard = "pasted";
    const clipboard = gui.getClipboard(testing.allocator).?;
    defer testing.allocator.free(clipboard);
    try testing.expectEqualStrings("pasted", clipboard);
    gui.setClipboard("copied");
    try testing.expectEqualStrings("copied", fake.clipboard_written.?);

    fake.shift = .{ .value = 1000, .is_relative = false };
    try testing.expectEqual(@as(i64, 1000), gui.askShift(testing.allocator).?.value);
    fake.move_position = 3;
    try testing.expectEqual(@as(usize, 3), gui.askMovePosition(&.{1}).?);
}

test "confirm unsaved changes asks, saves or discards" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const dir = try testing.allocator.dupe(u8, buffer[0..len]);
    defer testing.allocator.free(dir);
    const target = try std.fs.path.join(testing.allocator, &.{ dir, "saved.ass" });
    defer testing.allocator.free(target);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gui = &f.gui;

    var fake: FakeGui = .{};
    defer fake.deinit();
    gui.setImpl(fake.impl());

    // The application loads an empty file at startup, which marks the state as
    // saved; there is nothing to ask about then.
    try f.subs.unload();
    fake.box_answer = .cancel;
    try testing.expect(!f.undo.needsSave());
    try testing.expect(try gui.confirmUnsavedChanges());
    try testing.expectEqualStrings("", fake.box_title);

    // Make the buffer dirty.
    try f.subs.events().append(try ass_event(testing.allocator));
    try testing.expect(f.undo.push());

    // Cancel keeps the user in the editor.
    try testing.expect(!try gui.confirmUnsavedChanges());
    try testing.expectEqualStrings("Question", fake.box_title);
    try testing.expectEqualStrings("Do you wish to save changes to \"Untitled\"?", fake.box_text);
    try testing.expectEqualSlices(MessageButton, &.{ .save, .discard, .cancel }, fake.box_buttons[0..fake.box_button_count]);

    // Discard proceeds without saving.
    fake.box_answer = .discard;
    try testing.expect(try gui.confirmUnsavedChanges());
    try testing.expectEqual(@as(?[]const u8, null), f.subs.path);

    // Save with no path asks for a destination; canceling the dialog aborts.
    fake.box_answer = .save;
    try testing.expect(!try gui.confirmUnsavedChanges());
    try testing.expectEqual(@as(?[]const u8, null), f.subs.path);

    // A destination saves the file and remembers the path.
    fake.save_path = target;
    try testing.expect(try gui.confirmUnsavedChanges());
    try testing.expectEqualStrings(target, f.subs.path.?);
    try tmp.dir.access(testing.io, "saved.ass", .{});
    try testing.expect(!f.undo.needsSave());

    // With a path, saving does not ask for one.
    try f.subs.events().append(try ass_event(testing.allocator));
    try testing.expect(f.undo.push());
    fake.save_path = null;
    try testing.expect(try gui.confirmUnsavedChanges());
    try testing.expectEqualStrings(target, f.subs.path.?);
}

fn ass_event(gpa: Allocator) !*@import("fmt").ass.Event {
    return @import("fmt").ass.Event.create(gpa, .{ .text = "text" });
}

test "dialog directory follows the last directory, the file and the cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const dir = try testing.allocator.dupe(u8, buffer[0..len]);
    defer testing.allocator.free(dir);
    const subs_path = try std.fs.path.join(testing.allocator, &.{ dir, "a.ass" });
    defer testing.allocator.free(subs_path);

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gui = &f.gui;

    const cwd = try gui.getDialogDir(testing.allocator);
    defer testing.allocator.free(cwd);
    const expected_sentinel = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(expected_sentinel);
    const expected_cwd: []const u8 = expected_sentinel;
    try testing.expectEqualStrings(expected_cwd, cwd);

    f.subs.path = try testing.allocator.dupe(u8, subs_path);
    const from_subs = try gui.getDialogDir(testing.allocator);
    defer testing.allocator.free(from_subs);
    try testing.expectEqualStrings(dir, from_subs);

    try gui.setLastDirectory("/tmp/pictures");
    const last = try gui.getDialogDir(testing.allocator);
    defer testing.allocator.free(last);
    try testing.expectEqualStrings("/tmp/pictures", last);

    try gui.setLastDirectory("/tmp/other");
    const replaced = try gui.getDialogDir(testing.allocator);
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings("/tmp/other", replaced);
}

test "update throttling emits begin and end" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var begins: usize = 0;
    var ends: usize = 0;
    const Counter = struct {
        fn onBegin(counter: *usize) void {
            counter.* += 1;
        }
        fn onEnd(counter: *usize) void {
            counter.* += 1;
        }
    };
    try f.gui.request_begin_update.connect(testing.allocator, &begins, Counter.onBegin);
    try f.gui.request_end_update.connect(testing.allocator, &ends, Counter.onEnd);

    f.gui.beginUpdate();
    f.gui.endUpdate();
    try testing.expectEqual(@as(usize, 1), begins);
    try testing.expectEqual(@as(usize, 1), ends);
}
