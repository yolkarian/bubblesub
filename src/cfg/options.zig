//! Main program options (port of `bubblesub/cfg/options.py`).
//!
//! The storage is a `yaml.Value` mapping: the built-in `options.yaml` is
//! loaded first and the user's `options.yaml` is deep-merged on top of it
//! (`OptionsConfig._merge` semantics: mappings merge recursively, everything
//! else replaces).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const base = @import("base.zig");
const yaml = @import("yaml.zig");
const Value = yaml.Value;
const Signal = @import("util").Signal;

/// Name of the user's options file inside the configuration root.
pub const FILE_NAME = "options.yaml";

/// Built-in defaults (`data/options.yaml`, embedded at compile time).
pub const BUILTIN = @embedFile("data/options.yaml");

pub const Error = error{ ConfigError, OutOfMemory } || Io.Dir.WriteFileError || Io.Dir.CreateDirPathError;

pub const Diagnostic = base.Diagnostic;

/// Port of `OptionsConfig`.
pub const Options = struct {
    gpa: Allocator,
    io: Io,
    /// The merged option tree (always a mapping).
    storage: Value = .{ .map = .empty },
    /// Emitted after every load and by `put`/`addRecentFile`.
    changed: Signal(void) = .{},
    /// Message for the last `ConfigError`.
    diagnostic: Diagnostic = .{},

    pub fn init(gpa: Allocator, io: Io) Error!Options {
        var self: Options = .{ .gpa = gpa, .io = io };
        errdefer self.deinit();
        // `OptionsConfig.__init__` calls `load(None)`.
        try self.load(null);
        return self;
    }

    pub fn deinit(self: *Options) void {
        self.storage.deinit(self.gpa);
        self.changed.deinit(self.gpa);
        self.diagnostic.deinit(self.gpa);
    }

    /// Reloads the built-in defaults, then merges the user's file if
    /// `root_dir` is given and contains one. Emits `changed`.
    pub fn load(self: *Options, root_dir: ?[]const u8) Error!void {
        self.storage.deinit(self.gpa);
        self.storage = .{ .map = .empty };

        try self.loads(BUILTIN);

        if (root_dir) |dir| {
            const path = try std.fs.path.join(self.gpa, &.{ dir, FILE_NAME });
            defer self.gpa.free(path);
            if (fileExists(self.io, path)) {
                const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_file_size)) catch |err| {
                    self.diagnostic.setFormatted(self.gpa, "error loading {s}: {s}", .{ path, @errorName(err) }) catch {};
                    return error.ConfigError;
                };
                defer self.gpa.free(text);
                self.loads(text) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    // `OptionsConfig.load` wraps the inner error:
                    // `error loading <user_path>: <ex>`.
                    const inner = self.diagnostic.message;
                    const owned = self.diagnostic.owned;
                    self.diagnostic.message = "";
                    self.diagnostic.owned = false;
                    self.diagnostic.setFormatted(self.gpa, "error loading {s}: {s}", .{ path, inner }) catch {};
                    if (owned) self.gpa.free(inner);
                    return error.ConfigError;
                };
            }
        }

        self.changed.emit({});
    }

    fn loads(self: *Options, text: []const u8) Error!void {
        var info: yaml.ErrorInfo = .{};
        var source = yaml.parse(self.gpa, text, &info) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                self.diagnostic.setFormatted(
                    self.gpa,
                    "line {d}: {s}",
                    .{ info.line, info.message },
                ) catch {};
                return error.ConfigError;
            },
        };
        defer source.deinit(self.gpa);

        if (source != .map) {
            self.diagnostic.setStatic("the option file must contain a mapping");
            return error.ConfigError;
        }
        try self.storage.mergeInto(self.gpa, &source);
    }

    /// Port of `OptionsConfig.save`: writes the whole tree, creating parent
    /// directories.
    pub fn save(self: *Options, root_dir: []const u8) Error!void {
        const path = try std.fs.path.join(self.gpa, &.{ root_dir, FILE_NAME });
        defer self.gpa.free(path);
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
        }
        const text = try yaml.emitAlloc(self.gpa, self.storage);
        defer self.gpa.free(text);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = text });
    }

    /// Port of `OptionsConfig.__getitem__` — panics when the key is missing,
    /// like Python's `KeyError` for built-in option names.
    pub fn get(self: Options, key: []const u8) *Value {
        const value = self.storage.getPtr(key);
        std.debug.assert(value != null);
        return value.?;
    }

    /// Port of `OptionsConfig.get`: `null` when the key is absent.
    pub fn getOptional(self: Options, key: []const u8) ?Value {
        return self.storage.get(key);
    }

    /// Port of `OptionsConfig.__contains__`.
    pub fn contains(self: Options, key: []const u8) bool {
        return self.storage.get(key) != null;
    }

    /// Port of `OptionsConfig.__setitem__`: replaces the value. Like the
    /// Python original it does not emit `changed`, which only reports a
    /// (re)load and recent-file updates; listeners such as the config saver
    /// and the menu rebuild would otherwise run on every stored widget state.
    pub fn set(self: *Options, key: []const u8, value: Value) Allocator.Error!void {
        try self.storage.putString(self.gpa, key, value);
    }

    /// Looks a value up by dotted path, e.g. `"gui.visibility.note-editor"`.
    pub fn lookup(self: *Options, path: []const u8) ?*Value {
        var current: *Value = &self.storage;
        var parts = std.mem.splitScalar(u8, path, '.');
        while (parts.next()) |part| {
            current = current.getPtr(part) orelse return null;
        }
        return current;
    }

    /// Reads an integer option; asserts that the option exists and is an
    /// integer (built-in options always are).
    pub fn getInt(self: *Options, path: []const u8) i64 {
        const value = self.lookup(path);
        std.debug.assert(value != null);
        return switch (value.?.*) {
            .integer => |i| i,
            .float => |f| std.math.lossyCast(i64, f),
            .boolean => |b| @intFromBool(b),
            else => std.debug.panic("option {s} is not a number", .{path}),
        };
    }

    /// Reads a float option; integers are accepted (`getFloat` in the
    /// contract).
    pub fn getFloat(self: *Options, path: []const u8) f64 {
        const value = self.lookup(path);
        std.debug.assert(value != null);
        return switch (value.?.*) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            else => std.debug.panic("option {s} is not a number", .{path}),
        };
    }

    /// Reads a boolean option.
    pub fn getBool(self: *Options, path: []const u8) bool {
        const value = self.lookup(path);
        std.debug.assert(value != null);
        return switch (value.?.*) {
            .boolean => |b| b,
            .integer => |i| i != 0,
            else => std.debug.panic("option {s} is not a boolean", .{path}),
        };
    }

    /// Reads a string option; the slice is owned by the option tree.
    pub fn getString(self: *Options, path: []const u8) []const u8 {
        const value = self.lookup(path);
        std.debug.assert(value != null);
        return switch (value.?.*) {
            .string => |s| s,
            else => std.debug.panic("option {s} is not a string", .{path}),
        };
    }

    /// Reads a list-of-strings option into freshly allocated storage; the
    /// caller frees the slice, the strings stay owned by the tree.
    pub fn getStringList(self: *Options, gpa: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
        const value = self.lookup(path);
        std.debug.assert(value != null);
        const list = switch (value.?.*) {
            .list => |l| l,
            else => std.debug.panic("option {s} is not a list", .{path}),
        };
        var out = try gpa.alloc([]const u8, list.items.len);
        for (list.items, 0..) |item, i| {
            out[i] = switch (item) {
                .string => |s| s,
                else => std.debug.panic("option {s} is not a list of strings", .{path}),
            };
        }
        return out;
    }

    /// Port of `OptionsConfig.__setitem__` for a nested option
    /// (`opt["gui"]["x"] = y`): creates the intermediate maps and takes
    /// ownership of `value`. Does not emit `changed` (see `set`).
    pub fn put(self: *Options, path: []const u8, value: Value) Allocator.Error!void {
        var current: *Value = &self.storage;
        var parts = std.mem.splitScalar(u8, path, '.');
        var last: ?[]const u8 = null;
        while (parts.next()) |part| {
            if (last) |key| {
                const gop = try current.map.getOrPut(self.gpa, key);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.gpa.dupe(u8, key);
                    gop.value_ptr.* = .{ .map = .empty };
                } else if (gop.value_ptr.* != .map) {
                    gop.value_ptr.deinit(self.gpa);
                    gop.value_ptr.* = .{ .map = .empty };
                }
                current = gop.value_ptr;
            }
            last = part;
        }
        if (last) |key| {
            try current.putString(self.gpa, key, value);
        } else {
            var owned = value;
            owned.deinit(self.gpa);
        }
    }

    /// Port of `OptionsConfig.add_recent_file`: removes an existing entry for
    /// `path`, puts the path first and keeps at most ten entries. Emits
    /// `changed`.
    pub fn addRecentFile(self: *Options, path: []const u8) Allocator.Error!void {
        var list: Value.List = .empty;
        errdefer {
            for (list.items) |*item| item.deinit(self.gpa);
            list.deinit(self.gpa);
        }

        if (self.storage.get("recent_files")) |existing| {
            if (existing == .list) {
                for (existing.list.items) |item| {
                    if (item != .string) continue;
                    if (std.mem.eql(u8, item.string, path)) continue;
                    try list.append(self.gpa, try item.clone(self.gpa));
                }
            }
        }

        try list.insert(self.gpa, 0, try yaml.initString(self.gpa, path));
        if (list.items.len > 10) {
            for (list.items[10..]) |*item| item.deinit(self.gpa);
            list.shrinkRetainingCapacity(10);
        }

        try self.storage.putString(self.gpa, "recent_files", .{ .list = list });
        self.changed.emit({});
    }

    /// Recent files, in reverse chronological order (owned by the tree).
    pub fn recentFiles(self: *const Options) []const Value {
        const value = self.storage.get("recent_files") orelse return &.{};
        return switch (value) {
            .list => |list| list.items,
            else => &.{},
        };
    }
};

