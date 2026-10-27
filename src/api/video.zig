//! Video stream manager (port of `bubblesub/api/video.py`).
//!
//! `VideoApi` is the generic stream manager instantiated for `VideoStream`;
//! unlike `AudioApi` its streams also need the subtitle API (screenshots burn
//! in the current subtitles).

const std = @import("std");
const util = @import("util");

pub const VideoStream = @import("video_stream.zig").VideoStream;
pub const VideoStreamUnavailable = @import("video_stream.zig").VideoStreamUnavailable;
pub const VideoApi = @import("base_streams.zig").StreamsApi(VideoStream);
pub const StreamUnavailable = @import("base_streams.zig").StreamUnavailable;

test {
    std.testing.refAllDecls(@This());
    _ = VideoApi;
}
