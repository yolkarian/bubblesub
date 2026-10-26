//! The ASS file container (port of `ass_file.py`, `reader.py`, `writer.py`).
//!
//! `AssFile` owns the script info, the styles, the events and any extra
//! sections, and reproduces the exact byte layout of Python's `write_ass`:
//!
//! ```text
//! [Script Info]
//! …
//! <blank>
//! [V4+ Styles]
//! …
//! <blank>
//! [Events]
//! …
//! <blank>
//! [extra section]
//! …
//! ```
//!
//! Every section is written with its trailing whitespace stripped, followed by
//! a single `"\n"` (Python's `print(…to_ass_string().rstrip())`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const event_mod = @import("event.zig");
const key_value = @import("key_value.zig");
const list = @import("list.zig");
const string_table = @import("string_table.zig");
const style_mod = @import("style.zig");
const tabular = @import("tabular.zig");
const util = @import("util.zig");

pub const Event = event_mod.Event;
pub const EventList = event_mod.EventList;
pub const Style = style_mod.Style;
pub const StyleList = style_mod.StyleList;
pub const KeyValueList = key_value.KeyValueList;
pub const StringTable = string_table.StringTable;
pub const StringTableRow = string_table.RowItem;

/// `Script Info` section: an ordered key/value mapping.
pub const ScriptInfo = KeyValueList;

/// A section bubblesub does not model: it is kept as either a key/value
/// mapping or a string table, exactly as it was read.
pub const ExtraSection = union(enum) {
    key_value: KeyValueList,
    string_table: StringTable,

    pub fn name(self: *const ExtraSection) []const u8 {
        return switch (self.*) {
            .key_value => |*section| section.name,
            .string_table => |*section| section.name,
        };
    }

    pub fn deinit(self: *ExtraSection) void {
        switch (self.*) {
            .key_value => |*section| section.deinit(),
            .string_table => |*section| section.deinit(),
        }
        self.* = undefined;
    }

    pub fn writeTo(self: *ExtraSection, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.*) {
            .key_value => |*section| try section.writeTo(w),
            .string_table => |*section| try section.writeTo(w),
        }
    }

    pub fn eql(a: *const ExtraSection, b: *const ExtraSection) bool {
        if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
        return switch (a.*) {
            .key_value => |*section| KeyValueList.eql(section, &b.key_value),
            .string_table => |*section| StringTable.eql(section, &b.string_table),
        };
    }
};

