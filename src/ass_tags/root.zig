//! ASS override-tag parsing and composing: a port of the `ass_tag_parser`
//! library plus the text helpers of `bubblesub/ass_util.py`.
//!
//! ```zig
//! var diag: ass_tags.Diagnostic = .{};
//! const items = try ass_tags.parse(gpa, line, &diag);
//! defer ass_tags.freeItems(gpa, items);
//! const line_again = try ass_tags.compose(gpa, items);
//! defer gpa.free(line_again);
//! ```
//!
//! Positions in [`Meta`] are **byte** offsets into the parsed line (Python used
//! string indices); the module therefore behaves identically for ASCII lines
//! and gives byte offsets, which is what the ASS writers and the spell checker
//! need.

const std = @import("std");

pub const ass_struct = @import("ass_struct.zig");
pub const ass_parser = @import("ass_parser.zig");
pub const ass_composer = @import("ass_composer.zig");
pub const draw_struct = ass_struct;
pub const draw_parser = @import("draw_parser.zig");
pub const draw_composer = @import("draw_composer.zig");
pub const common = @import("common.zig");
pub const errors = @import("errors.zig");
pub const io = @import("io.zig");
pub const numbers = @import("numbers.zig");
pub const text = @import("text.zig");
pub const transform = @import("transform.zig");

pub const Meta = ass_struct.Meta;
pub const Item = ass_struct.Item;
pub const DrawCmd = ass_struct.DrawCmd;
pub const DrawPoint = ass_struct.DrawPoint;

pub const Diagnostic = errors.Diagnostic;
pub const Kind = errors.Kind;
pub const Error = errors.Error;
pub const ParseError = errors.Error;

pub const parse_ass = ass_parser.parse;
pub const parse_draw_commands = draw_parser.parse;
pub const compose_ass = ass_composer.compose;
pub const compose_ass_opts = ass_composer.composeOpts;
pub const compose_draw_commands = draw_composer.compose;
pub const ass_to_plaintext = ass_parser.toPlaintext;

/// Parses one ASS line into items. `diag` (optional) receives the Python
/// `ParseError` message, class and position on failure.
pub const parse = ass_parser.parse;
/// Composes items back into an ASS line (Python's `autoinsert=True` default).
pub const compose = ass_composer.compose;
/// Composes items back into an ASS line, optionally without auto-inserted
/// braces (Python's `compose_ass(ass_line, autoinsert=False)`).
pub const composeOpts = ass_composer.composeOpts;
/// Strips ASS tags from a line (Python's `ass_to_plaintext`).
pub const toPlaintext = ass_parser.toPlaintext;
/// Frees the result of [`parse`] together with everything it owns.
pub const freeItems = ass_struct.freeItems;
/// Frees the result of [`parse_draw_commands`].
pub const freeDrawCommands = ass_struct.freeDrawPath;

test {
    std.testing.refAllDecls(@This());
    _ = @import("ass_parser.zig");
    _ = @import("transform.zig");
    _ = @import("ass_composer.zig");
    _ = @import("ass_struct.zig");
    _ = @import("draw_parser.zig");
    _ = @import("draw_composer.zig");
    _ = @import("common.zig");
    _ = @import("errors.zig");
    _ = @import("io.zig");
    _ = @import("numbers.zig");
    _ = @import("text.zig");
    _ = @import("tests.zig");
}
