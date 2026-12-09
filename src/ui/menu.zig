//! Menus (port of `bubblesub/ui/menu.py`).
//!
//! The configuration (`cfg.MenuConfig`) is a tree of labels and command lines.
//! Building happens in two steps so the interesting part can be tested
//! without a display:
//!
//! 1. `buildSpec` turns the configuration tree into an owned `Entry` tree,
//!    expanding the `!recent!`, `!themes!` and `!plugins!` placeholders and
//!    looking up the shortcut bound to each command line;
//! 2. `MenuBar` turns that into one `GMenu` model for a `GtkPopoverMenuBar`
//!    (the classic menu bar of the Qt original, `QMainWindow.menuBar()`),
//!    plus a `GSimpleActionGroup` with one `GSimpleAction` per entry that runs
//!    the command lines. On macOS the same model is the application's menu
//!    bar at the top of the screen instead.
//!
//! `MenuButton` keeps the `GtkMenuButton`-based mechanism for the menus that
//! are popovers anchored to a widget — the subtitles grid context menu.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const cfg = @import("cfg");
const api = @import("api");
const plugin = @import("plugin");
const themes = @import("themes.zig");

const gtk = @import("gtk.zig");
const hotkeys_mod = @import("hotkeys.zig");
const macos = @import("macos.zig");
const c = gtk.c;

/// What activating an entry does.
pub const ActionKind = enum {
    /// Run a command line through `api.cmd.runCmdline`.
    command,
    /// `LoadRecentFileAction`: load the file (`entry.payload` is the path).
    load_recent_file,
    /// `LoadThemeAction`: switch the theme (`entry.payload` is the theme).
    load_theme,
    /// Group separator.
    separator,
};

pub const Entry = struct {
    kind: ActionKind,
    /// Display label (mnemonics still use Qt's `&`).
    label: []const u8 = "",
    /// Shortcut bound to the command line, shown after the label.
    shortcut: ?[]const u8 = null,
    /// Command line, file path or theme name.
    payload: []const u8 = "",
    /// `false` for the "(no recent files found)" placeholders.
    enabled: bool = true,
    /// Nested entries of a submenu.
    children: []const Entry = &.{},
    /// Whether this entry is a submenu holder rather than a plain action.
    nested: bool = false,
};

/// Inputs of the model builder. Everything is borrowed.
pub const SpecContext = struct {
    /// Hotkeys of the menu's context, used to look the shortcut of each
    /// command line up (`MenuBuilder.hotkey_map`).
    hotkeys: []const cfg.Hotkey,
    hotkey_context: cfg.HotkeyContext,
    /// `cfg.opt` recent files, in order.
    recent_files: []const []const u8,
    /// Plugin menu items (already sorted); empty when none are loaded.
    plugin_menu: []const cfg.MenuItem = &.{},
};

/// Shortcut bound to `cmdline` in `context`; later configuration lines win,
/// like the dict built by `_build_hotkey_map`.
pub fn shortcutFor(hotkeys: []const cfg.Hotkey, context: cfg.HotkeyContext, cmdline: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (hotkeys) |hotkey| {
        if (hotkey.context != context) continue;
        if (!std.mem.eql(u8, hotkey.cmdline, cmdline)) continue;
        found = hotkey.shortcut;
    }
    return found;
}

/// Port of `MenuBuilder.build` and the `build_*` methods. Every string in the
/// result is allocated from `arena`.
pub fn buildSpec(arena: Allocator, items: []const cfg.MenuItem, ctx: SpecContext) Allocator.Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try out.ensureTotalCapacity(arena, items.len);
    for (items) |item| {
        const entry = try buildItem(arena, item, ctx);
        // An unlabelled `!recent!`/`!plugins!`/`!themes!` splices its entries
        // into the parent menu, like `MenuBuilder` adding actions to `parent`.
        if (entry.label.len == 0 and entry.nested and
            (item.type == .recent_files or item.type == .plugins or item.type == .themes))
        {
            for (entry.children) |child| try out.append(arena, child);
            continue;
        }
        try out.append(arena, entry);
    }
    return out.toOwnedSlice(arena);
}

