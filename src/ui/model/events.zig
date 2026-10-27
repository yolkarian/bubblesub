//! Subtitles grid model (port of `bubblesub/ui/model/events.py`).
//!
//! The Qt original was a `QAbstractTableModel` with one column per ASS event
//! property. Here the same column vocabulary drives the `GtkColumnView` of the
//! subtitles grid: [`Column`] is the port of `AssEventsModelColumn`, [`Cell`]
//! carries what a cell is painted with (text, alignment, background) and
//! [`format`] holds the pure per-column formatting of the Python `_Column`
//! classes.
//!
//! Cells are *rendered* rather than looked up per role because the GTK cell
//! factories read the value on every draw: formatting a timestamp or counting
//! the characters of a line is not free, and the grid repaints the whole
//! visible page whenever subtitles change.
//!
//! The Python model also implements `setData` (`_set_data`), but the grid
//! constructs it without the `editable` option, so Qt never calls it; the
//! inline editing path is therefore not part of this port.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass = @import("fmt").ass;
const ass_tags = @import("ass_tags");
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const themes = @import("../themes.zig");
const proxy = @import("proxy.zig");

/// Column indexes of the subtitles grid (`AssEventsModelColumn`).
pub const Column = enum(usize) {
    start = 0,
    end = 1,
    style = 2,
    actor = 3,
    text = 4,
    note = 5,
    short_duration = 6,
    long_duration = 7,
    chars_per_sec = 8,
    layer = 9,
    margin_vertical = 10,
    margin_left = 11,
    margin_right = 12,
    is_comment = 13,

    pub const count = 14;

    /// `_COLUMNS[...].header`.
    pub fn title(self: Column) []const u8 {
        return switch (self) {
            .start => "Start",
            .end => "End",
            .style => "Style",
            .actor => "Actor",
            .text => "Text",
            .note => "Note",
            .short_duration => "Duration",
            .long_duration => "Duration (long)",
            .chars_per_sec => "CPS",
            .layer => "Layer",
            .margin_vertical => "Vertical margin",
            .margin_left => "Left margin",
            .margin_right => "Right margin",
            .is_comment => "Is comment?",
        };
    }

    /// Stable identifier used for the `gui.grid_columns.<id>.*` options.
    pub fn id(self: Column) []const u8 {
        return switch (self) {
            .start => "start",
            .end => "end",
            .style => "style",
            .actor => "actor",
            .text => "text",
            .note => "note",
            .short_duration => "short-duration",
            .long_duration => "long-duration",
            .chars_per_sec => "cps",
            .layer => "layer",
            .margin_vertical => "margin-vertical",
            .margin_left => "margin-left",
            .margin_right => "margin-right",
            .is_comment => "is-comment",
        };
    }

    /// Columns hidden by `_setup_header_menu`.
    pub fn hiddenByDefault(self: Column) bool {
        return switch (self) {
            .long_duration, .layer, .margin_vertical, .margin_left, .margin_right, .is_comment => true,
            else => false,
        };
    }

    /// Columns that stretch to fill the view (`QHeaderView.Stretch`).
    pub fn stretches(self: Column) bool {
        return self == .text or self == .note;
    }

    /// Columns whose text is left aligned; everything else is centred.
    pub fn leftAligned(self: Column) bool {
        return self == .text or self == .note;
    }

    /// Columns the grid paints with ASS-tag highlighting
    /// (`setItemDelegateForColumn(TEXT/NOTE)`).
    pub fn highlightsAssMarks(self: Column) bool {
        return self == .text or self == .note;
    }

    pub fn fromIndex(index: usize) Column {
        std.debug.assert(index < count);
        return @fromBackingInt(@intCast(index));
    }
};

/// Width of the row-number column (Qt's vertical header).
pub const number_title = "#";
/// Identifier of the row-number column in `gui.grid_columns`.
pub const number_id = "number";

/// `TextAlignmentRole` of a cell.
pub const Alignment = enum { left, center, right };

/// A painted cell: text plus presentation hints. `text` is owned by the
/// caller's arena.
pub const Cell = struct {
    text: []const u8 = "",
    /// Text and note are left aligned, everything else is centred.
    alignment: Alignment = .center,
    /// `BackgroundRole`: the comment colour, or the CPS blend.
    background: ?themes.Color = null,
};

/// What formatting needs from the grid: the theme palette and the CPS limit
/// from the options.
pub const PaintContext = struct {
    theme: *const themes.Theme,
    /// `subs.max_characters_per_second`.
    cps_limit: f64,
    /// `palette().base()` and `palette().highlight()` of the Qt original.
    base_color: themes.Color,
    highlight_color: themes.Color,
};

