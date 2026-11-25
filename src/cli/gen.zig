//! Build step behind `bubblesub-cli`'s offline help: writes the manifest of
//! the built-in commands (`control/describe.zig`) and the agent skill
//! generated from it (`skill_intro.md` + the command reference).
//!
//!     gen MANIFEST_OUT SKILL_OUT     write both files
//!     gen --check SKILL_FILE         fail when the committed skill is stale

const std = @import("std");
const Io = std.Io;

const control = @import("control");
const build_info = @import("build_info");
const reference = @import("reference.zig");

const intro = @embedFile("skill_intro.md");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var manifest_out: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &manifest_out.writer };
    try control.describe.write(arena, &js, build_info.version, try control.describe.builtIn(arena));
    const manifest_text = manifest_out.written();
    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest_text, .{});

    var skill: Io.Writer.Allocating = .init(arena);
    try skill.writer.writeAll(intro);
    try skill.writer.writeByte('\n');
    try reference.writeSkillReference(&skill.writer, manifest);

    if (args.len == 3 and std.mem.eql(u8, args[1], "--check")) {
        const committed = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(1 << 20));
        if (!std.mem.eql(u8, committed, skill.written())) {
            std.debug.print("{s} is out of date; regenerate it with `zig build skill`\n", .{args[2]});
            std.process.exit(1);
        }
        return;
    }
    if (args.len != 3) {
        std.debug.print("usage: gen MANIFEST_OUT SKILL_OUT | gen --check SKILL_FILE\n", .{});
        std.process.exit(2);
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = manifest_text });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = skill.written() });
}