fn buildItem(arena: Allocator, item: cfg.MenuItem, ctx: SpecContext) Allocator.Error!Entry {
    return switch (item.type) {
        .separator => .{ .kind = .separator },
        .command => blk: {
            const label = item.label orelse "";
            const cmdline = item.cmdline orelse "";
            break :blk .{
                .kind = .command,
                .label = try arena.dupe(u8, label),
                .shortcut = shortcutFor(ctx.hotkeys, ctx.hotkey_context, cmdline),
                .payload = try arena.dupe(u8, cmdline),
            };
        },
        .submenu => .{
            .kind = .command,
            .label = try arena.dupe(u8, item.label orelse ""),
            .children = try buildSpec(arena, item.children.items, ctx),
            .nested = true,
        },
        .recent_files => blk: {
            const children = try recentFileEntries(arena, ctx.recent_files);
            break :blk .{
                .kind = .command,
                .label = if (item.label) |label| try arena.dupe(u8, label) else "",
                .children = children,
                .nested = true,
            };
        },
        .plugins => blk: {
            const children = if (ctx.plugin_menu.len == 0)
                try placeholder(arena, "(no plugins found)")
            else
                try buildSpec(arena, ctx.plugin_menu, ctx);
            break :blk .{
                .kind = .command,
                .label = if (item.label) |label| try arena.dupe(u8, label) else "",
                .children = children,
                .nested = true,
            };
        },
        .themes => blk: {
            const children = try arena.alloc(Entry, themes.all_kinds.len);
            for (themes.all_kinds, 0..) |kind, i| {
                children[i] = .{
                    .kind = .load_theme,
                    .label = try arena.print("Switch to &{s} theme", .{kind.title()}),
                    .payload = kind.name(),
                };
            }
            break :blk .{
                .kind = .command,
                .label = if (item.label) |label| try arena.dupe(u8, label) else "",
                .children = children,
                .nested = true,
            };
        },
    };
}

fn recentFileEntries(arena: Allocator, files: []const []const u8) Allocator.Error![]Entry {
    if (files.len == 0) return placeholder(arena, "(no recent files found)");
    const entries = try arena.alloc(Entry, files.len);
    for (files, 0..) |file, i| {
        entries[i] = .{
            .kind = .load_recent_file,
            .label = try arena.dupe(u8, file),
            .payload = try arena.dupe(u8, file),
        };
    }
    return entries;
}

fn placeholder(arena: Allocator, text: []const u8) Allocator.Error![]Entry {
    const entries = try arena.alloc(Entry, 1);
    entries[0] = .{ .kind = .command, .label = try arena.dupe(u8, text), .enabled = false };
    return entries;
}

/// Name of the `GtkPopoverMenuBar` in the CSS tree (`menubar`), so the theme
/// can style `menubar > item` like the Qt menu bar.
pub const widget_name = "menubar";

/// Action group name of the window's menu actions; entry `n` of the model
/// refers to `menu.action<n>`. NUL terminated: it is handed to the C API.
pub const action_namespace: [:0]const u8 = "menu";

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

/// Data hung off every `GSimpleAction` of a menu.
const ActionData = struct {
    /// Whose action it is: the bar (main menu) or a `MenuButton`.
    owner: Owner,
    kind: ActionKind,
    /// Command line, recent file path or theme name, owned.
    payload: []u8,
    /// Action name inside the group (`action<n>`), owned.
    name: []u8,

    const Owner = union(enum) {
        bar: *MenuBar,
        button: *MenuButton,
    };

    fn api_(self: *ActionData) *api.Api {
        return switch (self.owner) {
            .bar => |bar| bar.api,
            .button => |button| button.api,
        };
    }

    fn gpa(self: *ActionData) Allocator {
        return switch (self.owner) {
            .bar => |bar| bar.gpa,
            .button => |button| button.gpa,
        };
    }
};

/// `GSimpleAction::activate` is emitted as `(action, GVariant *parameter,
/// user_data)`; the parameter is always NULL for the parameterless actions of
/// these menus, but the slot is still part of the signature.
fn onActivate(_: ?*c.GObject, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const action: *ActionData = @ptrCast(@alignCast(data.?));
    const api_ = action.api_();
    switch (action.kind) {
        .command => api_.cmd.runCmdline(action.payload),
        .load_recent_file => api_.subs.loadAss(action.payload) catch |err| {
            api_.log.err("problem loading {s}: {s}", .{ action.payload, @errorName(err) });
        },
        // `ThemeManager.apply_theme`: what `set-theme` does, so the choice is
        // saved and the custom-drawn panels repaint.
        .load_theme => api_.gui.setTheme(action.payload) catch |err| {
            api_.log.err("problem applying theme {s}: {s}", .{ action.payload, @errorName(err) });
        },
        .separator => {},
    }
}

