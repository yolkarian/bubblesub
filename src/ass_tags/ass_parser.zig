//! ASS line parser (port of `ass_tag_parser/ass_parser.py`).
//!
//! An ASS dialogue line is split into [`Item`]s: plain text runs (`AssText`),
//! override-tag blocks (a `list_opening` item, the tags/comments, a
//! `list_ending` item) and the tags themselves. Drawing data after a `\p<n>`
//! tag with `n > 0` is parsed as draw commands and attached to that tag.
//!
//! The port follows the Python implementation statement by statement,
//! including its quirks: a `\` that starts an unknown tag aborts the parse; the
//! escapes `\N`, `\n`, `\h`, `\\` inside a tag block become comments whose meta
//! is shifted by two characters (a bug in the original); empty arguments parse
//! as `None`; `\q` without an argument is an error because Python tests
//! `value not in range(4)`; and a drawing tag nested inside `\t(…)` still
//! captures the drawing text that follows the block.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ass_struct = @import("ass_struct.zig");
const draw_parser = @import("draw_parser.zig");
const errors = @import("errors.zig");
const io = @import("io.zig");
const numbers = @import("numbers.zig");

const Diagnostic = errors.Diagnostic;
const Error = errors.Error;
const Item = ass_struct.Item;
const Meta = ass_struct.Meta;
const Reader = io.Reader;

/// Parse context (Python's `_ParseContext`).
const Context = struct {
    reader: Reader,
    /// A `\p<n>` tag (n > 0) is waiting for the drawing block that follows it.
    /// Python stores the tag object; the port remembers that such a tag exists
    /// and patches the last matching item when the block is reached, because
    /// tag lists are reallocated while they are being built.
    pending_draw: bool = false,
};

/// Arguments of a complex tag: the text of one comma separated argument plus
/// the global offset where it starts.
const Arg = struct { text: []const u8, start: usize };

/// Maximum number of complex arguments the parser keeps. Python accepts any
/// count and then rejects it through `valid_counts`; the parser needs enough
/// slots to still report the right "got N" for the counts it accepts.
const max_args = 16;

// ---------------------------------------------------------------------------
// argument helpers
// ---------------------------------------------------------------------------

/// `_single_arg`.
fn singleArg(ctx: *Context, tag: []const u8) Error!?[]const u8 {
    if (ctx.reader.peekIs('(')) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} doesn't take complex arguments", .{tag});
    }
    const start = ctx.reader.pos;
    while (!ctx.reader.eof() and !isSingleArgTerminator(ctx.reader.peek(1))) {
        ctx.reader.skip(1);
    }
    const arg = ctx.reader.text[start..ctx.reader.pos];
    if (arg.len == 0) return null;
    return arg;
}

/// `ctx.io.peek(1) not in r"\()"` — Python's `"" in "\()"` is true.
fn isSingleArgTerminator(ch: []const u8) bool {
    if (ch.len == 0) return true;
    return ch[0] == '\\' or ch[0] == '(' or ch[0] == ')';
}

/// `_complex_args`: parenthesised, comma separated arguments.
///
/// The arguments are contiguous runs of the reader text, so they are returned
/// as slices (no copying, unlike Python's string concatenation).
fn complexArgs(
    ctx: *Context,
    tag: []const u8,
    valid_counts: []const usize,
    args: *[max_args]Arg,
    count: *usize,
) Error!void {
    if (!std.mem.eql(u8, ctx.reader.read(1), "(")) {
        return ctx.reader.fail(.bad_ass_tag_argument, "expected brace", .{});
    }

    var brackets: usize = 1;
    var arg_start = ctx.reader.globalPos();
    var arg_start_local = ctx.reader.pos;
    count.* = 0;
    while (brackets > 0) {
        const pos_before = ctx.reader.pos;
        const ch = ctx.reader.read(1);
        if (ch.len == 0) {
            // At EOF Python's `char` is `""`, and `"" in "{}"` is true, so the
            // curly brace branch fires instead of the EOF one.
            return ctx.reader.fail(.unexpected_curly_brace, "unexpected curly brace", .{});
        }
        const c = ch[0];
        if (c == '(') {
            brackets += 1;
        } else if (c == ')') {
            brackets -= 1;
            if (brackets == 0) {
                pushArg(args, count, arg_start, ctx.reader.text[arg_start_local..pos_before]);
                break;
            }
        } else if (c == ',') {
            if (brackets == 1) {
                pushArg(args, count, arg_start, ctx.reader.text[arg_start_local..pos_before]);
                arg_start = ctx.reader.globalPos();
                arg_start_local = ctx.reader.pos;
            }
        } else if (c == '{' or c == '}') {
            return ctx.reader.fail(.unexpected_curly_brace, "unexpected curly brace", .{});
        } else if (ctx.reader.eof()) {
            return ctx.reader.fail(.bad_ass_tag_argument, "unterminated brace", .{});
        }
    }

    if (!containsCount(valid_counts, count.*)) {
        var msg_buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&msg_buf);
        w.print("{s} takes ", .{tag}) catch {};
        for (valid_counts, 0..) |valid, i| {
            if (i != 0) w.writeAll(" or ") catch {};
            w.print("{d}", .{valid}) catch {};
        }
        w.print(" arguments (got {d})", .{count.*}) catch {};
        return errors.failText(ctx.reader.diag, .bad_ass_tag_argument, ctx.reader.globalPos(), w.buffered());
    }
}

