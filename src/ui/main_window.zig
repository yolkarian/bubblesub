//! Main window (port of `bubblesub/ui/main_window.py`).
//!
//! Layout (matching the Qt splitters):
//!
//! ```
//! main (vertical)
//! ├── top (horizontal)
//! │   ├── video (vertical: preview, controller, volume)
//! │   └── editor_splitter (vertical)
//! │       ├── audio (spectrogram / timeline / video band / slider)
//! │       └── editor
//! └── console_splitter (horizontal)
//!     ├── subs grid
//!     └── console
//! ```
//!
//! Splitter positions live in `gui.splitters.<name>` as integers (Qt stored
//! `QSplitter.saveState()` blobs; a position is the equivalent here and is
//! readable in the config file).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;
const App = @import("app.zig").App;
const themes = @import("themes.zig");
const views = @import("views.zig");
const menu = @import("menu.zig");
const hotkeys_mod = @import("hotkeys.zig");
const Console = @import("console.zig").Console;
const StatusBar = @import("statusbar.zig").StatusBar;
const SubsGrid = @import("subs_grid.zig").SubsGrid;
const Editor = @import("editor.zig").Editor;
const Audio = @import("audio/main.zig").Audio;
const Video = @import("video.zig").Video;
const AppPanels = @import("app.zig").Panels;

/// `ClosingState`.
pub const ClosingState = enum { ready, waiting_for_confirmation, confirmed };

fn onWindowMapped(_: ?*c.GtkWindow, data: ?*anyopaque) callconv(.c) void {
    const window: *MainWindow = @ptrCast(@alignCast(data.?));
    // Positions only stick once the panes have been allocated, so the
    // defaults are applied from an idle callback after the first layout.
    _ = c.g_idle_add(onApplyDefaultsIdle, window);
}

fn onApplyDefaultsIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const window: *MainWindow = @ptrCast(@alignCast(data.?));
    window.applyDefaultSplitters();
    return gtk.SOURCE_REMOVE;
}

/// A named splitter, persisted in `gui.splitters.<key>`.
const Splitter = struct {
    key: []const u8,
    widget: *c.GtkPaned,
};