/// Whether every command of `cmdline` reports `isEnabled` (the menu action's
/// sensitivity). Unparsable command lines count as disabled after logging.
pub fn cmdlineEnabled(cmd_api: *api.CommandApi, cmdline: []const u8) bool {
    const invocations = cmd_api.parseCmdlineLogged(cmdline);
    defer cmd_api.freeInvocations(invocations);
    for (invocations) |*invocation| {
        if (!cmd_api.invocationEnabled(invocation)) return false;
    }
    return true;
}

/// Re-evaluates the sensitivity of every command action of one menu
/// (`_on_menu_about_to_show`): the enabled state of a command depends on the
/// selection, the loaded file, the undo stack and the playback state, so it is
/// refreshed whenever a menu opens (the GTK menu models are built once and
/// bound to the actions, which GTK then re-reads).
fn refreshActions(actions: []const *ActionData) void {
    for (actions) |action| {
        if (action.kind != .command) continue;
        const enabled = cmdlineEnabled(&action.api_().cmd, action.payload);
        setEnabled(action, enabled);
    }
}

fn setEnabled(action: *ActionData, enabled: bool) void {
    const map: *c.GActionMap = switch (action.owner) {
        .bar => |bar| bar.actionMap() orelse return,
        .button => |button| @ptrCast(button.group orelse return),
    };
    const name_z = action.gpa().dupeSentinel(u8, action.name, 0) catch return;
    defer action.gpa().free(name_z);
    // `g_action_map_lookup_action` returns a borrowed reference: the map keeps
    // owning the action, unref-ing it here would leave a dangling entry.
    const found = c.g_action_map_lookup_action(map, name_z);
    if (found == null) return;
    c.g_simple_action_set_enabled(@ptrCast(found), if (enabled) gtk.TRUE else gtk.FALSE);
}

// ---------------------------------------------------------------------------
// Model building
// ---------------------------------------------------------------------------

/// Builder state shared by the model and the action list of one rebuild.
const Builder = struct {
    gpa: Allocator,
    arena: Allocator,
    /// Created actions, in the order the model refers to them
    /// (`menu.action0`, `menu.action1`, …).
    actions: std.ArrayList(*ActionData) = .empty,
    /// Action map the new actions are registered in, and the prefix the
    /// model's items name them with.
    map: *c.GActionMap,
    prefix: []const u8,
    owner: ActionData.Owner,

    fn deinit(self: *Builder) void {
        self.actions.deinit(self.gpa);
    }

    /// Registers one action for `entry` and returns `prefix.action<n>`, the
    /// detailed action name the menu item refers to. Both the payload and the
    /// name are owned by the action, so they outlive this rebuild.
    fn addAction(self: *Builder, kind: ActionKind, payload: []const u8) Allocator.Error![]u8 {
        // Everything that can fail comes first: once the action is in the
        // map, its signal handler refers to `data`, which the list owns.
        try self.actions.ensureUnusedCapacity(self.gpa, 1);
        const data = try self.gpa.create(ActionData);
        errdefer self.gpa.destroy(data);
        const owned = try self.gpa.dupe(u8, payload);
        errdefer self.gpa.free(owned);
        const name = try self.gpa.print("action{d}", .{self.actions.items.len});
        errdefer self.gpa.free(name);
        const name_z = try self.gpa.dupeSentinel(u8, name, 0);
        defer self.gpa.free(name_z);
        const detailed = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ self.prefix, name });

        data.* = .{
            .owner = self.owner,
            .kind = kind,
            .payload = owned,
            .name = name,
        };
        const action = c.g_simple_action_new(name_z, null);
        _ = gtk.connect(action, "activate", onActivate, data);
        c.g_action_map_add_action(self.map, @ptrCast(action));
        c.g_object_unref(@ptrCast(action));
        self.actions.appendAssumeCapacity(data);
        return detailed;
    }
};

/// Shortcut of a command line, rendered for a GTK menu item label.
///
/// Qt shows the shortcut right-aligned after a tab, separate from the label;
/// a `GtkModelButton` has no shortcut column, so the shortcut is appended to
/// the label, exactly like the Qt original's
/// `action.setText(action.text() + "\t" + shortcut)`. GMenu also has an
/// `accel` attribute, but GTK only turns it into a working accelerator when
/// the application installs one (`gtk_application_set_accels_for_action`) and
/// this program dispatches shortcuts itself (`ui/hotkeys.zig`, one key
/// controller for the whole window) — an `accel` attribute would then be a
/// label without a key. The configured shortcut is parsed and printed again
/// in the canonical spelling, so `Primary+O` reads `Ctrl+O` on Linux and
/// `Cmd+O` on macOS; a shortcut that does not parse is shown as written.
fn shortcutLabel(arena: Allocator, shortcut: []const u8) Allocator.Error![]u8 {
    const key = hotkeys_mod.parseShortcut(shortcut) catch return arena.print("  ({s})", .{shortcut});
    return arena.print("  ({f})", .{key});
}

