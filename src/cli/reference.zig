//! Renders the command manifest (the JSON of `control/describe.zig`) as
//! human help and as the command reference of the agent skill. Shared by
//! `bubblesub-cli` (offline help from the embedded manifest) and the build
//! step that generates `SKILL.md`.

const std = @import("std");
const Writer = std.Io.Writer;
const Value = std.json.Value;

/// The client's own verbs, listed before the editor commands.
pub const client_commands = [_]struct { name: []const u8, usage: []const u8, help: []const u8 }{
    .{ .name = "sessions", .usage = "sessions", .help = "List the running sessions." },
    .{ .name = "start", .usage = "start [--name NAME] [--gui] [--no-media] [--no-video] [--no-config] [FILE]", .help = "Start a session (headless unless --gui) and wait until it accepts commands." },
    .{ .name = "stop", .usage = "stop", .help = "Quit the session (refused with unsaved changes unless --unsaved save|discard)." },
    .{ .name = "batch", .usage = "batch [-f FILE|-] [--no-atomic]", .help = "Run commands (one per line: a command line or a JSON argv array) as one undo step." },
    .{ .name = "watch", .usage = "watch [TOPIC...]", .help = "Print notifications as JSON lines: subs, selection, playback, media, log, session." },
    .{ .name = "wait", .usage = "wait CONDITION", .help = "Block until media-ready, selection-changed, subs-changed or playback-stopped." },
    .{ .name = "help", .usage = "help [--live] [COMMAND]", .help = "Show this list or the details of one command." },
    .{ .name = "schema", .usage = "schema [--live] [COMMAND]", .help = "Print the machine-readable command description (JSON)." },
    .{ .name = "skill", .usage = "skill [ass-effects]", .help = "Print the agent skill (SKILL.md) for this version, or its ASS effects reference." },
    .{ .name = "version", .usage = "version", .help = "Print the client and protocol versions." },
};

