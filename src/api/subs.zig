//! Subtitles API (port of `bubblesub/api/subs.py`).
//!
//! Owns the single `AssFile` instance of the program. Because the Python
//! original replaces `self.ass_file` wholesale on load while the Zig port keeps
//! one stable instance, loads and undo restores go through
//! `AssFile.replaceContents`, which announces the old items as removed and the
//! new ones as inserted so that every listener stays connected.
//!
//! Selection fix-up on item removal is part of the port: the selected events
//! that survive a removal are re-selected at their new indexes
//! (`_on_items_about_to_be_removed` / `_on_items_removed`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cfg = @import("cfg");
const fmt = @import("fmt");
const util = @import("util");
const ass = fmt.ass;

/// Payload of `selection_changed` (`pyqtSignal(list, bool)`); `indexes` is
/// valid only while the signal is emitted.
pub const SelectionChange = struct {
    indexes: []const usize,
    changed: bool,
};

/// The subtitles API: ASS styles, events, script info and the grid selection.
pub const SubtitlesApi = struct {
    gpa: Allocator,
    io: Io,
    cfg: *cfg.Config,
    /// The one and only ASS file; never replaced, so signal connections stay
    /// valid (loads use `replaceContents`).
    ass_file: ass.AssFile,
    /// Path of the loaded file, or `null` for an unsaved buffer.
    path: ?[]u8 = null,
    loaded: util.Signal(void) = .{},
    saved: util.Signal(void) = .{},
    selection_changed: util.Signal(SelectionChange) = .{},
    /// Explanation of the last failed load (Python raises
    /// `CorruptAssError` with a message).
    diagnostic: ass.Diagnostic = .{},

    selected_indexes: std.ArrayList(usize) = .empty,
    /// Events to re-select after a removal (see `_on_items_about_to_be_removed`).
    selection_to_commit: std.ArrayList(*ass.Event) = .empty,
    /// Whether the removal/removal-fix-up listeners are connected.
    watching_events: bool = false,
    /// Incremented on every change of the document (events, styles, script
    /// info): the CLI's `rev`, which lets a caller notice concurrent edits.
    revision: u64 = 0,

    pub fn init(self: *SubtitlesApi, gpa: Allocator, io: Io, config: *cfg.Config) Allocator.Error!void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .cfg = config,
            .ass_file = try ass.AssFile.init(gpa),
        };
        self.attachEvents();
        self.ass_file.events.changed.connect(gpa, self, SubtitlesApi.bumpRevision) catch {};
        self.ass_file.styles.changed.connect(gpa, self, SubtitlesApi.bumpRevision) catch {};
        self.ass_file.script_info.changed.connect(gpa, self, SubtitlesApi.bumpRevision) catch {};
    }

    fn bumpRevision(self: *SubtitlesApi) void {
        self.revision +%= 1;
    }

    pub fn deinit(self: *SubtitlesApi) void {
        self.detachEvents();
        self.ass_file.events.changed.disconnect(self, SubtitlesApi.bumpRevision);
        self.ass_file.styles.changed.disconnect(self, SubtitlesApi.bumpRevision);
        self.ass_file.script_info.changed.disconnect(self, SubtitlesApi.bumpRevision);
        self.loaded.deinit(self.gpa);
        self.saved.deinit(self.gpa);
        self.selection_changed.deinit(self.gpa);
        self.selected_indexes.deinit(self.gpa);
        self.selection_to_commit.deinit(self.gpa);
        if (self.path) |path| self.gpa.free(path);
        self.ass_file.deinit();
        self.* = undefined;
    }

    fn attachEvents(self: *SubtitlesApi) void {
        if (self.watching_events) return;
        self.watching_events = true;
        self.ass_file.events.items_about_to_be_removed.connect(
            self.gpa,
            self,
            SubtitlesApi.onItemsAboutToBeRemoved,
        ) catch {};
        self.ass_file.events.items_removed.connect(self.gpa, self, SubtitlesApi.onItemsRemoved) catch {};
    }

    fn detachEvents(self: *SubtitlesApi) void {
        if (!self.watching_events) return;
        self.watching_events = false;
        self.ass_file.events.items_about_to_be_removed.disconnect(self, SubtitlesApi.onItemsAboutToBeRemoved);
        self.ass_file.events.items_removed.disconnect(self, SubtitlesApi.onItemsRemoved);
    }

    pub fn events(self: *SubtitlesApi) *ass.EventList {
        return self.ass_file.events;
    }

    pub fn styles(self: *SubtitlesApi) *ass.StyleList {
        return self.ass_file.styles;
    }

    pub fn scriptInfo(self: *SubtitlesApi) *ass.ScriptInfo {
        return self.ass_file.script_info;
    }

    /// The serialized ASS file (`write_ass`), owned by the caller.
    pub fn assToOwnedString(self: *SubtitlesApi, gpa: Allocator) Allocator.Error![]u8 {
        return self.ass_file.toOwnedString(gpa);
    }

    // -- remembered media paths ---------------------------------------------

    /// Paths stored in the `Video File` script info entry, resolved against
    /// the directory of the loaded file (`remembered_video_paths`).
    pub fn rememberedVideoPaths(self: *SubtitlesApi, gpa: Allocator) Allocator.Error![][]u8 {
        return self.rememberedPaths(gpa, "Video File");
    }

    /// Same for `Audio File` (`remembered_audio_paths`).
    pub fn rememberedAudioPaths(self: *SubtitlesApi, gpa: Allocator) Allocator.Error![][]u8 {
        return self.rememberedPaths(gpa, "Audio File");
    }

    fn rememberedPaths(self: *SubtitlesApi, gpa: Allocator, key: []const u8) Allocator.Error![][]u8 {
        const value = self.ass_file.script_info.get(key) orelse "";
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |item| gpa.free(item);
            paths.deinit(gpa);
        }

        var segments = std.mem.splitScalar(u8, value, '|');
        while (segments.next()) |segment| {
            if (segment.len == 0) continue;
            if (self.path) |subs_path| {
                if (!std.fs.path.isAbsolute(segment)) {
                    const parent = std.fs.path.dirname(subs_path) orelse ".";
                    const combined = try std.fs.path.join(gpa, &.{ parent, segment });
                    try paths.append(gpa, combined);
                    continue;
                }
            }
            try paths.append(gpa, try gpa.dupe(u8, segment));
        }
        return paths.toOwnedSlice(gpa);
    }

    /// Frees a slice returned by the `remembered*Paths` functions.
    pub fn freePaths(gpa: Allocator, paths: [][]u8) void {
        for (paths) |path| gpa.free(path);
        gpa.free(paths);
    }

    /// Adds `path` to `Video File` unless an equivalent file is already
    /// remembered (`remember_video_path_if_needed`).
    pub fn rememberVideoPathIfNeeded(self: *SubtitlesApi, path: []const u8) !void {
        try self.rememberPathIfNeeded("Video File", path);
    }

    /// Same for `Audio File`.
    pub fn rememberAudioPathIfNeeded(self: *SubtitlesApi, path: []const u8) !void {
        try self.rememberPathIfNeeded("Audio File", path);
    }

    fn rememberPathIfNeeded(self: *SubtitlesApi, key: []const u8, path: []const u8) !void {
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(self.gpa);

        const remembered = try self.rememberedPaths(self.gpa, key);
        defer freePaths(self.gpa, remembered);
        try paths.appendSlice(self.gpa, remembered);

        var already_there = false;
        for (remembered) |candidate| {
            if (self.sameFile(candidate, path)) {
                already_there = true;
                break;
            }
        }
        if (!already_there) {
            // Keep the path as the user gave it: the Python original stringifies
            // the exact `Path` it was handed.
            try paths.append(self.gpa, path);
            const joined = try std.mem.join(self.gpa, "|", paths.items);
            defer self.gpa.free(joined);
            try self.ass_file.script_info.set(key, joined);
        }
    }

    /// Python's `Path.samefile`: both files exist and have the same device and
    /// inode number.
    fn sameFile(self: *SubtitlesApi, a: []const u8, b: []const u8) bool {
        const cwd = Io.Dir.cwd();
        const stat_a = cwd.statFile(self.io, a, .{}) catch return false;
        const stat_b = cwd.statFile(self.io, b, .{}) catch return false;
        // `Stat` in the Zig standard library exposes the inode but not the
        // device; the inode alone is not unique across filesystems, so compare
        // the resolved paths as the fallback.
        if (stat_a.inode != stat_b.inode) return false;
        const real_a = cwd.realPathFileAlloc(self.io, a, self.gpa) catch null;
        defer if (real_a) |p| self.gpa.free(p);
        const real_b = cwd.realPathFileAlloc(self.io, b, self.gpa) catch null;
        defer if (real_b) |p| self.gpa.free(p);
        if (real_a != null and real_b != null) return std.mem.eql(u8, real_a.?, real_b.?);
        return true;
    }

    // -- language -----------------------------------------------------------

    /// Language of the subtitles in ISO 639-1 form, or `null`.
    pub fn language(self: *SubtitlesApi) ?[]const u8 {
        const value = self.ass_file.script_info.get("Language") orelse return null;
        if (value.len == 0) return null;
        return value;
    }

    /// Sets (or removes, for `null`/empty) the `Language` script info entry.
    pub fn setLanguage(self: *SubtitlesApi, new_language: ?[]const u8) Allocator.Error!void {
        if (new_language) |value| {
            if (value.len != 0) {
                try self.ass_file.script_info.set("Language", value);
                return;
            }
        }
        self.ass_file.script_info.remove("Language");
    }

    // -- selection ----------------------------------------------------------

    pub fn hasSelection(self: *SubtitlesApi) bool {
        return self.selected_indexes.items.len > 0;
    }

    /// Indexes of the selected events, in ascending order.
    pub fn selectedIndexes(self: *SubtitlesApi) []const usize {
        return self.selected_indexes.items;
    }

    /// Stores the selection sorted and deduplicated, then emits
    /// `selection_changed`. `changed` tells whether the selection actually
    /// differed.
    ///
    /// Python only sorts (`sorted(new_selection)`); the duplicates an unsorted
    /// index list could contain are dropped here so that `selectedEvents`
    /// never returns the same event twice.
    pub fn setSelectedIndexes(self: *SubtitlesApi, new_selection: []const usize) Allocator.Error!void {
        // Sort and dedupe into a scratch buffer so that the old selection stays
        // readable for the `changed` comparison.
        var sorted: std.ArrayList(usize) = .empty;
        defer sorted.deinit(self.gpa);
        try sorted.appendSlice(self.gpa, new_selection);
        std.mem.sort(usize, sorted.items, {}, std.sort.asc(usize));

        var unique: usize = 0;
        for (sorted.items) |index| {
            if (unique != 0 and sorted.items[unique - 1] == index) continue;
            sorted.items[unique] = index;
            unique += 1;
        }
        sorted.shrinkRetainingCapacity(unique);

        var changed = sorted.items.len != self.selected_indexes.items.len;
        if (!changed) {
            for (sorted.items, self.selected_indexes.items) |lhs, rhs| {
                if (lhs != rhs) {
                    changed = true;
                    break;
                }
            }
        }

        self.selected_indexes.clearRetainingCapacity();
        try self.selected_indexes.appendSlice(self.gpa, sorted.items);

        self.selection_changed.emit(.{ .indexes = self.selected_indexes.items, .changed = changed });
    }

    /// The selected events, in selection order.
    pub fn selectedEvents(self: *SubtitlesApi, gpa: Allocator) Allocator.Error![]*ass.Event {
        var result = try gpa.alloc(*ass.Event, self.selected_indexes.items.len);
        for (self.selected_indexes.items, 0..) |index, i| {
            result[i] = self.ass_file.events.get(index);
        }
        return result;
    }

    /// Name of the first style, or `"Default"` (`default_style_name`).
    pub fn defaultStyleName(self: *SubtitlesApi) []const u8 {
        return self.defaultStyleNameFor(&self.ass_file);
    }

    fn defaultStyleNameFor(self: *SubtitlesApi, file: *const ass.AssFile) []const u8 {
        _ = self;
        if (file.styles.len() > 0) {
            const style = file.styles.get(0);
            if (style.name.len != 0) return style.name;
        }
        return "Default";
    }

    // -- load/save ----------------------------------------------------------

    /// Replaces the current file with an empty one containing just the
    /// default style and the configured spell check language (`unload`).
    pub fn unload(self: *SubtitlesApi) !void {
        self.replacePath(null);
        try self.setSelectedIndexes(&.{});

        var empty = try ass.AssFile.init(self.gpa);
        defer empty.deinit();
        // Python assigns `self.ass_file = AssFile()` first, so
        // `default_style_name` always sees an empty style list here.
        const style_name = self.defaultStyleNameFor(&empty);
        try empty.styles.append(try ass.Style.create(self.gpa, .{ .name = style_name }));
        try empty.script_info.set("Language", self.cfg.opt.getString("gui.spell_check"));

        try self.ass_file.replaceContents(&empty);
        self.loaded.emit({});
    }

    /// Parses `path` and makes it the current file (`load_ass`).
    pub fn loadAss(self: *SubtitlesApi, path: []const u8) !void {
        const text = try Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_subs_size));
        defer self.gpa.free(text);

        var parsed = try ass.AssFile.parse(self.gpa, text, &self.diagnostic);
        defer parsed.deinit();

        try self.cfg.opt.addRecentFile(path);

        try self.setSelectedIndexes(&.{});
        self.replacePath(path);
        try self.ass_file.replaceContents(&parsed);
        self.loaded.emit({});
    }

    /// Serializes the file to `path`; when `remember_path` is set, the path
    /// becomes the current one, `saved` fires and the path is added to the
    /// recent files (`save_ass`).
    pub fn saveAss(self: *SubtitlesApi, path: []const u8, remember_path: bool) !void {
        if (remember_path) self.replacePath(path);

        const text = try self.ass_file.toOwnedString(self.gpa);
        defer self.gpa.free(text);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = text });

        if (remember_path) {
            self.saved.emit({});
            try self.cfg.opt.addRecentFile(path);
        }
    }

    /// Upper bound for ASS files; the format is text and the original reads it
    /// line by line.
    const max_subs_size: usize = 64 * 1024 * 1024;

    fn replacePath(self: *SubtitlesApi, path: ?[]const u8) void {
        if (self.path) |old| {
            self.gpa.free(old);
            self.path = null;
        }
        if (path) |new| {
            self.path = self.gpa.dupe(u8, new) catch null;
        }
    }

    // -- selection fix-up on removal ---------------------------------------

    /// Remembers which selected events survive the upcoming removal.
    fn onItemsAboutToBeRemoved(self: *SubtitlesApi, range: ass.Range) void {
        self.selection_to_commit.clearRetainingCapacity();
        const count = self.ass_file.events.len();
        for (self.selected_indexes.items) |index| {
            if (index >= count) continue; // stale index: nothing to re-select
            if (index >= range.index and index < range.index + range.count) continue;
            self.selection_to_commit.append(self.gpa, self.ass_file.events.get(index)) catch return;
        }
    }

    /// Re-selects the remembered events at their new indexes.
    fn onItemsRemoved(self: *SubtitlesApi, range: ass.Range) void {
        _ = range;
        var indexes: std.ArrayList(usize) = .empty;
        defer indexes.deinit(self.gpa);
        for (self.selection_to_commit.items) |event| {
            const index = self.ass_file.events.getIndex(event) orelse continue;
            indexes.append(self.gpa, index) catch return;
        }
        self.selection_to_commit.clearRetainingCapacity();
        self.setSelectedIndexes(indexes.items) catch {};
    }

    /// Restores the loaded file from a serialized form (used by the undo API):
    /// parses `text` into a temporary file, then swaps the contents in place.
    ///
    /// `AssFile.write` omits the `Format:` line of an empty tabular section,
    /// and the parser then rejects the section ("expected a table header") —
    /// the Python original gets away with it only because its undo API
    /// unpickles an `AssFile` instead of re-reading text. The missing headers
    /// are therefore synthesized before parsing: they carry no information and
    /// parse back to the same empty section.
    pub fn restoreFromString(self: *SubtitlesApi, text: []const u8) !void {
        const normalized = try self.normalizeAssText(text);
        defer self.gpa.free(normalized);
        var parsed = try ass.AssFile.parse(self.gpa, normalized, &self.diagnostic);
        defer parsed.deinit();
        try self.ass_file.replaceContents(&parsed);
    }

    /// Parses a serialized document (an undo snapshot, a CLI before-state)
    /// into a detached file owned by `gpa`, with the same normalization as
    /// [`restoreFromString`].
    pub fn parseSnapshot(self: *SubtitlesApi, gpa: Allocator, text: []const u8) !ass.AssFile {
        const normalized = try self.normalizeAssText(text);
        defer self.gpa.free(normalized);
        return ass.AssFile.parse(gpa, normalized, null);
    }

    /// Adds the default `Format:` line to the `[Events]` and `[V4+ Styles]`
    /// sections when they are empty.
    fn normalizeAssText(self: *SubtitlesApi, text: []const u8) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer aw.deinit();

        var lines = std.mem.splitScalar(u8, text, '\n');
        var pending_header: ?[]const u8 = null;
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (pending_header) |header| {
                if (trimmed.len != 0 and trimmed[0] != '[') {
                    pending_header = null;
                } else {
                    aw.writer.print("{s}\n", .{header}) catch return error.OutOfMemory;
                    pending_header = null;
                }
            }
            aw.writer.print("{s}\n", .{line}) catch return error.OutOfMemory;
            if (std.mem.eql(u8, trimmed, "[Events]")) {
                pending_header = ass.events_header_line;
            } else if (std.mem.eql(u8, trimmed, "[V4+ Styles]")) {
                pending_header = ass.styles_header_line;
            }
        }
        if (pending_header) |header| aw.writer.print("{s}\n", .{header}) catch return error.OutOfMemory;

        return aw.toOwnedSlice();
    }
};