/// Appends the menu item for `entry` to `parent` (one section of a menu).
fn addModelItem(builder: *Builder, parent: *c.GMenu, entry: Entry) Allocator.Error!void {
    if (entry.kind == .separator) return;
    if (entry.nested) {
        const submenu = c.g_menu_new();
        defer c.g_object_unref(@ptrCast(submenu));
        try addModelEntries(builder, submenu.?, entry.children);
        const label = try gtk.mnemonicLabelZ(builder.arena, entry.label);
        const item = c.g_menu_item_new_submenu(label.ptr, @ptrCast(@alignCast(submenu)));
        defer c.g_object_unref(@ptrCast(item));
        c.g_menu_append_item(parent, item);
        return;
    }

    // An item without an action name is insensitive — exactly what
    // `setEnabled(False)` did for "(no recent files found)".
    if (!entry.enabled) {
        const label = try gtk.mnemonicLabelZ(builder.arena, entry.label);
        const item = c.g_menu_item_new(label.ptr, null);
        defer c.g_object_unref(@ptrCast(item));
        c.g_menu_append_item(parent, item);
        return;
    }

    const detailed = try builder.addAction(entry.kind, entry.payload);

    var label_text: std.ArrayList(u8) = .empty;
    try label_text.appendSlice(builder.arena, entry.label);
    if (entry.shortcut) |shortcut| {
        try label_text.appendSlice(builder.arena, try shortcutLabel(builder.arena, shortcut));
    }
    const label = try gtk.mnemonicLabelZ(builder.arena, label_text.items);
    // `detailed` is NUL terminated: `allocPrint` into the arena is not, so
    // the action name is rebuilt as a sentinel string here.
    const detailed_z = try builder.arena.dupeSentinel(u8, detailed, 0);
    const item = c.g_menu_item_new(label.ptr, detailed_z.ptr);
    defer c.g_object_unref(@ptrCast(item));
    c.g_menu_append_item(parent, item);
}

/// Fills `menu` with `entries`; separators split the model into sections,
/// which GTK renders separated by a line (Qt's `addSeparator`).
fn addModelEntries(builder: *Builder, menu: *c.GMenu, entries: []const Entry) Allocator.Error!void {
    var section = c.g_menu_new();
    defer c.g_object_unref(@ptrCast(section));
    var empty = true;

    for (entries) |entry| {
        if (entry.kind == .separator) {
            if (!empty) {
                c.g_menu_append_section(menu, null, @ptrCast(@alignCast(section)));
                c.g_object_unref(@ptrCast(section));
                section = c.g_menu_new();
                empty = true;
            }
            continue;
        }
        empty = false;
        try addModelItem(builder, section.?, entry);
    }
    if (!empty) c.g_menu_append_section(menu, null, @ptrCast(@alignCast(section)));
}

// ---------------------------------------------------------------------------
// The window menu bar
// ---------------------------------------------------------------------------

