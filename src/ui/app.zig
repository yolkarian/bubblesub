//! UI context shared by every panel (the counterpart of the attributes the
//! Python `MainWindow` kept on itself).
//!
//! Panels are created by `main_window.zig` and registered here so that the
//! `GuiApi` implementation can find their widgets by target name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cfg = @import("cfg");

const gtk = @import("gtk.zig");
const c = gtk.c;
const themes = @import("themes.zig");
const Console = @import("console.zig").Console;
const StatusBar = @import("statusbar.zig").StatusBar;
const SubsGrid = @import("subs_grid.zig").SubsGrid;
const Editor = @import("editor.zig").Editor;
const Audio = @import("audio/main.zig").Audio;
const Video = @import("video.zig").Video;
const MenuBar = @import("menu.zig").MenuBar;
const hotkeys = @import("hotkeys.zig");

/// One panel the window hosts. Panels are created by their owning module and
/// registered here; the union keeps the concrete types out of the window.
pub const Panels = struct {
    console: *Console,
    status_bar: *StatusBar,
    subs_grid: *SubsGrid,
    editor: *Editor,
    audio: *Audio,
    video: *Video,
};

/// `App` — everything a panel needs.
pub const App = struct {
    gpa: Allocator,
    io: Io,
    api: *api.Api,
    cfg: *cfg.Config,
    /// The main window; valid from `main_window.create` on.
    window: gtk.Widget = null,
    theme: themes.Theme = .{},
    hotkeys: *hotkeys.Hotkeys = undefined,
    menu_bar: ?*MenuBar = null,
    panels: ?Panels = null,
    /// The window object; it owns the widgets and is destroyed first, so the
    /// pointer is only valid while the window lives.
    main_window: ?*@import("main_window.zig").MainWindow = null,

    /// Looks a target widget up among the panels (used by `show-widget`,
    /// `focus-widget` and the view manager). A missing panel yields null.
    pub fn targetWidget(self: *App, target: api.TargetWidget) ?gtk.Widget {
        const panels = self.panels orelse return null;
        if (self.menu_bar) |bar| {
            _ = bar;
        }
        if (panels.console.targetWidget(target)) |widget| return widget;
        if (panels.status_bar.targetWidget(target)) |widget| return widget;
        if (panels.subs_grid.targetWidget(target)) |widget| return widget;
        if (panels.editor.targetWidget(target)) |widget| return widget;
        if (panels.audio.targetWidget(target)) |widget| return widget;
        if (panels.video.targetWidget(target)) |widget| return widget;
        return null;
    }

    /// The window pointer as the modal helpers want it.
    pub fn windowPtr(self: *App) ?gtk.Window {
        const widget = self.window orelse return null;
        return @ptrCast(widget);
    }
};

/// Adapter so `views.ViewManager` can look widgets up through an `App`.
pub fn findWidgetForViews(ctx: *anyopaque, target: api.TargetWidget) ?gtk.Widget {
    const app: *App = @ptrCast(@alignCast(ctx));
    return app.targetWidget(target);
}
