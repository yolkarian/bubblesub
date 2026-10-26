//! Hotkey configuration (port of `bubblesub/cfg/hotkeys.py`).
//!
//! The file format is line oriented:
//!
//! ```
//! [global]                 # optional context header
//! Ctrl+O  file.open        # <shortcut> <whitespace> <cmdline>
//! ```
//!
//! Lines starting with `#` and blank lines are ignored. The context defaults to
//! `global` and applies to the lines that follow it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const base = @import("base.zig");
const util = @import("util");

/// Name of the user's hotkey file inside the configuration root.
pub const FILE_NAME = "hotkeys.conf";
/// Name of the shipped example file.
pub const EXAMPLE_NAME = "hotkeys.example";

/// Built-in hotkeys (`data/hotkeys.conf`, embedded at compile time).
pub const BUILTIN = @embedFile("data/hotkeys.conf");
/// Example file written on first run (`data/hotkeys.example`).
pub const EXAMPLE = @embedFile("data/hotkeys.example");

/// Which GUI widget the hotkey works in (`HotkeyContext`).
pub const HotkeyContext = enum {
    global,
    spectrogram,
    subtitles_grid,

    /// Parses the name used in the config file (`HotkeyContext(value)`).
    pub fn parse(text: []const u8) ?HotkeyContext {
        if (std.mem.eql(u8, text, "global")) return .global;
        if (std.mem.eql(u8, text, "spectrogram")) return .spectrogram;
        if (std.mem.eql(u8, text, "subtitles_grid")) return .subtitles_grid;
        return null;
    }

    pub fn name(self: HotkeyContext) []const u8 {
        return switch (self) {
            .global => "global",
            .spectrogram => "spectrogram",
            .subtitles_grid => "subtitles_grid",
        };
    }
};

/// Hotkey definition (`Hotkey`).
pub const Hotkey = struct {
    context: HotkeyContext,
    /// Owned by the config.
    shortcut: []const u8,
    /// Owned by the config.
    cmdline: []const u8,
};

pub const Error = error{ ConfigError, OutOfMemory } || Io.Dir.WriteFileError || Io.Dir.CreateDirPathError;

pub const Diagnostic = base.Diagnostic;

