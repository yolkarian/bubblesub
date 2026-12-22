//! Cross-cutting conventions of the command catalogue: the port of
//! `tests/test_command_help.py` and `tests/test_command_naming.py`, plus the
//! declarative replacement for the Python class-name test and the
//! `docs/doc.md` round trip.
//!
//! The Python tests inspected the `BaseCommand` subclasses; here the same
//! rules are checked over [`cmd.all`](root.zig), the single source of truth for
//! the built-in command list:
//!
//! * every command has a non-empty, single-sentence help text without
//!   surrounding whitespace (`help_text_extra` included);
//! * every argument has help text (`help.get_params_help` raises otherwise);
//! * every command has at least one name, all names are kebab-case and
//!   globally unique;
//! * the Zig declaration name is the `snake_case` form of the primary name;
//! * [`doc.writeDocumentation`] reproduces the committed `docs/doc.md`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");

const root = @import("root.zig");
const doc = @import("doc.zig");
const help = @import("help.zig");

const testing = std.testing;

/// Every module that contributes commands, with the file name so the failure
/// messages can point at the module a declaration lives in.
const module_names = [_][]const u8{
    // CmdSubs:
    "sub_clipboard",  "sub_clone",          "sub_delete",      "sub_insert",        "karaoke",
    "sub_merge",      "sub_move",           "sub_select",      "sub_set",           "sub_shift",
    "sub_sort",       "sub_split",          "sub_stretch",
    // CmdMisc:
        "audio_scroll_view", "audio_set_sel",
    "audio_set_view", "audio_zoom_view",    "file_ops",        "file_properties",   "focus_widget",
    "help",           "mute",               "noop",            "pause",             "play_region",
    "query",          "styles",             "info",            "sub_find",          "spelling",
    "sub_tag",        "option",             "video_info",      "audio_analysis",    "quit",
    "reload_cmds",    "save_audio_sample",  "save_screenshot", "search",            "seek",
    "set_palette",    "set_playback_speed", "set_volume",      "show_view",         "show_widget",
    "spellcheck",     "styles_manager",     "undo",            "video_pan",         "video_zoom",
    "render_audio",   "render_video",
};

test "every command has a single-sentence help text without padding" {
    try testing.expect(root.all.len >= 1);

    for (root.all) |cmd| {
        try testing.expect(cmd.names.len > 0);
        try testing.expect(cmd.help_text.len > 0);

        // `cls.help_text.count(".") == 1`
        var dots: usize = 0;
        for (cmd.help_text) |char| {
            if (char == '.') dots += 1;
        }
        if (dots != 1) {
            std.debug.print(
                "command {s}: help text must be one sentence: \"{s}\"\n",
                .{ cmd.names[0], cmd.help_text },
            );
            return error.TestUnexpectedResult;
        }

        // `cls.help_text.strip() == cls.help_text`
        try testing.expectEqualStrings(
            std.mem.trim(u8, cmd.help_text, " \t\n\r\x0b\x0c"),
            cmd.help_text,
        );
        try testing.expectEqualStrings(
            std.mem.trim(u8, cmd.help_text_extra, " \t\n\r\x0b\x0c"),
            cmd.help_text_extra,
        );
    }
}

test "every argument has help text" {
    for (root.all) |cmd| {
        for (cmd.args) |arg| {
            if (arg.help.len == 0) {
                std.debug.print("command {s}: argument {s} has no help text\n", .{
                    cmd.names[0],
                    arg.dest,
                });
                return error.TestUnexpectedResult;
            }
        }
    }
}

/// Whether `text` is kebab-case: lowercase letters and digits in
/// dash-separated words.
fn isKebabCase(text: []const u8) bool {
    if (text.len == 0) return false;
    if (text[0] == '-' or text[text.len - 1] == '-') return false;
    var previous_dash = false;
    for (text) |char| {
        if (char == '-') {
            if (previous_dash) return false;
            previous_dash = true;
            continue;
        }
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char)) return false;
        previous_dash = false;
    }
    return true;
}

test "names are kebab-case and globally unique" {
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |key| testing.allocator.free(key.*);
        seen.deinit(testing.allocator);
    }

    for (root.all) |cmd| {
        try testing.expect(cmd.names.len > 0);
        for (cmd.names) |name| {
            if (!isKebabCase(name)) {
                std.debug.print("command name {s} is not kebab-case\n", .{name});
                return error.TestUnexpectedResult;
            }
            if (seen.get(name)) |owner| {
                std.debug.print(
                    "command name {s} is registered twice ({s} and {s})\n",
                    .{ name, owner, cmd.names[0] },
                );
                return error.TestUnexpectedResult;
            }
            try seen.put(testing.allocator, try testing.allocator.dupe(u8, name), cmd.names[0]);
        }
    }
}