/// Upper bound for a configuration file; option files are tiny.
const max_file_size: usize = 16 * 1024 * 1024;

fn fileExists(io: Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

const testing = std.testing;

fn testOptions() !Options {
    return Options.init(testing.allocator, testing.io);
}

test "built-in options load and are typed" {
    var options = try testOptions();
    defer options.deinit();

    try testing.expectEqual(@as(i64, 1000), options.getInt("basic.max_undo"));
    try testing.expectEqual(false, options.getBool("basic.vim_mode"));
    try testing.expectEqual(@as(i64, 15), options.getInt("subs.max_characters_per_second"));
    try testing.expectEqualStrings("dynamic", options.getString("audio.auto_view_style"));
    try testing.expectEqualStrings("full", options.getString("view.current"));
    try testing.expectEqual(false, options.getBool("gui.visibility.console-container"));
    try testing.expectEqual(@as(usize, 0), options.recentFiles().len);

    const levels = try options.getStringList(testing.allocator, "basic.log_levels");
    defer testing.allocator.free(levels);
    try testing.expectEqual(@as(usize, 4), levels.len);
    try testing.expectEqualStrings("cmd-echo", levels[3]);
}

test "user file is deep-merged over the defaults" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = FILE_NAME,
        .data =
        \\basic:
        \\    max_undo: 5
        \\    extra: hello
        \\nested:
        \\    child:
        \\        a: 1
        \\
        ,
    });

    var options = try testOptions();
    defer options.deinit();

    var changed: usize = 0;
    const Counter = struct {
        fn bump(n: *usize) void {
            n.* += 1;
        }
    };
    try options.changed.connect(testing.allocator, &changed, Counter.bump);

    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);
    try options.load(root);

    // A merge keeps untouched defaults and adds new keys.
    try testing.expectEqual(@as(i64, 5), options.getInt("basic.max_undo"));
    try testing.expectEqual(false, options.getBool("basic.vim_mode"));
    try testing.expectEqualStrings("hello", options.getString("basic.extra"));
    try testing.expectEqual(@as(i64, 1), options.getInt("nested.child.a"));
    try testing.expectEqual(@as(i64, 2000), options.getInt("subs.default_duration"));
    try testing.expectEqual(@as(usize, 1), changed);
}