/// Port of `HotkeysConfig`.
pub const HotkeysConfig = struct {
    gpa: Allocator,
    io: Io,
    /// Hotkeys in file order; later duplicates shadow earlier ones in `get`.
    hotkeys: std.ArrayList(Hotkey) = .empty,
    changed: Signal(*const Hotkey) = .{},
    added: Signal(*const Hotkey) = .{},
    deleted: Signal(*const Hotkey) = .{},
    diagnostic: Diagnostic = .{},

    const Signal = util.Signal;

    pub fn init(gpa: Allocator, io: Io) Error!HotkeysConfig {
        var self: HotkeysConfig = .{ .gpa = gpa, .io = io };
        errdefer self.deinit();
        // `HotkeysConfig.__init__` calls `load(None)`.
        try self.load(null);
        return self;
    }

    pub fn deinit(self: *HotkeysConfig) void {
        self.clearHotkeys();
        self.hotkeys.deinit(self.gpa);
        self.changed.deinit(self.gpa);
        self.added.deinit(self.gpa);
        self.deleted.deinit(self.gpa);
        self.diagnostic.deinit(self.gpa);
    }

    fn clearHotkeys(self: *HotkeysConfig) void {
        for (self.hotkeys.items) |hotkey| {
            self.gpa.free(hotkey.shortcut);
            self.gpa.free(hotkey.cmdline);
        }
        self.hotkeys.clearRetainingCapacity();
    }

    /// Writes `hotkeys.example` next to the user's config if the file does not
    /// exist yet (`create_example_file`).
    pub fn createExampleFile(self: *HotkeysConfig, root_dir: []const u8) Error!void {
        const path = try std.fs.path.join(self.gpa, &.{ root_dir, FILE_NAME });
        defer self.gpa.free(path);
        if (fileExists(self.io, path)) return;
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(self.io, parent);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = EXAMPLE });
    }

    /// Reloads the built-in hotkeys, then appends the user's file. Unlike
    /// `OptionsConfig.load` this does not emit `changed` (the Python code does
    /// not either).
    pub fn load(self: *HotkeysConfig, root_dir: ?[]const u8) Error!void {
        self.clearHotkeys();
        try self.loads(BUILTIN);
        if (root_dir) |dir| {
            const path = try std.fs.path.join(self.gpa, &.{ dir, FILE_NAME });
            defer self.gpa.free(path);
            if (fileExists(self.io, path)) {
                const text = readFile(self.gpa, self.io, path) catch |err| {
                    try self.wrapError(path, @errorName(err));
                    return error.ConfigError;
                };
                defer self.gpa.free(text);
                try self.loadUserFile(text, path);
            }
        }
    }

    fn loadUserFile(self: *HotkeysConfig, text: []const u8, path: []const u8) Error!void {
        self.loads(text) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            {
                // `load` wraps every error of the user's file:
                // `error loading <user_path>: <ex>`. The inner message is
                // already in `diagnostic`; join the two.
                const inner = self.diagnostic.message;
                const owned = self.diagnostic.owned;
                self.diagnostic.message = "";
                self.diagnostic.owned = false;
                self.diagnostic.setFormatted(self.gpa, "error loading {s}: {s}", .{ path, inner }) catch {};
                if (owned) self.gpa.free(inner);
                return error.ConfigError;
            }
        };
    }

    fn wrapError(self: *HotkeysConfig, path: []const u8, reason: []const u8) !void {
        self.diagnostic.setFormatted(self.gpa, "error loading {s}: {s}", .{ path, reason }) catch {};
    }

    /// Port of `HotkeysConfig._loads`.
    fn loads(self: *HotkeysConfig, text: []const u8) Error!void {
        var cur_context: HotkeyContext = .global;
        var line_number: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            line_number += 1;
            const line = std.mem.trim(u8, raw_line, " \t\r\n\x0b\x0c");
            if (line.len == 0 or line[0] == '#') continue;

            if (line[0] == '[' and line[line.len - 1] == ']') {
                const name = line[1 .. line.len - 1];
                cur_context = HotkeyContext.parse(name) orelse {
                    self.diagnostic.setFormatted(
                        self.gpa,
                        "\"{s}\" is not a valid hotkey context",
                        .{name},
                    ) catch {};
                    return error.ConfigError;
                };
                continue;
            }

            // `re.split(r"\s+", line, maxsplit=1)`: the first whitespace run
            // separates the shortcut from the command line.
            var split_at: ?usize = null;
            for (line, 0..) |c, i| {
                if (isSpace(c)) {
                    split_at = i;
                    break;
                }
            }
            const index = split_at orelse {
                self.diagnostic.setFormatted(
                    self.gpa,
                    "syntax error near line #{d} ({s})",
                    .{ line_number, line },
                ) catch {};
                return error.ConfigError;
            };
            const shortcut = line[0..index];
            var rest = line[index..];
            rest = std.mem.trimStart(u8, rest, " \t\r\n\x0b\x0c");

            try self.append(.{
                .context = cur_context,
                .shortcut = try self.gpa.dupe(u8, shortcut),
                .cmdline = try self.gpa.dupe(u8, rest),
            });
        }
    }

    fn append(self: *HotkeysConfig, hotkey: Hotkey) Error!void {
        errdefer {
            self.gpa.free(hotkey.shortcut);
            self.gpa.free(hotkey.cmdline);
        }
        try self.hotkeys.append(self.gpa, hotkey);
    }

    /// Iterates over every hotkey in file order (`__iter__`).
    pub fn iterator(self: *const HotkeysConfig) []const Hotkey {
        return self.hotkeys.items;
    }

    /// Port of `HotkeysConfig.__getitem__`: the command line bound to
    /// `context`+`shortcut`, `null` when unbound. Comparison is exact (the
    /// Python code does not lowercase in the getter).
    pub fn get(self: *const HotkeysConfig, context: HotkeyContext, shortcut: []const u8) ?[]const u8 {
        for (self.hotkeys.items) |hotkey| {
            if (hotkey.context == context and std.mem.eql(u8, hotkey.shortcut, shortcut)) {
                return hotkey.cmdline;
            }
        }
        return null;
    }

    /// Port of `HotkeysConfig.__setitem__`: binds `shortcut` to `cmdline`,
    /// `null` removes the binding. Lookup is case-insensitive on the shortcut;
    /// `added` fires for a new binding, `changed` for a modified one and
    /// `deleted` for a removal. Emits nothing when the binding is already the
    /// same or when a missing binding is removed.
    pub fn set(
        self: *HotkeysConfig,
        context: HotkeyContext,
        shortcut: []const u8,
        cmdline: ?[]const u8,
    ) Error!void {
        for (self.hotkeys.items, 0..) |*hotkey, i| {
            if (hotkey.context != context) continue;
            if (!std.ascii.eqlIgnoreCase(hotkey.shortcut, shortcut)) continue;

            if (cmdline) |new_cmdline| {
                if (!std.mem.eql(u8, new_cmdline, hotkey.cmdline)) {
                    const copy = try self.gpa.dupe(u8, new_cmdline);
                    self.gpa.free(hotkey.cmdline);
                    hotkey.cmdline = copy;
                    self.changed.emit(hotkey);
                }
            } else {
                // `deleted` fires (not `changed`), like the Python code.
                const removed = hotkey.*;
                _ = self.hotkeys.orderedRemove(i);
                self.deleted.emit(&removed);
                self.gpa.free(removed.shortcut);
                self.gpa.free(removed.cmdline);
            }
            return;
        }

        const new_cmdline = cmdline orelse return;
        const hotkey: Hotkey = .{
            .context = context,
            .shortcut = try self.gpa.dupe(u8, shortcut),
            .cmdline = try self.gpa.dupe(u8, new_cmdline),
        };
        try self.append(hotkey);
        self.added.emit(&self.hotkeys.items[self.hotkeys.items.len - 1]);
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn fileExists(io: Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn readFile(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 * 1024 * 1024));
}