/// Parsed ASS file.
pub const AssFile = struct {
    const Self = @This();

    gpa: Allocator,
    /// Heap allocated so that items can keep a stable back-pointer.
    script_info: *ScriptInfo,
    styles: *StyleList,
    events: *EventList,
    extra_sections: std.ArrayList(ExtraSection) = .empty,

    pub const Error = Allocator.Error || errors.Error;

    /// Creates an empty file (`AssFile()` in Python: empty script info, no
    /// styles, no events, no extra sections).
    pub fn init(gpa: Allocator) Allocator.Error!Self {
        const script_info = try gpa.create(ScriptInfo);
        errdefer gpa.destroy(script_info);
        script_info.* = KeyValueList.init(gpa, key_value.script_info_name);

        const styles = try StyleList.create(gpa);
        errdefer styles.destroy();

        const events = try EventList.create(gpa);
        errdefer events.destroy();

        return .{
            .gpa = gpa,
            .script_info = script_info,
            .styles = styles,
            .events = events,
        };
    }

    pub fn deinit(self: *Self) void {
        const gpa = self.gpa;
        self.script_info.deinit();
        gpa.destroy(self.script_info);
        self.styles.destroy();
        self.events.destroy();
        for (self.extra_sections.items) |*section| section.deinit();
        self.extra_sections.deinit(gpa);
        self.* = undefined;
    }

    /// Creates an empty file containing just the default `Default` style,
    /// like `SubtitlesApi.unload()` does.
    pub fn initWithDefaultStyle(gpa: Allocator) Allocator.Error!Self {
        var file = try Self.init(gpa);
        errdefer file.deinit();
        try file.styles.append(try Style.create(gpa, .{ .name = "Default" }));
        return file;
    }

    /// Creates a fresh file and parses `text` into it.
    pub fn parse(gpa: Allocator, text: []const u8, diag: ?*errors.Diagnostic) Error!Self {
        var file = try Self.init(gpa);
        errdefer file.deinit();
        try file.parseInto(text, diag);
        return file;
    }

    /// Clears the file and parses `text` into it, keeping existing listeners.
    pub fn parseInto(self: *Self, text: []const u8, diag: ?*errors.Diagnostic) Error!void {
        var sections: std.ArrayList(SectionInfo) = .empty;
        defer {
            for (sections.items) |*info| info.deinit(self.gpa);
            sections.deinit(self.gpa);
        }
        try collectSections(self.gpa, text, &sections, diag);

        self.script_info.clear();
        self.events.clear();
        self.styles.clear();
        for (self.extra_sections.items) |*section| section.deinit();
        self.extra_sections.clearRetainingCapacity();

        for (sections.items) |*info| {
            const name = info.name;
            if (std.mem.eql(u8, name, style_mod.StyleHooks.default_name)) {
                try self.styles.consumeAssLines(info.lines.items, diag);
            } else if (std.mem.eql(u8, name, event_mod.EventHooks.default_name)) {
                try self.events.consumeAssLines(info.lines.items, diag);
            } else if (std.mem.eql(u8, name, key_value.script_info_name)) {
                try self.script_info.consumeAssLines(info.lines.items, diag);
            } else if (info.is_tabular) {
                var section: StringTable = .init(self.gpa);
                errdefer section.deinit();
                try section.consumeAssLines(info.lines.items, diag);
                try self.extra_sections.append(self.gpa, .{ .string_table = section });
            } else {
                var section: KeyValueList = .init(self.gpa, "");
                errdefer section.deinit();
                try section.consumeAssLines(info.lines.items, diag);
                try self.extra_sections.append(self.gpa, .{ .key_value = section });
            }
        }
    }

    /// Writes the file exactly like `write_ass` does.
    pub fn write(self: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buffer: std.Io.Writer.Allocating = .init(self.gpa);
        defer buffer.deinit();

        try writeSection(w, &buffer, self.script_info);
        try w.writeByte('\n');
        try writeSection(w, &buffer, self.styles);
        try w.writeByte('\n');
        try writeSection(w, &buffer, self.events);
        for (self.extra_sections.items) |*section| {
            try w.writeByte('\n');
            buffer.writer.end = 0;
            try section.writeTo(&buffer.writer);
            try writeRstrip(w, buffer.written());
            try w.writeByte('\n');
        }
    }

    fn writeSection(w: *std.Io.Writer, buffer: *std.Io.Writer.Allocating, section: anytype) std.Io.Writer.Error!void {
        buffer.writer.end = 0;
        try section.writeTo(&buffer.writer);
        try writeRstrip(w, buffer.written());
        try w.writeByte('\n');
    }

    /// Returns the serialized file, as `write_ass(ass_file)` would.
    pub fn toOwnedString(self: *const Self, gpa: Allocator) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        self.write(&aw.writer) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    /// Moves every section of `src` into `self`, leaving `src` empty but
    /// usable. Listeners connected to `self` stay connected: the old items are
    /// announced as removed and the new ones as inserted, so views can update
    /// in place (the counterpart of Python's `ass_file = read_ass(…)` plus
    /// signal reconnection done by `SubtitlesApi`).
    pub fn replaceContents(self: *Self, src: *Self) Allocator.Error!void {
        std.debug.assert(self != src);

        // Script info: one aggregated change notification.
        self.script_info.clearQuiet();
        try self.script_info.copyEntriesFrom(src.script_info);
        self.script_info.changed.emit({});

        try self.events.replaceAllDetached(src.events.items.items);
        src.events.items.clearRetainingCapacity();
        for (src.events.items.items) |item| item.parent = self.events;

        try self.styles.replaceAllDetached(src.styles.items.items);
        src.styles.items.clearRetainingCapacity();
        for (src.styles.items.items) |item| item.parent = self.styles;

        for (self.extra_sections.items) |*section| section.deinit();
        self.extra_sections.clearRetainingCapacity();
        try self.extra_sections.appendSlice(self.gpa, src.extra_sections.items);
        src.extra_sections.clearRetainingCapacity();
    }

    /// Deep equality of two files (Python's `__eq__`).
    pub fn eql(a: *const Self, b: *const Self) bool {
        if (!KeyValueList.eql(a.script_info, b.script_info)) return false;
        if (!EventList.eql(a.events, b.events)) return false;
        if (!StyleList.eql(a.styles, b.styles)) return false;
        if (a.extra_sections.items.len != b.extra_sections.items.len) return false;
        for (a.extra_sections.items, b.extra_sections.items) |*lhs, *rhs| {
            if (!ExtraSection.eql(lhs, rhs)) return false;
        }
        return true;
    }

    /// Deep copy (used by the undo API).
    pub fn clone(self: *const Self, gpa: Allocator) Allocator.Error!Self {
        var copy = try Self.init(gpa);
        errdefer copy.deinit();

        try copy.script_info.copyEntriesFrom(self.script_info);
        try copy.script_info.setName(self.script_info.name);

        var new_events = try gpa.alloc(*Event, self.events.len());
        defer gpa.free(new_events);
        var created: usize = 0;
        errdefer for (new_events[0..created]) |item| item.destroy();
        for (self.events.slice(), 0..) |item, i| {
            new_events[i] = try item.clone(gpa);
            created += 1;
        }
        try copy.events.extendDetached(new_events);

        var new_styles = try gpa.alloc(*Style, self.styles.len());
        defer gpa.free(new_styles);
        created = 0;
        errdefer for (new_styles[0..created]) |item| item.destroy();
        for (self.styles.slice(), 0..) |item, i| {
            new_styles[i] = try item.clone(gpa);
            created += 1;
        }
        try copy.styles.extendDetached(new_styles);

        try copy.extra_sections.ensureTotalCapacity(gpa, self.extra_sections.items.len);
        for (self.extra_sections.items) |*section| {
            var dup: ExtraSection = switch (section.*) {
                .key_value => |*kv| .{ .key_value = try cloneKeyValue(gpa, kv) },
                .string_table => |*table| .{ .string_table = try cloneStringTable(gpa, table) },
            };
            errdefer dup.deinit();
            try copy.extra_sections.append(gpa, dup);
        }

        return copy;
    }
};