pub const MainWindow = struct {
    app: *App,
    window: gtk.Widget,
    root_box: gtk.Widget,
    menu_bar: *menu.MenuBar,
    status_bar: *StatusBar,
    console: *Console,
    subs_grid: *SubsGrid,
    editor: *Editor,
    audio: *Audio,
    video: *Video,

    editor_splitter: *c.GtkPaned,
    top_bar: *c.GtkPaned,
    console_splitter: *c.GtkPaned,
    main_splitter: *c.GtkPaned,

    view_manager: views.ViewManager,
    hotkeys: *hotkeys_mod.Hotkeys,
    closing: ClosingState = .ready,
    /// True while `close` was requested from `api.gui.request_quit`.
    quit_requested: bool = false,

    /// Builds the whole window for `application` (`MainWindow.__init__`).
    pub fn create(app: *App, application: *c.GtkApplication) !*MainWindow {
        const gpa = app.gpa;
        const self = try gpa.create(MainWindow);
        errdefer gpa.destroy(self);

        const window = c.gtk_application_window_new(application);
        c.gtk_window_set_title(@ptrCast(window), "bubblesub");
        c.gtk_window_set_default_size(@ptrCast(window), 1600, 1000);

        // Panels first: the menu bar and status bar need them, and the
        // splitters lay them out.
        const console = try Console.create(app);
        errdefer console.destroy();
        const status_bar = try StatusBar.create(app);
        errdefer status_bar.destroy();
        const subs_grid = try SubsGrid.create(app);
        errdefer subs_grid.destroy();
        const editor = try Editor.create(app);
        errdefer editor.destroy();
        const audio = try Audio.create(app);
        errdefer audio.destroy();
        const video = try Video.create(app);
        errdefer video.destroy();

        // The action group of the menu lives on the window, so the bar is
        // created after the window exists.
        const menu_bar = try menu.MenuBar.create(gpa, app.api, window);
        errdefer menu_bar.destroy();

        self.* = .{
            .app = app,
            .window = window,
            .root_box = gtk.box(c.GTK_ORIENTATION_VERTICAL, 0),
            .menu_bar = menu_bar,
            .status_bar = status_bar,
            .console = console,
            .subs_grid = subs_grid,
            .editor = editor,
            .audio = audio,
            .video = video,
            .editor_splitter = undefined,
            .top_bar = undefined,
            .console_splitter = undefined,
            .main_splitter = undefined,
            .view_manager = views.ViewManager.init(app, @import("app.zig").findWidgetForViews),
            .hotkeys = undefined,
        };
        app.window = window;
        app.menu_bar = menu_bar;
        app.panels = AppPanels{
            .console = console,
            .status_bar = status_bar,
            .subs_grid = subs_grid,
            .editor = editor,
            .audio = audio,
            .video = video,
        };

        // --- splitters -----------------------------------------------------
        // `build_splitter(parent, [(4, audio), (1, editor)], vertical)`
        self.editor_splitter = buildSplitter(app, &.{
            .{ .stretch = 4, .widget = audio.root() },
            .{ .stretch = 1, .widget = editor.root() },
        }, c.GTK_ORIENTATION_VERTICAL);
        self.top_bar = buildSplitter(app, &.{
            .{ .stretch = 1, .widget = video.root() },
            .{ .stretch = 1, .widget = @ptrCast(@alignCast(self.editor_splitter)) },
        }, c.GTK_ORIENTATION_HORIZONTAL);
        self.console_splitter = buildSplitter(app, &.{
            .{ .stretch = 2, .widget = subs_grid.root() },
            .{ .stretch = 1, .widget = console.root() },
        }, c.GTK_ORIENTATION_HORIZONTAL);
        self.main_splitter = buildSplitter(app, &.{
            .{ .stretch = 1, .widget = @ptrCast(@alignCast(self.top_bar)) },
            .{ .stretch = 5, .widget = @ptrCast(@alignCast(self.console_splitter)) },
        }, c.GTK_ORIENTATION_VERTICAL);

        // `video.layout().setContentsMargins(0, 0, 2, 0)` and the editor's
        // left margin: the panels keep a 2 px gap around the vertical split.
        c.gtk_widget_set_margin_end(video.root(), 2);
        c.gtk_widget_set_margin_start(editor.root(), 2);

        // --- window chrome -------------------------------------------------
        const wrapper = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 0);
        gtk.setMargins(wrapper, 8, 8, 8, 8);
        c.gtk_widget_set_hexpand(@ptrCast(@alignCast(self.main_splitter)), gtk.TRUE);
        c.gtk_widget_set_vexpand(@ptrCast(@alignCast(self.main_splitter)), gtk.TRUE);
        gtk.boxAppend(wrapper, @ptrCast(@alignCast(self.main_splitter)));
        c.gtk_widget_set_vexpand(wrapper, gtk.TRUE);

        // macOS shows the menu at the top of the screen instead.
        if (menu_bar.root()) |bar| gtk.boxAppend(self.root_box, bar);
        gtk.boxAppend(self.root_box, wrapper);
        c.gtk_widget_set_vexpand(wrapper, gtk.TRUE);
        gtk.boxAppend(self.root_box, status_bar.root());
        c.gtk_window_set_child(gtk.asWindow(window), self.root_box);

        // --- state ---------------------------------------------------------
        self.restoreFonts();
        self.view_manager.restoreView(&app.cfg.opt);
        self.restoreSplitters();
        self.updateTitle();

        // Qt derives the initial splitter sizes from the stretch factors;
        // GTK needs the positions, and they only stick once the window has a
        // size. `onMap` applies the defaults for the splitters that have no
        // stored position.
        _ = gtk.connect(window, "map", onWindowMapped, self);

        // Hotkeys: one key controller on the window, contexts resolved by the
        // focused widget's target (see `onKeyPressed`).
        self.hotkeys = try gpa.create(hotkeys_mod.Hotkeys);
        self.hotkeys.* = hotkeys_mod.Hotkeys.init(gpa, app.api);
        app.hotkeys = self.hotkeys;
        try self.hotkeys.rebuild();
        const key_controller = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(key_controller, c.GTK_PHASE_CAPTURE);
        _ = gtk.connect(key_controller, "key-pressed", onKeyPressed, self);
        c.gtk_widget_add_controller(window, key_controller);

        // --- signals -------------------------------------------------------
        try app.api.gui.terminated.connect(gpa, self, onTerminated);
        try app.api.gui.request_quit.connect(gpa, self, onRequestQuit);
        try app.api.gui.request_begin_update.connect(gpa, self, onBeginUpdate);
        try app.api.gui.request_end_update.connect(gpa, self, onEndUpdate);
        try app.api.subs.loaded.connect(gpa, self, onSubsLoaded);
        try app.api.cmd.commands_loaded.connect(gpa, self, onCommandsLoaded);
        try app.api.cfg.opt.changed.connect(gpa, self, onOptionsChanged);
        // Menu sensitivity: every popover of the menu bar re-checks the
        // commands when it opens (`_on_menu_about_to_show`), and the signals
        // that can flip a command's state while a menu is already open
        // refresh it again.
        try app.api.subs.selection_changed.connect(gpa, self, onMenuStateChanged);
        try app.api.subs.saved.connect(gpa, self, onMenuStateChangedVoid);
        try app.api.playback.state_changed.connect(gpa, self, onMenuStateChangedPlayback);
        try app.api.playback.pause_changed.connect(gpa, self, onMenuStateChangedBool);
        try app.api.video.stream_loaded.connect(gpa, self, onMenuStateChangedVideoStream);
        try app.api.video.stream_unloaded.connect(gpa, self, onMenuStateChangedVideoStream);
        try app.api.audio.stream_loaded.connect(gpa, self, onMenuStateChangedAudioStream);
        try app.api.audio.stream_unloaded.connect(gpa, self, onMenuStateChangedAudioStream);
        try app.api.cfg.hotkeys.changed.connect(gpa, self, onHotkeyChanged);
        try app.api.cfg.hotkeys.added.connect(gpa, self, onHotkeyChanged);
        try app.api.cfg.hotkeys.deleted.connect(gpa, self, onHotkeyChanged);

        _ = gtk.connect(window, "close-request", onCloseRequest, self);

        // The subtitles grid has the initial focus (`self.subs_grid.setFocus()`).
        _ = c.gtk_widget_grab_focus(subs_grid.root());

        return self;
    }

    pub fn destroy(self: *MainWindow) void {
        const gpa = self.app.gpa;
        self.app.api.gui.terminated.disconnectAll(self);
        self.app.api.gui.request_quit.disconnectAll(self);
        self.app.api.gui.request_begin_update.disconnectAll(self);
        self.app.api.gui.request_end_update.disconnectAll(self);
        self.app.api.subs.loaded.disconnectAll(self);
        self.app.api.cmd.commands_loaded.disconnectAll(self);
        self.app.api.cfg.opt.changed.disconnectAll(self);
        self.app.api.subs.selection_changed.disconnectAll(self);
        self.app.api.subs.saved.disconnectAll(self);
        self.app.api.playback.state_changed.disconnectAll(self);
        self.app.api.playback.pause_changed.disconnectAll(self);
        self.app.api.video.stream_loaded.disconnectAll(self);
        self.app.api.video.stream_unloaded.disconnectAll(self);
        self.app.api.audio.stream_loaded.disconnectAll(self);
        self.app.api.audio.stream_unloaded.disconnectAll(self);
        self.app.api.cfg.hotkeys.changed.disconnectAll(self);
        self.app.api.cfg.hotkeys.added.disconnectAll(self);
        self.app.api.cfg.hotkeys.deleted.disconnectAll(self);

        self.hotkeys.deinit();
        gpa.destroy(self.hotkeys);

        // Drop the focus before any panel goes away: `GtkRoot` holds a weak
        // reference to the focused widget, and a window torn down with a
        // focus widget that some panel already freed would unparent the freed
        // pointer during `gtk_window_destroy`.
        c.gtk_root_set_focus(@ptrCast(self.window), null);

        self.console.destroy();
        self.status_bar.destroy();
        self.subs_grid.destroy();
        self.editor.destroy();
        self.audio.destroy();
        self.video.destroy();
        self.menu_bar.destroy();

        self.app.panels = null;
        self.app.menu_bar = null;
        self.app.window = null;
        c.gtk_window_destroy(gtk.asWindow(self.window));
        gpa.destroy(self);
    }

    /// `_setup_menu` — also called when commands or options changed.
    pub fn setupMenu(self: *MainWindow) void {
        self.menu_bar.rebuild() catch |err| {
            self.app.api.log.err("problem building the menu: {s}", .{@errorName(err)});
        };
    }

    /// `_update_title`: `bubblesub - <path>` or plain `bubblesub`.
    pub fn updateTitle(self: *MainWindow) void {
        const gpa = self.app.gpa;
        const title = if (self.app.api.subs.path) |path|
            gpa.print("bubblesub - {s}", .{path}) catch return
        else
            gpa.dupe(u8, "bubblesub") catch return;
        defer gpa.free(title);
        const title_z = gpa.dupeSentinel(u8, title, 0) catch return;
        defer gpa.free(title_z);
        c.gtk_window_set_title(gtk.asWindow(self.window), title_z);
    }

    fn splitters(self: *MainWindow) [5]Splitter {
        return .{
            .{ .key = "audio", .widget = @ptrCast(@alignCast(self.audio.root())) },
            .{ .key = "top", .widget = self.top_bar },
            .{ .key = "editor", .widget = self.editor_splitter },
            .{ .key = "main", .widget = self.main_splitter },
            .{ .key = "console", .widget = self.console_splitter },
        };
    }

    /// `_restore_splitters`: positions from `gui.splitters.<key>`.
    pub fn restoreSplitters(self: *MainWindow) void {
        for (self.splitters()) |splitter| {
            const path = splitterPath(splitter.key);
            const value = self.app.cfg.opt.lookup(path) orelse continue;
            if (value.* != .integer) continue;
            const position: c_int = @intCast(std.math.clamp(value.integer, 0, std.math.maxInt(i32)));
            c.gtk_paned_set_position(splitter.widget, position);
        }
    }

    /// Default positions from the stretch factors of `build_splitter` calls
    /// (`QSplitter` distributes the space proportionally on first show).
    pub fn applyDefaultSplitters(self: *MainWindow) void {
        const height: u32 = @intCast(@max(0, c.gtk_widget_get_height(self.window)));
        const width: u32 = @intCast(@max(0, c.gtk_widget_get_width(self.window)));
        if (height == 0 or width == 0) return;

        // `QSplitter` distributes only the *extra* space by the stretch
        // factors, so these fractions reproduce the reference layout
        // (docs/screen.png) rather than the factors themselves. Each
        // fraction is relative to the space of its own paned: the editor
        // splitter lives inside the top half of the main splitter.
        const main_position = height * 450 / 1000;
        const defaults = [_]struct { key: []const u8, widget: *c.GtkPaned, position: u32 }{
            // top (video + spectrogram/editor) vs. subtitles grid + console
            .{ .key = "main", .widget = self.main_splitter, .position = main_position },
            // video vs. spectrogram/editor
            .{ .key = "top", .widget = self.top_bar, .position = width * 390 / 1000 },
            // spectrogram vs. editor, within the top part
            .{ .key = "editor", .widget = self.editor_splitter, .position = main_position * 600 / 1000 },
            // subtitles grid vs. console
            .{ .key = "console", .widget = self.console_splitter, .position = width * 640 / 1000 },
        };
        for (defaults) |splitter| {
            if (self.app.cfg.opt.lookup(splitterPath(splitter.key)) != null) continue;
            c.gtk_paned_set_position(splitter.widget, @intCast(splitter.position));
        }
    }

    /// `_store_splitters`: writes the current positions.
    pub fn storeSplitters(self: *MainWindow) void {
        for (self.splitters()) |splitter| {
            const position = c.gtk_paned_get_position(splitter.widget);
            self.app.cfg.opt.put(splitterPath(splitter.key), .{ .integer = position }) catch {};
        }
    }

    /// `_restore_fonts`: `gui.fonts.main` is a Qt font description.
    pub fn restoreFonts(self: *MainWindow) void {
        const value = self.app.cfg.opt.lookup("gui.fonts.main") orelse return;
        if (value.* != .string) return;
        const font = themes.Font.parse(value.string) orelse return;
        self.app.theme.setFont(self.app.gpa, font) catch {};
    }

    /// `_store_fonts`: writes the current font back in Qt's string form.
    pub fn storeFonts(self: *MainWindow) void {
        const gpa = self.app.gpa;
        const font = self.app.theme.font orelse return;
        // `put` takes ownership of the string.
        const text = font.toOwnedString(gpa) catch return;
        self.app.cfg.opt.put("gui.fonts.main", .{ .string = text }) catch gpa.free(text);
    }

    /// `closeEvent`: confirm unsaved changes once, then quit.
    pub fn requestClose(self: *MainWindow) void {
        switch (self.closing) {
            .confirmed => {
                // Qt's `event.accept()` closes the window and quits the
                // application; the widgets then die with the window. GTK
                // would finalize every child here, so the panels could no
                // longer unparent (and free) their own widgets in
                // `MainWindow.destroy`. Quit the main loop instead and let
                // the orderly `destroy` path tear the window down after
                // `g_application_run` returned.
                self.app.api.gui.terminated.emit({});
                if (c.gtk_window_get_application(gtk.asWindow(self.window))) |application| {
                    c.g_application_quit(@ptrCast(application));
                } else {
                    c.gtk_window_destroy(gtk.asWindow(self.window));
                }
            },
            .waiting_for_confirmation => {},
            .ready => {
                self.closing = .waiting_for_confirmation;
                const ok = self.app.api.gui.confirmUnsavedChanges() catch false;
                if (!ok) {
                    self.closing = .ready;
                    return;
                }
                self.closing = .confirmed;
                self.requestClose();
            },
        }
    }

    /// `HotkeyManager` context of the currently focused widget: the
    /// spectrogram and the subtitles grid have their own; everything else is
    /// global.
    pub fn focusContext(self: *MainWindow) cfg.HotkeyContext {
        const focus = c.gtk_root_get_focus(@ptrCast(self.window));
        if (focus == null) return .global;
        var current: gtk.OptionalWidget = @ptrCast(focus);
        while (current) |widget| {
            if (widget == self.subs_grid.root()) return .subtitles_grid;
            if (widget == self.audio.root()) return .spectrogram;
            current = c.gtk_widget_get_parent(widget);
        }
        return .global;
    }
};

