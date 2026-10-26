//! Menu configuration (port of `bubblesub/cfg/menu.py`).
//!
//! The file is a tree written with indentation, split into sections by
//! `[context]` headers:
//!
//! ```
//! [main]
//! &File
//!     Open|open          # label|command
//!     Open recent|!recent!
//!     -
//!     Save as|save-as
//! ```
//!
//! A line without `|` is a submenu (its children are the more indented lines
//! that follow); `-` is a separator. `&` mnemonics are kept in the labels.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const base = @import("base.zig");

/// Name of the user's menu file inside the configuration root.
pub const FILE_NAME = "menu.conf";
/// Built-in menus (`data/menu.conf`, embedded at compile time).
pub const BUILTIN = @embedFile("data/menu.conf");
/// Example file written on first run (`data/menu.example`).
pub const EXAMPLE = @embedFile("data/menu.example");

/// Which GUI widget the menu appears in (`MenuContext`).
pub const MenuContext = enum {
    main,
    subtitles_grid,

    pub fn parse(text: []const u8) ?MenuContext {
        if (std.mem.eql(u8, text, "main")) return .main;
        if (std.mem.eql(u8, text, "subtitles_grid")) return .subtitles_grid;
        return null;
    }

    pub fn name(self: MenuContext) []const u8 {
        return switch (self) {
            .main => "main",
            .subtitles_grid => "subtitles_grid",
        };
    }
};

/// Menu item type (`MenuItemType`).
pub const MenuItemType = enum { separator, submenu, command, recent_files, plugins, themes };

/// Menu item in the GUI (`MenuItem`). Labels and command lines are owned by
/// the config; submenu items own their children.
pub const MenuItem = struct {
    type: MenuItemType,
    label: ?[]const u8 = null,
    cmdline: ?[]const u8 = null,
    children: std.ArrayList(MenuItem) = .empty,

    /// `MenuCommand` convenience constructor: a command item.
    pub fn command(label: []const u8, cmdline: []const u8) MenuItem {
        return .{ .type = .command, .label = label, .cmdline = cmdline };
    }

    /// `MenuSeparator` convenience constructor.
    pub fn separator() MenuItem {
        return .{ .type = .separator };
    }

    /// `SubMenu` convenience constructor: a submenu with the given label and
    /// no children yet (`append` adds them).
    pub fn submenu(label: []const u8) MenuItem {
        return .{ .type = .submenu, .label = label };
    }

    /// Appends a child (used by the config, which owns the memory).
    pub fn append(self: *MenuItem, gpa: Allocator, item: MenuItem) Allocator.Error!void {
        try self.children.append(gpa, item);
    }
};

pub const Error = error{ ConfigError, OutOfMemory } || Io.Dir.WriteFileError || Io.Dir.CreateDirPathError;

pub const Diagnostic = base.Diagnostic;