const testing = std.testing;

test "built-in hotkeys parse" {
    var config = try HotkeysConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    try testing.expect(config.hotkeys.items.len > 20);
    for (config.hotkeys.items) |hotkey| {
        try testing.expect(hotkey.shortcut.len > 0);
        try testing.expect(hotkey.cmdline.len > 0);
    }
    try testing.expect(config.get(.global, "Ctrl+O") != null);
}

test "hotkey parsing reports the same errors as hotkeys.py" {
    var config = try HotkeysConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    try testing.expectError(error.ConfigError, config.loads("[bogus]\n"));
    try testing.expectEqualStrings("\"bogus\" is not a valid hotkey context", config.diagnostic.message);

    config.diagnostic.clear(testing.allocator);
    try testing.expectError(error.ConfigError, config.loads("Ctrl+O\n"));
    try testing.expectEqualStrings("syntax error near line #1 (Ctrl+O)", config.diagnostic.message);

    // Blank lines and comments are skipped, so the line number is that of the
    // offending line.
    config.diagnostic.clear(testing.allocator);
    try testing.expectError(error.ConfigError, config.loads("# c\n\nCtrl+O\n"));
    try testing.expectEqualStrings("syntax error near line #3 (Ctrl+O)", config.diagnostic.message);
}

