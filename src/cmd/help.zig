//! `help` command plus the shared help formatters (port of
//! `bubblesub/cmd/help.py`).
//!
//! `getUsage` / `getParamsHelp` are the plain-text counterparts of argparse's
//! `format_usage` / parameter list used by the `help` command and by
//! [`doc.writeDocumentation`](doc.zig). They are not the argparse layout: the
//! original built them from `parser._actions` directly, so they are ported
//! from [`api.ArgSpec`] here.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");

/// `transform_help`: lowercase the first character, strip trailing dots.
pub fn transformHelp(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    if (text.len == 0) return gpa.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, std.ascii.toLower(text[0]));
    const trimmed = std.mem.trimEnd(u8, text[1..], ".");
    try out.appendSlice(gpa, trimmed);
    return out.toOwnedSlice(gpa);
}

/// Whether an action takes no value (`action.nargs == 0` in argparse).
fn takesNoValue(arg: *const api.ArgSpec) bool {
    if (arg.flags.len == 0) return false;
    return arg.action != .store;
}

/// Whether an argument is required in the `format_action` sense: optionals
/// only when declared `required=True`, positionals unless `nargs="?"`.
fn isRequired(arg: *const api.ArgSpec) bool {
    if (arg.flags.len > 0) return arg.required;
    return !arg.optional_positional;
}

/// `help.format_action`: one action as it appears in the help usage line.
pub fn formatAction(gpa: Allocator, arg: *const api.ArgSpec) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const required = isRequired(arg);
    if (!required) try out.append(gpa, '[');

    if (arg.flags.len > 0) {
        for (arg.flags, 0..) |flag, i| {
            if (i != 0) try out.append(gpa, '|');
            try out.appendSlice(gpa, flag);
        }
    } else {
        try out.appendSlice(gpa, arg.dest);
    }

    if (arg.flags.len > 0 and !takesNoValue(arg)) {
        try out.append(gpa, '=');
        // `action.default or "…"`: an empty or missing default shows "…".
        if (arg.default) |default| {
            if (default.len == 0) {
                try out.appendSlice(gpa, "\u{2026}");
            } else {
                try out.appendSlice(gpa, default);
            }
        } else {
            try out.appendSlice(gpa, "\u{2026}");
        }
    }

    if (!required) try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
}

fn addBackticks(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8, backticks: bool) Allocator.Error!void {
    if (backticks) try out.append(gpa, '`');
    try out.appendSlice(gpa, text);
    if (backticks) try out.append(gpa, '`');
}

/// `help.get_usage`: `Usage: <name> <action> <action> …`.
pub fn getUsage(
    gpa: Allocator,
    cmd_name: []const u8,
    cmd: *const api.Command,
    backticks: bool,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "Usage: ");
    const prefix: []const u8 = if (backticks) "`" else "";
    try out.appendSlice(gpa, prefix);

    var desc: std.ArrayList(u8) = .empty;
    defer desc.deinit(gpa);
    try desc.appendSlice(gpa, cmd_name);
    for (cmd.args) |*arg| {
        try desc.append(gpa, ' ');
        const action = try formatAction(gpa, arg);
        defer gpa.free(action);
        try desc.appendSlice(gpa, action);
    }
    try out.appendSlice(gpa, desc.items);
    try out.appendSlice(gpa, prefix);
    return out.toOwnedSlice(gpa);
}

/// Error of [`getParamsHelp`] when an argument has no help text
/// (the Python code raises `ValueError`).
pub const MissingHelpText = error{MissingHelpText};

