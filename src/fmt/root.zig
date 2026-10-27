//! Format parsers/serializers: the ASS subtitle format (`ass/`) and the WAV
//! writer (`wav.zig`, backed by libsndfile), mirroring the Python package
//! layout.

const std = @import("std");

pub const ass = @import("ass/root.zig");
pub const wav = @import("wav.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("ass/root.zig");
    _ = @import("wav.zig");
}
