//! Machine-readable description of the commands: the data behind
//! `bubblesub-cli help`, `schema` and `skill`.
//!
//! The session answers `cmd.describe` with the commands it has registered
//! (plugins included); the build writes the same JSON for the built-in
//! commands so the client can show help without a running session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cmd = @import("cmd");
const protocol = @import("protocol");

pub const Entry = struct {
    command: *const api.Command,
    origin: api.Origin,
};

/// The registered commands with their origin, sorted by primary name.
pub fn registered(arena: Allocator, a: *api.Api) Allocator.Error![]Entry {
    const core = try a.cmd.allOfOrigin(arena, .core);
    const user = try a.cmd.allOfOrigin(arena, .user);
    const entries = try arena.alloc(Entry, core.len + user.len);
    for (core, 0..) |command, i| entries[i] = .{ .command = command, .origin = .core };
    for (user, 0..) |command, i| entries[core.len + i] = .{ .command = command, .origin = .user };
    std.mem.sort(Entry, entries, {}, lessThan);
    return entries;
}

/// The built-in commands (`cmd.all`), sorted by primary name.
pub fn builtIn(arena: Allocator) Allocator.Error![]Entry {
    const entries = try arena.alloc(Entry, cmd.all.len);
    for (cmd.all, 0..) |command, i| entries[i] = .{ .command = command, .origin = .core };
    std.mem.sort(Entry, entries, {}, lessThan);
    return entries;
}

fn lessThan(_: void, lhs: Entry, rhs: Entry) bool {
    return std.mem.lessThan(u8, lhs.command.names[0], rhs.command.names[0]);
}

/// Writes `{"protocol":…,"app_version":…,"categories":[…],"commands":[…]}`.
pub fn write(
    arena: Allocator,
    js: *std.json.Stringify,
    app_version: []const u8,
    entries: []const Entry,
) (Allocator.Error || Io.Writer.Error)!void {
    try js.beginObject();
    try js.objectField("protocol");
    try js.write(protocol.version);
    try js.objectField("app_version");
    try js.write(app_version);

    try js.objectField("categories");
    try js.beginArray();
    for (std.enums.values(api.Category)) |category| {
        try js.beginObject();
        try js.objectField("name");
        try js.write(category.name());
        try js.objectField("title");
        try js.write(category.title());
        try js.endObject();
    }
    try js.endArray();

    try js.objectField("commands");
    try js.beginArray();
    for (entries) |entry| try writeCommand(arena, js, entry);
    try js.endArray();
    try js.endObject();
}

fn writeCommand(arena: Allocator, js: *std.json.Stringify, entry: Entry) (Allocator.Error || Io.Writer.Error)!void {
    const command = entry.command;
    const name = command.names[0];
    try js.beginObject();
    try js.objectField("name");
    try js.write(name);
    try js.objectField("aliases");
    try js.write(command.names[1..]);
    try js.objectField("category");
    try js.write(command.category.name());
    try js.objectField("kind");
    try js.write(command.kind.name());
    try js.objectField("origin");
    try js.write(@tagName(entry.origin));
    try js.objectField("help");
    try js.write(command.help_text);
    if (command.help_text_extra.len > 0) {
        try js.objectField("help_extra");
        try js.write(command.help_text_extra);
    }
    try js.objectField("usage");
    const usage = try cmd.help.getUsage(arena, name, command, false);
    const prefix = "Usage: ";
    try js.write(if (std.mem.startsWith(u8, usage, prefix)) usage[prefix.len..] else usage);

    try js.objectField("args");
    try js.beginArray();
    for (command.args) |*arg| try writeArg(js, arg);
    try js.endArray();

    if (command.groups.len > 0) {
        try js.objectField("groups");
        try js.beginArray();
        for (command.groups, 0..) |group, group_index| {
            try js.beginObject();
            try js.objectField("required");
            try js.write(group.required);
            try js.objectField("members");
            try js.beginArray();
            for (command.args) |arg| {
                const member = arg.group orelse continue;
                if (member == group_index) try js.write(arg.flags[arg.flags.len - 1]);
            }
            try js.endArray();
            try js.endObject();
        }
        try js.endArray();
    }

    if (command.examples.len > 0) {
        try js.objectField("examples");
        try js.beginArray();
        for (command.examples) |example| {
            try js.beginObject();
            try js.objectField("cmdline");
            try js.write(example.cmdline);
            try js.objectField("help");
            try js.write(example.help);
            try js.endObject();
        }
        try js.endArray();
    }
    try js.endObject();
}

fn writeArg(js: *std.json.Stringify, arg: *const api.ArgSpec) Io.Writer.Error!void {
    const positional = arg.flags.len == 0;
    try js.beginObject();
    try js.objectField("dest");
    try js.write(arg.dest);
    if (positional) {
        try js.objectField("positional");
        try js.write(true);
    } else {
        try js.objectField("flags");
        try js.write(arg.flags);
    }
    try js.objectField("type");
    try js.write(arg.resolvedType().name());
    try js.objectField("required");
    try js.write(if (positional) !arg.optional_positional else arg.required);
    if (arg.default) |default| {
        if (arg.action == .store) {
            try js.objectField("default");
            try js.write(default);
        }
    }
    if (arg.choices.len > 0) {
        try js.objectField("choices");
        try js.write(arg.choices);
    }
    if (arg.help.len > 0) {
        try js.objectField("help");
        try js.write(arg.help);
    }
    try js.endObject();
}

test "every built-in command describes itself as valid JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var aw: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try write(arena, &js, "test", try builtIn(arena));

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{});
    const commands = parsed.object.get("commands").?.array.items;
    try std.testing.expectEqual(cmd.all.len, commands.len);
    for (commands) |command| {
        const object = command.object;
        try std.testing.expect(object.get("name").?.string.len > 0);
        // Built-in commands always have a real category.
        try std.testing.expect(!std.mem.eql(u8, object.get("category").?.string, "plugin"));
        try std.testing.expect(object.get("usage").?.string.len > 0);
    }
}