fn str(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

fn array(object: std.json.ObjectMap, key: []const u8) []const Value {
    const value = object.get(key) orelse return &.{};
    return switch (value) {
        .array => |items| items.items,
        else => &.{},
    };
}

fn commands(manifest: Value) []const Value {
    return array(manifest.object, "commands");
}

/// The command called `name` (or with `name` among its aliases).
pub fn findCommand(manifest: Value, name: []const u8) ?Value {
    for (commands(manifest)) |command| {
        if (std.mem.eql(u8, str(command.object, "name"), name)) return command;
        for (array(command.object, "aliases")) |alias| {
            if (alias == .string and std.mem.eql(u8, alias.string, name)) return command;
        }
    }
    return null;
}

/// `bubblesub-cli help`: the client verbs, then the editor commands grouped
/// by category.
pub fn writeOverview(w: *Writer, manifest: Value) Writer.Error!void {
    try w.writeAll("Client commands:\n");
    for (client_commands) |command| {
        try w.print("  {s:<11} {s}\n", .{ command.name, command.help });
    }
    try w.writeAll("\nEditor commands (bubblesub-cli help COMMAND for the arguments):\n");
    for (array(manifest.object, "categories")) |category| {
        const name = str(category.object, "name");
        var printed_title = false;
        for (commands(manifest)) |command| {
            if (!std.mem.eql(u8, str(command.object, "category"), name)) continue;
            if (!printed_title) {
                try w.print("\n{s}\n", .{str(category.object, "title")});
                printed_title = true;
            }
            try w.print("  {s:<22} {s}\n", .{ str(command.object, "name"), firstLine(str(command.object, "help")) });
        }
    }
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// `bubblesub-cli help COMMAND`.
pub fn writeCommand(w: *Writer, command: Value) Writer.Error!void {
    const object = command.object;
    try w.print("usage: bubblesub-cli {s}\n\n{s}\n", .{ str(object, "usage"), str(object, "help") });
    const extra = str(object, "help_extra");
    if (extra.len > 0) try w.print("{s}\n", .{extra});

    const aliases = array(object, "aliases");
    if (aliases.len > 0) {
        try w.writeAll("\naliases:");
        for (aliases) |alias| try w.print(" {s}", .{alias.string});
        try w.writeByte('\n');
    }
    try w.print("category: {s}, kind: {s}\n", .{ str(object, "category"), str(object, "kind") });

    const args = array(object, "args");
    if (args.len > 0) {
        try w.writeAll("\narguments:\n");
        for (args) |arg| try writeArgument(w, arg.object);
    }
    for (array(object, "groups")) |group| {
        try w.writeAll(if (group.object.get("required").?.bool) "\none of (required):" else "\nat most one of:");
        for (array(group.object, "members")) |member| try w.print(" {s}", .{member.string});
        try w.writeByte('\n');
    }
    const examples = array(object, "examples");
    if (examples.len > 0) {
        try w.writeAll("\nexamples:\n");
        for (examples) |example| {
            try w.print("  bubblesub-cli {s}\n      {s}\n", .{ str(example.object, "cmdline"), str(example.object, "help") });
        }
    }
}

fn writeArgument(w: *Writer, arg: std.json.ObjectMap) Writer.Error!void {
    try w.writeAll("  ");
    const flags = array(arg, "flags");
    if (flags.len == 0) {
        try w.writeAll(str(arg, "dest"));
    } else {
        for (flags, 0..) |flag, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(flag.string);
        }
    }
    const kind = str(arg, "type");
    if (!std.mem.eql(u8, kind, "bool")) try w.print(" <{s}>", .{kind});
    if (arg.get("required")) |required| {
        if (required == .bool and required.bool) try w.writeAll(" (required)");
    }
    try w.writeByte('\n');
    const help = str(arg, "help");
    if (help.len > 0) try w.print("      {s}\n", .{help});
    const choices = array(arg, "choices");
    if (choices.len > 0) {
        try w.writeAll("      one of:");
        for (choices) |choice| try w.print(" {s}", .{choice.string});
        try w.writeByte('\n');
    }
    const default = str(arg, "default");
    if (arg.get("default") != null) try w.print("      default: {s}\n", .{if (default.len == 0) "\"\"" else default});
}

/// The generated part of `SKILL.md`: every command with its usage, grouped
/// by category.
pub fn writeSkillReference(w: *Writer, manifest: Value) Writer.Error!void {
    try w.writeAll("## Command reference\n\n");
    try w.writeAll("Generated from the commands of this version; `bubblesub-cli help COMMAND` shows the arguments\n");
    try w.writeAll("with their types and defaults, `bubblesub-cli schema COMMAND` the same as JSON.\n");
    try w.writeAll("Kinds: `query` reads only, `edit` changes the document (one undo step), `state` changes\n");
    try w.writeAll("the session (selection, playback, views, files), `presentation` changes the GUI only,\n");
    try w.writeAll("`interactive` opens a dialog (GUI with `--interactive` only), `app` controls the program.\n");

    try w.writeAll("\n### Client commands\n\n");
    for (client_commands) |command| {
        try w.print("- `{s}` — {s}\n", .{ command.usage, command.help });
    }
    for (array(manifest.object, "categories")) |category| {
        const name = str(category.object, "name");
        var printed_title = false;
        for (commands(manifest)) |command| {
            const object = command.object;
            if (!std.mem.eql(u8, str(object, "category"), name)) continue;
            if (!printed_title) {
                try w.print("\n### {s}\n\n", .{str(category.object, "title")});
                printed_title = true;
            }
            try w.print("- `{s}` ({s}) — {s}\n", .{ str(object, "usage"), str(object, "kind"), firstLine(str(object, "help")) });
        }
    }
}

test "renders the overview and a command" {
    const manifest_text =
        \\{"protocol":1,"app_version":"t","categories":[{"name":"edit","title":"Editing"},{"name":"query","title":"Queries"}],
        \\ "commands":[{"name":"sub-set","aliases":["sub-change"],"category":"edit","kind":"edit","origin":"core",
        \\   "help":"Updates given subtitles parameters.","usage":"sub-set [-t|--target=selected] [--text=…]",
        \\   "args":[{"dest":"target","flags":["-t","--target"],"type":"selection","required":false,"default":"selected","help":"subtitles to change"},
        \\           {"dest":"comment","flags":["--comment"],"type":"bool","required":false}],
        \\   "examples":[{"cmdline":"sub-set -t 3 --text Hi","help":"replace the text of line 3"}]}]}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try std.json.parseFromSliceLeaky(Value, arena, manifest_text, .{});

    var out: Writer.Allocating = .init(arena);
    try writeOverview(&out.writer, manifest);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\nEditing\n  sub-set ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Queries") == null);

    out.clearRetainingCapacity();
    const command = findCommand(manifest, "sub-change").?;
    try writeCommand(&out.writer, command);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "  -t, --target <selection>\n      subtitles to change\n      default: selected\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  --comment\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bubblesub-cli sub-set -t 3 --text Hi") != null);

    out.clearRetainingCapacity();
    try writeSkillReference(&out.writer, manifest);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "### Editing\n\n- `sub-set [-t|--target=selected] [--text=…]` (edit) — Updates") != null);
}