test "invalid user file reports a ConfigError message" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE_NAME, .data = "a: [1, 2\n" });

    var options = try testOptions();
    defer options.deinit();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);

    try testing.expectError(error.ConfigError, options.load(root));
    // The message is wrapped with the file path, like options.py.
    const prefix = try std.fmt.allocPrint(testing.allocator, "error loading {s}/" ++ FILE_NAME ++ ": line ", .{root});
    defer testing.allocator.free(prefix);
    try testing.expect(std.mem.startsWith(u8, options.diagnostic.message, prefix));
    // The reason and position are libyaml's (it reports the end of the
    // stream, which is the start of the line after the input).
    try testing.expect(std.mem.endsWith(u8, options.diagnostic.message, "line 2: did not find expected ',' or ']'"));
}

test "save writes the whole tree and it round-trips" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var options = try testOptions();
    defer options.deinit();
    try options.put("gui.grid_columns.col1", .{ .integer = 7 });

    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);
    try options.save(root);

    const text = try tmp.dir.readFileAlloc(testing.io, FILE_NAME, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "audio:\n"));
    try testing.expect(std.mem.find(u8, text, "col1: 7") != null);

    var reloaded = try testOptions();
    defer reloaded.deinit();
    try reloaded.load(root);
    try testing.expectEqual(@as(i64, 7), reloaded.getInt("gui.grid_columns.col1"));
    try testing.expectEqual(@as(i64, 1000), reloaded.getInt("basic.max_undo"));
}

