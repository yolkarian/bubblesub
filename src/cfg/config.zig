//! Umbrella configuration object (port of `bubblesub/cfg/config.py`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const base = @import("base.zig");
const data = @import("data.zig");
const hotkeys_mod = @import("hotkeys.zig");
const menu_mod = @import("menu.zig");
const options_mod = @import("options.zig");

pub const Options = options_mod.Options;
pub const HotkeysConfig = hotkeys_mod.HotkeysConfig;
pub const MenuConfig = menu_mod.MenuConfig;
pub const Diagnostic = base.Diagnostic;

pub const Error = options_mod.Error || hotkeys_mod.Error || menu_mod.Error;

/// Port of `Config`; `DEFAULT_PATH` is `data.appConfigDir`.
pub const Config = struct {
    gpa: Allocator,
    io: Io,
    opt: Options,
    hotkeys: HotkeysConfig,
    menu: MenuConfig,
    /// The directory the config was last loaded from/saved to, owned by the
    /// config. Empty until `load`/`save` (`Path()` in Python).
    root_dir: []const u8 = "",

    /// Port of `Config.__init__`: loads the built-ins only.
    pub fn init(gpa: Allocator, io: Io) Error!Config {
        var opt = try Options.init(gpa, io);
        errdefer opt.deinit();
        var hotkeys = try HotkeysConfig.init(gpa, io);
        errdefer hotkeys.deinit();
        var menu = try MenuConfig.init(gpa, io);
        errdefer menu.deinit();
        return .{
            .gpa = gpa,
            .io = io,
            .opt = opt,
            .hotkeys = hotkeys,
            .menu = menu,
        };
    }

    pub fn deinit(self: *Config) void {
        self.opt.deinit();
        self.hotkeys.deinit();
        self.menu.deinit();
        if (self.root_dir.len > 0) self.gpa.free(self.root_dir);
        self.root_dir = "";
    }

    /// Port of `Config.load`.
    pub fn load(self: *Config, root_dir: []const u8) Error!void {
        try self.setRootDir(root_dir);
        try self.opt.load(root_dir);
        try self.hotkeys.load(root_dir);
        try self.menu.load(root_dir);
    }

    /// Port of `Config.save`.
    pub fn save(self: *Config, root_dir: []const u8) Error!void {
        try self.opt.save(root_dir);
        try self.hotkeys.createExampleFile(root_dir);
        try self.menu.createExampleFile(root_dir);
    }

    fn setRootDir(self: *Config, root_dir: []const u8) Allocator.Error!void {
        if (self.root_dir.len > 0) self.gpa.free(self.root_dir);
        self.root_dir = try self.gpa.dupe(u8, root_dir);
    }

    /// `$XDG_CONFIG_HOME/bubblesub` for the given environment (owned by the
    /// caller).
    pub fn defaultPath(gpa: Allocator, environ: ?std.process.Environ.Map) ![]u8 {
        return data.appConfigDir(gpa, environ);
    }
};

const testing = std.testing;

test "config loads built-ins, then the user directory, then saves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    var config = try Config.init(testing.allocator, testing.io);
    defer config.deinit();

    try testing.expectEqual(@as(i64, 1000), config.opt.getInt("basic.max_undo"));
    try testing.expect(config.hotkeys.iterator().len > 0);
    try testing.expect(config.menu.get(.main).children.items.len > 0);

    // User overrides land on top of the built-ins.
    try tmp.dir.createDirPath(testing.io, "bubblesub");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "bubblesub/" ++ options_mod.FILE_NAME,
        .data = "basic:\n    max_undo: 42\n",
    });
    const user_root = try std.fs.path.join(testing.allocator, &.{ root, "bubblesub" });
    defer testing.allocator.free(user_root);
    try config.load(user_root);
    try testing.expectEqual(@as(i64, 42), config.opt.getInt("basic.max_undo"));
    try testing.expectEqualStrings(user_root, config.root_dir);

    // Recent files survive a save/reload cycle.
    try config.opt.addRecentFile("/media/a.ass");
    try config.opt.addRecentFile("/media/b.ass");

    // `save` writes options plus the example hotkey/menu files.
    try config.save(user_root);
    for ([_][]const u8{ options_mod.FILE_NAME, hotkeys_mod.FILE_NAME, menu_mod.FILE_NAME }) |name| {
        const path = try std.fs.path.join(testing.allocator, &.{ user_root, name });
        defer testing.allocator.free(path);
        var file = try std.Io.Dir.cwd().openFile(testing.io, path, .{});
        file.close(testing.io);
    }

    var reloaded = try Config.init(testing.allocator, testing.io);
    defer reloaded.deinit();
    try reloaded.load(user_root);
    try testing.expectEqual(@as(i64, 42), reloaded.opt.getInt("basic.max_undo"));
    const recent = reloaded.opt.recentFiles();
    try testing.expectEqual(@as(usize, 2), recent.len);
    try testing.expectEqualStrings("/media/b.ass", recent[0].string);
    try testing.expectEqualStrings("/media/a.ass", recent[1].string);
}
