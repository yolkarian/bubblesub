//! The `plugin` module: the shared-library plugin system that replaces the
//! Python plugins (`pluginbase` + `bubblesub/api/cmd.py`).
//!
//! | Zig file | Purpose |
//! |---|---|
//! | `abi.zig` | the C ABI (`extern struct`s, callback types, `ABI_VERSION`) |
//! | `bubblesub_plugin.h` | the same ABI as a C header for C/C++ plugins |
//! | `host.zig` | the loader/registry: scan, load, register, reload, menu |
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

pub const abi = @import("abi.zig");
pub const host = @import("host.zig");

pub const Host = host.Host;
pub const Options = host.Options;
pub const scripts_dir_name = host.scripts_dir_name;
pub const currentMenuItems = host.currentMenuItems;
pub const currentHost = host.currentHost;

test {
    std.testing.refAllDecls(@This());
    _ = @import("abi.zig");
    _ = @import("host.zig");
    _ = @import("host_test.zig");
}
