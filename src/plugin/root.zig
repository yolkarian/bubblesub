//! The `plugin` module: the Lua 5.5 plugin system that replaces the Python
//! plugins (`pluginbase` + `bubblesub/api/cmd.py`).
//!
//! | Zig file | Purpose |
//! |---|---|
//! | `host.zig` | the loader/registry: scan, load, register, reload, menu, timeout |
//! | `library.zig` | what scripts see: the sandboxed standard library, `bubblesub`, `ctx` |
//! | `lua.zig` | Lua glue: allocator with a memory budget, stack helpers, errors |
//!
//! ```zig
//! const plugin = @import("plugin");
//!
//! const host = try plugin.Host.create(gpa, io, &api, .{});
//! defer host.destroy();
//! host.reload();                       // `reload-cmds`/`reload_commands`
//! for (host.menuItems()) |item| …;     // the `!plugins!` menu
//! ```

const std = @import("std");

pub const host = @import("host.zig");

pub const Host = host.Host;
pub const Options = host.Options;
pub const scripts_dir_name = host.scripts_dir_name;
pub const currentMenuItems = host.currentMenuItems;
pub const currentHost = host.currentHost;

test {
    std.testing.refAllDecls(@This());
    _ = @import("host.zig");
    _ = @import("library.zig");
    _ = @import("lua.zig");
    _ = @import("host_test.zig");
}
