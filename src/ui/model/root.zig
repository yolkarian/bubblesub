//! Table models behind the panels (port of `bubblesub/ui/model/`).
//!
//! * `proxy.zig`  — the `GListModel` adapter over an observable item list,
//! * `events.zig` — the subtitles grid columns.

const std = @import("std");

pub const proxy = @import("proxy.zig");
pub const events = @import("events.zig");

pub const Row = proxy.Row;
pub const Adapter = proxy.Adapter;
pub const Column = events.Column;
pub const Cell = events.Cell;
pub const PaintContext = events.PaintContext;
pub const EventsModel = events.EventsModel;

test {
    std.testing.refAllDecls(@This());
    _ = @import("proxy.zig");
    _ = @import("events.zig");
}
