//! `api.gui.Impl` — the GUI half of the commands (port of the `QWidget`
//! manipulation the Python commands did via `api.gui.exec`).
//!
//! Every dialog function blocks: it opens a modal window and spins a nested
//! `GMainLoop` (`gtk.runModal`) until the user answers, then returns the
//! answer. Asynchronous GTK APIs (GtkFileDialog, clipboard reads) are wrapped
//! the same way.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;
const themes = @import("themes.zig");
const views = @import("views.zig");
const common = @import("dialogs/common.zig");
const App = @import("app.zig").App;
const MainWindow = @import("main_window.zig").MainWindow;

/// The concrete implementation; `app.window` and `app.panels` must be set.
pub const GuiImpl = struct {
    app: *App,

    pub fn init(app: *App) api.gui.Impl {
        return .{ .ctx = app, .vtable = &vtable };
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

    fn appOf(ctx: *anyopaque) *App {
        return @ptrCast(@alignCast(ctx));
    }

    fn windowOf(app: *App) gtk.OptionalWidget {
        return app.windowPtr();
    }

    // --- widgets -------------------------------------------------------

    fn isWidgetVisible(ctx: *anyopaque, target: api.TargetWidget) bool {
        const app = appOf(ctx);
        // `GuiApi.is_widget_visible` raises for unknown widgets; without a
        // widget the command reports "not available".
        const widget = app.targetWidget(target) orelse return false;
        return gtk.isEffectivelyVisible(widget);
    }

    fn showWidget(ctx: *anyopaque, target: api.TargetWidget, mode: api.ShowMode) void {
        const app = appOf(ctx);
        if (app.targetWidget(target)) |widget| {
            const visible = gtk.isVisible(widget);
            const show = switch (mode) {
                .show => true,
                .hide => false,
                .toggle => !visible,
            };
            gtk.setVisible(widget, show);
        }
    }

    fn focusWidget(ctx: *anyopaque, target: api.TargetWidget, select: bool) void {
        const app = appOf(ctx);
        const widget = app.targetWidget(target) orelse return;
        if (!gtk.isVisible(widget)) return;
        _ = c.gtk_widget_grab_focus(widget);
        if (select) {
            // `widget.selectAll()`: entries and spin buttons are editables,
            // the text and note editors are text views.
            if (gtk.isEditable(widget)) {
                c.gtk_editable_select_region(@ptrCast(widget), 0, -1);
            } else if (gtk.isTextView(widget)) {
                const buffer = c.gtk_text_view_get_buffer(@ptrCast(widget));
                var start: c.GtkTextIter = undefined;
                var end: c.GtkTextIter = undefined;
                c.gtk_text_buffer_get_bounds(buffer, &start, &end);
                c.gtk_text_buffer_select_range(buffer, &start, &end);
            }
        }
    }

    fn setView(ctx: *anyopaque, view: api.View) void {
        const app = appOf(ctx);
        const window: *MainWindow = windowFromApp(app) orelse return;
        // `ViewManager.set_view` + `_run_view`: pause playback, then apply.
        app.api.playback.setPaused(true);
        window.view_manager.setView(viewFromApi(view));
    }

    fn setTheme(ctx: *anyopaque, name: []const u8) anyerror!void {
        const app = appOf(ctx);
        const kind = themes.ThemeKind.fromName(name) orelse {
            app.api.log.err("unknown theme: \"{s}\"", .{name});
            return;
        };
        try app.theme.apply(app.gpa, kind);
        // `put` takes ownership: `kind.name()` is a static string, so it has
        // to be copied before it enters the option tree.
        const name_copy = app.gpa.dupe(u8, kind.name()) catch return;
        app.cfg.opt.put("gui.current_theme", .{ .string = name_copy }) catch app.gpa.free(name_copy);
        app.themeChanged();
    }

    // --- message and file dialogs --------------------------------------

    fn messageBox(
        ctx: *anyopaque,
        title: []const u8,
        text: []const u8,
        buttons: []const api.MessageButton,
        default: api.MessageButton,
    ) ?api.MessageButton {
        const app = appOf(ctx);
        return common.messageBox(app.gpa, windowOf(app), title, text, buttons, default);
    }

    fn openFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
    ) ?[]u8 {
        return runFileDialog(ctx, gpa, .open, title, filter, directory, null);
    }

    fn saveFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        return runFileDialog(ctx, gpa, .save, title, filter, directory, file_name);
    }

    const FileMode = enum { open, save };

    const FileDialogState = struct {
        gpa: Allocator,
        loop: *c.GMainLoop,
        /// Which async call was started: the finish function of the
        /// `GAsyncResult` depends on it (`gtk_file_dialog_open_finish` on a
        /// result of `gtk_file_dialog_save` always fails with
        /// `G_IO_ERROR_FAILED`, i.e. every save looked cancelled).
        mode: FileMode,
        /// Owned result path (null when cancelled); handed to the caller.
        path: ?[]u8 = null,
        dialog: ?*c.GtkFileDialog = null,
    };

    fn runFileDialog(
        ctx: *anyopaque,
        gpa: Allocator,
        mode: FileMode,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        if (gtk.isTerminating()) return null;
        const app = appOf(ctx);
        const dialog = c.gtk_file_dialog_new();
        defer c.g_object_unref(@ptrCast(dialog));

        const title_z = gpa.dupeSentinel(u8, title, 0) catch return null;
        defer gpa.free(title_z);
        c.gtk_file_dialog_set_title(dialog, title_z);
        c.gtk_file_dialog_set_modal(dialog, gtk.TRUE);

        // A `GListStore` of `GtkFileFilter` keeps the filter alive for the
        // duration of the dialog.
        var store: ?*c.GListStore = null;
        if (filter) |f| {
            const file_filter = c.gtk_file_filter_new();
            defer c.g_object_unref(@ptrCast(file_filter));
            const name_z = gpa.dupeSentinel(u8, f.name, 0) catch return null;
            defer gpa.free(name_z);
            c.gtk_file_filter_set_name(file_filter, name_z);
            for (f.patterns) |pattern| {
                const pattern_z = gpa.dupeSentinel(u8, pattern, 0) catch return null;
                defer gpa.free(pattern_z);
                c.gtk_file_filter_add_pattern(file_filter, pattern_z);
            }
            store = c.g_list_store_new(c.gtk_file_filter_get_type());
            c.g_list_store_append(store, file_filter);
            c.gtk_file_dialog_set_filters(dialog, @ptrCast(store));
        }
        defer if (store) |s| c.g_object_unref(@ptrCast(s));

        var folder_file: ?*c.GFile = null;
        defer if (folder_file) |file| c.g_object_unref(@ptrCast(file));
        if (directory) |dir_path| {
            if (dir_path.len > 0) {
                const dir_z = gpa.dupeSentinel(u8, dir_path, 0) catch return null;
                defer gpa.free(dir_z);
                folder_file = c.g_file_new_for_path(dir_z);
                if (folder_file) |file| c.gtk_file_dialog_set_initial_folder(dialog, file);
            }
        }
        if (file_name) |name| {
            const name_z = gpa.dupeSentinel(u8, name, 0) catch return null;
            defer gpa.free(name_z);
            c.gtk_file_dialog_set_initial_name(dialog, name_z);
        }

        const state = gpa.create(FileDialogState) catch return null;
        defer gpa.destroy(state);
        const loop = c.g_main_loop_new(null, gtk.FALSE);
        defer c.g_main_loop_unref(loop);
        state.* = .{ .gpa = gpa, .loop = loop.?, .mode = mode, .dialog = dialog };

        const cancellable = c.g_cancellable_new().?;
        defer c.g_object_unref(@ptrCast(cancellable));
        var pending: gtk.PendingAnswer = .{ .dismiss = gtk.cancelPending, .ctx = cancellable };

        const parent: ?*c.GtkWindow = if (windowOf(app)) |w| gtk.asWindow(w) else null;
        switch (mode) {
            .open => c.gtk_file_dialog_open(dialog, parent, cancellable, onFileChosen, state),
            .save => c.gtk_file_dialog_save(dialog, parent, cancellable, onFileChosen, state),
        }
        gtk.beginWait(&pending);
        c.g_main_loop_run(loop);
        gtk.endWait(&pending);

        const path = state.path;
        // The loop ended; drop the state's ownership into the caller's hands.
        state.path = null;
        return path;
    }

    fn onFileChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const state: *FileDialogState = @ptrCast(@alignCast(data.?));
        const dialog: *c.GtkFileDialog = @ptrCast(@alignCast(source.?));
        var err: [*c]c.GError = null;
        // The finish function must match the call that produced `result`:
        // `gtk_file_dialog_save_finish` additionally resolves the entered
        // name to a file in the chosen folder, which `open_finish` never
        // does (`NULL` on a save result).
        const file = switch (state.mode) {
            .open => c.gtk_file_dialog_open_finish(dialog, result, &err),
            .save => c.gtk_file_dialog_save_finish(dialog, result, &err),
        };
        if (err != null) {
            // Cancelled or dismissed: no answer.
            c.g_error_free(err);
        } else if (file) |f| {
            defer c.g_object_unref(@ptrCast(f));
            const raw = c.g_file_get_path(f);
            if (raw != null) {
                defer c.g_free(@ptrCast(raw));
                state.path = state.gpa.dupe(u8, std.mem.span(raw)) catch null;
            }
        }
        c.g_main_loop_quit(state.loop);
    }

    // --- prompts --------------------------------------------------------

    fn askTime(ctx: *anyopaque, request: api.TimeJumpRequest) ?api.TimeJumpResult {
        const app = appOf(ctx);
        // `time_jump_dialog` default labels (both "Time:").
        return common.timeJumpDialog(app.gpa, windowOf(app), request, "Time:", "Time:");
    }

    fn askNumber(
        ctx: *anyopaque,
        title: []const u8,
        label: []const u8,
        min: i64,
        max: i64,
        value: i64,
    ) ?i64 {
        const app = appOf(ctx);
        return common.askNumber(app.gpa, windowOf(app), title, label, min, max, value);
    }

    // --- command dialogs (owned by the Dialogs group) --------------------

    fn showFileProperties(ctx: *anyopaque) anyerror!void {
        const app = appOf(ctx);
        return @import("dialogs/file_properties.zig").show(app);
    }

    fn showStylesManager(ctx: *anyopaque) anyerror!void {
        const app = appOf(ctx);
        return @import("dialogs/styles_manager.zig").show(app);
    }

    fn showSpellCheck(ctx: *anyopaque, language: []const u8) anyerror!void {
        const app = appOf(ctx);
        return @import("dialogs/spellcheck.zig").show(app, language);
    }

    fn showSearch(ctx: *anyopaque, replace: bool) anyerror!void {
        const app = appOf(ctx);
        return @import("dialogs/search.zig").show(app, replace);
    }

    fn searchRepeat(ctx: *anyopaque, reverse: bool) anyerror!bool {
        const app = appOf(ctx);
        return @import("dialogs/search.zig").repeat(app, reverse);
    }

    fn askShift(ctx: *anyopaque, gpa: Allocator) ?api.ShiftRequest {
        const app = appOf(ctx);
        return @import("dialogs/sub_shift.zig").askShift(app, gpa);
    }

    fn askMovePosition(ctx: *anyopaque, indexes: []const usize) ?usize {
        const app = appOf(ctx);
        return @import("dialogs/sub_move.zig").askMovePosition(app, indexes);
    }

    // --- clipboard -------------------------------------------------------

    const ClipboardState = struct {
        gpa: Allocator,
        loop: *c.GMainLoop,
        text: ?[]u8 = null,
    };

    fn getClipboard(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        if (gtk.isTerminating()) return null;
        const app = appOf(ctx);
        const widget = app.window orelse return null;
        const clipboard = c.gtk_widget_get_clipboard(widget);
        if (clipboard == null) return null;

        const state = gpa.create(ClipboardState) catch return null;
        defer gpa.destroy(state);
        const loop = c.g_main_loop_new(null, gtk.FALSE);
        defer c.g_main_loop_unref(loop);
        state.* = .{ .gpa = gpa, .loop = loop.? };

        const cancellable = c.g_cancellable_new().?;
        defer c.g_object_unref(@ptrCast(cancellable));
        var pending: gtk.PendingAnswer = .{ .dismiss = gtk.cancelPending, .ctx = cancellable };
        c.gdk_clipboard_read_text_async(clipboard, cancellable, onClipboardRead, state);
        gtk.beginWait(&pending);
        c.g_main_loop_run(loop);
        gtk.endWait(&pending);
        const text = state.text;
        state.text = null;
        return text;
    }

    fn onClipboardRead(source: ?*c.GObject, result: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const state: *ClipboardState = @ptrCast(@alignCast(data.?));
        const clipboard: *c.GdkClipboard = @ptrCast(@alignCast(source.?));
        var err: [*c]c.GError = null;
        const raw = c.gdk_clipboard_read_text_finish(clipboard, result, &err);
        if (err != null) {
            c.g_error_free(err);
        } else if (raw != null) {
            defer c.g_free(@ptrCast(raw));
            state.text = state.gpa.dupe(u8, std.mem.span(raw)) catch null;
        }
        c.g_main_loop_quit(state.loop);
    }

    fn setClipboard(ctx: *anyopaque, text: []const u8) void {
        const app = appOf(ctx);
        const widget = app.window orelse return;
        const clipboard = c.gtk_widget_get_clipboard(widget);
        if (clipboard == null) return;
        const text_z = app.gpa.dupeSentinel(u8, text, 0) catch return;
        defer app.gpa.free(text_z);
        c.gdk_clipboard_set_text(clipboard, text_z);
    }
};

/// Finds the `MainWindow` behind the app (the window is owned by it).
fn windowFromApp(app: *App) ?*MainWindow {
    if (app.main_window) |window| return window;
    return null;
}

/// `api.View` → `views.View`.
fn viewFromApi(view: api.View) views.View {
    return switch (view) {
        .full => .full,
        .audio => .audio,
        .video => .video,
        .subs => .subs,
    };
}

const testing = std.testing;

test "view conversion covers every view" {
    try testing.expectEqual(views.View.full, viewFromApi(.full));
    try testing.expectEqual(views.View.audio, viewFromApi(.audio));
    try testing.expectEqual(views.View.video, viewFromApi(.video));
    try testing.expectEqual(views.View.subs, viewFromApi(.subs));
}