/// The main menu bar (`QMainWindow.menuBar()`): one `GMenu` whose submenus
/// are the top-level entries of `cfg.menu[main]`.
///
/// Elsewhere it is a `GtkPopoverMenuBar` in the window, and the actions live
/// in a `GSimpleActionGroup` inserted on the window (not on the bar): the
/// popovers are children of the bar but their actions are resolved through
/// the window, which keeps them working while a popover is open and after the
/// bar's model was replaced.
///
/// On macOS the model is the application's menu bar at the top of the screen
/// (`gtk_application_set_menubar`, after GTK's own application menu), and
/// the actions are window actions (`win.action<n>`): the native menu resolves
/// those through the active window even when no widget has the focus.
pub const MenuBar = struct {
    gpa: Allocator,
    api: *api.Api,
    /// The in-window `GtkPopoverMenuBar`; null on macOS.
    widget: gtk.OptionalWidget = null,
    /// The application window: the parent of the action group, or (macOS)
    /// the action map itself.
    window: gtk.Widget,
    group: ?*c.GSimpleActionGroup = null,
    /// Model handed over to the bar or the application; kept to release our
    /// reference.
    model: ?*c.GMenu = null,
    actions: std.ArrayList(*ActionData) = .empty,

    const native = builtin.os.tag == .macos;

    pub fn create(gpa: Allocator, api_: *api.Api, window: gtk.Widget) !*MenuBar {
        const self = try gpa.create(MenuBar);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .api = api_, .window = window };
        if (native) {
            watchMenuTracking(self);
        } else {
            // `GtkPopoverMenuBar` wants a model at construction time;
            // `rebuild` replaces it right away, so an empty menu is used as
            // the placeholder.
            const empty_model = c.g_menu_new();
            defer c.g_object_unref(@ptrCast(empty_model));
            const bar = c.gtk_popover_menu_bar_new_from_model(@ptrCast(@alignCast(empty_model)));
            c.gtk_widget_set_name(bar, widget_name);
            c.gtk_widget_add_css_class(bar, widget_name);
            self.widget = bar;
            const group = c.g_simple_action_group_new();
            c.gtk_widget_insert_action_group(window, action_namespace, @ptrCast(group));
            self.group = group;
        }
        try self.rebuild();
        return self;
    }

    /// The widget to put into the window; null when the menu bar is the
    /// system's (macOS).
    pub fn root(self: *MenuBar) gtk.OptionalWidget {
        return self.widget;
    }

    /// The map that holds the actions: the group, or the window itself.
    fn actionMap(self: *MenuBar) ?*c.GActionMap {
        if (native) return @ptrCast(self.window);
        return @ptrCast(self.group orelse return null);
    }

    /// `_setup_menu`: rebuilds the model and its actions.
    pub fn rebuild(self: *MenuBar) !void {
        self.clear();

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const menu_config = self.api.cfg.menu.get(.main);
        const spec = try buildSpec(arena, menu_config.children.items, .{
            .hotkeys = self.api.cfg.hotkeys.iterator(),
            .hotkey_context = .global,
            .recent_files = try recentFilePaths(arena, &self.api.cfg.opt),
            // The `!plugins!` placeholder lists what the plugin host loaded
            // (`CommandApi._plugin_menu`).
            .plugin_menu = plugin.currentMenuItems(),
        });

        var builder: Builder = .{
            .gpa = self.gpa,
            .arena = arena,
            .map = self.actionMap().?,
            .prefix = if (native) "win" else action_namespace,
            .owner = .{ .bar = self },
        };
        defer builder.deinit();

        const model = c.g_menu_new();
        errdefer c.g_object_unref(@ptrCast(model));

        for (spec) |entry| {
            try addModelItem(&builder, model.?, entry);
        }

        if (native) {
            if (c.gtk_window_get_application(gtk.asWindow(self.window))) |application| {
                c.gtk_application_set_menubar(application, @ptrCast(@alignCast(model)));
            }
        } else {
            c.gtk_popover_menu_bar_set_menu_model(@ptrCast(self.widget.?), @ptrCast(@alignCast(model)));
        }
        // The bar (or the application) holds its own reference; ours is kept
        // so `destroy` can drop the model even after the bar is gone
        // (unparenting frees the bar before the model is released).
        if (self.model) |previous| c.g_object_unref(@ptrCast(previous));
        self.model = model;

        // `clear` emptied the old list; its buffer is replaced, not reused.
        self.actions.deinit(self.gpa);
        self.actions = builder.actions;
        builder.actions = .empty;

        self.refreshSensitivity();

        // Command sensitivity is re-evaluated whenever a menu opens
        // (`_on_menu_about_to_show`); the popovers are created by the bar and
        // may be replaced when the model changes, so this hook is installed on
        // every rebuild.
        self.connectPopovers();
    }

    /// Drops the actions of the previous model.
    fn clear(self: *MenuBar) void {
        if (self.actionMap()) |map| {
            for (self.actions.items) |action| {
                const name_z = self.gpa.dupeSentinel(u8, action.name, 0) catch continue;
                defer self.gpa.free(name_z);
                c.g_action_map_remove_action(map, name_z);
            }
        }
        for (self.actions.items) |action| {
            self.gpa.free(action.payload);
            self.gpa.free(action.name);
            self.gpa.destroy(action);
        }
        self.actions.clearRetainingCapacity();
    }

    /// Re-evaluates the sensitivity of every command action; called after a
    /// rebuild and whenever the state that commands look at changes.
    pub fn refreshSensitivity(self: *MenuBar) void {
        refreshActions(self.actions.items);
    }

    /// Hooks `show` on every popover of the bar: `GtkPopoverMenuBar` creates
    /// one popover per top-level item and keeps it across model changes, so
    /// the handler is connected by walking the bar's children.
    fn connectPopovers(self: *MenuBar) void {
        const bar = self.widget orelse return;
        var child = c.gtk_widget_get_first_child(bar);
        while (child != null) : (child = c.gtk_widget_get_next_sibling(child)) {
            const popover = findPopover(child);
            if (popover) |pop| {
                // A popover that is already hooked keeps one handler; the
                // user data is this bar, so `disconnect` by data is enough.
                _ = c.g_signal_handlers_disconnect_matched(@ptrCast(pop), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
                _ = gtk.connect(pop, "show", onPopoverShow, self);
            }
        }
    }

    pub fn destroy(self: *MenuBar) void {
        if (native) {
            unwatchMenuTracking(self);
            // After `g_application_run` returned the application is no longer
            // registered and has dropped its menu bar already.
            if (c.gtk_window_get_application(gtk.asWindow(self.window))) |application| {
                if (c.g_application_get_is_registered(@ptrCast(application)) != 0) {
                    c.gtk_application_set_menubar(application, null);
                }
            }
        } else if (self.widget) |bar| {
            // Unparent the bar first: GTK disposes the popovers (and their
            // `GtkPopoverMenu` item widgets that were built lazily when a
            // menu was first opened) while the model they were built from is
            // still alive. Tearing the model down first leaves those items
            // pointing at dead widgets, and the unparent in the middle of
            // this teardown then hits `gtk_widget_get_mapped: assertion
            // 'GTK_IS_WIDGET (widget)' failed`.
            if (c.gtk_widget_get_parent(bar) != null) c.gtk_widget_unparent(bar);
        }

        self.clear();
        if (self.group) |group| {
            c.gtk_widget_insert_action_group(self.window, action_namespace, null);
            c.g_object_unref(@ptrCast(group));
            self.group = null;
        }
        self.actions.deinit(self.gpa);
        // Unparenting dropped the last reference to the bar, so the model must
        // be released through our own pointer: `set_menu_model` would trip its
        // `GTK_IS_POPOVER_MENU_BAR` assertion on the freed widget.
        if (self.model) |model| {
            c.g_object_run_dispose(@ptrCast(@alignCast(model)));
            c.g_object_unref(@ptrCast(@alignCast(model)));
            self.model = null;
        }
        self.gpa.destroy(self);
    }
};