const testing = std.testing;

fn testConfig() !cfg.Config {
    return cfg.Config.init(testing.allocator, testing.io);
}

/// Absolute path of a `std.testing.tmpDir`, owned by the caller.
fn tmpPath(dir: Io.Dir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

const sample_ass =
    \\[Script Info]
    \\Title: Sample
    \\ScriptType: v4.00+
    \\PlayResX: 640
    \\PlayResY: 480
    \\Video File: movie.mp4|/videos/other.mkv
    \\Audio File: sound.wav
    \\Language: pl
    \\
    \\[V4+ Styles]
    \\Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    \\Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H20202020,&H7F202020,1,0,0,0,100,100,0,0,1,3,0,2,20,20,20,1
    \\Style: Alt,Times New Roman,24,&H00FFFFFF,&H000000FF,&H20202020,&H7F202020,0,0,0,0,100,100,0,0,1,3,0,2,20,20,20,1
    \\
    \\[Events]
    \\Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
    \\Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,First
    \\Dialogue: 0,0:00:02.00,0:00:03.00,Alt,,0,0,0,,Second
    \\Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,Third
    \\
;

test "load and save round trip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(tmp.dir);
    defer testing.allocator.free(dir);

    const path = try std.fs.path.join(testing.allocator, &.{ dir, "sample.ass" });
    defer testing.allocator.free(path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sample.ass", .data = sample_ass });

    var config = try testConfig();
    defer config.deinit();

    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    var load_count: usize = 0;
    const Watcher = struct {
        fn onLoaded(counter: *usize) void {
            counter.* += 1;
        }
    };
    try subs.loaded.connect(testing.allocator, &load_count, Watcher.onLoaded);

    try subs.loadAss(path);
    try testing.expectEqualStrings(path, subs.path.?);
    try testing.expectEqual(@as(usize, 1), load_count);
    try testing.expectEqual(@as(usize, 3), subs.events().len());
    try testing.expectEqualStrings("First", subs.events().get(0).text);
    try testing.expectEqualStrings("Second", subs.events().get(1).text);
    try testing.expectEqualStrings("Alt", subs.events().get(1).style_name);
    try testing.expectEqualStrings("pl", subs.language().?);
    try testing.expectEqualStrings("Default", subs.defaultStyleName());
    try testing.expectEqual(@as(usize, 2), subs.styles().len());

    // The path was remembered as a recent file.
    const recent = config.opt.recentFiles();
    try testing.expect(recent.len >= 1);
    try testing.expectEqualStrings(path, recent[0].string);

    const out_path = try std.fs.path.join(testing.allocator, &.{ dir, "out.ass" });
    defer testing.allocator.free(out_path);

    var save_count: usize = 0;
    const SaveWatcher = struct {
        fn onSaved(counter: *usize) void {
            counter.* += 1;
        }
    };
    try subs.saved.connect(testing.allocator, &save_count, SaveWatcher.onSaved);

    try subs.saveAss(out_path, true);
    try testing.expectEqualStrings(out_path, subs.path.?);
    try testing.expectEqual(@as(usize, 1), save_count);

    const written = try tmp.dir.readFileAlloc(testing.io, "out.ass", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(written);
    const in_memory = try subs.assToOwnedString(testing.allocator);
    defer testing.allocator.free(in_memory);
    try testing.expectEqualStrings(in_memory, written);

    // The written file parses back to the same content.
    var reparsed = try ass.AssFile.parse(testing.allocator, written, null);
    defer reparsed.deinit();
    try testing.expect(ass.AssFile.eql(&reparsed, &subs.ass_file));

    // Without `remember_path` neither the path nor the signal change.
    const silent_path = try std.fs.path.join(testing.allocator, &.{ dir, "silent.ass" });
    defer testing.allocator.free(silent_path);
    try subs.saveAss(silent_path, false);
    try testing.expectEqualStrings(out_path, subs.path.?);
    try testing.expectEqual(@as(usize, 1), save_count);
}

test "unload resets to an empty file with the configured language" {
    var config = try testConfig();
    defer config.deinit();

    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    try subs.events().append(try ass.Event.create(testing.allocator, .{ .text = "Text" }));
    try subs.setSelectedIndexes(&.{0});
    subs.path = try testing.allocator.dupe(u8, "/tmp/whatever.ass");

    var loaded_count: usize = 0;
    const Watcher = struct {
        fn onLoaded(counter: *usize) void {
            counter.* += 1;
        }
    };
    try subs.loaded.connect(testing.allocator, &loaded_count, Watcher.onLoaded);

    try subs.unload();
    try testing.expectEqual(@as(?[]const u8, null), subs.path);
    try testing.expectEqual(@as(usize, 1), loaded_count);
    try testing.expectEqual(@as(usize, 0), subs.events().len());
    try testing.expectEqual(@as(usize, 1), subs.styles().len());
    try testing.expectEqualStrings("Default", subs.styles().get(0).name);
    try testing.expectEqualStrings(config.opt.getString("gui.spell_check"), subs.language().?);
    try testing.expectEqual(@as(usize, 0), subs.selectedIndexes().len);
}

test "removing events fixes up the selection" {
    var config = try testConfig();
    defer config.deinit();

    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    const events = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (events) |text| {
        try subs.events().append(try ass.Event.create(testing.allocator, .{ .text = text }));
    }

    var changes: std.ArrayList(SelectionChangeCopy) = .empty;
    defer {
        freeSelectionChanges(&changes);
        changes.deinit(testing.allocator);
    }
    const Watcher = struct {
        const Change = @import("subs.zig").SelectionChange;
        fn onSelection(self: *std.ArrayList(SelectionChangeCopy), change: Change) void {
            const copy = testing.allocator.dupe(usize, change.indexes) catch return;
            self.append(testing.allocator, .{ .indexes = copy, .changed = change.changed }) catch {
                testing.allocator.free(copy);
            };
        }
    };
    try subs.selection_changed.connect(testing.allocator, &changes, Watcher.onSelection);

    // Select "b" and "d".
    try subs.setSelectedIndexes(&.{ 1, 3 });
    freeSelectionChanges(&changes);
    changes.clearRetainingCapacity();

    // Removing "a" then "c" leaves "b" and "d" at 0 and 1.
    subs.events().remove(0, 1);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, subs.selectedIndexes());
    subs.events().remove(1, 1);
    try testing.expectEqual(@as(usize, 2), subs.selectedIndexes().len);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, subs.selectedIndexes());
    try testing.expectEqualStrings("b", subs.events().get(0).text);
    try testing.expectEqualStrings("d", subs.events().get(1).text);
    try testing.expect(changes.items.len >= 1);
    try testing.expect(changes.items[changes.items.len - 1].changed);

    // Removing a selected event drops it from the selection.
    try subs.setSelectedIndexes(&.{ 0, 2 });
    try testing.expectEqual(@as(usize, 3), subs.events().len());
    subs.events().remove(0, 1);
    try testing.expectEqualSlices(usize, &.{1}, subs.selectedIndexes());

    // Removing everything clears the selection.
    try subs.setSelectedIndexes(&.{1});
    subs.events().clear();
    try testing.expectEqual(@as(usize, 0), subs.selectedIndexes().len);
}

