//! Build step behind `bubblesub-cli`'s offline help: writes the manifest of
//! the built-in commands (`control/describe.zig`), the agent skill generated
//! from it (`skill_intro.md` + the command reference) and the skill's ASS
//! effects reference (`skill_ass_effects.md`, whose tag examples must parse).
//!
//!     gen MANIFEST_OUT SKILL_OUT EFFECTS_OUT     write the three files
//!     gen --check SKILL_FILE EFFECTS_FILE        fail when a committed file is stale

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const ass_tags = @import("ass_tags");
const control = @import("control");
const build_info = @import("build_info");
const reference = @import("reference.zig");

const intro = @embedFile("skill_intro.md");
const effects = @embedFile("skill_ass_effects.md");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (checkExamples(arena, effects)) |message| {
        std.debug.print("skill_ass_effects.md: {s}\n", .{message});
        std.process.exit(1);
    }

    var manifest_out: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &manifest_out.writer };
    try control.describe.write(arena, &js, build_info.version, try control.describe.builtIn(arena));
    const manifest_text = manifest_out.written();
    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest_text, .{});

    var skill: Io.Writer.Allocating = .init(arena);
    try skill.writer.writeAll(intro);
    try skill.writer.writeByte('\n');
    try reference.writeSkillReference(&skill.writer, manifest);

    if (args.len == 4 and std.mem.eql(u8, args[1], "--check")) {
        const files = [_]struct { path: []const u8, data: []const u8 }{
            .{ .path = args[2], .data = skill.written() },
            .{ .path = args[3], .data = effects },
        };
        for (files) |file| {
            const committed = try Io.Dir.cwd().readFileAlloc(io, file.path, arena, .limited(1 << 20));
            if (!std.mem.eql(u8, committed, file.data)) {
                std.debug.print("{s} is out of date; regenerate it with `zig build skill`\n", .{file.path});
                std.process.exit(1);
            }
        }
        return;
    }
    if (args.len != 4) {
        std.debug.print("usage: gen MANIFEST_OUT SKILL_OUT EFFECTS_OUT | gen --check SKILL_FILE EFFECTS_FILE\n", .{});
        std.process.exit(2);
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = manifest_text });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = skill.written() });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = effects });
}

/// Parses every ASS example of `doc` with bubblesub's tag parser: the inline
/// code spans that contain an override block (`{\…`), except command lines
/// (quoted arguments, `{{` placeholders). Returns why the first bad one
/// fails, or null.
fn checkExamples(arena: Allocator, doc: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, doc, '\n');
    var in_fence = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;
        var rest = line;
        while (std.mem.indexOfScalar(u8, rest, '`')) |open| {
            const after = rest[open + 1 ..];
            const close = std.mem.indexOfScalar(u8, after, '`') orelse break;
            const span = after[0..close];
            rest = after[close + 1 ..];
            if (std.mem.indexOf(u8, span, "{\\") == null) continue;
            if (std.mem.indexOf(u8, span, "{{") != null or std.mem.indexOfScalar(u8, span, '\'') != null) continue;
            var diag: ass_tags.Diagnostic = .{};
            const items = ass_tags.parse(arena, span, &diag) catch |err| {
                var message: Io.Writer.Allocating = .init(arena);
                message.writer.print("`{s}` does not parse: {s} (", .{ span, @errorName(err) }) catch return "out of memory";
                diag.formatFull(&message.writer) catch return "out of memory";
                message.writer.writeByte(')') catch return "out of memory";
                return message.written();
            };
            ass_tags.freeItems(arena, items);
        }
    }
    return null;
}