test "user hotkeys append to the built-ins with their context" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = FILE_NAME,
        .data =
        \\# user hotkeys
        \\[spectrogram]
        \\F5  audio.view +10s
        \\[subtitles_grid]
        \\F5  subs.next
        \\
        ,
    });

    var config = try HotkeysConfig.init(testing.allocator, testing.io);
    defer config.deinit();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    const before = config.hotkeys.items.len;
    try config.load(root);
    try testing.expectEqual(before + 2, config.hotkeys.items.len);
    try testing.expectEqualStrings("audio.view +10s", config.get(.spectrogram, "F5").?);
    try testing.expectEqualStrings("subs.next", config.get(.subtitles_grid, "F5").?);
    try testing.expectEqual(HotkeyContext.spectrogram, config.hotkeys.items[before].context);
    try testing.expectEqual(HotkeyContext.subtitles_grid, config.hotkeys.items[before + 1].context);
}

test "user hotkey errors are wrapped with the file path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE_NAME, .data = "[oops]\n" });

    var config = try HotkeysConfig.init(testing.allocator, testing.io);
    defer config.deinit();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    try testing.expectError(error.ConfigError, config.load(root));
    const expected = try std.fmt.allocPrint(testing.allocator, "error loading {s}/" ++ FILE_NAME ++ ": \"oops\" is not a valid hotkey context", .{root});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, config.diagnostic.message);
}

test "createExampleFile only writes when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    var config = try HotkeysConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    try config.createExampleFile(root);
    const written = try tmp.dir.readFileAlloc(testing.io, FILE_NAME, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(EXAMPLE, written);

    // A second call keeps the existing file.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE_NAME, .data = "custom\n" });
    try config.createExampleFile(root);
    const kept = try tmp.dir.readFileAlloc(testing.io, FILE_NAME, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("custom\n", kept);
}

test "set/delete maintain the bindings and fire signals" {
    var config = try HotkeysConfig.init(testing.allocator, testing.io);
    defer config.deinit();

    const Watcher = struct {
        added: usize = 0,
        changed: usize = 0,
        deleted: usize = 0,
        fn onAdded(self: *@This(), hotkey: *const Hotkey) void {
            _ = hotkey;
            self.added += 1;
        }
        fn onChanged(self: *@This(), hotkey: *const Hotkey) void {
            _ = hotkey;
            self.changed += 1;
        }
        fn onDeleted(self: *@This(), hotkey: *const Hotkey) void {
            _ = hotkey;
            self.deleted += 1;
        }
    };
    var watcher: Watcher = .{};
    try config.added.connect(testing.allocator, &watcher, Watcher.onAdded);
    try config.changed.connect(testing.allocator, &watcher, Watcher.onChanged);
    try config.deleted.connect(testing.allocator, &watcher, Watcher.onDeleted);

    // A new binding.
    try config.set(.subtitles_grid, "Ctrl+Q", "subs.qux");
    try testing.expectEqualStrings("subs.qux", config.get(.subtitles_grid, "Ctrl+Q").?);
    try testing.expectEqual(@as(usize, 1), watcher.added);

    // Case-insensitive lookup updates the existing binding.
    try config.set(.subtitles_grid, "ctrl+q", "subs.other");
    try testing.expectEqual(@as(usize, 1), watcher.added);
    try testing.expectEqual(@as(usize, 1), watcher.changed);
    try testing.expectEqualStrings("subs.other", config.get(.subtitles_grid, "Ctrl+Q").?);

    // An identical value emits nothing.
    try config.set(.subtitles_grid, "Ctrl+Q", "subs.other");
    try testing.expectEqual(@as(usize, 1), watcher.changed);

    // `null` removes the binding.
    try config.set(.subtitles_grid, "Ctrl+Q", null);
    try testing.expect(config.get(.subtitles_grid, "Ctrl+Q") == null);
    try testing.expectEqual(@as(usize, 1), watcher.deleted);

    // Removing a missing binding is a no-op.
    try config.set(.subtitles_grid, "Ctrl+Q", null);
    try testing.expectEqual(@as(usize, 1), watcher.deleted);
}