/// Formats one cell of `event` (`_get_data`, `DisplayRole`).
///
/// `arena` owns the formatted text.
pub fn format(arena: Allocator, event: *const ass.Event, column: Column, ctx: PaintContext) Allocator.Error!Cell {
    var cell: Cell = .{ .alignment = if (column.leftAligned()) .left else .center };
    const duration = event.duration();
    const character_count: ?usize = if (column == .chars_per_sec)
        (ass_tags.text.characterCount(arena, event.text) catch null)
    else
        null;

    if (event.is_comment) {
        cell.background = ctx.theme.color("grid/comment");
    } else if (column == .chars_per_sec) {
        if (duration != 0) {
            if (character_count) |count| {
                cell.background = try cpsBackground(count, duration, ctx);
            }
        }
    }

    cell.text = switch (column) {
        .start => try util.msToStrAlloc(arena, event.start),
        .end => try util.msToStrAlloc(arena, event.end),
        .style => try escapeNewlines(arena, event.style_name),
        .actor => try escapeNewlines(arena, event.actor),
        .text => try escapeNewlines(arena, event.text),
        .note => try escapeNewlines(arena, event.note),
        .short_duration => try formatShortDuration(arena, duration),
        .long_duration => try util.msToStrAlloc(arena, duration),
        .chars_per_sec => if (duration > 0)
            try formatCps(arena, character_count orelse 0, duration)
        else
            "-",
        .layer => try arena.print("{d}", .{event.layer}),
        .margin_vertical => try arena.print("{d}", .{event.margin_vertical}),
        .margin_left => try arena.print("{d}", .{event.margin_left}),
        .margin_right => try arena.print("{d}", .{event.margin_right}),
        .is_comment => if (event.is_comment) "True" else "False",
    };
    return cell;
}

/// `_TextPropertyColumn.display`: newlines become the literal `\N` the row
/// shows instead of breaking the grid line.
fn escapeNewlines(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.ensureTotalCapacity(arena, value.len);
    for (value) |ch| {
        if (ch == '\n') {
            out.appendAssumeCapacity('\\');
            out.appendAssumeCapacity('N');
        } else {
            out.appendAssumeCapacity(ch);
        }
    }
    return out.toOwnedSlice(arena);
}

/// `_ShortDurationColumn.display`: `f"{duration / 1000:.1f}"`, keeping the
/// sign of negative durations.
fn formatShortDuration(arena: Allocator, duration: i64) Allocator.Error![]const u8 {
    const seconds = @as(f64, @floatFromInt(duration)) / 1000.0;
    return arena.print("{d:.1}", .{seconds});
}

/// `_CpsColumn.display`: `f"{value:.1f}"`.
fn formatCps(arena: Allocator, character_count: usize, duration: i64) Allocator.Error![]const u8 {
    const cps = @as(f64, @floatFromInt(character_count)) / (@as(f64, @floatFromInt(duration)) / 1000.0);
    return arena.print("{d:.1}", .{cps});
}

/// `_get_background_cps`: blend base → highlight by how far the CPS rate
/// exceeds the configured limit.
fn cpsBackground(character_count: usize, duration: i64, ctx: PaintContext) Allocator.Error!?themes.Color {
    const limit = if (ctx.cps_limit > 0) ctx.cps_limit else 1;
    var ratio = @as(f64, @floatFromInt(character_count)) / (@abs(@as(f64, @floatFromInt(duration))) / 1000.0);
    ratio -= limit;
    ratio = @max(0, ratio);
    ratio /= limit;
    ratio = @min(1, ratio);
    return blendColors(ctx.base_color, ctx.highlight_color, ratio);
}

/// `ui/util.py:blend_colors`: linear interpolation of the RGB channels
/// (`int()` truncates like Python's `int(float)`).
pub fn blendColors(first: themes.Color, second: themes.Color, ratio: f64) themes.Color {
    return .{
        .red = blendChannel(first.red, second.red, ratio),
        .green = blendChannel(first.green, second.green, ratio),
        .blue = blendChannel(first.blue, second.blue, ratio),
        .alpha = 0xff,
    };
}

fn blendChannel(a: u8, b: u8, ratio: f64) u8 {
    const value = @as(f64, @floatFromInt(a)) * (1 - ratio) + @as(f64, @floatFromInt(b)) * ratio;
    const truncated: i64 = @intFromFloat(value);
    return @intCast(std.math.clamp(truncated, 0, 255));
}