/// Copy of a `SelectionChange` used to record emissions in tests.
const SelectionChangeCopy = struct { indexes: []usize, changed: bool };

fn freeSelectionChanges(changes: *std.ArrayList(SelectionChangeCopy)) void {
    for (changes.items) |change| testing.allocator.free(change.indexes);
}

test "the selection is sorted and deduplicated" {
    var config = try testConfig();
    defer config.deinit();

    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    try subs.setSelectedIndexes(&.{ 3, 1, 3, 0, 1 });
    try testing.expectEqualSlices(usize, &.{ 0, 1, 3 }, subs.selectedIndexes());

    var seen: usize = 0;
    const Watcher = struct {
        fn onSelection(counter: *usize, change: SelectionChange) void {
            counter.* += 1;
            _ = change;
        }
    };
    try subs.selection_changed.connect(testing.allocator, &seen, Watcher.onSelection);

    // The same selection again is reported as unchanged.
    var last_changed: ?bool = null;
    const ChangeWatcher = struct {
        fn onChange(slot: *?bool, change: SelectionChange) void {
            slot.* = change.changed;
        }
    };
    try subs.selection_changed.connect(testing.allocator, &last_changed, ChangeWatcher.onChange);

    try subs.setSelectedIndexes(&.{ 1, 0, 3 });
    try testing.expectEqual(@as(usize, 1), seen);
    try testing.expectEqual(@as(?bool, false), last_changed);

    try subs.setSelectedIndexes(&.{2});
    try testing.expectEqual(@as(?bool, true), last_changed);
}

