//! Port of `scripts/generate_documentation`: renders `docs/doc.md` from the
//! built-in hotkeys and the registered commands.
//!
//! [`writeDocumentation`] writes the exact Markdown the Python script
//! produced (hotkey table + command reference), so a `zig build docs` step can
//! regenerate the committed file and a test can compare both byte for byte.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cfg = @import("cfg");
const help = @import("help.zig");

/// `\N{NON-BREAKING HYPHEN}`: command names in headings use it so they never
/// break across lines.
const non_breaking_hyphen = "\u{2011}";

/// `get_anchor_name(prefix, name)`: `<prefix>-<name>`, slashes become dashes.
pub fn getAnchorName(gpa: Allocator, prefix: []const u8, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, prefix);
    try out.append(gpa, '-');
    for (name) |char| {
        try out.append(gpa, if (char == '/') '-' else char);
    }
    return out.toOwnedSlice(gpa);
}

/// `make_table`: a Markdown table with newlines rendered as `<br>`.
pub fn makeTable(
    gpa: Allocator,
    header_names: []const []const u8,
    rows: []const []const []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "| ");
    for (header_names, 0..) |name, i| {
        if (i != 0) try out.appendSlice(gpa, " | ");
        try out.appendSlice(gpa, name);
    }
    try out.appendSlice(gpa, " |\n|");
    for (header_names, 0..) |_, i| {
        if (i != 0) try out.append(gpa, '|');
        try out.appendSlice(gpa, ":--");
    }
    try out.appendSlice(gpa, "|\n");

    for (rows) |row| {
        try out.append(gpa, '|');
        for (row, 0..) |cell, i| {
            if (i != 0) try out.appendSlice(gpa, " | ");
            for (cell) |char| {
                if (char == '\n') {
                    try out.appendSlice(gpa, "<br>");
                } else {
                    try out.append(gpa, char);
                }
            }
        }
        try out.appendSlice(gpa, " |\n");
    }
    return out.toOwnedSlice(gpa);
}

/// `shlex.quote`: the shell-safe spelling of one argument.
///
/// Port of CPython's `shlex.quote`, which searches for `[^\w@%+=:,./-]` with
/// the `re.ASCII` flag: everything outside `[A-Za-z0-9_@%+=:,./-]` (including
/// every non-ASCII character) makes the argument quoted, and single quotes are
/// spliced as `'"'"'`.
pub fn shlexQuote(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    if (text.len == 0) return gpa.dupe(u8, "''");
    if (isShellSafe(text)) return gpa.dupe(u8, text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '\'');
    for (text) |char| {
        if (char == '\'') {
            try out.appendSlice(gpa, "'\"'\"'");
        } else {
            try out.append(gpa, char);
        }
    }
    try out.append(gpa, '\'');
    return out.toOwnedSlice(gpa);
}

/// Inverse of `[^\w@%+=:,./-]` under `re.ASCII`.
fn isShellSafe(text: []const u8) bool {
    for (text) |char| {
        if (!isAsciiShellSafe(char)) return false;
    }
    return true;
}

fn isAsciiShellSafe(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or
        std.mem.findScalar(u8, "@%+=:,./-", char) != null;
}

/// `generate_hotkeys_documentation`: the "# Default hotkeys" section.
pub fn writeHotkeysDocumentation(
    w: *Io.Writer,
    gpa: Allocator,
    hotkeys: *const cfg.HotkeysConfig,
) !void {
    var rows: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (rows.items) |row| {
            for (row) |cell| gpa.free(cell);
            gpa.free(row);
        }
        rows.deinit(gpa);
    }

    for (hotkeys.iterator()) |hotkey| {
        const invocations = try api.cmd.CommandApi.splitInvocation(gpa, hotkey.cmdline);
        defer api.cmd.CommandApi.freeSplitInvocation(gpa, invocations);

        var last_cell: std.ArrayList(u8) = .empty;
        errdefer last_cell.deinit(gpa);
        for (invocations) |tokens| {
            if (tokens.len == 0) continue;
            if (last_cell.items.len > 0) try last_cell.appendSlice(gpa, "; ");

            const cmd_name = tokens[0];
            const anchor = try getAnchorName(gpa, "cmd", cmd_name);
            defer gpa.free(anchor);
            // `f'<a …>{cmd_name}</a> ' + " ".join(quoted_args)`: the space is
            // always there, even without arguments.
            try last_cell.print(gpa, "<a href=\"#user-content-{s}\">{s}</a> ", .{
                anchor,
                cmd_name,
            });
            for (tokens[1..], 0..) |arg, i| {
                const quoted = try shlexQuote(gpa, arg);
                defer gpa.free(quoted);
                if (i != 0) try last_cell.append(gpa, ' ');
                try last_cell.appendSlice(gpa, quoted);
            }
        }

        var code: std.ArrayList(u8) = .empty;
        errdefer code.deinit(gpa);
        try code.appendSlice(gpa, "<code>");
        try code.appendSlice(gpa, last_cell.items);
        try code.appendSlice(gpa, "</code>");
        last_cell.deinit(gpa);

        const shortcut = try gpa.print("<kbd>{s}</kbd>", .{hotkey.shortcut});
        errdefer gpa.free(shortcut);

        const context_text = ctxName(hotkey.context);
        const context = try gpa.dupe(u8, context_text);
        errdefer gpa.free(context);

        const row = try gpa.alloc([]const u8, 3);
        row[0] = shortcut;
        row[1] = context;
        row[2] = try code.toOwnedSlice(gpa);
        try rows.append(gpa, row);
    }

    try w.writeAll("# Default hotkeys\n\n");
    try w.writeAll("Context refers to the currently focused widget. ");
    try w.writeAll("<kbd>Primary</kbd> is <kbd>Ctrl</kbd> on Linux and <kbd>Cmd</kbd> on macOS.\n\n");

    const table = try makeTable(
        gpa,
        &.{ "Shortcut", "Context", "Command" },
        rows.items,
    );
    defer gpa.free(table);
    // `print(table)` — the table already ends with a newline, `print` adds
    // the blank line that separates the sections.
    try w.writeAll(table);
    try w.writeAll("\n");
}