fn containsCount(counts: []const usize, count: usize) bool {
    for (counts) |c| if (c == count) return true;
    return false;
}

fn pushArg(args: *[max_args]Arg, count: *usize, start: usize, text: []const u8) void {
    if (count.* < args.len) args[count.*] = .{ .text = text, .start = start };
    count.* += 1;
}

/// Parses argument `index` with Python's `float()`; a `ValueError` escapes as
/// `error.InvalidNumber` (Python does not catch it for complex arguments).
fn argFloat(args: *const [max_args]Arg, index: usize) Error!f64 {
    return numbers.parseFloat(args[index].text) catch errors.failNumber();
}

fn argInt(args: *const [max_args]Arg, index: usize) Error!numbers.Int {
    return numbers.parseInt(args[index].text) catch errors.failNumber();
}

/// `_bool_arg`.
fn boolArg(ctx: *Context, tag: []const u8) Error!?bool {
    const text = (try singleArg(ctx, tag)) orelse return null;
    if (std.mem.eql(u8, text, "0")) return false;
    if (std.mem.eql(u8, text, "1")) return true;
    return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires a boolean", .{tag});
}

/// `_int_arg`.
fn intArg(ctx: *Context, tag: []const u8) Error!?i64 {
    const text = (try singleArg(ctx, tag)) orelse return null;
    const value = numbers.parseInt(text) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires an integer", .{tag});
    return value.value;
}

/// `_positive_int_arg`.
fn positiveIntArg(ctx: *Context, tag: []const u8) Error!?i64 {
    const value = (try intArg(ctx, tag)) orelse return null;
    if (value < 0) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive integers", .{tag});
    }
    return value;
}

/// `_float_arg`.
fn floatArg(ctx: *Context, tag: []const u8) Error!?f64 {
    const text = (try singleArg(ctx, tag)) orelse return null;
    return numbers.parseFloat(text) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires a decimal", .{tag});
}

/// `_positive_float_arg`.
fn positiveFloatArg(ctx: *Context, tag: []const u8) Error!?f64 {
    const value = (try floatArg(ctx, tag)) orelse return null;
    if (value < 0) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive decimals", .{tag});
    }
    return value;
}

// ---------------------------------------------------------------------------
// individual tags
// ---------------------------------------------------------------------------

/// `_pos_args` (`\pos`, `\org`).
fn posArgs(ctx: *Context, tag: []const u8) Error!Item {
    var args: [max_args]Arg = undefined;
    var count: usize = 0;
    try complexArgs(ctx, tag, &.{2}, &args, &count);
    const x = argFloat(&args, 0) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only decimal arguments", .{tag});
    const y = argFloat(&args, 1) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only decimal arguments", .{tag});
    if (std.mem.eql(u8, tag, "\\pos")) return .{ .position = .{ .x = x, .y = y } };
    return .{ .rotation_origin = .{ .x = x, .y = y } };
}

/// `_move_args`.
fn moveArgs(ctx: *Context, tag: []const u8) Error!Item {
    var args: [max_args]Arg = undefined;
    var count: usize = 0;
    try complexArgs(ctx, tag, &.{ 4, 6 }, &args, &count);

    const x1 = argFloat(&args, 0) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal coordinates", .{tag});
    const y1 = argFloat(&args, 1) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal coordinates", .{tag});
    const x2 = argFloat(&args, 2) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal coordinates", .{tag});
    const y2 = argFloat(&args, 3) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal coordinates", .{tag});

    var time1: ?f64 = null;
    var time2: ?f64 = null;
    if (count == 6) {
        const t1 = argFloat(&args, 4) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
        const t2 = argFloat(&args, 5) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
        if (t1 < 0 or t2 < 0) {
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive times", .{tag});
        }
        time1 = t1;
        time2 = t2;
    }

    return .{ .move = .{ .x1 = x1, .y1 = y1, .x2 = x2, .y2 = y2, .time1 = time1, .time2 = time2 } };
}

/// `_fade_simple_args`.
fn fadeSimpleArgs(ctx: *Context, tag: []const u8) Error!Item {
    var args: [max_args]Arg = undefined;
    var count: usize = 0;
    try complexArgs(ctx, tag, &.{2}, &args, &count);

    const t1 = argFloat(&args, 0) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    const t2 = argFloat(&args, 1) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    if (t1 < 0 or t2 < 0) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive times", .{tag});
    }
    return .{ .fade = .{ .time1 = t1, .time2 = t2 } };
}