fn cloneKeyValue(gpa: Allocator, src: *const KeyValueList) Allocator.Error!KeyValueList {
    var copy: KeyValueList = .{ .gpa = gpa };
    errdefer copy.deinit();
    try copy.setName(src.name);
    try copy.copyEntriesFrom(src);
    return copy;
}

fn cloneStringTable(gpa: Allocator, src: *const StringTable) Allocator.Error!StringTable {
    var copy: StringTable = .init(gpa);
    errdefer copy.deinit();
    try copy.setName(src.name);
    var created: usize = 0;
    var items = try gpa.alloc(*string_table.RowItem, src.len());
    defer gpa.free(items);
    errdefer for (items[0..created]) |item| item.destroy();
    for (src.slice(), 0..) |item, i| {
        items[i] = try item.clone(gpa);
        created += 1;
    }
    try copy.extendDetached(items);
    return copy;
}

/// Writes `text` without its trailing whitespace (Python's `str.rstrip()`).
fn writeRstrip(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(util.stripEnd(text));
}

/// One section found in the document while scanning.
const SectionInfo = struct {
    name: []u8,
    is_tabular: bool,
    lines: std.ArrayList(tabular.Line),

    fn deinit(self: *SectionInfo, gpa: Allocator) void {
        gpa.free(self.name);
        self.lines.deinit(gpa);
    }
};