/// The events model: the `GListModel` of the grid plus the options the cells
/// are formatted with.
pub const EventsModel = struct {
    gpa: Allocator,
    api: *api.Api,
    adapter: proxy.Adapter(ass.Event, ass.EventHooks),

    pub fn init(self: *EventsModel, gpa: Allocator, api_: *api.Api) Allocator.Error!*c.GListModel {
        self.* = .{
            .gpa = gpa,
            .api = api_,
            .adapter = undefined,
        };
        return self.adapter.init(gpa, api_.subs.events());
    }

    pub fn deinit(self: *EventsModel) void {
        self.adapter.deinit();
        self.* = undefined;
    }

    pub fn model(self: *EventsModel) *c.GListModel {
        return self.adapter.model();
    }

    pub fn len(self: *EventsModel) usize {
        return self.adapter.len();
    }

    /// The event of row `index`, or null.
    pub fn eventAt(self: *EventsModel, index: usize) ?*ass.Event {
        return self.adapter.itemAt(index);
    }

    /// Painting context from the theme palette and the CPS limit.
    pub fn paintContext(self: *EventsModel, theme: *const themes.Theme, base: themes.Color, highlight: themes.Color) PaintContext {
        return .{
            .theme = theme,
            .cps_limit = @floatFromInt(self.api.cfg.opt.getInt("subs.max_characters_per_second")),
            .base_color = base,
            .highlight_color = highlight,
        };
    }
};

const testing = std.testing;

fn colorEql(a: themes.Color, b: themes.Color) bool {
    return a.red == b.red and a.green == b.green and a.blue == b.blue and a.alpha == b.alpha;
}

fn testEvent(fields: ass.Event.Fields) !*ass.Event {
    return ass.Event.create(testing.allocator, fields);
}

fn testPaintContext() PaintContext {
    const theme: themes.Theme = .{ .kind = .dark };
    return .{
        .theme = &theme,
        .cps_limit = 15,
        .base_color = .{ .red = 0x19, .green = 0x19, .blue = 0x19 },
        .highlight_color = .{ .red = 0x14, .green = 0x64, .blue = 0xA0 },
    };
}

test "column metadata" {
    try testing.expectEqual(@as(usize, 14), Column.count);
    try testing.expectEqualStrings("Start", Column.start.title());
    try testing.expectEqualStrings("Duration (long)", Column.long_duration.title());
    try testing.expectEqualStrings("CPS", Column.chars_per_sec.title());
    try testing.expectEqualStrings("Is comment?", Column.is_comment.title());
    try testing.expectEqual(Column.text, Column.fromIndex(4));

    var hidden: usize = 0;
    for (0..Column.count) |index| {
        if (Column.fromIndex(index).hiddenByDefault()) hidden += 1;
    }
    try testing.expectEqual(@as(usize, 6), hidden);
    try testing.expect(!Column.start.hiddenByDefault());
    try testing.expect(Column.text.stretches());
    try testing.expect(Column.note.stretches());
    try testing.expect(!Column.start.stretches());
    try testing.expect(Column.text.leftAligned());
    try testing.expect(!Column.start.leftAligned());
    try testing.expect(Column.text.highlightsAssMarks());
    try testing.expect(!Column.style.highlightsAssMarks());
}

test "column ids are unique and option safe" {
    var seen: [Column.count][]const u8 = undefined;
    for (0..Column.count) |index| {
        const id = Column.fromIndex(index).id();
        try testing.expect(id.len > 0);
        try testing.expect(std.mem.findScalar(u8, id, '.') == null);
        for (seen[0..index]) |other| try testing.expect(!std.mem.eql(u8, other, id));
        seen[index] = id;
    }
    try testing.expectEqualStrings("start", Column.start.id());
    try testing.expectEqualStrings("cps", Column.chars_per_sec.id());
}

test "time columns format with the ASS timestamp" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const event = try testEvent(.{ .start = 2_147_483_647, .end = 2_147_484_000 });
    defer event.destroy();
    const ctx = testPaintContext();

    const start = try format(arena, event, .start, ctx);
    try testing.expectEqualStrings("596:31:23.647", start.text);
    try testing.expectEqual(Alignment.center, start.alignment);

    try testing.expectEqualStrings("596:31:24.000", (try format(arena, event, .end, ctx)).text);
}

test "duration columns use seconds and the long form" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = testPaintContext();

    const event = try testEvent(.{ .start = 1000, .end = 2134 });
    defer event.destroy();

    try testing.expectEqualStrings("1.1", (try format(arena, event, .short_duration, ctx)).text);
    try testing.expectEqualStrings("00:00:01.134", (try format(arena, event, .long_duration, ctx)).text);

    event.setEnd(0);
    try testing.expectEqualStrings("-1.0", (try format(arena, event, .short_duration, ctx)).text);
    try testing.expectEqualStrings("-00:00:01.000", (try format(arena, event, .long_duration, ctx)).text);
}

test "text columns escape newlines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = testPaintContext();

    // `AssEvent.create` already normalized `\n` to `\N`; the model shows the
    // escape sequence rather than breaking the row.
    const event = try testEvent(.{ .text = "one\ntwo", .note = "a\nb" });
    defer event.destroy();

    const text = try format(arena, event, .text, ctx);
    try testing.expectEqualStrings("one\\Ntwo", text.text);
    try testing.expectEqual(Alignment.left, text.alignment);
    try testing.expectEqualStrings("a\\Nb", (try format(arena, event, .note, ctx)).text);
}