/// `_fade_complex_args`.
fn fadeComplexArgs(ctx: *Context, tag: []const u8) Error!Item {
    var args: [max_args]Arg = undefined;
    var count: usize = 0;
    try complexArgs(ctx, tag, &.{7}, &args, &count);

    const a1 = (argInt(&args, 0) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires integer alpha values", .{tag})).value;
    const a2 = (argInt(&args, 1) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires integer alpha values", .{tag})).value;
    const a3 = (argInt(&args, 2) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires integer alpha values", .{tag})).value;
    if (a1 < 0 or a2 < 0 or a3 < 0) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive alpha values", .{tag});
    }

    const t1 = argFloat(&args, 3) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    const t2 = argFloat(&args, 4) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    const t3 = argFloat(&args, 5) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    const t4 = argFloat(&args, 6) catch
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    if (t1 < 0 or t2 < 0 or t3 < 0 or t4 < 0) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive times", .{tag});
    }

    return .{ .fade_complex = .{
        .alpha1 = a1,
        .alpha2 = a2,
        .alpha3 = a3,
        .time1 = t1,
        .time2 = t2,
        .time3 = t3,
        .time4 = t4,
    } };
}

/// `_bold_arg`.
fn boldArgs(ctx: *Context, tag: []const u8) Error!Item {
    const weight = try positiveIntArg(ctx, tag);
    const enabled: ?bool = if (weight) |w| w != 0 else null;
    const out_weight: ?i64 = if (weight) |w| (if (w == 0 or w == 1) null else w) else null;
    return .{ .bold = .{ .enabled = enabled, .weight = out_weight } };
}

/// `_alignment_arg`.
fn alignmentArgs(ctx: *Context, tag: []const u8) Error!Item {
    const value = try positiveIntArg(ctx, tag);
    const legacy = std.mem.eql(u8, tag, "\\a");
    if (value == null) return .{ .alignment = .{ .alignment = null, .legacy = legacy } };
    var alignment = value.?;
    if (legacy) {
        switch (alignment) {
            1, 2, 3 => {},
            5, 6, 7 => alignment -= 1,
            9, 10, 11 => alignment -= 2,
            else => return ctx.reader.fail(.bad_ass_tag_argument, "{s} expects 1-3, 5-7 or 9-11", .{tag}),
        }
    } else if (alignment < 1 or alignment > 9) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} expects 1-9", .{tag});
    }
    return .{ .alignment = .{ .alignment = alignment, .legacy = legacy } };
}

/// `_color_arg`.
fn colorArgs(ctx: *Context, tag: []const u8) Error!Item {
    const start = ctx.reader.globalPos();
    const arg = try singleArg(ctx, tag);
    var sub = Reader.init(arg orelse "");
    sub.parent_pos = start;
    sub.global_text = ctx.reader.global_text;
    sub.diag = ctx.reader.diag;

    const short = std.mem.eql(u8, tag, "\\c");
    const target: i64 = if (std.mem.eql(u8, tag, "\\1c"))
        1
    else if (std.mem.eql(u8, tag, "\\2c"))
        2
    else if (std.mem.eql(u8, tag, "\\3c"))
        3
    else if (std.mem.eql(u8, tag, "\\4c"))
        4
    else
        1;

    if (sub.eof()) {
        return .{ .color = .{ .red = null, .green = null, .blue = null, .target = target, .short = short } };
    }
    if (!std.mem.eql(u8, sub.read(1), "&")) {
        return sub.fail(.bad_ass_tag_argument, "expected ampersand", .{});
    }
    if (!std.mem.eql(u8, sub.read(1), "H")) {
        return sub.fail(.bad_ass_tag_argument, "expected uppercase H", .{});
    }
    var rgb: [3]i64 = .{ 0, 0, 0 };
    for (&rgb) |*component| {
        component.* = (numbers.parseHex(sub.read(2)) catch
            return sub.fail(.bad_ass_tag_argument, "expected hexadecimal number", .{})).value;
    }
    if (!std.mem.eql(u8, sub.read(1), "&")) {
        return sub.fail(.bad_ass_tag_argument, "expected ampersand", .{});
    }
    if (!sub.eof()) {
        return sub.fail(.bad_ass_tag_argument, "extra data", .{});
    }
    return .{ .color = .{ .red = rgb[2], .green = rgb[1], .blue = rgb[0], .target = target, .short = short } };
}

/// `_alpha_arg`.
fn alphaArgs(ctx: *Context, tag: []const u8) Error!Item {
    const start = ctx.reader.globalPos();
    const arg = try singleArg(ctx, tag);
    var sub = Reader.init(arg orelse "");
    sub.parent_pos = start;
    sub.global_text = ctx.reader.global_text;
    sub.diag = ctx.reader.diag;

    const target: i64 = if (std.mem.eql(u8, tag, "\\1a"))
        1
    else if (std.mem.eql(u8, tag, "\\2a"))
        2
    else if (std.mem.eql(u8, tag, "\\3a"))
        3
    else if (std.mem.eql(u8, tag, "\\4a"))
        4
    else
        0;

    if (!sub.peekIs('&')) {
        return .{ .alpha = .{ .value = null, .target = target } };
    }
    sub.skip(1);
    if (!std.mem.eql(u8, sub.read(1), "H")) {
        return sub.fail(.bad_ass_tag_argument, "expected uppercase H", .{});
    }
    const value = (numbers.parseHex(sub.read(2)) catch
        return sub.fail(.bad_ass_tag_argument, "expected hexadecimal number", .{})).value;
    if (!std.mem.eql(u8, sub.read(1), "&")) {
        return sub.fail(.bad_ass_tag_argument, "expected ampersand", .{});
    }
    if (!sub.eof()) {
        return sub.fail(.bad_ass_tag_argument, "extra data", .{});
    }
    return .{ .alpha = .{ .value = value, .target = target } };
}