/// `help.get_params_help`: the `* -f, --flag: help (can be a, b)` list.
pub fn getParamsHelp(
    gpa: Allocator,
    cmd: *const api.Command,
    backticks: bool,
) (Allocator.Error || MissingHelpText)![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    for (cmd.args) |*arg| {
        if (arg.help.len == 0) return error.MissingHelpText;

        try out.appendSlice(gpa, "* ");
        if (arg.flags.len > 0) {
            for (arg.flags, 0..) |flag, i| {
                if (i != 0) try out.appendSlice(gpa, ", ");
                try addBackticks(gpa, &out, flag, backticks);
            }
        } else {
            try addBackticks(gpa, &out, arg.dest, backticks);
        }
        try out.appendSlice(gpa, ": ");
        try out.appendSlice(gpa, arg.help);
        if (arg.choices.len > 0) {
            try out.appendSlice(gpa, " (can be ");
            for (arg.choices, 0..) |choice, i| {
                if (i != 0) try out.appendSlice(gpa, ", ");
                try addBackticks(gpa, &out, choice, backticks);
            }
            try out.append(gpa, ')');
        }
        try out.append(gpa, '\n');
    }
    const trimmed = std.mem.trimEnd(u8, out.items, "\n");
    const result = gpa.dupe(u8, trimmed) catch |err| {
        out.deinit(gpa);
        return err;
    };
    out.deinit(gpa);
    return result;
}

// ---------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------

fn run(ctx: *api.Context) anyerror!void {
    if (ctx.str("cmd")) |cmd_name| {
        try showHelpForCommand(ctx, cmd_name);
    } else {
        try showHelpForAllCommands(ctx);
    }
}

fn showHelpForCommand(ctx: *api.Context, cmd_name: []const u8) !void {
    const cmd = ctx.api.cmd.get(cmd_name) orelse {
        ctx.api.log.err("no command named \"{s}\"", .{cmd_name});
        return;
    };

    const log = &ctx.api.log;
    log.info("{s}", .{cmd.names[0]});

    if (cmd.names.len > 1) {
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        defer aw.deinit();
        try aw.writer.writeAll("(aliases: ");
        for (cmd.names[1..], 0..) |alias, i| {
            if (i != 0) try aw.writer.writeAll(", ");
            try aw.writer.writeAll(alias);
        }
        try aw.writer.writeAll(")\n");
        log.info("{s}", .{aw.written()});
    }

    log.info("{s}", .{cmd.help_text});
    if (cmd.help_text_extra.len > 0) log.info("{s}", .{cmd.help_text_extra});

    if (cmd.args.len > 0) {
        log.info("", .{});
        const usage = try getUsage(ctx.arena, cmd_name, cmd, false);
        log.info("{s}", .{usage});
        const params = getParamsHelp(ctx.arena, cmd, false) catch |err| switch (err) {
            error.MissingHelpText => return ctx.fail(
                "Command {s} has no help text for one of its arguments",
                .{cmd_name},
            ),
            error.OutOfMemory => return error.OutOfMemory,
        };
        log.info("{s}", .{params});
    }
}

fn showHelpForAllCommands(ctx: *api.Context) !void {
    const log = &ctx.api.log;
    log.info("available core commands:", .{});
    try listCommands(ctx, .core);

    const user = try ctx.api.cmd.allOfOrigin(ctx.arena, .user);
    if (user.len > 0) {
        log.info("", .{});
        log.info("available user commands:", .{});
        try listCommands(ctx, .user);
    }
}

fn listCommands(ctx: *api.Context, origin: api.Origin) !void {
    const found = try ctx.api.cmd.allOfOrigin(ctx.arena, origin);
    // `sorted(..., key=lambda cls: cls.names[0])`.
    std.mem.sort(*const api.Command, found, {}, struct {
        fn lessThan(_: void, a: *const api.Command, b: *const api.Command) bool {
            return std.mem.order(u8, a.names[0], b.names[0]) == .lt;
        }
    }.lessThan);

    for (found) |cmd| {
        const summary = try transformHelp(ctx.arena, cmd.help_text);
        ctx.api.log.info("- {s}: {s}", .{ cmd.names[0], summary });
    }
}

pub const help: api.Command = .{
    .names = &.{"help"},
    .category = .app,
    .kind = .query,
    .help_text = "Lists available commands.",
    .args = &.{
        .{
            .dest = "cmd",
            .optional_positional = true,
            .help = "command name to get help for",
        },
    },
    .run = run,
};