test "add_recent_file dedupes, prepends and keeps ten entries" {
    var options = try testOptions();
    defer options.deinit();

    var changed: usize = 0;
    const Counter = struct {
        fn bump(n: *usize) void {
            n.* += 1;
        }
    };
    try options.changed.connect(testing.allocator, &changed, Counter.bump);

    try options.addRecentFile("/a.ass");
    try options.addRecentFile("/b.ass");
    try options.addRecentFile("/a.ass");

    var files = options.recentFiles();
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("/a.ass", files[0].string);
    try testing.expectEqualStrings("/b.ass", files[1].string);
    try testing.expectEqual(@as(usize, 3), changed);

    for (0..15) |i| {
        var buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/f{d}.ass", .{i});
        try options.addRecentFile(path);
    }
    files = options.recentFiles();
    try testing.expectEqual(@as(usize, 10), files.len);
    try testing.expectEqualStrings("/f14.ass", files[0].string);
    try testing.expectEqualStrings("/f5.ass", files[9].string);
}

test "storing options does not notify listeners" {
    var options = try testOptions();
    defer options.deinit();

    var changed: usize = 0;
    const Counter = struct {
        fn bump(n: *usize) void {
            n.* += 1;
        }
    };
    try options.changed.connect(testing.allocator, &changed, Counter.bump);

    // `opt[...] = value` in Python never emitted `changed`.
    try options.put("gui.splitters.main", .{ .integer = 300 });
    try options.set("custom", .{ .boolean = true });
    try testing.expectEqual(@as(usize, 0), changed);
    try testing.expectEqual(@as(i64, 300), options.getInt("gui.splitters.main"));
    try testing.expect(options.getBool("custom"));
}

test "merge replaces non-mappings in both directions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = FILE_NAME,
        .data =
        \\video:
        \\    subs_sync_interval:
        \\        deep: 1
        \\basic:
        \\    max_undo: not-a-number
        \\
        ,
    });

    var options = try testOptions();
    defer options.deinit();
    const root = try base.absolutePath(testing.io, tmp.dir, testing.allocator);
    defer testing.allocator.free(root);
    try options.load(root);

    // A map replaces a scalar...
    try testing.expectEqual(@as(i64, 1), options.getInt("video.subs_sync_interval.deep"));
    // ... and a scalar replaces a number that used to be an integer.
    try testing.expectEqualStrings("not-a-number", options.getString("basic.max_undo"));
}

test "put creates intermediate maps and lookup resolves dotted paths" {
    var options = try testOptions();
    defer options.deinit();

    try testing.expect(options.lookup("gui.visibility.note-editor") != null);
    try testing.expect(options.lookup("gui.visibility.missing") == null);

    try options.put("gui.new_group.deep.value", .{ .boolean = true });
    try testing.expectEqual(true, options.getBool("gui.new_group.deep.value"));

    // Overwriting a scalar with a map replaces it.
    try options.put("gui.new_group.deep", .{ .map = .empty });
    try testing.expect(options.lookup("gui.new_group.deep.value") == null);
    try testing.expectEqual(@as(usize, 0), options.lookup("gui.new_group.deep").?.map.count());
}