/// `_karaoke_arg`.
fn karaokeArgs(ctx: *Context, tag: []const u8, karaoke_type: i64) Error!Item {
    const value = (try positiveFloatArg(ctx, tag)) orelse
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires an argument", .{tag});
    return .{ .karaoke = .{ .duration = value * 10, .karaoke_type = karaoke_type } };
}

/// `_wrap_style_arg`. Python checks `value not in range(4)`, which is also true
/// for a missing argument.
fn wrapStyleArgs(ctx: *Context, tag: []const u8) Error!Item {
    const value = try positiveIntArg(ctx, tag);
    if (value == null or value.? < 0 or value.? > 3) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} expects 0, 1, 2 or 3", .{tag});
    }
    return .{ .wrap_style = .{ .style = value.? } };
}

/// `_animation_args`; needs `parseAssTags` which is defined below.
fn animationArgs(gpa: Allocator, ctx: *Context, tag: []const u8) Error!Item {
    var args: [max_args]Arg = undefined;
    var count: usize = 0;
    try complexArgs(ctx, tag, &.{ 1, 2, 3, 4 }, &args, &count);

    var acceleration_arg: ?[]const u8 = null;
    var time1_arg: ?[]const u8 = null;
    var time2_arg: ?[]const u8 = null;
    var tags_arg: []const u8 = "";
    var tags_start: usize = 0;
    if (count == 1) {
        tags_arg = args[0].text;
        tags_start = args[0].start;
    } else if (count == 2) {
        acceleration_arg = args[0].text;
        tags_arg = args[1].text;
        tags_start = args[1].start;
    } else if (count == 3) {
        time1_arg = args[0].text;
        time2_arg = args[1].text;
        tags_arg = args[2].text;
        tags_start = args[2].start;
    } else {
        time1_arg = args[0].text;
        time2_arg = args[1].text;
        acceleration_arg = args[2].text;
        tags_arg = args[3].text;
        tags_start = args[3].start;
    }

    var acceleration: ?f64 = null;
    if (acceleration_arg) |text| {
        acceleration = numbers.parseFloat(text) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal acceleration value", .{tag});
    }
    if (acceleration) |value| {
        if (value < 0) {
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive acceleration value", .{tag});
        }
    }

    var time1: ?f64 = null;
    var time2: ?f64 = null;
    if (time1_arg) |text| {
        time1 = numbers.parseFloat(text) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    }
    if (time2_arg) |text| {
        time2 = numbers.parseFloat(text) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} requires decimal times", .{tag});
    }
    if ((time1 != null and time1.? < 0) or (time2 != null and time2.? < 0)) {
        return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only positive times", .{tag});
    }

    // Re-parse the animation body as a tag list.
    const old_reader = ctx.reader;
    defer ctx.reader = old_reader;
    ctx.reader = .{
        .text = tags_arg,
        .parent_pos = tags_start,
        .global_text = old_reader.global_text,
        .diag = old_reader.diag,
    };
    var tags: std.ArrayList(Item) = .empty;
    errdefer {
        freeItemsPartial(gpa, tags.items);
        tags.deinit(gpa);
    }
    try parseAssTags(gpa, ctx, &tags);

    return .{ .animation = .{
        .tags = try tags.toOwnedSlice(gpa),
        .time1 = time1,
        .time2 = time2,
        .acceleration = acceleration,
    } };
}

// ---------------------------------------------------------------------------
// tag dispatch table (Python's `_PARSING_MAP`, order matters)
// ---------------------------------------------------------------------------

const Handler = enum {
    positive_float,
    float,
    pos,
    rotation_origin,
    move,
    fade_complex,
    fade_simple,
    z_rotation_long,
    z_rotation_short,
    single,
    positive_int,
    bool,
    bold,
    karaoke_kf,
    karaoke_ko,
    karaoke_k,
    karaoke_upper_k,
    wrap_style,
    alpha,
    color,
    alignment,
    baseline_offset,
    draw,
    animation,
};

const TagSpec = struct {
    prefix: []const u8,
    handler: Handler,
    variant: []const u8,
};