/// `gui.splitters.<key>` option path (static, no allocation).
fn splitterPath(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "audio")) return "gui.splitters.audio";
    if (std.mem.eql(u8, key, "top")) return "gui.splitters.top";
    if (std.mem.eql(u8, key, "editor")) return "gui.splitters.editor";
    if (std.mem.eql(u8, key, "main")) return "gui.splitters.main";
    return "gui.splitters.console";
}

const SplitterChild = struct { stretch: u32, widget: gtk.Widget };

/// `build_splitter`: a paned widget with the given children; the stretch
/// factor becomes the child's resize/shrink behaviour (`QSplitter` divides
/// the extra space by the factors; GTK only expands the last resizing child).
fn buildSplitter(app: *App, children: []const SplitterChild, orientation: c.GtkOrientation) *c.GtkPaned {
    _ = app;
    const paned: *c.GtkPaned = @ptrCast(@alignCast(c.gtk_paned_new(orientation)));
    c.gtk_paned_set_start_child(paned, children[0].widget);
    c.gtk_paned_set_end_child(paned, children[1].widget);
    // `setStretchFactor(i, f)`: a larger factor means "absorbs the extra
    // space". GTK gives that role to the resizing child; the factor decides
    // which one it is.
    if (children[0].stretch >= children[1].stretch) {
        c.gtk_paned_set_resize_start_child(paned, gtk.TRUE);
        c.gtk_paned_set_shrink_start_child(paned, gtk.FALSE);
        c.gtk_paned_set_resize_end_child(paned, gtk.FALSE);
        c.gtk_paned_set_shrink_end_child(paned, gtk.TRUE);
    } else {
        c.gtk_paned_set_resize_start_child(paned, gtk.FALSE);
        c.gtk_paned_set_shrink_start_child(paned, gtk.TRUE);
        c.gtk_paned_set_resize_end_child(paned, gtk.TRUE);
        c.gtk_paned_set_shrink_end_child(paned, gtk.FALSE);
    }
    return paned;
}

