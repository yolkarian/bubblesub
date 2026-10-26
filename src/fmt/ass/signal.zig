//! The observable list, re-exported from the `util` module.
//!
//! This indirection exists because `ass_parser/util.py` (ported to
//! `./util.zig`) and the `util` *module* would otherwise share the name
//! `util`, which Zig would resolve to the named module.

pub const Signal = @import("util").Signal;