const parsing_map = [_]TagSpec{
    .{ .prefix = "\\bord", .handler = .positive_float, .variant = "border" },
    .{ .prefix = "\\xbord", .handler = .positive_float, .variant = "x_border" },
    .{ .prefix = "\\ybord", .handler = .positive_float, .variant = "y_border" },
    .{ .prefix = "\\shad", .handler = .positive_float, .variant = "shadow" },
    .{ .prefix = "\\xshad", .handler = .positive_float, .variant = "x_shadow" },
    .{ .prefix = "\\yshad", .handler = .positive_float, .variant = "y_shadow" },
    .{ .prefix = "\\fsp", .handler = .float, .variant = "letter_spacing" },
    .{ .prefix = "\\fax", .handler = .float, .variant = "x_shear" },
    .{ .prefix = "\\fay", .handler = .float, .variant = "y_shear" },
    .{ .prefix = "\\pos", .handler = .pos, .variant = "position" },
    .{ .prefix = "\\org", .handler = .rotation_origin, .variant = "rotation_origin" },
    .{ .prefix = "\\move", .handler = .move, .variant = "move" },
    .{ .prefix = "\\fade", .handler = .fade_complex, .variant = "fade_complex" },
    .{ .prefix = "\\fad", .handler = .fade_simple, .variant = "fade" },
    .{ .prefix = "\\frx", .handler = .float, .variant = "x_rotation" },
    .{ .prefix = "\\fry", .handler = .float, .variant = "y_rotation" },
    .{ .prefix = "\\frz", .handler = .z_rotation_long, .variant = "z_rotation" },
    .{ .prefix = "\\fr", .handler = .z_rotation_short, .variant = "z_rotation" },
    .{ .prefix = "\\fn", .handler = .single, .variant = "font_name" },
    .{ .prefix = "\\fscx", .handler = .positive_float, .variant = "font_x_scale" },
    .{ .prefix = "\\fscy", .handler = .positive_float, .variant = "font_y_scale" },
    .{ .prefix = "\\fs", .handler = .positive_float, .variant = "font_size" },
    .{ .prefix = "\\fe", .handler = .positive_int, .variant = "font_encoding" },
    .{ .prefix = "\\blur", .handler = .positive_float, .variant = "blur_edges_gauss" },
    .{ .prefix = "\\be", .handler = .positive_float, .variant = "blur_edges" },
    .{ .prefix = "\\i", .handler = .bool, .variant = "italic" },
    .{ .prefix = "\\u", .handler = .bool, .variant = "underline" },
    .{ .prefix = "\\s", .handler = .bool, .variant = "strikeout" },
    .{ .prefix = "\\b", .handler = .bold, .variant = "bold" },
    .{ .prefix = "\\kf", .handler = .karaoke_kf, .variant = "karaoke" },
    .{ .prefix = "\\ko", .handler = .karaoke_ko, .variant = "karaoke" },
    .{ .prefix = "\\k", .handler = .karaoke_k, .variant = "karaoke" },
    .{ .prefix = "\\K", .handler = .karaoke_upper_k, .variant = "karaoke" },
    .{ .prefix = "\\q", .handler = .wrap_style, .variant = "wrap_style" },
    .{ .prefix = "\\r", .handler = .single, .variant = "reset_style" },
    .{ .prefix = "\\alpha", .handler = .alpha, .variant = "alpha" },
    .{ .prefix = "\\1a", .handler = .alpha, .variant = "alpha" },
    .{ .prefix = "\\2a", .handler = .alpha, .variant = "alpha" },
    .{ .prefix = "\\3a", .handler = .alpha, .variant = "alpha" },
    .{ .prefix = "\\4a", .handler = .alpha, .variant = "alpha" },
    .{ .prefix = "\\1c", .handler = .color, .variant = "color" },
    .{ .prefix = "\\2c", .handler = .color, .variant = "color" },
    .{ .prefix = "\\3c", .handler = .color, .variant = "color" },
    .{ .prefix = "\\4c", .handler = .color, .variant = "color" },
    .{ .prefix = "\\c", .handler = .color, .variant = "color" },
    .{ .prefix = "\\an", .handler = .alignment, .variant = "alignment" },
    .{ .prefix = "\\a", .handler = .alignment, .variant = "alignment" },
    .{ .prefix = "\\pbo", .handler = .baseline_offset, .variant = "baseline_offset" },
    .{ .prefix = "\\p", .handler = .draw, .variant = "draw" },
    .{ .prefix = "\\t", .handler = .animation, .variant = "animation" },
};

// ---------------------------------------------------------------------------
// tag parsing
// ---------------------------------------------------------------------------