// ---------------------------------------------------------------------------
// Signal handlers
// ---------------------------------------------------------------------------

fn onTerminated(ctx: *MainWindow) void {
    ctx.storeSplitters();
    ctx.view_manager.storeView(ctx.app.gpa, &ctx.app.cfg.opt) catch |err| {
        ctx.app.api.log.err("problem storing widget visibility: {s}", .{@errorName(err)});
    };
    ctx.storeFonts();
    ctx.console.storeHistory();
}

fn onRequestQuit(ctx: *MainWindow, request: api.gui.QuitRequest) void {
    ctx.quit_requested = true;
    // The `quit` command already confirmed (or was told to discard) the
    // unsaved changes; asking again would show the dialog twice.
    if (request.confirmed and ctx.closing == .ready) ctx.closing = .confirmed;
    ctx.requestClose();
}

fn onBeginUpdate(ctx: *MainWindow) void {
    // `setUpdatesEnabled(False)`: GTK has no switch for that, but a widget
    // that is not mapped does not redraw either, and the batch of changes is
    // painted once when the strip is shown again.
    _ = ctx;
}

fn onEndUpdate(ctx: *MainWindow) void {
    if (c.gtk_widget_get_parent(ctx.root_box) != null) c.gtk_widget_queue_draw(ctx.root_box);
}

