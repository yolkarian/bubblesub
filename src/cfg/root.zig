//! Port of the `bubblesub.cfg` package: program options, hotkeys and menu
//! configuration plus the YAML reader/writer they are stored with.
//!
//! Python counterparts: `cfg/base.py`, `cfg/config.py`, `cfg/hotkeys.py`,
//! `cfg/menu.py`, `cfg/options.py` and `data.py`.

const std = @import("std");

pub const yaml = @import("yaml.zig");
pub const Value = yaml.Value;

pub const base = @import("base.zig");
pub const ConfigError = base.ConfigError;
pub const Diagnostic = base.Diagnostic;

pub const data = @import("data.zig");
pub const paths = data;

pub const options = @import("options.zig");
pub const Options = options.Options;

pub const hotkeys = @import("hotkeys.zig");
pub const HotkeyContext = hotkeys.HotkeyContext;
pub const Hotkey = hotkeys.Hotkey;
pub const HotkeysConfig = hotkeys.HotkeysConfig;

pub const menu = @import("menu.zig");
pub const MenuContext = menu.MenuContext;
pub const MenuItemType = menu.MenuItemType;
pub const MenuItem = menu.MenuItem;
pub const MenuConfig = menu.MenuConfig;

pub const config = @import("config.zig");
pub const Config = config.Config;

test "the public API promised by the architecture contract is present" {
    comptime {
        const V = yaml.Value;
        for ([_][]const u8{ "kind", "kindName", "deinit", "clone", "eql", "getPtr", "get", "putString", "mergeInto" }) |name| {
            if (!@hasDecl(V, name)) @compileError("Value." ++ name ++ " missing");
        }
        for ([_][]const u8{ "parse", "emit", "emitAlloc", "resolvePlain", "resolvesToString", "initString" }) |name| {
            if (!@hasDecl(yaml, name)) @compileError("yaml." ++ name ++ " missing");
        }
        const O = Options;
        for ([_][]const u8{ "init", "deinit", "load", "save", "get", "getOptional", "contains", "set", "lookup", "getInt", "getFloat", "getBool", "getString", "getStringList", "put", "addRecentFile", "recentFiles" }) |name| {
            if (!@hasDecl(O, name)) @compileError("Options." ++ name ++ " missing");
        }
        const H = HotkeysConfig;
        for ([_][]const u8{ "init", "deinit", "load", "createExampleFile", "iterator", "get", "set" }) |name| {
            if (!@hasDecl(H, name)) @compileError("HotkeysConfig." ++ name ++ " missing");
        }
        for ([_][]const u8{ "parse", "name" }) |name| {
            if (!@hasDecl(HotkeyContext, name)) @compileError("HotkeyContext." ++ name);
        }
        const M = MenuConfig;
        for ([_][]const u8{ "init", "deinit", "load", "createExampleFile", "get" }) |name| {
            if (!@hasDecl(M, name)) @compileError("MenuConfig." ++ name ++ " missing");
        }
        for ([_][]const u8{ "command", "separator", "submenu", "append" }) |name| {
            if (!@hasDecl(MenuItem, name)) @compileError("MenuItem." ++ name ++ " missing");
        }
        const C = Config;
        for ([_][]const u8{ "init", "deinit", "load", "save", "defaultPath" }) |name| {
            if (!@hasDecl(C, name)) @compileError("Config." ++ name ++ " missing");
        }
        for ([_][]const u8{ "configDir", "cacheDir", "appConfigDir", "appCacheDir", "homeDir" }) |name| {
            if (!@hasDecl(paths, name)) @compileError("paths." ++ name ++ " missing");
        }
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("yaml.zig");
    _ = @import("base.zig");
    _ = @import("data.zig");
    _ = @import("options.zig");
    _ = @import("hotkeys.zig");
    _ = @import("menu.zig");
    _ = @import("config.zig");
}