/// `_parse_ass_tag`.
fn parseAssTag(gpa: Allocator, ctx: *Context) Error!Item {
    const start = ctx.reader.globalPos();

    for ([_][]const u8{ "\\clip", "\\iclip" }) |prefix| {
        if (!std.mem.eql(u8, ctx.reader.peek(prefix.len), prefix)) continue;
        ctx.reader.skip(prefix.len);
        const inverse = std.mem.eql(u8, prefix, "\\iclip");
        var args: [max_args]Arg = undefined;
        var count: usize = 0;
        try complexArgs(ctx, prefix, &.{ 1, 2, 4 }, &args, &count);

        if (count == 1) {
            // Python parses the drawing text here; the tag keeps the result but
            // no meta (the base class default `None`).
            const parsed = try draw_parser.parse(gpa, args[0].text, ctx.reader.diag);
            return .{ .clip_vector = .{ .scale = null, .path = parsed, .inverse = inverse } };
        }

        if (count == 2) {
            const scale = numbers.parseInt(args[0].text) catch
                return ctx.reader.fail(.bad_ass_tag_argument, "{s} scale must be integer", .{prefix});
            if (scale.value < 0) {
                return ctx.reader.fail(.bad_ass_tag_argument, "{s} scale must be positive integer", .{prefix});
            }
            const parsed = try draw_parser.parse(gpa, args[1].text, ctx.reader.diag);
            return .{ .clip_vector = .{ .scale = scale.value, .path = parsed, .inverse = inverse } };
        }

        // count == 4
        const x1 = argFloat(&args, 0) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only decimal coordinates", .{prefix});
        const y1 = argFloat(&args, 1) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only decimal coordinates", .{prefix});
        const x2 = argFloat(&args, 2) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only decimal coordinates", .{prefix});
        const y2 = argFloat(&args, 3) catch
            return ctx.reader.fail(.bad_ass_tag_argument, "{s} takes only decimal coordinates", .{prefix});
        return .{ .clip_rectangle = .{ .x1 = x1, .y1 = y1, .x2 = x2, .y2 = y2, .inverse = inverse } };
    }

    for (parsing_map) |spec| {
        if (!std.mem.eql(u8, ctx.reader.peek(spec.prefix.len), spec.prefix)) continue;
        ctx.reader.skip(spec.prefix.len);
        const tag = spec.prefix;
        var ret: Item = switch (spec.handler) {
            .positive_float, .float => blk: {
                const value = if (spec.handler == .positive_float)
                    try positiveFloatArg(ctx, tag)
                else
                    try floatArg(ctx, tag);
                break :blk makeFloatTag(spec.variant, value);
            },
            .pos, .rotation_origin => try posArgs(ctx, tag),
            .move => try moveArgs(ctx, tag),
            .fade_complex => try fadeComplexArgs(ctx, tag),
            .fade_simple => try fadeSimpleArgs(ctx, tag),
            .z_rotation_long, .z_rotation_short => blk: {
                const value = try floatArg(ctx, tag);
                break :blk .{ .z_rotation = .{ .angle = value, .short = spec.handler == .z_rotation_short } };
            },
            .single => blk: {
                const value = try singleArg(ctx, tag);
                break :blk switch (spec.variant[0]) {
                    'f' => .{ .font_name = .{ .name = value } },
                    else => .{ .reset_style = .{ .style = value } },
                };
            },
            .positive_int => blk: {
                const value = try positiveIntArg(ctx, tag);
                break :blk .{ .font_encoding = .{ .encoding = value } };
            },
            .bool => blk: {
                const value = try boolArg(ctx, tag);
                break :blk switch (spec.variant[0]) {
                    'i' => .{ .italic = .{ .enabled = value } },
                    'u' => .{ .underline = .{ .enabled = value } },
                    else => .{ .strikeout = .{ .enabled = value } },
                };
            },
            .bold => try boldArgs(ctx, tag),
            .karaoke_kf, .karaoke_ko, .karaoke_k, .karaoke_upper_k => blk: {
                const karaoke_type: i64 = switch (spec.handler) {
                    .karaoke_k => 1,
                    .karaoke_upper_k => 2,
                    .karaoke_kf => 3,
                    else => 4,
                };
                break :blk try karaokeArgs(ctx, tag, karaoke_type);
            },
            .wrap_style => try wrapStyleArgs(ctx, tag),
            .alpha => try alphaArgs(ctx, tag),
            .color => try colorArgs(ctx, tag),
            .alignment => try alignmentArgs(ctx, tag),
            .baseline_offset => blk: {
                const value = try floatArg(ctx, tag);
                break :blk .{ .baseline_offset = .{ .y = value } };
            },
            .draw => blk: {
                const value = try positiveIntArg(ctx, tag);
                break :blk .{ .draw = .{ .scale = value, .path = &.{} } };
            },
            .animation => try animationArgs(gpa, ctx, tag),
        };

        ret.metaPtr().* = .{
            .start = start,
            .end = ctx.reader.globalPos(),
            .text = ctx.reader.global_text[start..ctx.reader.globalPos()],
        };

        switch (ret) {
            .draw => |draw| {
                if (draw.scale != null and draw.scale.? > 0) ctx.pending_draw = true;
            },
            else => {},
        }
        return ret;
    }

    return ctx.reader.fail(.unknown_tag, "unrecognized tag", .{});
}

/// Builds the single-optional-float tags (`\bord`, `\fs`, …).
fn makeFloatTag(variant: []const u8, value: ?f64) Item {
    if (std.mem.eql(u8, variant, "border")) return .{ .border = .{ .size = value } };
    if (std.mem.eql(u8, variant, "x_border")) return .{ .x_border = .{ .size = value } };
    if (std.mem.eql(u8, variant, "y_border")) return .{ .y_border = .{ .size = value } };
    if (std.mem.eql(u8, variant, "shadow")) return .{ .shadow = .{ .size = value } };
    if (std.mem.eql(u8, variant, "x_shadow")) return .{ .x_shadow = .{ .size = value } };
    if (std.mem.eql(u8, variant, "y_shadow")) return .{ .y_shadow = .{ .size = value } };
    if (std.mem.eql(u8, variant, "letter_spacing")) return .{ .letter_spacing = .{ .spacing = value } };
    if (std.mem.eql(u8, variant, "x_shear")) return .{ .x_shear = .{ .value = value } };
    if (std.mem.eql(u8, variant, "y_shear")) return .{ .y_shear = .{ .value = value } };
    if (std.mem.eql(u8, variant, "x_rotation")) return .{ .x_rotation = .{ .angle = value } };
    if (std.mem.eql(u8, variant, "y_rotation")) return .{ .y_rotation = .{ .angle = value } };
    if (std.mem.eql(u8, variant, "font_x_scale")) return .{ .font_x_scale = .{ .scale = value } };
    if (std.mem.eql(u8, variant, "font_y_scale")) return .{ .font_y_scale = .{ .scale = value } };
    if (std.mem.eql(u8, variant, "font_size")) return .{ .font_size = .{ .size = value } };
    if (std.mem.eql(u8, variant, "blur_edges_gauss")) return .{ .blur_edges_gauss = .{ .weight = value } };
    if (std.mem.eql(u8, variant, "blur_edges")) return .{ .blur_edges = .{ .times = value } };
    unreachable;
}