/// Port of `MenuConfig`. `menus[0]` is `main`, `menus[1]`
/// `subtitles_grid` — the `MenuContext` enum order, like the Python dict built
/// by iterating `MenuContext`.
pub const MenuConfig = struct {
    gpa: Allocator,
    io: Io,
    menus: [2]MenuItem = .{ MenuItem.submenu(""), MenuItem.submenu("") },
    diagnostic: Diagnostic = .{},

    pub fn init(gpa: Allocator, io: Io) Error!MenuConfig {
        var self: MenuConfig = .{ .gpa = gpa, .io = io };
        errdefer self.deinit();
        // `MenuConfig.__init__` calls `load(None)`.
        try self.load(null);
        return self;
    }

    pub fn deinit(self: *MenuConfig) void {
        for (&self.menus) |*menu| freeItem(self.gpa, menu);
        self.diagnostic.deinit(self.gpa);
    }

    /// Writes `menu.conf` next to the user's config if it does not exist yet.
    pub fn createExampleFile(self: *MenuConfig, root_dir: []const u8) Error!void {
        const path = try std.fs.path.join(self.gpa, &.{ root_dir, FILE_NAME });
        defer self.gpa.free(path);
        if (fileExists(self.io, path)) return;
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(self.io, parent);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = EXAMPLE });
    }

    /// Port of `MenuConfig.load`: resets both contexts to empty submenus,
    /// loads the built-in file, then appends the user's file.
    pub fn load(self: *MenuConfig, root_dir: ?[]const u8) Error!void {
        for (&self.menus) |*menu| {
            freeItem(self.gpa, menu);
            menu.* = MenuItem.submenu("");
        }

        try self.loads(BUILTIN);

        if (root_dir) |dir| {
            const path = try std.fs.path.join(self.gpa, &.{ dir, FILE_NAME });
            defer self.gpa.free(path);
            if (fileExists(self.io, path)) {
                const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(16 * 1024 * 1024)) catch |err| {
                    self.diagnostic.setFormatted(self.gpa, "error loading {s}: {s}", .{ path, @errorName(err) }) catch {};
                    return error.ConfigError;
                };
                defer self.gpa.free(text);
                self.loads(text) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    {
                        const inner = self.diagnostic.message;
                        const owned = self.diagnostic.owned;
                        self.diagnostic.message = "";
                        self.diagnostic.owned = false;
                        self.diagnostic.setFormatted(self.gpa, "error loading {s}: {s}", .{ path, inner }) catch {};
                        if (owned) self.gpa.free(inner);
                        return error.ConfigError;
                    }
                };
            }
        }
    }

    /// Port of `MenuConfig._loads`: splits the text into per-context sections,
    /// then grows the trees.
    fn loads(self: *MenuConfig, text: []const u8) Error!void {
        var sections: [2]std.ArrayList(u8) = .{ .empty, .empty };
        defer for (&sections) |*section| section.deinit(self.gpa);

        var active_context: MenuContext = .main;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, " \t\r\x0b\x0c");
            if (line.len == 0 or line[0] == '#') continue;

            if (line[0] == '[' and line[line.len - 1] == ']') {
                const name = line[1 .. line.len - 1];
                active_context = MenuContext.parse(name) orelse {
                    self.diagnostic.setFormatted(
                        self.gpa,
                        "\"{s}\" is not a valid menu context",
                        .{name},
                    ) catch {};
                    return error.ConfigError;
                };
                continue;
            }

            const section = &sections[@intFromEnum(active_context)];
            try section.appendSlice(self.gpa, line);
            try section.append(self.gpa, '\n');
        }

        for (&sections, 0..) |*section, i| {
            if (section.items.len == 0) continue;
            // The trailing newline yields an empty element, exactly like
            // `section_text.split("\n")` in Python.
            var source: std.ArrayList([]const u8) = .empty;
            defer source.deinit(self.gpa);
            var it = std.mem.splitScalar(u8, section.items, '\n');
            while (it.next()) |item| try source.append(self.gpa, item);
            try recurseTree(self.gpa, &self.menus[i], -1, &source);
        }
    }

    /// Port of `MenuConfig.__getitem__`.
    pub fn get(self: *MenuConfig, context: MenuContext) *MenuItem {
        return &self.menus[@intFromEnum(context)];
    }
};

/// Frees `item`'s children, label and command line (but not `item` itself).
fn freeItem(gpa: Allocator, item: *MenuItem) void {
    for (item.children.items) |*child| freeItem(gpa, child);
    item.children.deinit(gpa);
    item.children = .empty;
    if (item.label) |label| gpa.free(label);
    item.label = null;
    if (item.cmdline) |cmdline| gpa.free(cmdline);
    item.cmdline = null;
}

