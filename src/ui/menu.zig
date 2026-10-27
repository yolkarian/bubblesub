//! Menus (port of `bubblesub/ui/menu.py`).
//!
//! The configuration (`cfg.MenuConfig`) is a tree of labels and command lines.
//! Building happens in two steps so the interesting part can be tested
//! without a display:
//!
//! 1. `buildSpec` turns the configuration tree into an owned `Entry` tree,
//!    expanding the `!recent!`, `!themes!` and `!plugins!` placeholders and
//!    appending the shortcut bound to each command line;
//! 2. `MenuButton`/`MenuBar` turn that into GTK widgets (one `GtkMenuButton`
//!    with a `GtkPopoverMenu` per menu) plus `GSimpleAction`s that run the
//!    command lines.

const std = @import("std");
const Allocator = std.mem.Allocator;

const cfg = @import("cfg");
const api = @import("api");
const plugin = @import("plugin");
const themes = @import("themes.zig");

const gtk = @import("gtk.zig");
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
    /// Hotkeys of the menu's context, used to append the shortcut to labels
    /// (`MenuBuilder.hotkey_map`).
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

// ---------------------------------------------------------------------------
// GTK widgets
// ---------------------------------------------------------------------------

/// Data hung off every `GSimpleAction` of a menu.
const ActionData = struct {
    menu: *MenuButton,
    kind: ActionKind,
    payload: []u8,
};

/// Prefix of the action group of the Nth menu in the window (`menu0`,
/// `menu1`, …), keeping the names of different menus apart.
pub fn actionPrefix(gpa: Allocator, index: usize) Allocator.Error![]u8 {
    return gpa.print("menu{d}", .{index});
}

/// One menu: a `GtkMenuButton` with a `GtkPopoverMenu` built from the
/// configuration. `label == null` yields a button whose popover the caller
/// opens (the subtitles grid context menu).
pub const MenuButton = struct {
    gpa: Allocator,
    api: *api.Api,
    theme: *themes.Theme,
    widget: gtk.Widget,
    /// Action group of this menu, inserted into the button so the popover can
    /// resolve `prefix.actionN`.
    group: ?*c.GSimpleActionGroup = null,
    prefix: []u8 = @constCast("menu"),
    actions: std.ArrayList(*ActionData) = .empty,
    menu_context: cfg.MenuContext = .main,
    hotkey_context: cfg.HotkeyContext = .global,

    pub fn create(
        gpa: Allocator,
        api_: *api.Api,
        theme: *themes.Theme,
        label: ?[]const u8,
        menu_context: cfg.MenuContext,
        hotkey_context: cfg.HotkeyContext,
        prefix: []const u8,
    ) !*MenuButton {
        const self = try gpa.create(MenuButton);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .api = api_,
            .theme = theme,
            .widget = c.gtk_menu_button_new(),
            .prefix = try gpa.dupe(u8, prefix),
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
        self.gpa.free(self.prefix);
        if (c.gtk_widget_get_parent(self.widget) != null) c.gtk_widget_unparent(self.widget);
        self.gpa.destroy(self);
    }

    fn clearActions(self: *MenuButton) void {
        // Drop the old group: its actions die with it, which also disconnects
        // their signals before the payloads are freed.
        if (self.group) |group| {
            c.gtk_widget_insert_action_group(self.widget, "menu", null);
            c.g_object_unref(@ptrCast(group));
            self.group = null;
        }
        for (self.actions.items) |action| {
            self.gpa.free(action.payload);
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
        c.gtk_widget_insert_action_group(self.widget, "menu", @ptrCast(self.group));

        const model = c.g_menu_new();
        defer c.g_object_unref(@ptrCast(model));
        try self.fillModel(arena, model.?, spec);

        // The menu button takes ownership of the popover reference.
        const popover = c.gtk_popover_menu_new_from_model_full(@ptrCast(@alignCast(model)), c.GTK_POPOVER_MENU_SLIDING);
        c.gtk_menu_button_set_popover(@ptrCast(self.widget), popover);
        // Command sensitivity is re-evaluated whenever the menu opens
        // (`_on_menu_about_to_show`).
        _ = gtk.connect(popover, "show", onShow, self);
    }

    /// Fills `menu` with `entries`; separators split the model into sections,
    /// which GTK renders separated by a line (Qt's `addSeparator`).
    fn fillModel(self: *MenuButton, arena: Allocator, menu: *c.GMenu, entries: []const Entry) Allocator.Error!void {
        _ = arena;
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
            try self.appendEntry(section.?, entry);
        }
        if (!empty) c.g_menu_append_section(menu, null, @ptrCast(@alignCast(section)));
    }

    fn appendEntry(self: *MenuButton, parent: *c.GMenu, entry: Entry) Allocator.Error!void {
        if (entry.nested) {
            const submenu = c.g_menu_new();
            defer c.g_object_unref(@ptrCast(submenu));
            try self.fillModel(self.gpa, submenu.?, entry.children);
            const label_z = try gtk.mnemonicLabelZ(self.gpa, entry.label);
            defer self.gpa.free(label_z);
            const item = c.g_menu_item_new_submenu(label_z, @ptrCast(@alignCast(submenu)));
            defer c.g_object_unref(@ptrCast(item));
            c.g_menu_append_item(parent, item);
            return;
        }

        if (!entry.enabled) {
            // GTK shows a label-only item as insensitive.
            const label_z = try gtk.mnemonicLabelZ(self.gpa, entry.label);
            defer self.gpa.free(label_z);
            const item = c.g_menu_item_new(label_z, null);
            defer c.g_object_unref(@ptrCast(item));
            c.g_menu_append_item(parent, item);
            return;
        }

        const data = try self.gpa.create(ActionData);
        errdefer self.gpa.destroy(data);
        data.* = .{
            .menu = self,
            .kind = entry.kind,
            .payload = try self.gpa.dupe(u8, entry.payload),
        };
        try self.actions.append(self.gpa, data);

        const name = try self.gpa.print("action{d}", .{self.actions.items.len - 1});
        defer self.gpa.free(name);
        const name_z = try self.gpa.dupeSentinel(u8, name, 0);
        defer self.gpa.free(name_z);
        const action = c.g_simple_action_new(name_z, null);
        _ = gtk.connect(action, "activate", onActivate, data);
        c.g_action_map_add_action(@ptrCast(self.actionGroup()), @ptrCast(action));
        c.g_object_unref(@ptrCast(action));

        // Qt right-aligns the shortcut after a tab; GTK popover menus have no
        // shortcut column, so it is appended to the label in parentheses.
        var label_buf: std.ArrayList(u8) = .empty;
        defer label_buf.deinit(self.gpa);
        try label_buf.appendSlice(self.gpa, entry.label);
        if (entry.shortcut) |shortcut| {
            try label_buf.print(self.gpa, "  ({s})", .{shortcut});
        }
        const label_z = try gtk.mnemonicLabelZ(self.gpa, label_buf.items);
        defer self.gpa.free(label_z);

        const detailed = try self.gpa.print("menu.{s}", .{name});
        defer self.gpa.free(detailed);
        const detailed_z = try self.gpa.dupeSentinel(u8, detailed, 0);
        defer self.gpa.free(detailed_z);

        const item = c.g_menu_item_new(label_z, detailed_z);
        defer c.g_object_unref(@ptrCast(item));
        c.g_menu_append_item(parent, item);
    }

    fn actionGroup(self: *MenuButton) *c.GSimpleActionGroup {
        if (self.group == null) self.group = c.g_simple_action_group_new();
        return self.group.?;
    }

    /// Looks the action up for sensitivity updates.
    fn setActionEnabled(self: *MenuButton, index: usize, enabled: bool) void {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "action{d}", .{index}) catch return;
        const name_z = self.gpa.dupeSentinel(u8, name, 0) catch return;
        defer self.gpa.free(name_z);
        const action = c.g_action_map_lookup_action(@ptrCast(self.actionGroup()), name_z);
        if (action == null) return;
        defer c.g_object_unref(action);
        c.g_simple_action_set_enabled(@ptrCast(action), if (enabled) gtk.TRUE else gtk.FALSE);
    }
};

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