/// Port of `_collect_section_info_list`.
///
/// Lines are stripped, BOM-prefixed first lines are handled, blank lines and
/// `;` comments are skipped. A `Format:` line marks the current section as
/// tabular. Text before the first heading is an error.
fn collectSections(
    gpa: Allocator,
    text: []const u8,
    out: *std.ArrayList(SectionInfo),
    diag: ?*errors.Diagnostic,
) (Allocator.Error || errors.Error)!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var line_num: usize = 1;
    while (it.next()) |raw| : (line_num += 1) {
        var line = raw;
        if (line.len != 0 and line[0] == 0xEF) {
            // UTF-8 BOM: `str.startswith("\N{BOM}")`.
            if (std.mem.startsWith(u8, line, "\xEF\xBB\xBF")) line = line[3..];
        }
        line = util.strip(line);
        if (line.len == 0) continue;
        if (line[0] == ';') continue;

        if (tabular.headingName(line)) |name| {
            try out.append(gpa, .{
                .name = try gpa.dupe(u8, name),
                .is_tabular = false,
                .lines = .empty,
            });
        } else if (out.items.len == 0) {
            return errors.failLine(diag, line_num, line, "expected a section", .{});
        } else if (std.mem.startsWith(u8, line, "Format:")) {
            out.items[out.items.len - 1].is_tabular = true;
        }
        try out.items[out.items.len - 1].lines.append(gpa, .{ .num = line_num, .text = line });
    }
}

/// Reads an ASS file from an open file handle's contents.
pub fn readFromText(gpa: Allocator, text: []const u8, diag: ?*errors.Diagnostic) AssFile.Error!AssFile {
    return AssFile.parse(gpa, text, diag);
}

const testing = std.testing;

const dummy_ass_file =
    "\u{feff}[Script Info]\n" ++
    "; Script generated by Aegisub 3.2.2\n" ++
    "; http://www.aegisub.org/\n" ++
    "Title: Default Aegisub file\n" ++
    "ScriptType: v4.00+\n" ++
    "WrapStyle: 0\n" ++
    "ScaledBorderAndShadow: yes\n" ++
    "YCbCr Matrix: TV.601\n" ++
    "PlayResX: 1920\n" ++
    "PlayResY: 1080\n" ++
    "\n" ++
    "[Aegisub Project Garbage]\n" ++
    "Last Style Storage: Default\n" ++
    "Audio File: [ReinForce] Saki -  Achiga-hen ~Episode of Side-A~ Kuro's Birthday (BDRip 1920x1080 x264 FLAC).mkv\n" ++
    "Video File: [ReinForce] Saki -  Achiga-hen ~Episode of Side-A~ Kuro's Birthday (BDRip 1920x1080 x264 FLAC).mkv\n" ++
    "Video AR Mode: 4\n" ++
    "Video AR Value: 1.777778\n" ++
    "Video Zoom Percent: 0.375000\n" ++
    "Scroll Position: 33\n" ++
    "Active Line: 47\n" ++
    "Video Position: 7132\n" ++
    "\n" ++
    "[V4+ Styles]\n" ++
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n" ++
    "Style: Default,Arial,55,&H00E7F4FF,&H000000FF,&H0025315A,&H00000000,-1,0,0,0,100,100,0,0,1,2.5,0,2,10,10,10,1\n" ++
    "\n" ++
    "[Events]\n" ++
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" ++
    "Dialogue: 0,0:00:06.21,0:00:07.22,Default,,0,0,0,,Ako!{NOTE:\u{30a2}\u{30b3}}\n" ++
    "Dialogue: 0,0:00:08.71,0:00:10.95,Default,,0,0,0,,- Shizu!\\N- Ako!\n" ++
    "\n" ++
    "[Favorite Meals]\n" ++
    "Format: Name,Rating\n" ++
    "Cuisine: Pizza,10\n" ++
    "Cuisine: Macaroni,8\n" ++
    "Cuisine: Veggies,1\n";

