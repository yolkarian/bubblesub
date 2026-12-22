//! Media module: ffms2 (indexing, video/audio decoding), FFT/spectrogram math,
//! video band helpers, libass rendering and PNG encoding.
//!
//! Mirrors the parts of the Python program that used `ffms2`,
//! `numpy`/`pyfftw` (spectrogram), `ass_renderer` (libass), `PIL` (PNG
//! screenshots and the Lanczos resize), with the numeric work of those Python
//! packages done by Zig packages (`num`, `z2d`, `zigimg`) except where only a
//! C library does the job:
//!
//! | Zig | Python |
//! |---|---|
//! | `ffms` | `ffms2` usage in `api/audio_stream.py`, `api/video_stream.py` |
//! | `fft` | `numpy.fft` / `pyfftw` (`num.fft` here) |
//! | `spectrogram` | `ui/audio/audio_preview.py` (`SpectrumWorker`) |
//! | `speech` | — (speech detection for `audio-speech` and `sub-check-timing`) |
//! | `video_band` | `ui/audio/video_preview.py` (`VideoBandWorker`) |
//! | `ass_render` | `ref/ass_renderer` (libass, `z2d`, libswscale) |
//! | `png` | `PIL.Image.save` for screenshots (`zigimg`) |

const std = @import("std");

pub const ffms = @import("ffms.zig");
pub const fft = @import("fft.zig");
pub const spectrogram = @import("spectrogram.zig");
pub const speech = @import("speech.zig");
pub const video_band = @import("video_band.zig");
pub const video_cuts = @import("video_cuts.zig");
pub const ass_render = @import("ass_render.zig");
pub const png = @import("png.zig");

pub const AssRenderer = ass_render.AssRenderer;
pub const SampleFormat = ffms.SampleFormat;
pub const Index = ffms.Index;
pub const VideoSource = ffms.VideoSource;
pub const AudioSource = ffms.AudioSource;
pub const indexFile = ffms.indexFile;

test {
    std.testing.refAllDecls(@This());
    _ = @import("ffms.zig");
    _ = @import("fft.zig");
    _ = @import("spectrogram.zig");
    _ = @import("speech.zig");
    _ = @import("video_band.zig");
    _ = @import("video_cuts.zig");
    _ = @import("ass_render.zig");
    _ = @import("png.zig");
    _ = @import("ffms_test.zig");
}