test "numeric columns" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = testPaintContext();

    const event = try testEvent(.{ .layer = 3, .margin_left = 10, .margin_right = 20, .margin_vertical = 30 });
    defer event.destroy();

    try testing.expectEqualStrings("3", (try format(arena, event, .layer, ctx)).text);
    try testing.expectEqualStrings("10", (try format(arena, event, .margin_left, ctx)).text);
    try testing.expectEqualStrings("20", (try format(arena, event, .margin_right, ctx)).text);
    try testing.expectEqualStrings("30", (try format(arena, event, .margin_vertical, ctx)).text);
    try testing.expectEqualStrings("False", (try format(arena, event, .is_comment, ctx)).text);

    event.setComment(true);
    try testing.expectEqualStrings("True", (try format(arena, event, .is_comment, ctx)).text);
}

test "cps column" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = testPaintContext();

    // Four characters over two seconds.
    const event = try testEvent(.{ .start = 0, .end = 2000, .text = "test" });
    defer event.destroy();
    try testing.expectEqualStrings("2.0", (try format(arena, event, .chars_per_sec, ctx)).text);

    // Tags do not count toward the character count.
    try event.setText("{\\b1}test");
    try testing.expectEqualStrings("2.0", (try format(arena, event, .chars_per_sec, ctx)).text);

    // A zero duration shows a dash and no background.
    event.setEnd(0);
    const zero = try format(arena, event, .chars_per_sec, ctx);
    try testing.expectEqualStrings("-", zero.text);
    try testing.expect(zero.background == null);

    // A negative duration shows a dash too (`duration > 0` guard).
    event.setEnd(-1000);
    try testing.expectEqualStrings("-", (try format(arena, event, .chars_per_sec, ctx)).text);
}

test "cps background blends base and highlight" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = testPaintContext();

    // Well under the limit: the base colour.
    const slow = try testEvent(.{ .start = 0, .end = 2000, .text = "test" });
    defer slow.destroy();
    const slow_bg = (try format(arena, slow, .chars_per_sec, ctx)).background.?;
    try testing.expectEqual(@as(u8, 0x19), slow_bg.red);
    try testing.expectEqual(@as(u8, 0x19), slow_bg.green);

    // Far above the limit: the highlight colour (ratio clamps at 1).
    const fast = try testEvent(.{ .start = 0, .end = 1000, .text = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" });
    defer fast.destroy();
    const fast_bg = (try format(arena, fast, .chars_per_sec, ctx)).background.?;
    try testing.expectEqual(@as(u8, 0x14), fast_bg.red);
    try testing.expectEqual(@as(u8, 0xA0), fast_bg.blue);

    // Part way: the channels interpolate and truncate like Python's `int()`.
    // 23 characters per second against a limit of 15 gives ratio 8/15, so the
    // red channel lands between the highlight (0x14) and the base (0x19).
    const mid = try testEvent(.{ .start = 0, .end = 1000, .text = "aaaaaaaaaaaaaaaaaaaaaaa" });
    defer mid.destroy();
    const mid_bg = (try format(arena, mid, .chars_per_sec, ctx)).background.?;
    try testing.expectEqual(@as(u8, 22), mid_bg.red);
    try testing.expectEqual(@as(u8, 65), mid_bg.green);
}

test "comment rows use the comment background" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = testPaintContext();

    const event = try testEvent(.{ .text = "x", .is_comment = true });
    defer event.destroy();
    const cell = try format(arena, event, .start, ctx);
    const expected = ctx.theme.color("grid/comment").?;
    try testing.expect(colorEql(cell.background.?, expected));

    // The comment colour wins over the CPS blend.
    const cps = try format(arena, event, .chars_per_sec, ctx);
    try testing.expect(colorEql(cps.background.?, expected));
}

test "blend colors truncates like python" {
    const black: themes.Color = .{ .red = 0, .green = 0, .blue = 0 };
    const white: themes.Color = .{ .red = 255, .green = 255, .blue = 255 };
    try testing.expectEqual(@as(u8, 127), blendColors(black, white, 0.5).red);
    try testing.expectEqual(@as(u8, 0), blendColors(black, white, 0).red);
    try testing.expectEqual(@as(u8, 255), blendColors(black, white, 1).red);
    // Out-of-range ratios clamp instead of wrapping.
    try testing.expectEqual(@as(u8, 255), blendColors(black, white, 2).red);
    try testing.expectEqual(@as(u8, 0), blendColors(black, white, -1).red);
    try testing.expectEqual(@as(u8, 0xff), blendColors(black, white, 0.5).alpha);
}