const dummy_ass_file_reparsed =
    "[Script Info]\n" ++
    "Title: Default Aegisub file\n" ++
    "ScriptType: v4.00+\n" ++
    "WrapStyle: 0\n" ++
    "ScaledBorderAndShadow: yes\n" ++
    "YCbCr Matrix: TV.601\n" ++
    "PlayResX: 1920\n" ++
    "PlayResY: 1080\n" ++
    "\n" ++
    "[V4+ Styles]\n" ++
    "Format: Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV,Encoding\n" ++
    "Style: Default,Arial,55,&H00E7F4FF,&H000000FF,&H0025315A,&H00000000,-1,0,0,0,100,100,0,0,1,2.5,0,2,10,10,10,1\n" ++
    "\n" ++
    "[Events]\n" ++
    "Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\n" ++
    "Dialogue: 0,0:00:06.21,0:00:07.22,Default,,0,0,0,,{TIME:6210,7220}Ako!{NOTE:\u{30a2}\u{30b3}}\n" ++
    "Dialogue: 0,0:00:08.71,0:00:10.95,Default,,0,0,0,,{TIME:8710,10950}- Shizu!\\N- Ako!\n" ++
    "\n" ++
    "[Aegisub Project Garbage]\n" ++
    "Last Style Storage: Default\n" ++
    "Audio File: [ReinForce] Saki -  Achiga-hen ~Episode of Side-A~ Kuro's Birthday (BDRip 1920x1080 x264 FLAC).mkv\n" ++
    "Video File: [ReinForce] Saki -  Achiga-hen ~Episode of Side-A~ Kuro's Birthday (BDRip 1920x1080 x264 FLAC).mkv\n" ++
    "Video AR Mode: 4\n" ++
    "Video AR Value: 1.777778\n" ++
    "Video Zoom Percent: 0.375000\n" ++
    "Scroll Position: 33\n" ++
    "Active Line: 47\n" ++
    "Video Position: 7132\n" ++
    "\n" ++
    "[Favorite Meals]\n" ++
    "Format: Name,Rating\n" ++
    "Cuisine: Pizza,10\n" ++
    "Cuisine: Macaroni,8\n" ++
    "Cuisine: Veggies,1\n";

test "read a representative file" {
    var file = try AssFile.parse(testing.allocator, dummy_ass_file, null);
    defer file.deinit();

    try testing.expectEqual(@as(usize, 7), file.script_info.count());
    try testing.expectEqualStrings("Default Aegisub file", file.script_info.get("Title").?);
    try testing.expectEqual(@as(usize, 1), file.styles.len());
    try testing.expectEqual(@as(usize, 2), file.events.len());
    try testing.expectEqual(@as(usize, 2), file.extra_sections.items.len);
    try testing.expectEqualStrings("Aegisub Project Garbage", file.extra_sections.items[0].name());
    try testing.expectEqualStrings("Favorite Meals", file.extra_sections.items[1].name());
    const meals = &file.extra_sections.items[1].string_table;
    try testing.expectEqual(@as(usize, 3), meals.len());
    try testing.expectEqualStrings("Cuisine", meals.get(0).item_type);
    try testing.expectEqualStrings("Pizza", meals.get(0).get("Name").?);
    try testing.expectEqualStrings("10", meals.get(0).get("Rating").?);

    const first = file.events.get(0);
    try testing.expectEqual(@as(i64, 6210), first.start);
    try testing.expectEqual(@as(i64, 7220), first.end);
    try testing.expectEqualStrings("Ako!", first.text);
    try testing.expectEqualStrings("\u{30a2}\u{30b3}", first.note);
    try testing.expectEqualStrings("Default", first.style_name);
}

test "write a representative file" {
    var file = try AssFile.parse(testing.allocator, dummy_ass_file, null);
    defer file.deinit();
    const text = try file.toOwnedString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(dummy_ass_file_reparsed, text);
}

test "empty and comment-only files" {
    const cases = [_][]const u8{ "", "; hi\n;there\n" };
    for (cases) |source| {
        var file = try AssFile.parse(testing.allocator, source, null);
        defer file.deinit();
        const text = try file.toOwnedString(testing.allocator);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("[Script Info]\n\n[V4+ Styles]\n\n[Events]\n", text);
    }
}

test "text before the first section is an error" {
    var diag: errors.Diagnostic = .{};
    try testing.expectError(error.CorruptAss, AssFile.parse(testing.allocator, "no sections", &diag));
    try testing.expectEqual(@as(usize, 1), diag.line_num);
    try testing.expectEqualStrings("expected a section", diag.message);
}

