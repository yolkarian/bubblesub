//! Common errors (port of `bubblesub/errors.py`).
//!
//! Python's exceptions carry a message; Zig errors do not. Errors that the
//! original program reports to the user with a message are returned here and
//! the message is recorded through the diagnostics mechanism of the calling
//! module (see the architecture notes). `ResourceUnavailable` is the only
//! error type `errors.py` defined.

/// Scenarios when a resource is not available (missing video, audio,
/// spectrogram cache, …).
pub const ResourceUnavailable = error{ResourceUnavailable};