// ---------------------------------------------------------------------------
// tag lists
// ---------------------------------------------------------------------------

/// Allocates an owned copy of a comment's text (comments are the only items
/// whose text is not a slice of the input: they get concatenated by
/// `_merge_comments`).
fn makeComment(gpa: Allocator, text: []const u8, meta: Meta) Error!Item {
    return .{ .comment = .{ .meta = meta, .text = try gpa.dupe(u8, text) } };
}

/// `_parse_ass_tags`.
fn parseAssTags(gpa: Allocator, ctx: *Context, out: *std.ArrayList(Item)) Error!void {
    while (!ctx.reader.eof()) {
        if (ctx.reader.peekIs('\\')) {
            const two = ctx.reader.peek(2);
            if (std.mem.eql(u8, two, "\\N") or std.mem.eql(u8, two, "\\n") or
                std.mem.eql(u8, two, "\\h") or std.mem.eql(u8, two, "\\\\"))
            {
                const text = ctx.reader.read(2);
                const after = ctx.reader.globalPos();
                // Python: `Meta(ctx.io.global_pos, ctx.io.global_pos + 2, …)`
                // using the position *after* the read — reproduced verbatim.
                try out.append(gpa, try makeComment(gpa, text, .{
                    .start = after,
                    .end = after + 2,
                    .text = text,
                }));
            } else {
                try out.append(gpa, try parseAssTag(gpa, ctx));
            }
        } else {
            const start = ctx.reader.globalPos();
            while (!ctx.reader.eof() and !ctx.reader.peekIs('\\')) ctx.reader.skip(1);
            const end = ctx.reader.globalPos();
            const text = ctx.reader.global_text[start..end];
            try out.append(gpa, try makeComment(gpa, text, .{ .start = start, .end = end, .text = text }));
        }
    }
}

/// `_merge_comments`: adjacent comments collapse into one item covering both.
fn mergeComments(gpa: Allocator, out: *std.ArrayList(Item)) Error!void {
    if (out.items.len == 0) return;
    var write: usize = 1;
    var read: usize = 1;
    while (read < out.items.len) : (read += 1) {
        const cur = out.items[read];
        var merged = false;
        if (write > 0) {
            const prev_is_comment = std.meta.activeTag(out.items[write - 1]) == .comment;
            const cur_is_comment = std.meta.activeTag(cur) == .comment;
            if (prev_is_comment and cur_is_comment) {
                const prev = &out.items[write - 1];
                const prev_text = prev.comment.text;
                const prev_start = prev.comment.meta.?.start;
                const cur_end = cur.comment.meta.?.end;
                const joined = try std.mem.concat(gpa, u8, &.{ prev_text, cur.comment.text });
                gpa.free(prev_text);
                gpa.free(cur.comment.text);
                prev.* = .{ .comment = .{
                    .meta = .{ .start = prev_start, .end = cur_end, .text = joined },
                    .text = joined,
                } };
                merged = true;
            }
        }
        if (!merged) {
            out.items[write] = cur;
            write += 1;
        }
    }
    out.shrinkRetainingCapacity(write);
}

// ---------------------------------------------------------------------------
// whole line
// ---------------------------------------------------------------------------

/// `_parse_ass`.
fn parseAss(gpa: Allocator, ctx: *Context, out: *std.ArrayList(Item)) Error!void {
    while (!ctx.reader.eof()) {
        const start = ctx.reader.pos;
        if (ctx.reader.peekIs('{')) {
            ctx.reader.skip(1);
            var end: usize = 0;
            while (true) {
                if (ctx.reader.eof()) {
                    return ctx.reader.fail(.unterminated_curly_brace, "unterminated curly brace", .{});
                }
                if (ctx.reader.peekIs('{')) {
                    return ctx.reader.fail(.unexpected_curly_brace, "unexpected curly brace", .{});
                }
                if (ctx.reader.peekIs('}')) {
                    ctx.reader.skip(1);
                    end = ctx.reader.pos;
                    break;
                }
                ctx.reader.skip(1);
            }
            const open = start + 1;

            try out.append(gpa, .{ .list_opening = .{ .meta = .{
                .start = start,
                .end = open,
                .text = ctx.reader.text[start..open],
            } } });

            const old_reader = ctx.reader;
            defer ctx.reader = old_reader;
            var tags: std.ArrayList(Item) = .empty;
            defer tags.deinit(gpa);
            errdefer freeItemsPartial(gpa, tags.items);
            ctx.reader = old_reader.divide(open, end - 1);
            try parseAssTags(gpa, ctx, &tags);
            ctx.reader = old_reader;
            try mergeComments(gpa, &tags);
            try out.appendSlice(gpa, tags.items);

            try out.append(gpa, .{ .list_ending = .{ .meta = .{
                .start = end - 1,
                .end = end,
                .text = ctx.reader.text[end - 1 .. end],
            } } });
        } else {
            while (!ctx.reader.eof()) {
                if (ctx.reader.peekIs('{')) break;
                if (ctx.reader.peekIs('}')) {
                    return ctx.reader.fail(.unexpected_curly_brace, "unexpected curly brace", .{});
                }
                ctx.reader.skip(1);
            }
            const end = ctx.reader.pos;
            const text = ctx.reader.text[start..end];
            if (ctx.pending_draw) {
                ctx.pending_draw = false;
                const path = try draw_parser.parse(gpa, text, ctx.reader.diag);
                if (findPendingDraw(out.items)) |item| {
                    ass_struct.freeDrawPath(gpa, item.draw.path);
                    item.draw.path = path;
                } else {
                    ass_struct.freeDrawPath(gpa, path);
                }
            } else {
                try out.append(gpa, .{ .text = .{
                    .meta = .{ .start = start, .end = end, .text = text },
                    .text = text,
                } });
            }
        }
    }
}