/// `hotkey.context.name.replace("_", " ").strip().lower()`.
fn ctxName(context: cfg.HotkeyContext) []const u8 {
    return switch (context) {
        .global => "global",
        .spectrogram => "spectrogram",
        .subtitles_grid => "subtitles grid",
    };
}

/// `generate_commands_documentation`: the "# Default commands" section.
pub fn writeCommandsDocumentation(
    w: *Io.Writer,
    gpa: Allocator,
    commands: []const *const api.Command,
) !void {
    try w.writeAll("# Default commands\n");

    // `sorted(api.cmd.get_all(), key=lambda cls: cls.names[0])`.
    const sorted = try gpa.dupe(*const api.Command, commands);
    defer gpa.free(sorted);
    std.mem.sort(*const api.Command, sorted, {}, struct {
        fn lessThan(_: void, a: *const api.Command, b: *const api.Command) bool {
            return std.mem.order(u8, a.names[0], b.names[0]) == .lt;
        }
    }.lessThan);

    for (sorted) |cmd| {
        const anchor = try getAnchorName(gpa, "cmd", cmd.names[0]);
        defer gpa.free(anchor);

        var display: std.ArrayList(u8) = .empty;
        defer display.deinit(gpa);
        for (cmd.names[0]) |char| {
            if (char == '-') {
                try display.appendSlice(gpa, non_breaking_hyphen);
            } else {
                try display.append(gpa, char);
            }
        }

        try w.print("### <a name=\"{s}\"></a>`{s}`\n", .{ anchor, display.items });

        if (cmd.names.len > 1) {
            try w.writeAll("Aliases: ");
            for (cmd.names[1..], 0..) |alias, i| {
                if (i != 0) try w.writeAll(", ");
                try w.print("`{s}`", .{alias});
            }
            try w.writeAll("\n\n");
        }

        try w.writeAll(std.mem.trimEnd(u8, cmd.help_text, " \t\n\r"));
        if (cmd.help_text_extra.len > 0) {
            try w.writeAll(" ");
            try w.writeAll(std.mem.trimEnd(u8, cmd.help_text_extra, " \t\n\r"));
        }
        try w.writeAll("\n");

        if (cmd.args.len > 0) {
            try w.writeAll("\n");
            const usage = try help.getUsage(gpa, display.items, cmd, true);
            defer gpa.free(usage);
            try w.print("{s}\n", .{usage});
            const params = try help.getParamsHelp(gpa, cmd, true);
            defer gpa.free(params);
            try w.print("{s}\n", .{params});
        }

        try w.writeAll("\n");
    }
}

/// Render the whole `docs/doc.md`.
pub fn writeDocumentation(
    w: *Io.Writer,
    hotkeys: *const cfg.HotkeysConfig,
    commands: []const *const api.Command,
) !void {
    const gpa = hotkeys.gpa;

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    try writeHotkeysDocumentation(&aw.writer, gpa, hotkeys);
    try writeCommandsDocumentation(&aw.writer, gpa, commands);

    const text = std.mem.trim(u8, aw.written(), " \t\n\r");
    try w.writeAll(text);
    try w.writeAll("\n");
}

const testing = std.testing;

test "anchors and tables follow the Python generator" {
    const anchor = try getAnchorName(testing.allocator, "cmd", "sub/insert");
    defer testing.allocator.free(anchor);
    try testing.expectEqualStrings("cmd-sub-insert", anchor);

    const rows = [_][]const []const u8{
        &.{ "<kbd>Ctrl+O</kbd>", "global", "line\nbreak" },
    };
    const table = try makeTable(
        testing.allocator,
        &.{ "Shortcut", "Context", "Command" },
        &rows,
    );
    defer testing.allocator.free(table);
    try testing.expectEqualStrings(
        "| Shortcut | Context | Command |\n" ++
            "|:--|:--|:--|\n" ++
            "|<kbd>Ctrl+O</kbd> | global | line<br>break |\n",
        table,
    );
}

test "shlex.quote matches CPython" {
    const cases = [_][2][]const u8{
        .{ "plain", "plain" },
        .{ "", "''" },
        .{ "-d=-0.05", "-d=-0.05" },
        .{ "'{}-0.1'", "''\"'\"'{}-0.1'\"'\"''" },
        .{ "a b", "'a b'" },
        .{ "it's", "'it'\"'\"'s'" },
        .{ "a/b:c,d.e", "a/b:c,d.e" },
        .{ "semi;colon", "'semi;colon'" },
        .{ "{}-0.1", "'{}-0.1'" },
        .{ "zażółć", "'zażółć'" },
        .{ "a$b", "'a$b'" },
    };
    for (cases) |case| {
        const actual = try shlexQuote(testing.allocator, case[0]);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case[1], actual);
    }
}