/// macOS: the native menu bar has no "about to show" signal. AppKit posts
/// `NSMenuDidBeginTrackingNotification` when the user starts using the menu
/// bar, before it validates any item, so the sensitivity is refreshed then
/// (`_on_menu_about_to_show`).
fn watchMenuTracking(bar: *MenuBar) void {
    macos.observe("NSMenuDidBeginTrackingNotification", bar, onMenuTracking);
}

fn unwatchMenuTracking(bar: *MenuBar) void {
    macos.stopObserving(bar);
}

fn onMenuTracking(_: ?macos.Center, observer: ?*anyopaque, _: ?macos.CFStringRef, _: ?*const anyopaque, _: ?*const anyopaque) callconv(.c) void {
    const bar: *MenuBar = @ptrCast(@alignCast(observer.?));
    bar.refreshSensitivity();
}

/// `GtkPopoverMenu` inside a `GtkPopoverMenuBarItem`.
fn findPopover(widget: gtk.Widget) ?*c.GtkPopover {
    if (c.g_type_check_instance_is_a(@ptrCast(widget), c.gtk_popover_get_type()) != 0) {
        return @ptrCast(@alignCast(widget));
    }
    var child = c.gtk_widget_get_first_child(widget);
    while (child != null) : (child = c.gtk_widget_get_next_sibling(child)) {
        if (findPopover(child)) |popover| return popover;
    }
    return null;
}

fn onPopoverShow(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const bar: *MenuBar = @ptrCast(@alignCast(data.?));
    bar.refreshSensitivity();
}

// ---------------------------------------------------------------------------
// Menu button (popover menus anchored to a widget)
// ---------------------------------------------------------------------------