fn onActivate(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const action: *ActionData = @ptrCast(@alignCast(data.?));
    const menu = action.menu;
    switch (action.kind) {
        .command => menu.api.cmd.runCmdline(action.payload),
        .load_recent_file => menu.api.subs.loadAss(action.payload) catch |err| {
            menu.api.log.err("problem loading {s}: {s}", .{ action.payload, @errorName(err) });
        },
        .load_theme => menu.theme.apply(menu.gpa, themes.ThemeKind.fromName(action.payload) orelse .system_light) catch |err| {
            menu.api.log.err("problem applying theme {s}: {s}", .{ action.payload, @errorName(err) });
        },
        .separator => {},
    }
}

fn onShow(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const menu: *MenuButton = @ptrCast(@alignCast(data.?));
    for (menu.actions.items, 0..) |action, i| {
        if (action.kind != .command) continue;
        menu.setActionEnabled(i, cmdlineEnabled(&menu.api.cmd, action.payload));
    }
}

// ---------------------------------------------------------------------------
// The window menu bar
// ---------------------------------------------------------------------------

/// `setup_menu(api, self.menuBar(), cfg.menu[main], global)`: one
/// `GtkMenuButton` per top-level submenu of `[main]`, laid out in a row.
pub const MenuBar = struct {
    gpa: Allocator,
    api: *api.Api,
    theme: *themes.Theme,
    widget: gtk.Widget,
    buttons: std.ArrayList(*MenuButton) = .empty,

    pub fn create(gpa: Allocator, api_: *api.Api, theme: *themes.Theme) !*MenuBar {
        const self = try gpa.create(MenuBar);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .api = api_,
            .theme = theme,
            .widget = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 0),
        };
        c.gtk_widget_set_name(self.widget, "menubar");
        c.gtk_widget_add_css_class(self.widget, "menubar");
        try self.rebuild();
        return self;
    }

    pub fn root(self: *MenuBar) gtk.Widget {
        return self.widget;
    }

    /// `_setup_menu`: rebuilds every top-level menu.
    pub fn rebuild(self: *MenuBar) !void {
        for (self.buttons.items) |button| {
            // `MenuButton.destroy` unparents the widget itself; `gtk_box_remove`
            // first would drop the box's reference and finalize the button
            // before `destroy` could touch it.
            button.destroy();
        }
        self.buttons.clearRetainingCapacity();

        const menu_config = self.api.cfg.menu.get(.main);
        for (menu_config.children.items, 0..) |item, index| {
            if (item.type != .submenu) continue;
            const label = item.label orelse continue;
            const prefix = try actionPrefix(self.gpa, index);
            defer self.gpa.free(prefix);
            const button = try MenuButton.create(
                self.gpa,
                self.api,
                self.theme,
                label,
                .main,
                .global,
                prefix,
            );
            try self.buttons.append(self.gpa, button);
            gtk.boxAppend(self.widget, button.root());
        }
    }

    pub fn destroy(self: *MenuBar) void {
        for (self.buttons.items) |button| {
            button.destroy();
        }
        self.buttons.deinit(self.gpa);
        if (c.gtk_widget_get_parent(self.widget) != null) c.gtk_widget_unparent(self.widget);
        self.gpa.destroy(self);
    }
};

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