/// The item that a pending drawing block belongs to: the last `\p<n>` tag with
/// `n > 0` in document order (Python keeps a pointer to it; later `\p0` tags do
/// not replace it because they do not satisfy `scale > 0`).
fn findPendingDraw(items: []Item) ?*Item {
    var index = items.len;
    while (index > 0) {
        index -= 1;
        switch (items[index]) {
            .draw => |draw| {
                if (draw.scale != null and draw.scale.? > 0) return &items[index];
            },
            .animation => |animation| {
                if (findPendingDraw(@constCast(animation.tags))) |item| return item;
            },
            else => {},
        }
    }
    return null;
}

/// `parse_ass(text)`: parses one ASS line into items.
///
/// Text slices in the result point into `text`, which must outlive the items.
/// Comments own their text (they may be concatenations); release the result
/// with [`ass_struct.freeItems`].
pub fn parse(gpa: Allocator, text: []const u8, diag: ?*Diagnostic) Error![]Item {
    var ctx: Context = .{ .reader = .{ .text = text, .global_text = text, .diag = diag } };
    var out: std.ArrayList(Item) = .empty;
    errdefer {
        freeItemsPartial(gpa, out.items);
        out.deinit(gpa);
    }
    try parseAss(gpa, &ctx, &out);
    return out.toOwnedSlice(gpa);
}

fn freeItemsPartial(gpa: Allocator, items: []const Item) void {
    for (items) |item| {
        switch (item) {
            .comment => |comment| gpa.free(comment.text),
            .draw => |draw| ass_struct.freeDrawPath(gpa, draw.path),
            .clip_vector => |clip| ass_struct.freeDrawPath(gpa, clip.path),
            .animation => |animation| freeItemsPartial(gpa, animation.tags),
            else => {},
        }
    }
}

/// `ass_to_plaintext(text)`: strips ASS tags.
///
/// On a parse error Python falls back to removing every `{…}` group with a
/// regular expression; the port does the same. A `ValueError` from the draw
/// parser is *not* caught by Python and propagates (e.g. `{\p1}m - 2`).
pub fn toPlaintext(gpa: Allocator, text: []const u8) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const maybe_items = parse(gpa, text, null);
    if (maybe_items) |items| {
        defer ass_struct.freeItems(gpa, items);
        for (items) |item| {
            if (item.textOf()) |run| aw.writer.writeAll(run) catch return error.OutOfMemory;
        }
    } else |err| switch (err) {
        error.ParseError => {
            // `re.sub("{[^}]*}", "", text)` — a `{` without a matching `}`
            // does not match the pattern, so it is kept verbatim.
            var pos: usize = 0;
            while (pos < text.len) {
                const open = std.mem.findScalarPos(u8, text, pos, '{');
                const start = open orelse {
                    aw.writer.writeAll(text[pos..]) catch return error.OutOfMemory;
                    break;
                };
                aw.writer.writeAll(text[pos..start]) catch return error.OutOfMemory;
                const close = std.mem.findScalarPos(u8, text, start + 1, '}');
                if (close) |index| {
                    pos = index + 1;
                } else {
                    aw.writer.writeAll(text[start..]) catch return error.OutOfMemory;
                    break;
                }
            }
        },
        else => return err,
    }

    // `.replace("\\h", " ").replace("\\n", " ").replace("\\N", "\n")`, applied
    // in this order (Python's `str.replace` never rescans the replacement, and
    // none of the replacements contains a backslash, so one pass is enough).
    const plain = try aw.toOwnedSlice();
    defer gpa.free(plain);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < plain.len) {
        if (plain.len - pos >= 2 and plain[pos] == '\\') {
            switch (plain[pos + 1]) {
                'h' => {
                    try out.append(gpa, ' ');
                    pos += 2;
                    continue;
                },
                'n' => {
                    try out.append(gpa, ' ');
                    pos += 2;
                    continue;
                },
                'N' => {
                    try out.append(gpa, '\n');
                    pos += 2;
                    continue;
                },
                else => {},
            }
        }
        try out.append(gpa, plain[pos]);
        pos += 1;
    }
    return out.toOwnedSlice(gpa);
}