fn onSubsLoaded(ctx: *MainWindow) void {
    ctx.updateTitle();
    ctx.menu_bar.refreshSensitivity();
}

fn onMenuStateChanged(ctx: *MainWindow, _: api.SelectionChange) void {
    ctx.menu_bar.refreshSensitivity();
}

fn onMenuStateChangedVoid(ctx: *MainWindow) void {
    ctx.menu_bar.refreshSensitivity();
}

fn onMenuStateChangedPlayback(ctx: *MainWindow, _: api.PlaybackState) void {
    ctx.menu_bar.refreshSensitivity();
}

fn onMenuStateChangedBool(ctx: *MainWindow, _: bool) void {
    ctx.menu_bar.refreshSensitivity();
}

fn onMenuStateChangedVideoStream(ctx: *MainWindow, _: *api.VideoStream) void {
    ctx.menu_bar.refreshSensitivity();
}

fn onMenuStateChangedAudioStream(ctx: *MainWindow, _: *api.AudioStream) void {
    ctx.menu_bar.refreshSensitivity();
}

fn onCommandsLoaded(ctx: *MainWindow) void {
    ctx.setupMenu();
}

fn onOptionsChanged(ctx: *MainWindow) void {
    ctx.setupMenu();
}

fn onHotkeyChanged(ctx: *MainWindow, _: *const cfg.Hotkey) void {
    ctx.hotkeys.rebuild() catch |err| {
        ctx.app.api.log.err("problem rebuilding hotkeys: {s}", .{@errorName(err)});
    };
}