/// Port of `_get_node`. Labels and command lines are duplicated into `gpa`.
fn getNode(gpa: Allocator, token: []const u8) Allocator.Error!MenuItem {
    if (std.mem.eql(u8, token, "-")) return MenuItem.separator();

    var label: ?[]const u8 = null;
    var artifact = token;
    if (std.mem.findScalar(u8, token, '|')) |pipe| {
        label = token[0..pipe];
        artifact = token[pipe + 1 ..];
    }

    if (std.mem.eql(u8, artifact, "!recent!")) {
        return .{ .type = .recent_files, .label = if (label) |l| try gpa.dupe(u8, l) else null };
    }
    if (std.mem.eql(u8, artifact, "!plugins!")) {
        return .{ .type = .plugins, .label = if (label) |l| try gpa.dupe(u8, l) else null };
    }
    if (std.mem.eql(u8, artifact, "!themes!")) {
        return .{ .type = .themes, .label = if (label) |l| try gpa.dupe(u8, l) else null };
    }
    if (label != null) {
        return .{
            .type = .command,
            .label = try gpa.dupe(u8, label.?),
            .cmdline = try gpa.dupe(u8, artifact),
        };
    }
    return .{ .type = .submenu, .label = try gpa.dupe(u8, artifact) };
}

/// Port of `_recurse_tree`.
fn recurseTree(
    gpa: Allocator,
    parent: *MenuItem,
    parent_depth: i64,
    source: *std.ArrayList([]const u8),
) Error!void {
    while (source.items.len > 0) {
        const last_line = std.mem.trimEnd(u8, source.items[0], " \t\r\x0b\x0c");
        if (last_line.len == 0) break;

        var depth: usize = 0;
        while (depth < last_line.len and last_line[depth] == ' ') depth += 1;
        const current_depth: i64 = @intCast(depth);
        if (current_depth <= parent_depth) break;

        const token = std.mem.trim(u8, last_line, " \t\r\x0b\x0c");
        _ = source.orderedRemove(0);

        var node = try getNode(gpa, token);
        errdefer freeItem(gpa, &node);
        if (node.type == .submenu) {
            try recurseTree(gpa, &node, current_depth, source);
        }
        try parent.children.append(gpa, node);
    }
}

fn fileExists(io: Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

const testing = std.testing;

fn flatten(items: []const MenuItem, out: *std.ArrayList([]const u8), depth: usize) !void {
    for (items) |item| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        var n: usize = 0;
        while (n < depth) : (n += 1) try line.appendSlice(testing.allocator, "  ");
        try line.appendSlice(testing.allocator, @tagName(item.type));
        if (item.label) |label| {
            try line.appendSlice(testing.allocator, " ");
            try line.appendSlice(testing.allocator, label);
        }
        if (item.cmdline) |cmdline| {
            try line.appendSlice(testing.allocator, " -> ");
            try line.appendSlice(testing.allocator, cmdline);
        }
        try out.append(testing.allocator, try testing.allocator.dupe(u8, line.items));
        try flatten(item.children.items, out, depth + 1);
    }
}

test "built-in menu builds the same tree as menu.py" {
    var config = try MenuConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |line| testing.allocator.free(line);
        lines.deinit(testing.allocator);
    }
    try flatten(config.get(.main).children.items, &lines, 0);
    try testing.expect(lines.items.len > 50);
    try testing.expectEqualStrings("submenu &File", lines.items[0]);
    try testing.expectEqualStrings("  command New -> new", lines.items[1]);
    try testing.expectEqualStrings("  command Open -> open", lines.items[2]);
    try testing.expectEqualStrings("  recent_files Open recent", lines.items[3]);
    try testing.expectEqualStrings("  separator", lines.items[4]);

    // `&File` is New, Open, Open recent, a separator, Save, ...
    const open_recent = config.get(.main).children.items[0].children.items[2];
    try testing.expectEqual(MenuItemType.recent_files, open_recent.type);
    try testing.expectEqualStrings("Open recent", open_recent.label.?);
    try testing.expect(open_recent.cmdline == null);

    // `-` is a separator.
    const separator = config.get(.main).children.items[0].children.items[3];
    try testing.expectEqual(MenuItemType.separator, separator.type);
    try testing.expect(separator.label == null);

    // Nested submenus keep their tree shape.
    var found_move = false;
    for (config.get(.main).children.items) |item| {
        if (item.label) |label| {
            if (std.mem.eql(u8, label, "Su&btitles")) {
                for (item.children.items) |child| {
                    if (child.label) |child_label| {
                        if (std.mem.eql(u8, child_label, "Move selected subtitles")) {
                            found_move = true;
                            try testing.expectEqual(@as(usize, 3), child.children.items.len);
                            try testing.expectEqualStrings("Move up", child.children.items[0].label.?);
                            try testing.expectEqualStrings("sub-move --above", child.children.items[0].cmdline.?);
                        }
                    }
                }
            }
        }
    }
    try testing.expect(found_move);

    try testing.expect(config.get(.subtitles_grid).children.items.len > 5);
}