pub const commands = [_]*const api.Command{&help};

const testing = std.testing;

test "transform help lowercases and strips the full stop" {
    const lowered = try transformHelp(testing.allocator, "Lists available commands.");
    defer testing.allocator.free(lowered);
    try testing.expectEqualStrings("lists available commands", lowered);

    const no_dots = try transformHelp(testing.allocator, "Does nothing...");
    defer testing.allocator.free(no_dots);
    try testing.expectEqualStrings("does nothing", no_dots);

    const empty = try transformHelp(testing.allocator, "");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "format action mirrors help.format_action" {
    const cases = [_]struct { arg: api.ArgSpec, expected: []const u8 }{
        .{
            .arg = .{ .dest = "delta", .flags = &.{ "-d", "--delta" }, .required = true },
            .expected = "-d|--delta=\u{2026}",
        },
        .{
            .arg = .{ .dest = "start", .flags = &.{ "-s", "--start" }, .default = "cf" },
            .expected = "[-s|--start=cf]",
        },
        .{
            // A falsy default prints the ellipsis, like `default or "…"`.
            .arg = .{ .dest = "path", .flags = &.{ "-p", "--path" }, .default = "" },
            .expected = "[-p|--path=\u{2026}]",
        },
        .{
            .arg = .{ .dest = "precise", .flags = &.{"--precise"}, .action = .store_true },
            .expected = "[--precise]",
        },
        .{ .arg = .{ .dest = "target" }, .expected = "target" },
        .{
            .arg = .{ .dest = "cmd", .optional_positional = true },
            .expected = "[cmd]",
        },
    };
    for (cases) |case| {
        const actual = try formatAction(testing.allocator, &case.arg);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case.expected, actual);
    }
}

test "usage and parameter list of a full command" {
    const cmd: api.Command = .{
        .names = &.{ "audio-scroll-view", "spectrogram-scroll-view" },
        .help_text = "Scrolls the spectrogram horizontally.",
        .args = &.{
            .{
                .dest = "delta",
                .flags = &.{ "-d", "--delta" },
                .required = true,
                .help = "factor to shift the viewport by",
            },
        },
        .run = struct {
            fn run(_: *api.Context) anyerror!void {}
        }.run,
    };

    const usage = try getUsage(testing.allocator, "audio-scroll-view", &cmd, true);
    defer testing.allocator.free(usage);
    try testing.expectEqualStrings(
        "Usage: `audio-scroll-view -d|--delta=\u{2026}`",
        usage,
    );

    const plain = try getUsage(testing.allocator, "audio-scroll-view", &cmd, false);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("Usage: audio-scroll-view -d|--delta=\u{2026}", plain);

    const params = try getParamsHelp(testing.allocator, &cmd, true);
    defer testing.allocator.free(params);
    try testing.expectEqualStrings("* `-d`, `--delta`: factor to shift the viewport by", params);

    // `get_params_help` refuses arguments without help text.
    const undocumented: api.Command = .{
        .names = &.{"broken"},
        .help_text = "Broken.",
        .args = &.{.{ .dest = "x" }},
        .run = cmd.run,
    };
    try testing.expectError(error.MissingHelpText, getParamsHelp(testing.allocator, &undocumented, false));
}

test "parameter list spells out choices" {
    const cmd: api.Command = .{
        .names = &.{"mute"},
        .help_text = "Mutes.",
        .args = &.{.{
            .dest = "operation",
            .choices = &.{ "yes", "no", "toggle" },
            .help = "whether to mute the audio",
        }},
        .run = struct {
            fn run(_: *api.Context) anyerror!void {}
        }.run,
    };
    const params = try getParamsHelp(testing.allocator, &cmd, true);
    defer testing.allocator.free(params);
    try testing.expectEqualStrings(
        "* `operation`: whether to mute the audio (can be `yes`, `no`, `toggle`)",
        params,
    );
}
