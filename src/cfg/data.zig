//! Filesystem locations (port of `bubblesub/data.py`).
//!
//! The Python module reads the environment at import time through
//! `os.environ`; Zig has no global environment, so the callers pass an
//! environment map (or the values they already resolved) explicitly.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error;

/// Application name used for the per-user directories.
pub const APP_NAME = "bubblesub";

/// Directory name of the bundled data files (`src/cfg/data/`), relative to the
/// executable's source tree only. The contents are embedded in the binary.
pub const DATA_DIR = "data";

/// `$XDG_CONFIG_HOME` if set and non-empty, `$HOME/.config` otherwise.
pub fn configDir(gpa: Allocator, environ: ?std.process.Environ.Map) Error![]u8 {
    return dirFromEnv(gpa, environ, "XDG_CONFIG_HOME", ".config");
}

/// `$XDG_CACHE_HOME` if set and non-empty, `$HOME/.cache` otherwise.
pub fn cacheDir(gpa: Allocator, environ: ?std.process.Environ.Map) Error![]u8 {
    return dirFromEnv(gpa, environ, "XDG_CACHE_HOME", ".cache");
}

/// `$XDG_CONFIG_HOME/bubblesub` — the default configuration root
/// (`Config.DEFAULT_PATH` in `cfg/config.py`).
pub fn appConfigDir(gpa: Allocator, environ: ?std.process.Environ.Map) Error![]u8 {
    const base = try configDir(gpa, environ);
    defer gpa.free(base);
    return std.fs.path.join(gpa, &.{ base, APP_NAME });
}

/// `$XDG_CACHE_HOME/bubblesub` — the default cache root (`cache.py`).
pub fn appCacheDir(gpa: Allocator, environ: ?std.process.Environ.Map) Error![]u8 {
    const base = try cacheDir(gpa, environ);
    defer gpa.free(base);
    return std.fs.path.join(gpa, &.{ base, APP_NAME });
}

/// `$HOME` (`bubblesub.data.USER_HOME`); empty when unset, like Python's
/// `Path(os.path.expandvars("$HOME"))`.
pub fn homeDir(gpa: Allocator, environ: ?std.process.Environ.Map) Error![]u8 {
    const home = lookup(environ, "HOME") orelse "";
    return gpa.dupe(u8, home);
}

fn dirFromEnv(
    gpa: Allocator,
    environ: ?std.process.Environ.Map,
    variable: []const u8,
    fallback: []const u8,
) Error![]u8 {
    // `_path_from_env` returns the variable's value when it is truthy (a
    // non-empty string) and the fallback otherwise.
    if (lookup(environ, variable)) |value| {
        return gpa.dupe(u8, value);
    }
    const home = lookup(environ, "HOME") orelse "";
    return std.fs.path.join(gpa, &.{ home, fallback });
}

fn lookup(environ: ?std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const map = environ orelse return null;
    const value = map.get(key) orelse return null;
    if (value.len == 0) return null;
    return value;
}

const testing = std.testing;

fn envMap(pairs: []const struct { []const u8, []const u8 }) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(testing.allocator);
    errdefer map.deinit();
    for (pairs) |pair| try map.put(pair[0], pair[1]);
    return map;
}

test "XDG paths follow data.py" {
    {
        var env = try envMap(&.{.{ "HOME", "/home/user" }});
        defer env.deinit();

        const config = try configDir(testing.allocator, env);
        defer testing.allocator.free(config);
        try testing.expectEqualStrings("/home/user/.config", config);

        const cache = try cacheDir(testing.allocator, env);
        defer testing.allocator.free(cache);
        try testing.expectEqualStrings("/home/user/.cache", cache);

        const app = try appConfigDir(testing.allocator, env);
        defer testing.allocator.free(app);
        try testing.expectEqualStrings("/home/user/.config/bubblesub", app);
    }
    {
        var env = try envMap(&.{
            .{ "HOME", "/home/user" },
            .{ "XDG_CONFIG_HOME", "/cfg" },
            .{ "XDG_CACHE_HOME", "/cache" },
        });
        defer env.deinit();

        const config = try configDir(testing.allocator, env);
        defer testing.allocator.free(config);
        try testing.expectEqualStrings("/cfg", config);

        const cache = try appCacheDir(testing.allocator, env);
        defer testing.allocator.free(cache);
        try testing.expectEqualStrings("/cache/bubblesub", cache);
    }
    {
        // An empty variable is ignored, like Python's `if value:`.
        var env = try envMap(&.{
            .{ "HOME", "/home/user" },
            .{ "XDG_CONFIG_HOME", "" },
        });
        defer env.deinit();

        const config = try configDir(testing.allocator, env);
        defer testing.allocator.free(config);
        try testing.expectEqualStrings("/home/user/.config", config);
    }
    {
        // A missing environment falls back to relative paths.
        const config = try configDir(testing.allocator, null);
        defer testing.allocator.free(config);
        try testing.expectEqualStrings(".config", config);

        const home = try homeDir(testing.allocator, null);
        defer testing.allocator.free(home);
        try testing.expectEqualStrings("", home);
    }
}
