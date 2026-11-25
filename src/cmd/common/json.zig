//! JSON forms of the document used by structured results: the query
//! commands (`sub-list`, `style-list`, …) and the CLI's change reports.
//!
//! Field names are part of the CLI contract; times follow the caller's
//! `TimeFormat` (milliseconds by default). Event indexes are 1-based, like
//! the grid's row numbers and the selection syntax.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const fmt = @import("fmt");
const ass_tags = @import("ass_tags");

const Event = fmt.ass.Event;
const Style = fmt.ass.Style;

/// A field of the event JSON object.
pub const EventField = enum {
    index,
    start,
    end,
    duration,
    layer,
    style,
    actor,
    margin_l,
    margin_r,
    margin_v,
    effect,
    comment,
    text,
    note,
    /// Text without override blocks, `\N` as a line break.
    plain,
    /// Characters per second, as the grid's CPS column computes it.
    cps,
    /// Character count used for the CPS.
    chars,
};

pub const EventFields = std.EnumSet(EventField);

/// Every stored field; the derived ones (`plain`, `cps`, `chars`) only when
/// asked for.
pub const default_event_fields: EventFields = blk: {
    var set = EventFields.full;
    set.remove(.plain);
    set.remove(.cps);
    set.remove(.chars);
    break :blk set;
};

/// Parses `--fields` (`index,start,text`, or `all` for every field
/// including the derived ones).
pub fn parseEventFields(text: []const u8) error{UnknownField}!EventFields {
    if (std.mem.eql(u8, std.mem.trim(u8, text, " "), "all")) return EventFields.full;
    var set = EventFields.empty;
    var names = std.mem.splitScalar(u8, text, ',');
    while (names.next()) |raw| {
        const name = std.mem.trim(u8, raw, " ");
        if (name.len == 0) continue;
        const field = std.meta.stringToEnum(EventField, name) orelse return error.UnknownField;
        set.insert(field);
    }
    return set;
}

/// The comma separated list of field names, for error messages and help.
pub const event_field_names = blk: {
    var text: []const u8 = "";
    for (std.meta.fieldNames(EventField), 0..) |name, i| {
        text = text ++ (if (i == 0) "" else ",") ++ name;
    }
    break :blk text;
};

/// Writes one event as an object. `index` is 0-based (written 1-based).
pub fn writeEvent(
    arena: Allocator,
    js: *std.json.Stringify,
    time_format: api.TimeFormat,
    event: *const Event,
    index: usize,
    fields: EventFields,
) (Allocator.Error || Io.Writer.Error)!void {
    try js.beginObject();
    if (fields.contains(.index)) {
        try js.objectField("index");
        try js.write(index + 1);
    }
    if (fields.contains(.start)) {
        try js.objectField("start");
        try api.writeTimeValue(js, time_format, event.start);
    }
    if (fields.contains(.end)) {
        try js.objectField("end");
        try api.writeTimeValue(js, time_format, event.end);
    }
    if (fields.contains(.duration)) {
        try js.objectField("duration");
        try api.writeTimeValue(js, time_format, event.end - event.start);
    }
    if (fields.contains(.layer)) {
        try js.objectField("layer");
        try js.write(event.layer);
    }
    if (fields.contains(.style)) {
        try js.objectField("style");
        try js.write(event.style_name);
    }
    if (fields.contains(.actor)) {
        try js.objectField("actor");
        try js.write(event.actor);
    }
    if (fields.contains(.margin_l)) {
        try js.objectField("margin_l");
        try js.write(event.margin_left);
    }
    if (fields.contains(.margin_r)) {
        try js.objectField("margin_r");
        try js.write(event.margin_right);
    }
    if (fields.contains(.margin_v)) {
        try js.objectField("margin_v");
        try js.write(event.margin_vertical);
    }
    if (fields.contains(.effect)) {
        try js.objectField("effect");
        try js.write(event.effect);
    }
    if (fields.contains(.comment)) {
        try js.objectField("comment");
        try js.write(event.is_comment);
    }
    if (fields.contains(.text)) {
        try js.objectField("text");
        try js.write(event.text);
    }
    if (fields.contains(.note)) {
        try js.objectField("note");
        try js.write(event.note);
    }
    if (fields.contains(.plain)) {
        try js.objectField("plain");
        const plain = ass_tags.toPlaintext(arena, event.text) catch event.text;
        try js.write(plain);
    }
    if (fields.contains(.chars) or fields.contains(.cps)) {
        const count = ass_tags.text.characterCount(arena, event.text) catch 0;
        if (fields.contains(.chars)) {
            try js.objectField("chars");
            try js.write(count);
        }
        if (fields.contains(.cps)) {
            try js.objectField("cps");
            const duration = event.end - event.start;
            if (duration > 0) {
                const cps = @as(f64, @floatFromInt(count)) / (@as(f64, @floatFromInt(duration)) / 1000.0);
                try js.write(@round(cps * 10.0) / 10.0);
            } else {
                try js.write(null);
            }
        }
    }
    try js.endObject();
}

