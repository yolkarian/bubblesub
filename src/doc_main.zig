//! Generator behind `zig build docs`: renders `docs/doc.md` from the built-in
//! hotkeys and the command catalogue (`cmd.all`).
//!
//! Port of `scripts/generate_documentation`: that script booted the Python API
//! to collect the registered commands; here the catalogue is a plain list
//! ([`cmd.all`]), so the generator only needs the configuration defaults and
//! no GUI.
//!
//! Usage: `gen_docs [<path>]` writes the Markdown to `<path>`, or to stdout
//! when no path is given. `zig build docs` runs it with a temporary output file
//! and copies the result over `docs/doc.md`.

const std = @import("std");
const Io = std.Io;

const cfg = @import("cfg");
const cmd = @import("cmd");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var hotkeys = try cfg.HotkeysConfig.init(gpa, io);
    defer hotkeys.deinit();

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try cmd.doc.writeDocumentation(&aw.writer, &hotkeys, cmd.all);
    const text = aw.written();

    if (args.len > 1) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = text });
    } else {
        try std.Io.File.stdout().writeStreamingAll(io, text);
    }
}