/// One menu: a `GtkMenuButton` with a `GtkPopoverMenu` built from the
/// configuration. `label == null` yields a button whose popover the caller
/// opens (the subtitles grid context menu).
pub const MenuButton = struct {
    gpa: Allocator,
    api: *api.Api,
    widget: gtk.Widget,
    /// Action group of this menu, inserted into the button so the popover can
    /// resolve `prefix.actionN`.
    group: ?*c.GSimpleActionGroup = null,
    actions: std.ArrayList(*ActionData) = .empty,
    menu_context: cfg.MenuContext = .main,
    hotkey_context: cfg.HotkeyContext = .global,

    pub fn create(
        gpa: Allocator,
        api_: *api.Api,
        label: ?[]const u8,
        menu_context: cfg.MenuContext,
        hotkey_context: cfg.HotkeyContext,
        prefix: []const u8,
    ) !*MenuButton {
        _ = prefix;
        const self = try gpa.create(MenuButton);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .api = api_,
            .widget = c.gtk_menu_button_new(),
            .menu_context = menu_context,
            .hotkey_context = hotkey_context,
        };
        if (label) |text| {
            // Qt mnemonics (`&File`) become GTK's underscore mnemonics.
            const label_z = try gtk.mnemonicLabelZ(gpa, text);
            defer gpa.free(label_z);
            c.gtk_menu_button_set_label(@ptrCast(self.widget), label_z);
        }
        c.gtk_menu_button_set_use_underline(@ptrCast(self.widget), gtk.TRUE);
        try self.rebuild();
        return self;
    }

    pub fn root(self: *MenuButton) gtk.Widget {
        return self.widget;
    }

    pub fn destroy(self: *MenuButton) void {
        self.clearActions();
        self.actions.deinit(self.gpa);
        // `gtk_menu_button_set_popover(widget, null)` releases the button's
        // popover reference; the popover's own model references then die
        // before the widget tree goes away, which avoids touching disposed
        // widgets during teardown.
        if (c.g_type_check_instance_is_a(@ptrCast(self.widget), c.gtk_menu_button_get_type()) != 0) {
            c.gtk_menu_button_set_popover(@ptrCast(self.widget), null);
            if (c.gtk_widget_get_parent(self.widget) != null) c.gtk_widget_unparent(self.widget);
        }
        self.gpa.destroy(self);
    }

    fn clearActions(self: *MenuButton) void {
        // Drop the old group: its actions die with it, which also disconnects
        // their signals before the payloads are freed.
        if (self.group) |group| {
            if (c.g_type_check_instance_is_a(@ptrCast(self.widget), c.gtk_widget_get_type()) != 0) {
                c.gtk_widget_insert_action_group(self.widget, action_namespace, null);
            }
            c.g_object_unref(@ptrCast(group));
            self.group = null;
        }
        for (self.actions.items) |action| {
            self.gpa.free(action.payload);
            self.gpa.free(action.name);
            self.gpa.destroy(action);
        }
        self.actions.clearRetainingCapacity();
    }

    /// Rebuilds the popover from the configuration (`MainWindow._setup_menu`).
    pub fn rebuild(self: *MenuButton) !void {
        self.clearActions();

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const menu_config = self.api.cfg.menu.get(self.menu_context);
        const spec = try buildSpec(arena, menu_config.children.items, .{
            .hotkeys = self.api.cfg.hotkeys.iterator(),
            .hotkey_context = self.hotkey_context,
            .recent_files = try recentFilePaths(arena, &self.api.cfg.opt),
            // The `!plugins!` placeholder lists what the plugin host loaded
            // (`CommandApi._plugin_menu`).
            .plugin_menu = plugin.currentMenuItems(),
        });

        self.group = c.g_simple_action_group_new();
        c.gtk_widget_insert_action_group(self.widget, action_namespace, @ptrCast(self.group));

        const model = c.g_menu_new();
        defer c.g_object_unref(@ptrCast(model));

        var builder: Builder = .{
            .gpa = self.gpa,
            .arena = arena,
            .map = @ptrCast(self.group.?),
            .prefix = action_namespace,
            .owner = .{ .button = self },
        };
        defer builder.deinit();

        try addModelEntries(&builder, model.?, spec);

        // The menu button takes ownership of the popover reference.
        const popover = c.gtk_popover_menu_new_from_model_full(@ptrCast(@alignCast(model)), c.GTK_POPOVER_MENU_SLIDING);
        c.gtk_menu_button_set_popover(@ptrCast(self.widget), popover);
        // Command sensitivity is re-evaluated whenever the menu opens
        // (`_on_menu_about_to_show`).
        _ = gtk.connect(popover, "show", onButtonShow, self);

        // `clearActions` emptied the old list; its buffer is replaced.
        self.actions.deinit(self.gpa);
        self.actions = builder.actions;
        builder.actions = .empty;
    }
};

fn onButtonShow(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const button: *MenuButton = @ptrCast(@alignCast(data.?));
    refreshActions(button.actions.items);
}

/// `cfg.opt` recent files, in order.
fn recentFilePaths(arena: Allocator, options: *cfg.Options) Allocator.Error![]const []const u8 {
    const values = options.recentFiles();
    var out: std.ArrayList([]const u8) = .empty;
    try out.ensureTotalCapacity(arena, values.len);
    for (values) |value| {
        if (value != .string) continue;
        try out.append(arena, value.string);
    }
    return out.toOwnedSlice(arena);
}

const testing = std.testing;