test "remembered media paths are resolved against the subtitles directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(tmp.dir);
    defer testing.allocator.free(dir);

    const path = try std.fs.path.join(testing.allocator, &.{ dir, "subs.ass" });
    defer testing.allocator.free(path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "subs.ass", .data = sample_ass });

    var config = try testConfig();
    defer config.deinit();

    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    try subs.loadAss(path);

    const video = try subs.rememberedVideoPaths(testing.allocator);
    defer SubtitlesApi.freePaths(testing.allocator, video);
    try testing.expectEqual(@as(usize, 2), video.len);
    const expected_video = try std.fs.path.join(testing.allocator, &.{ dir, "movie.mp4" });
    defer testing.allocator.free(expected_video);
    try testing.expectEqualStrings(expected_video, video[0]);
    // Absolute paths are kept as they are.
    try testing.expectEqualStrings("/videos/other.mkv", video[1]);

    const audio = try subs.rememberedAudioPaths(testing.allocator);
    defer SubtitlesApi.freePaths(testing.allocator, audio);
    try testing.expectEqual(@as(usize, 1), audio.len);
    const expected_audio = try std.fs.path.join(testing.allocator, &.{ dir, "sound.wav" });
    defer testing.allocator.free(expected_audio);
    try testing.expectEqualStrings(expected_audio, audio[0]);

    // Without a loaded file, relative paths stay relative.
    try subs.unload();
    const relative = try subs.rememberedVideoPaths(testing.allocator);
    defer SubtitlesApi.freePaths(testing.allocator, relative);
    try testing.expectEqual(@as(usize, 0), relative.len);
}