fn onCloseRequest(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *MainWindow = @ptrCast(@alignCast(data.?));
    // The default handler would destroy the window before the confirmation
    // runs; `requestClose` destroys it itself once the user agrees.
    self.requestClose();
    return gtk.TRUE;
}

fn onKeyPressed(
    _: ?*c.GtkEventControllerKey,
    keyval: c.guint,
    keycode: c.guint,
    state: c.GdkModifierType,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *MainWindow = @ptrCast(@alignCast(data.?));

    // Qt gives the focused widget the key event first: a plain `Return` bound
    // to a command must not fire while the user types in the console prompt or
    // an editor. Only shortcuts with Ctrl/Alt/Super are global in that case.
    const focus = c.gtk_root_get_focus(@ptrCast(self.window));
    if (focus != null and isTextWidget(@ptrCast(focus))) {
        const global_modifiers = c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK | c.GDK_META_MASK;
        if ((state & global_modifiers) == 0) return gtk.FALSE;
    }

    const context = self.focusContext();
    const key = hotkeys_mod.shortcutKeyval(c.gtk_widget_get_display(self.window), keyval, keycode, state);
    if (self.hotkeys.activate(context, key, state)) return gtk.TRUE;
    return gtk.FALSE;
}

/// Whether the widget consumes plain character keys (editable or text view).
fn isTextWidget(widget: gtk.Widget) bool {
    if (gtk.isEditable(widget)) return true;
    if (c.g_type_check_instance_is_a(@ptrCast(widget), c.gtk_text_view_get_type()) != 0) return true;
    return false;
}

const testing = std.testing;

test "splitter option paths" {
    try testing.expectEqualStrings("gui.splitters.audio", splitterPath("audio"));
    try testing.expectEqualStrings("gui.splitters.top", splitterPath("top"));
    try testing.expectEqualStrings("gui.splitters.editor", splitterPath("editor"));
    try testing.expectEqualStrings("gui.splitters.main", splitterPath("main"));
    try testing.expectEqualStrings("gui.splitters.console", splitterPath("console"));
}