/// `snake_case("audio-scroll-view")` = `audio_scroll_view`.
fn snakeCase(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    const result = try gpa.dupe(u8, name);
    for (result) |*char| {
        if (char.* == '-') char.* = '_';
    }
    return result;
}

/// One `pub const <name>: api.Command` declaration of a module.
pub const Declaration = struct { name: []const u8, command: *const api.Command };

/// All command declarations of a module, discovered at comptime.
fn Declarations(comptime module: type) type {
    return struct {
        const entries = blk: {
            var list: [count(module)]Declaration = undefined;
            var index: usize = 0;
            for (@typeInfo(module).@"struct".decl_names) |name| {
                if (@TypeOf(@field(module, name)) == api.Command) {
                    list[index] = .{ .name = name, .command = &@field(module, name) };
                    index += 1;
                }
            }
            break :blk list;
        };

        fn count(comptime inner: type) usize {
            var total: usize = 0;
            for (@typeInfo(inner).@"struct".decl_names) |name| {
                if (@TypeOf(@field(inner, name)) == api.Command) total += 1;
            }
            return total;
        }
    };
}

test "declaration name is the snake_case of the first command name" {
    var checked: usize = 0;
    inline for (module_names) |module_name| {
        const module = @field(root, module_name);
        for (Declarations(module).entries) |entry| {
            const expected = try snakeCase(testing.allocator, entry.command.names[0]);
            defer testing.allocator.free(expected);
            if (!std.mem.eql(u8, expected, entry.name)) {
                std.debug.print(
                    "module {s}: declaration {s} does not match command name {s}\n",
                    .{ module_name, entry.name, entry.command.names[0] },
                );
                return error.TestUnexpectedResult;
            }
            checked += 1;
        }
    }
    // Every command of `all` must have been reached through a declaration.
    try testing.expectEqual(root.all.len, checked);
}

test "every module exports its commands in `all`" {
    var listed: usize = 0;
    inline for (module_names) |module_name| {
        const module = @field(root, module_name);
        for (module.commands) |cmd| {
            var found = false;
            for (root.all) |candidate| {
                if (candidate == cmd) found = true;
            }
            if (!found) {
                std.debug.print(
                    "module {s}: command {s} is missing from cmd.all\n",
                    .{ module_name, cmd.names[0] },
                );
                return error.TestUnexpectedResult;
            }
            listed += 1;
        }
    }
    try testing.expectEqual(root.all.len, listed);
}

test "help usage and parameter list work for every command" {
    for (root.all) |cmd| {
        const usage = try help.getUsage(testing.allocator, cmd.names[0], cmd, false);
        defer testing.allocator.free(usage);
        try testing.expect(std.mem.startsWith(u8, usage, "Usage: "));

        const params = try help.getParamsHelp(testing.allocator, cmd, false);
        defer testing.allocator.free(params);
        if (cmd.args.len > 0) {
            try testing.expect(std.mem.startsWith(u8, params, "* "));
        } else {
            try testing.expectEqual(@as(usize, 0), params.len);
        }
    }
}

test "documentation matches the committed docs/doc.md" {
    var hotkeys = try cfg.HotkeysConfig.init(testing.allocator, testing.io);
    defer hotkeys.deinit();

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try doc.writeDocumentation(&aw.writer, &hotkeys, root.all);
    const generated = aw.written();

    const committed = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "docs/doc.md",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(committed);

    if (!std.mem.eql(u8, generated, committed)) {
        // Show the first differing line so the failure is actionable.
        var generated_lines = std.mem.splitScalar(u8, generated, '\n');
        var committed_lines = std.mem.splitScalar(u8, committed, '\n');
        var number: usize = 1;
        while (true) : (number += 1) {
            const a = generated_lines.next();
            const b = committed_lines.next();
            if (a == null and b == null) break;
            const left = a orelse "";
            const right = b orelse "";
            if (!std.mem.eql(u8, left, right)) {
                std.debug.print(
                    "docs/doc.md differs at line {d}:\n  generated: {s}\n  committed: {s}\n",
                    .{ number, left, right },
                );
                break;
            }
        }
        return error.TestUnexpectedResult;
    }
}
