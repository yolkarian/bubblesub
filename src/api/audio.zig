//! Audio stream manager (port of `bubblesub/api/audio.py`).
//!
//! `AudioApi` is the generic stream manager instantiated for `AudioStream`;
//! it only differs from `VideoApi` in the streams it creates (`AudioStream`
//! needs no subtitle API).

const std = @import("std");
const util = @import("util");

pub const AudioStream = @import("audio_stream.zig").AudioStream;
pub const AudioStreamUnavailable = @import("audio_stream.zig").AudioStreamUnavailable;
pub const AudioApi = @import("base_streams.zig").StreamsApi(AudioStream);
pub const StreamUnavailable = @import("base_streams.zig").StreamUnavailable;

test {
    std.testing.refAllDecls(@This());
    _ = AudioApi;
}