test "extra sections are kept in place" {
    var file = try AssFile.parse(testing.allocator,
        \\[Script Info]
        \\Title: Kitchen sink
        \\
        \\[Custom Section]
        \\; a comment inside
        \\Key: value
        \\Spaced:    padded
        \\
        \\[Unknown Table]
        \\Format: Name,Rating
        \\Cuisine: Pizza,…
        \\
    , null);
    defer file.deinit();
    try testing.expectEqual(@as(usize, 2), file.extra_sections.items.len);
    try testing.expectEqualStrings("padded", file.extra_sections.items[0].key_value.get("Spaced").?);
    const text = try file.toOwnedString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "[Script Info]\nTitle: Kitchen sink\n\n[V4+ Styles]\n\n[Events]\n\n" ++
            "[Custom Section]\nKey: value\nSpaced: padded\n\n" ++
            "[Unknown Table]\nFormat: Name,Rating\nCuisine: Pizza,…\n",
        text,
    );
}

test "file equality" {
    var a = try AssFile.init(testing.allocator);
    defer a.deinit();
    var b = try AssFile.init(testing.allocator);
    defer b.deinit();
    try testing.expect(AssFile.eql(&a, &b));
    try a.script_info.set("key", "value");
    try testing.expect(!AssFile.eql(&a, &b));
    try b.script_info.set("key", "value");
    try testing.expect(AssFile.eql(&a, &b));
    try b.script_info.set("key", "changed");
    try testing.expect(!AssFile.eql(&a, &b));
}

test "replace contents moves sections and keeps listeners" {
    var target = try AssFile.init(testing.allocator);
    defer target.deinit();
    try target.styles.append(try Style.create(testing.allocator, .{ .name = "old" }));
    try target.events.append(try Event.create(testing.allocator, .{ .text = "old" }));

    const Rec = struct {
        removals: usize = 0,
        insertions: usize = 0,
        changes: usize = 0,
        fn onRemoved(self: *@This(), range: list.Range) void {
            _ = range;
            self.removals += 1;
        }
        fn onInserted(self: *@This(), range: list.Range) void {
            _ = range;
            self.insertions += 1;
        }
        fn onChanged(self: *@This()) void {
            self.changes += 1;
        }
    };
    var rec: Rec = .{};
    try target.events.items_removed.connect(testing.allocator, &rec, Rec.onRemoved);
    try target.events.items_inserted.connect(testing.allocator, &rec, Rec.onInserted);
    try target.script_info.changed.connect(testing.allocator, &rec, Rec.onChanged);

    var src = try AssFile.parse(testing.allocator, dummy_ass_file, null);
    defer src.deinit();
    try target.replaceContents(&src);

    try testing.expectEqual(@as(usize, 2), target.events.len());
    try testing.expectEqualStrings("Ako!", target.events.get(0).text);
    try testing.expect(target.events.get(0).parent == target.events);
    try testing.expectEqual(@as(usize, 1), target.styles.len());
    try testing.expect(target.styles.get(0).parent == target.styles);
    try testing.expectEqual(@as(usize, 7), target.script_info.count());
    try testing.expectEqual(@as(usize, 2), target.extra_sections.items.len);

    try testing.expectEqual(@as(usize, 1), rec.removals);
    try testing.expectEqual(@as(usize, 1), rec.insertions);
    try testing.expectEqual(@as(usize, 1), rec.changes);

    // The source is left empty but still usable.
    try testing.expectEqual(@as(usize, 0), src.events.len());
    try testing.expectEqual(@as(usize, 0), src.styles.len());
    try testing.expectEqual(@as(usize, 0), src.extra_sections.items.len);

    const text = try target.toOwnedString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(dummy_ass_file_reparsed, text);
}

test "clone is deep" {
    var file = try AssFile.parse(testing.allocator, dummy_ass_file, null);
    defer file.deinit();
    var copy = try file.clone(testing.allocator);
    defer copy.deinit();
    try testing.expect(AssFile.eql(&file, &copy));
    try copy.events.get(0).setText("changed");
    try testing.expect(!AssFile.eql(&file, &copy));
    try testing.expectEqualStrings("Ako!", file.events.get(0).text);
}