test "menu parsing errors match menu.py" {
    var config = try MenuConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    try testing.expectError(error.ConfigError, config.loads("[nope]\n"));
    try testing.expectEqualStrings("\"nope\" is not a valid menu context", config.diagnostic.message);
}

test "user menu appends to the built-in tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = FILE_NAME,
        .data =
        \\# a user menu
        \\[main]
        \\Test
        \\    &Pause|pause on
        \\    Submenu
        \\        &Unpause|pause off
        \\[subtitles_grid]
        \\Extra|noop
        \\
        ,
    });

    var config = try MenuConfig.init(testing.allocator, testing.io);
    defer config.deinit();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    const main_len = config.get(.main).children.items.len;
    const grid_len = config.get(.subtitles_grid).children.items.len;
    try config.load(root);

    try testing.expectEqual(main_len + 1, config.get(.main).children.items.len);
    try testing.expectEqual(grid_len + 1, config.get(.subtitles_grid).children.items.len);

    const test_menu = config.get(.main).children.items[main_len];
    try testing.expectEqual(MenuItemType.submenu, test_menu.type);
    try testing.expectEqualStrings("Test", test_menu.label.?);
    try testing.expectEqual(@as(usize, 2), test_menu.children.items.len);
    // `&` mnemonics are kept in the labels.
    try testing.expectEqualStrings("&Pause", test_menu.children.items[0].label.?);
    try testing.expectEqualStrings("pause on", test_menu.children.items[0].cmdline.?);
    try testing.expectEqual(MenuItemType.submenu, test_menu.children.items[1].type);
    try testing.expectEqualStrings("&Unpause", test_menu.children.items[1].children.items[0].label.?);

    const extra = config.get(.subtitles_grid).children.items[grid_len];
    try testing.expectEqualStrings("Extra", extra.label.?);
    try testing.expectEqualStrings("noop", extra.cmdline.?);
}

test "special menu tokens" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = FILE_NAME,
        .data =
        \\[main]
        \\Themes|!themes!
        \\Plugins|!plugins!
        \\!recent!
        \\
        ,
    });

    var config = try MenuConfig.init(testing.allocator, testing.io);
    defer config.deinit();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);
    const base_len = config.get(.main).children.items.len;
    try config.load(root);

    const themes = config.get(.main).children.items[base_len];
    try testing.expectEqual(MenuItemType.themes, themes.type);
    try testing.expectEqualStrings("Themes", themes.label.?);

    const plugins = config.get(.main).children.items[base_len + 1];
    try testing.expectEqual(MenuItemType.plugins, plugins.type);

    const recent = config.get(.main).children.items[base_len + 2];
    try testing.expectEqual(MenuItemType.recent_files, recent.type);
    try testing.expect(recent.label == null);
}

test "createExampleFile only writes when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    var config = try MenuConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    try config.createExampleFile(root);
    const written = try tmp.dir.readFileAlloc(testing.io, FILE_NAME, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(EXAMPLE, written);
}
