//! The control layer: lets `bubblesub-cli` drive a running bubblesub — the
//! GUI or a headless session — through a Unix socket.
//!
//! * `server.zig`: the socket server on the GLib main loop (JSON-RPC 2.0),
//! * `runner.zig`: runs CLI requests under the CLI's policies and builds the
//!   response envelopes,
//! * `diff.zig`: what a request changed,
//! * `describe.zig`: command metadata for `help`, `schema` and `skill`,
//! * `session.zig`: the session records in the runtime directory,
//! * `headless_gui.zig`, `virtual_player.zig`: the frontend of the headless
//!   session.

const std = @import("std");

pub const server = @import("server.zig");
pub const runner = @import("runner.zig");
pub const diff = @import("diff.zig");
pub const describe = @import("describe.zig");
pub const session = @import("session.zig");
pub const headless_gui = @import("headless_gui.zig");
pub const virtual_player = @import("virtual_player.zig");

pub const Server = server.Server;
pub const Runner = runner.Runner;
pub const HeadlessGui = headless_gui.HeadlessGui;
pub const VirtualPlayer = virtual_player.VirtualPlayer;

test {
    std.testing.refAllDecls(@This());
    _ = @import("runner_test.zig");
}