test "remembering paths skips duplicates and appends new ones" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(tmp.dir);
    defer testing.allocator.free(dir);

    const video_path = try std.fs.path.join(testing.allocator, &.{ dir, "video.mkv" });
    defer testing.allocator.free(video_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "video.mkv", .data = "" });
    const other_path = try std.fs.path.join(testing.allocator, &.{ dir, "other.mkv" });
    defer testing.allocator.free(other_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "other.mkv", .data = "" });

    var config = try testConfig();
    defer config.deinit();

    var subs: SubtitlesApi = undefined;
    try subs.init(testing.allocator, testing.io, &config);
    defer subs.deinit();

    try subs.rememberVideoPathIfNeeded(video_path);
    {
        const paths = try subs.rememberedVideoPaths(testing.allocator);
        defer SubtitlesApi.freePaths(testing.allocator, paths);
        try testing.expectEqual(@as(usize, 1), paths.len);
        try testing.expectEqualStrings(video_path, paths[0]);
    }

    // The same file via a different spelling of the path is skipped.
    const same_path = try std.fs.path.join(testing.allocator, &.{ dir, ".", "video.mkv" });
    defer testing.allocator.free(same_path);
    try subs.rememberVideoPathIfNeeded(same_path);
    {
        const paths = try subs.rememberedVideoPaths(testing.allocator);
        defer SubtitlesApi.freePaths(testing.allocator, paths);
        try testing.expectEqual(@as(usize, 1), paths.len);
    }

    try subs.rememberVideoPathIfNeeded(other_path);
    {
        const paths = try subs.rememberedVideoPaths(testing.allocator);
        defer SubtitlesApi.freePaths(testing.allocator, paths);
        try testing.expectEqual(@as(usize, 2), paths.len);
        try testing.expectEqualStrings(other_path, paths[1]);
    }

    // Audio has its own entry.
    try subs.rememberAudioPathIfNeeded(video_path);
    try testing.expectEqualStrings(video_path, subs.ass_file.script_info.get("Audio File").?);
}