/// Writes one style with every field of the styles manager.
pub fn writeStyle(js: *std.json.Stringify, style: *const Style) Io.Writer.Error!void {
    var color_buffer: [16]u8 = undefined;
    try js.beginObject();
    try js.objectField("name");
    try js.write(style.name);
    try js.objectField("font");
    try js.write(style.font_name);
    try js.objectField("size");
    try js.write(style.font_size);
    try js.objectField("bold");
    try js.write(style.bold);
    try js.objectField("italic");
    try js.write(style.italic);
    try js.objectField("underline");
    try js.write(style.underline);
    try js.objectField("strike_out");
    try js.write(style.strike_out);
    try js.objectField("primary_color");
    try js.write(style.primary_color.toAssString(&color_buffer));
    try js.objectField("secondary_color");
    try js.write(style.secondary_color.toAssString(&color_buffer));
    try js.objectField("outline_color");
    try js.write(style.outline_color.toAssString(&color_buffer));
    try js.objectField("back_color");
    try js.write(style.back_color.toAssString(&color_buffer));
    try js.objectField("scale_x");
    try js.write(style.scale_x);
    try js.objectField("scale_y");
    try js.write(style.scale_y);
    try js.objectField("spacing");
    try js.write(style.spacing);
    try js.objectField("angle");
    try js.write(style.angle);
    try js.objectField("border_style");
    try js.write(style.border_style);
    try js.objectField("outline");
    try js.write(style.outline);
    try js.objectField("shadow");
    try js.write(style.shadow);
    try js.objectField("alignment");
    try js.write(style.alignment);
    try js.objectField("margin_l");
    try js.write(style.margin_left);
    try js.objectField("margin_r");
    try js.write(style.margin_right);
    try js.objectField("margin_v");
    try js.write(style.margin_vertical);
    try js.objectField("encoding");
    try js.write(style.encoding);
    try js.endObject();
}

/// Writes 0-based indexes as a 1-based array.
pub fn writeIndexes(js: *std.json.Stringify, indexes: []const usize) Io.Writer.Error!void {
    try js.beginArray();
    for (indexes) |index| try js.write(index + 1);
    try js.endArray();
}

const testing = std.testing;

test "event fields" {
    const set = try parseEventFields("index, text,cps");
    try testing.expect(set.contains(.index));
    try testing.expect(set.contains(.text));
    try testing.expect(set.contains(.cps));
    try testing.expect(!set.contains(.start));
    try testing.expectError(error.UnknownField, parseEventFields("index,bogus"));
    try testing.expect((try parseEventFields("all")).contains(.plain));
    try testing.expect(!default_event_fields.contains(.plain));
    try testing.expect(default_event_fields.contains(.note));
}

test "event json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const event = try Event.create(testing.allocator, .{
        .start = 1000,
        .end = 3000,
        .style_name = "Default",
        .text = "{\\i1}Hello{\\i0} world",
    });
    defer event.destroy();

    var aw: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    var fields = EventFields.empty;
    fields.insert(.index);
    fields.insert(.start);
    fields.insert(.plain);
    fields.insert(.cps);
    try writeEvent(arena, &js, .ms, event, 4, fields);
    try testing.expectEqualStrings(
        "{\"index\":5,\"start\":1000,\"plain\":\"Hello world\",\"cps\":5}",
        aw.written(),
    );

    var aw_clock: Io.Writer.Allocating = .init(arena);
    var js_clock: std.json.Stringify = .{ .writer = &aw_clock.writer };
    var start_only = EventFields.empty;
    start_only.insert(.start);
    try writeEvent(arena, &js_clock, .clock, event, 0, start_only);
    try testing.expectEqualStrings("{\"start\":\"00:00:01.000\"}", aw_clock.written());
}