test "spec building expands recent files, themes and shortcuts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var menu_config = try cfg.MenuConfig.init(testing.allocator, testing.io);
    defer menu_config.deinit();

    const hotkeys = [_]cfg.Hotkey{
        .{ .context = .global, .shortcut = "Ctrl+O", .cmdline = "open" },
        .{ .context = .global, .shortcut = "Ctrl+Q", .cmdline = "quit" },
    };

    const spec = try buildSpec(arena, menu_config.get(.main).children.items, .{
        .hotkeys = &hotkeys,
        .hotkey_context = .global,
        .recent_files = &.{},
        .plugin_menu = &.{},
    });

    try testing.expectEqualStrings("&File", spec[0].label);
    try testing.expect(spec[0].nested);

    var saw_open = false;
    var saw_recent_placeholder = false;
    var saw_quit = false;
    for (spec[0].children) |entry| {
        if (std.mem.eql(u8, entry.label, "Open")) {
            saw_open = true;
            try testing.expectEqualStrings("open", entry.payload);
            try testing.expectEqualStrings("Ctrl+O", entry.shortcut.?);
        }
        if (std.mem.eql(u8, entry.label, "Quit")) {
            saw_quit = true;
            try testing.expectEqualStrings("quit", entry.payload);
            try testing.expectEqualStrings("Ctrl+Q", entry.shortcut.?);
        }
        // `Open recent|!recent!` is a labelled special: a submenu holding the
        // recent files (here the placeholder, since none are configured).
        for (entry.children) |child| {
            if (std.mem.eql(u8, child.label, "(no recent files found)")) {
                saw_recent_placeholder = true;
                try testing.expect(!child.enabled);
            }
        }
    }
    try testing.expect(saw_open);
    try testing.expect(saw_quit);
    try testing.expect(saw_recent_placeholder);

    var saw_themes = false;
    for (spec) |entry| {
        if (!std.mem.eql(u8, entry.label, "&View")) continue;
        for (entry.children) |child| {
            if (child.kind != .load_theme) continue;
            saw_themes = true;
            try testing.expectEqual(themes.all_kinds.len, entry.children.len - countNonTheme(entry.children));
            // Every theme is listed with its own title and name.
            try testing.expect(themes.ThemeKind.fromName(child.payload) != null);
            try testing.expect(child.label.len > "Switch to ".len);
        }
    }
    try testing.expect(saw_themes);
}

fn countNonTheme(entries: []const Entry) usize {
    var n: usize = 0;
    for (entries) |entry| {
        if (entry.kind != .load_theme) n += 1;
    }
    return n;
}

test "recent files are listed in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const entries = try recentFileEntries(arena_state.allocator(), &.{ "/a.ass", "/b.ass" });
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("/a.ass", entries[0].payload);
    try testing.expectEqual(ActionKind.load_recent_file, entries[0].kind);
}

test "shortcut lookup prefers the last binding" {
    const hotkeys = [_]cfg.Hotkey{
        .{ .context = .global, .shortcut = "Ctrl+O", .cmdline = "open" },
        .{ .context = .subtitles_grid, .shortcut = "Ctrl+X", .cmdline = "open" },
        .{ .context = .global, .shortcut = "Ctrl+Shift+O", .cmdline = "open" },
    };
    try testing.expectEqualStrings("Ctrl+Shift+O", shortcutFor(&hotkeys, .global, "open").?);
    try testing.expectEqualStrings("Ctrl+X", shortcutFor(&hotkeys, .subtitles_grid, "open").?);
    try testing.expectEqual(@as(?[]const u8, null), shortcutFor(&hotkeys, .global, "save"));
}

test "plugins placeholder is insensitive and lists the loaded items" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        const entries = try buildSpec(arena, &.{
            .{ .type = .plugins, .label = "!plugins!" },
        }, .{ .hotkeys = &.{}, .hotkey_context = .global, .recent_files = &.{} });
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expect(entries[0].nested);
        try testing.expectEqual(@as(usize, 1), entries[0].children.len);
        try testing.expectEqualStrings("(no plugins found)", entries[0].children[0].label);
        try testing.expect(!entries[0].children[0].enabled);
    }
}

test "unlabelled specials splice their entries into the parent menu" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = try buildSpec(arena, &.{
        .{ .type = .themes },
    }, .{ .hotkeys = &.{}, .hotkey_context = .global, .recent_files = &.{} });
    // `!themes!` with no label contributes one action per theme.
    try testing.expectEqual(themes.all_kinds.len, entries.len);
    for (entries) |entry| try testing.expectEqual(ActionKind.load_theme, entry.kind);
}
