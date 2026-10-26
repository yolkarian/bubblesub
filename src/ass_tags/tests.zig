//! Port of the Python test suites:
//! `tests/test_ass_parsing.py`, `tests/test_ass_composing.py`,
//! `tests/test_draw_parsing.py`, `tests/test_draw_composing.py` and
//! `tests/test_module_exports.py` of `ass_tag_parser`, plus
//! `bubblesub/tests/test_ass_util.py`.
//!
//! The Python tests compare whole `parse_ass` results for equality (dataclass
//! equality ignores `meta`), so the port compares item variant + payload for
//! every case. `meta` correctness is covered by dedicated tests.

const std = @import("std");
const testing = std.testing;
const ass_tags = @import("root.zig");

const Item = ass_tags.Item;
const Meta = ass_tags.Meta;

/// Parses `line` and fails the test on error, returning an owned slice.
fn parseOk(line: []const u8) ![]Item {
    var diag: ass_tags.Diagnostic = .{};
    return ass_tags.parse(testing.allocator, line, &diag) catch |err| {
        var buf: [256]u8 = undefined;
        std.debug.print("parse({s}) failed: {s} ({s})\n", .{ line, @errorName(err), diag.fullMessage(&buf) });
        return err;
    };
}

fn expectParseError(line: []const u8, message: []const u8) !void {
    var diag: ass_tags.Diagnostic = .{};
    const result = ass_tags.parse(testing.allocator, line, &diag);
    try testing.expectError(error.ParseError, result);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(message, diag.fullMessage(&buf));
}

fn expectItems(line: []const u8, expected: []const Item) !void {
    const actual = try parseOk(line);
    defer ass_tags.freeItems(testing.allocator, actual);
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual, 0..) |want, got, index| {
        if (std.meta.activeTag(want) != std.meta.activeTag(got)) {
            std.debug.print("{s}: item {d}: expected {s}, got {s}\n", .{
                line, index, want.typeName(), got.typeName(),
            });
            return error.TestExpectedEqual;
        }
        try expectPayload(line, index, want, got);
    }
}

fn expectPayload(line: []const u8, index: usize, want: Item, got: Item) !void {
    switch (want) {
        .comment => |w| try testing.expectEqualStrings(w.text, got.comment.text),
        .text => |w| try testing.expectEqualStrings(w.text, got.text.text),
        .bold => |w| {
            try testing.expectEqual(w.enabled, got.bold.enabled);
            try testing.expectEqual(w.weight, got.bold.weight);
        },
        .italic => |w| try testing.expectEqual(w.enabled, got.italic.enabled),
        .underline => |w| try testing.expectEqual(w.enabled, got.underline.enabled),
        .strikeout => |w| try testing.expectEqual(w.enabled, got.strikeout.enabled),
        .border => |w| try testing.expectEqual(w.size, got.border.size),
        .x_border => |w| try testing.expectEqual(w.size, got.x_border.size),
        .y_border => |w| try testing.expectEqual(w.size, got.y_border.size),
        .shadow => |w| try testing.expectEqual(w.size, got.shadow.size),
        .x_shadow => |w| try testing.expectEqual(w.size, got.x_shadow.size),
        .y_shadow => |w| try testing.expectEqual(w.size, got.y_shadow.size),
        .blur_edges => |w| try testing.expectEqual(w.times, got.blur_edges.times),
        .blur_edges_gauss => |w| try testing.expectEqual(w.weight, got.blur_edges_gauss.weight),
        .font_name => |w| {
            if (w.name) |name| {
                try testing.expectEqualStrings(name, got.font_name.name.?);
            } else try testing.expect(got.font_name.name == null);
        },
        .font_encoding => |w| try testing.expectEqual(w.encoding, got.font_encoding.encoding),
        .font_size => |w| try testing.expectEqual(w.size, got.font_size.size),
        .font_x_scale => |w| try testing.expectEqual(w.scale, got.font_x_scale.scale),
        .font_y_scale => |w| try testing.expectEqual(w.scale, got.font_y_scale.scale),
        .letter_spacing => |w| try testing.expectEqual(w.spacing, got.letter_spacing.spacing),
        .move => |w| {
            try testing.expectEqual(w.x1, got.move.x1);
            try testing.expectEqual(w.y1, got.move.y1);
            try testing.expectEqual(w.x2, got.move.x2);
            try testing.expectEqual(w.y2, got.move.y2);
            try testing.expectEqual(w.time1, got.move.time1);
            try testing.expectEqual(w.time2, got.move.time2);
        },
        .position => |w| {
            try testing.expectEqual(w.x, got.position.x);
            try testing.expectEqual(w.y, got.position.y);
        },
        .rotation_origin => |w| {
            try testing.expectEqual(w.x, got.rotation_origin.x);
            try testing.expectEqual(w.y, got.rotation_origin.y);
        },
        .x_rotation => |w| try testing.expectEqual(w.angle, got.x_rotation.angle),
        .y_rotation => |w| try testing.expectEqual(w.angle, got.y_rotation.angle),
        .z_rotation => |w| {
            try testing.expectEqual(w.angle, got.z_rotation.angle);
            try testing.expectEqual(w.short, got.z_rotation.short);
        },
        .alignment => |w| {
            try testing.expectEqual(w.alignment, got.alignment.alignment);
            try testing.expectEqual(w.legacy, got.alignment.legacy);
        },
        .reset_style => |w| {
            if (w.style) |style| {
                try testing.expectEqualStrings(style, got.reset_style.style.?);
            } else try testing.expect(got.reset_style.style == null);
        },
        .karaoke => |w| {
            try testing.expectEqual(w.duration, got.karaoke.duration);
            try testing.expectEqual(w.karaoke_type, got.karaoke.karaoke_type);
        },
        .color => |w| {
            try testing.expectEqual(w.red, got.color.red);
            try testing.expectEqual(w.green, got.color.green);
            try testing.expectEqual(w.blue, got.color.blue);
            try testing.expectEqual(w.target, got.color.target);
            try testing.expectEqual(w.short, got.color.short);
        },
        .alpha => |w| {
            try testing.expectEqual(w.value, got.alpha.value);
            try testing.expectEqual(w.target, got.alpha.target);
        },
        .wrap_style => |w| try testing.expectEqual(w.style, got.wrap_style.style),
        .fade => |w| {
            try testing.expectEqual(w.time1, got.fade.time1);
            try testing.expectEqual(w.time2, got.fade.time2);
        },
        .fade_complex => |w| {
            try testing.expectEqual(w.alpha1, got.fade_complex.alpha1);
            try testing.expectEqual(w.alpha2, got.fade_complex.alpha2);
            try testing.expectEqual(w.alpha3, got.fade_complex.alpha3);
            try testing.expectEqual(w.time1, got.fade_complex.time1);
            try testing.expectEqual(w.time2, got.fade_complex.time2);
            try testing.expectEqual(w.time3, got.fade_complex.time3);
            try testing.expectEqual(w.time4, got.fade_complex.time4);
        },
        .x_shear => |w| try testing.expectEqual(w.value, got.x_shear.value),
        .y_shear => |w| try testing.expectEqual(w.value, got.y_shear.value),
        .animation => |w| {
            try testing.expectEqual(w.time1, got.animation.time1);
            try testing.expectEqual(w.time2, got.animation.time2);
            try testing.expectEqual(w.acceleration, got.animation.acceleration);
            try testing.expectEqual(w.tags.len, got.animation.tags.len);
            for (w.tags, got.animation.tags, 0..) |want_sub, got_sub, sub_index| {
                if (std.meta.activeTag(want_sub) != std.meta.activeTag(got_sub)) {
                    std.debug.print("{s}: item {d} sub {d}: expected {s}, got {s}\n", .{
                        line, index, sub_index, want_sub.typeName(), got_sub.typeName(),
                    });
                    return error.TestExpectedEqual;
                }
                try expectPayload(line, sub_index, want_sub, got_sub);
            }
        },
        .baseline_offset => |w| try testing.expectEqual(w.y, got.baseline_offset.y),
        .draw => |w| {
            try testing.expectEqual(w.scale, got.draw.scale);
            try expectDrawCommands(w.path, got.draw.path);
        },
        .clip_rectangle => |w| {
            try testing.expectEqual(w.x1, got.clip_rectangle.x1);
            try testing.expectEqual(w.y1, got.clip_rectangle.y1);
            try testing.expectEqual(w.x2, got.clip_rectangle.x2);
            try testing.expectEqual(w.y2, got.clip_rectangle.y2);
            try testing.expectEqual(w.inverse, got.clip_rectangle.inverse);
        },
        .clip_vector => |w| {
            try testing.expectEqual(w.scale, got.clip_vector.scale);
            try testing.expectEqual(w.inverse, got.clip_vector.inverse);
            try expectDrawCommands(w.path, got.clip_vector.path);
        },
        .list_opening => {},
        .list_ending => {},
    }
}

fn expectDrawCommands(want: []const ass_tags.DrawCmd, got: []const ass_tags.DrawCmd) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w.typeName(), g.typeName());
        switch (w) {
            .move => |wm| {
                try testing.expectEqual(wm.close, g.move.close);
                try testing.expectEqual(wm.pos.x, g.move.pos.x);
                try testing.expectEqual(wm.pos.y, g.move.pos.y);
            },
            .line, .spline, .extend_spline => {
                const wp = switch (w) {
                    .line => |c| c.points,
                    .spline => |c| c.points,
                    .extend_spline => |c| c.points,
                    else => unreachable,
                };
                const gp = switch (g) {
                    .line => |c| c.points,
                    .spline => |c| c.points,
                    .extend_spline => |c| c.points,
                    else => unreachable,
                };
                try testing.expectEqual(wp.len, gp.len);
                for (wp, gp) |a, b| {
                    try testing.expectEqual(a.x, b.x);
                    try testing.expectEqual(a.y, b.y);
                }
            },
            .bezier => |wb| {
                for (wb.points, g.bezier.points) |a, b| {
                    try testing.expectEqual(a.x, b.x);
                    try testing.expectEqual(a.y, b.y);
                }
            },
            .close_spline => {},
        }
    }
}

const open = Item{ .list_opening = .{} };
const close = Item{ .list_ending = .{} };
const function = struct {
    fn text(t: []const u8) Item {
        return .{ .text = .{ .text = t } };
    }
    fn comment(t: []const u8) Item {
        return .{ .comment = .{ .text = t } };
    }
    fn move(x: f64, y: f64) ass_tags.DrawCmd {
        return .{ .move = .{ .pos = .{ .x = x, .y = y }, .close = true } };
    }
};

// ---------------------------------------------------------------------------
// test_ass_parsing.py: test_parsing_valid_ass_line
// ---------------------------------------------------------------------------

test "parsing valid ass line" {
    try expectItems("", &.{});
    try expectItems("\\b1", &.{function.text("\\b1")});
    try expectItems("{}", &.{ open, close });
    try expectItems("test", &.{function.text("test")});
    try expectItems("(test)", &.{function.text("(test)")});
    try expectItems("{(test)}", &.{ open, function.comment("(test)"), close });
    try expectItems("{\\b1()}", &.{ open, .{ .bold = .{ .enabled = true } }, function.comment("()"), close });
    try expectItems("{\\b1(}", &.{ open, .{ .bold = .{ .enabled = true } }, function.comment("("), close });
    try expectItems("{\\b1)}", &.{ open, .{ .bold = .{ .enabled = true } }, function.comment(")"), close });
    try expectItems("{\\t(test)}", &.{ open, .{ .animation = .{ .tags = &.{function.comment("test")} } }, close });
    try expectItems("{\\t(test()test)}", &.{ open, .{ .animation = .{ .tags = &.{function.comment("test()test")} } }, close });
    try expectItems("{\\t(\\t(test))}", &.{
        open,
        .{ .animation = .{ .tags = &.{.{ .animation = .{ .tags = &.{function.comment("test")} } }} } },
        close,
    });
    try expectItems("{garbage}", &.{ open, function.comment("garbage"), close });
    try expectItems("{asd\\Nasd}", &.{ open, function.comment("asd\\Nasd"), close });
    try expectItems("{asd\\Nasd\\nasd\\hasd\\\\asd}", &.{ open, function.comment("asd\\Nasd\\nasd\\hasd\\\\asd"), close });
    try expectItems("{\\p2}m 3 4{\\p0}", &.{
        open,
        .{ .draw = .{ .scale = 2, .path = &.{function.move(3, 4)} } },
        close,
        open,
        .{ .draw = .{ .scale = 0 } },
        close,
    });
    try expectItems("{\\an5\\an5}", &.{
        open,
        .{ .alignment = .{ .alignment = 5 } },
        .{ .alignment = .{ .alignment = 5 } },
        close,
    });
    try expectItems("{\\an5}{\\an5}", &.{
        open, .{ .alignment = .{ .alignment = 5 } }, close,
        open, .{ .alignment = .{ .alignment = 5 } }, close,
    });
    try expectItems("abc def{\\an5}ghi jkl{\\an5}123 456", &.{
        function.text("abc def"),
        open,
        .{ .alignment = .{ .alignment = 5 } },
        close,
        function.text("ghi jkl"),
        open,
        .{ .alignment = .{ .alignment = 5 } },
        close,
        function.text("123 456"),
    });
    try expectItems("I am {\\b1}not{\\b0} amused.", &.{
        function.text("I am "),
        open,
        .{ .bold = .{ .enabled = true } },
        close,
        function.text("not"),
        open,
        .{ .bold = .{ .enabled = false } },
        close,
        function.text(" amused."),
    });
    try expectItems("{\\b100}How {\\b300}bold {\\b500}can {\\b700}you {\\b900}get?", &.{
        open,                                             .{ .bold = .{ .enabled = true, .weight = 100 } }, close,
        function.text("How "),                            open,                                             .{ .bold = .{ .enabled = true, .weight = 300 } },
        close,                                            function.text("bold "),                           open,
        .{ .bold = .{ .enabled = true, .weight = 500 } }, close,                                            function.text("can "),
        open,                                             .{ .bold = .{ .enabled = true, .weight = 700 } }, close,
        function.text("you "),                            open,                                             .{ .bold = .{ .enabled = true, .weight = 900 } },
        close,                                            function.text("get?"),
    });
    try expectItems("-Hey\\N{\\rAlternate}-Huh?\\N{\\r}-Who are you?", &.{
        function.text("-Hey\\N"),
        open,
        .{ .reset_style = .{ .style = "Alternate" } },
        close,
        function.text("-Huh?\\N"),
        open,
        .{ .reset_style = .{} },
        close,
        function.text("-Who are you?"),
    });
    try expectItems("{\\1c&HFF0000&\\t(\\1c&H0000FF&)}Hello!", &.{
        open,
        .{ .color = .{ .red = 0, .green = 0, .blue = 255, .target = 1 } },
        .{ .animation = .{ .tags = &.{.{ .color = .{ .red = 255, .green = 0, .blue = 0, .target = 1 } }} } },
        close,
        function.text("Hello!"),
    });
    try expectItems("{\\an5\\t(0,5000,\\frz3600)}Wheee", &.{
        open,
        .{ .alignment = .{ .alignment = 5 } },
        .{ .animation = .{ .tags = &.{.{ .z_rotation = .{ .angle = 3600 } }}, .time1 = 0, .time2 = 5000 } },
        close,
        function.text("Wheee"),
    });
    try expectItems("{\\an5\\t(0,5000,0.5,\\frz3600)}Wheee", &.{
        open,
        .{ .alignment = .{ .alignment = 5 } },
        .{ .animation = .{ .tags = &.{.{ .z_rotation = .{ .angle = 3600 } }}, .time1 = 0, .time2 = 5000, .acceleration = 0.5 } },
        close,
        function.text("Wheee"),
    });
    try expectItems("{\\an5\\fscx0\\fscy0\\t(0,500,\\fscx100\\fscy100)}Boo!", &.{
        open,
        .{ .alignment = .{ .alignment = 5 } },
        .{ .font_x_scale = .{ .scale = 0 } },
        .{ .font_y_scale = .{ .scale = 0 } },
        .{ .animation = .{ .tags = &.{ .{ .font_x_scale = .{ .scale = 100 } }, .{ .font_y_scale = .{ .scale = 100 } } }, .time1 = 0, .time2 = 500 } },
        close,
        function.text("Boo!"),
    });
    try expectItems("{comment\\b1}", &.{
        open,
        function.comment("comment"),
        .{ .bold = .{ .enabled = true } },
        close,
    });
}

// ---------------------------------------------------------------------------
// test_ass_parsing.py: test_parsing_valid_single_tag
// ---------------------------------------------------------------------------

fn expectSingleTag(line: []const u8, tag: Item) !void {
    var items: [3]Item = .{ open, tag, close };
    try expectItems(line, &items);
}

test "parsing valid single tag" {
    try expectSingleTag("{\\i1}", .{ .italic = .{ .enabled = true } });
    try expectSingleTag("{\\i0}", .{ .italic = .{ .enabled = false } });
    try expectSingleTag("{\\i}", .{ .italic = .{} });
    try expectSingleTag("{\\b300}", .{ .bold = .{ .enabled = true, .weight = 300 } });
    try expectSingleTag("{\\b1}", .{ .bold = .{ .enabled = true } });
    try expectSingleTag("{\\b0}", .{ .bold = .{ .enabled = false } });
    try expectSingleTag("{\\b}", .{ .bold = .{} });
    try expectSingleTag("{\\u1}", .{ .underline = .{ .enabled = true } });
    try expectSingleTag("{\\u0}", .{ .underline = .{ .enabled = false } });
    try expectSingleTag("{\\u}", .{ .underline = .{} });
    try expectSingleTag("{\\s1}", .{ .strikeout = .{ .enabled = true } });
    try expectSingleTag("{\\s0}", .{ .strikeout = .{ .enabled = false } });
    try expectSingleTag("{\\s}", .{ .strikeout = .{} });
    try expectSingleTag("{\\bord0}", .{ .border = .{ .size = 0 } });
    try expectSingleTag("{\\xbord0}", .{ .x_border = .{ .size = 0 } });
    try expectSingleTag("{\\ybord0}", .{ .y_border = .{ .size = 0 } });
    try expectSingleTag("{\\bord4.4}", .{ .border = .{ .size = 4.4 } });
    try expectSingleTag("{\\xbord4.4}", .{ .x_border = .{ .size = 4.4 } });
    try expectSingleTag("{\\ybord4.4}", .{ .y_border = .{ .size = 4.4 } });
    try expectSingleTag("{\\bord}", .{ .border = .{} });
    try expectSingleTag("{\\xbord}", .{ .x_border = .{} });
    try expectSingleTag("{\\ybord}", .{ .y_border = .{} });
    try expectSingleTag("{\\shad0}", .{ .shadow = .{ .size = 0 } });
    try expectSingleTag("{\\xshad0}", .{ .x_shadow = .{ .size = 0 } });
    try expectSingleTag("{\\yshad0}", .{ .y_shadow = .{ .size = 0 } });
    try expectSingleTag("{\\shad4.4}", .{ .shadow = .{ .size = 4.4 } });
    try expectSingleTag("{\\xshad4.4}", .{ .x_shadow = .{ .size = 4.4 } });
    try expectSingleTag("{\\yshad4.4}", .{ .y_shadow = .{ .size = 4.4 } });
    try expectSingleTag("{\\shad}", .{ .shadow = .{} });
    try expectSingleTag("{\\xshad}", .{ .x_shadow = .{} });
    try expectSingleTag("{\\yshad}", .{ .y_shadow = .{} });
    try expectSingleTag("{\\be2}", .{ .blur_edges = .{ .times = 2.0 } });
    try expectSingleTag("{\\be2.2}", .{ .blur_edges = .{ .times = 2.2 } });
    try expectSingleTag("{\\be}", .{ .blur_edges = .{} });
    try expectSingleTag("{\\blur4}", .{ .blur_edges_gauss = .{ .weight = 4 } });
    try expectSingleTag("{\\blur4.4}", .{ .blur_edges_gauss = .{ .weight = 4.4 } });
    try expectSingleTag("{\\blur}", .{ .blur_edges_gauss = .{} });
    try expectSingleTag("{\\fn}", .{ .font_name = .{} });
    try expectSingleTag("{\\fnArial}", .{ .font_name = .{ .name = "Arial" } });
    try expectSingleTag("{\\fnComic Sans}", .{ .font_name = .{ .name = "Comic Sans" } });
    try expectSingleTag("{\\fe5}", .{ .font_encoding = .{ .encoding = 5 } });
    try expectSingleTag("{\\fe}", .{ .font_encoding = .{} });
    try expectSingleTag("{\\fs15}", .{ .font_size = .{ .size = 15.0 } });
    try expectSingleTag("{\\fs5.5}", .{ .font_size = .{ .size = 5.5 } });
    try expectSingleTag("{\\fs}", .{ .font_size = .{} });
    try expectSingleTag("{\\fscx5.5}", .{ .font_x_scale = .{ .scale = 5.5 } });
    try expectSingleTag("{\\fscy5.5}", .{ .font_y_scale = .{ .scale = 5.5 } });
    try expectSingleTag("{\\fscx}", .{ .font_x_scale = .{} });
    try expectSingleTag("{\\fscy}", .{ .font_y_scale = .{} });
    try expectSingleTag("{\\fsp5.5}", .{ .letter_spacing = .{ .spacing = 5.5 } });
    try expectSingleTag("{\\fsp-5.5}", .{ .letter_spacing = .{ .spacing = -5.5 } });
    try expectSingleTag("{\\fsp}", .{ .letter_spacing = .{} });
    try expectSingleTag("{\\frx5.5}", .{ .x_rotation = .{ .angle = 5.5 } });
    try expectSingleTag("{\\frx-5.5}", .{ .x_rotation = .{ .angle = -5.5 } });
    try expectSingleTag("{\\frx}", .{ .x_rotation = .{} });
    try expectSingleTag("{\\fry5.5}", .{ .y_rotation = .{ .angle = 5.5 } });
    try expectSingleTag("{\\fry-5.5}", .{ .y_rotation = .{ .angle = -5.5 } });
    try expectSingleTag("{\\fry}", .{ .y_rotation = .{} });
    try expectSingleTag("{\\frz5.5}", .{ .z_rotation = .{ .angle = 5.5 } });
    try expectSingleTag("{\\frz-5.5}", .{ .z_rotation = .{ .angle = -5.5 } });
    try expectSingleTag("{\\frz}", .{ .z_rotation = .{} });
    try expectSingleTag("{\\fr5.5}", .{ .z_rotation = .{ .angle = 5.5, .short = true } });
    try expectSingleTag("{\\fr-5.5}", .{ .z_rotation = .{ .angle = -5.5, .short = true } });
    try expectSingleTag("{\\fr}", .{ .z_rotation = .{ .short = true } });
    try expectSingleTag("{\\org(1,2)}", .{ .rotation_origin = .{ .x = 1, .y = 2 } });
    try expectSingleTag("{\\org(-1,-2)}", .{ .rotation_origin = .{ .x = -1, .y = -2 } });
    try expectSingleTag("{\\fax-1.5}", .{ .x_shear = .{ .value = -1.5 } });
    try expectSingleTag("{\\fay-1.5}", .{ .y_shear = .{ .value = -1.5 } });
    try expectSingleTag("{\\fax}", .{ .x_shear = .{} });
    try expectSingleTag("{\\fay}", .{ .y_shear = .{} });
    try expectSingleTag("{\\c&H123456&}", .{ .color = .{ .red = 0x56, .green = 0x34, .blue = 0x12, .target = 1, .short = true } });
    try expectSingleTag("{\\1c&H123456&}", .{ .color = .{ .red = 0x56, .green = 0x34, .blue = 0x12, .target = 1 } });
    try expectSingleTag("{\\2c&H123456&}", .{ .color = .{ .red = 0x56, .green = 0x34, .blue = 0x12, .target = 2 } });
    try expectSingleTag("{\\3c&H123456&}", .{ .color = .{ .red = 0x56, .green = 0x34, .blue = 0x12, .target = 3 } });
    try expectSingleTag("{\\4c&H123456&}", .{ .color = .{ .red = 0x56, .green = 0x34, .blue = 0x12, .target = 4 } });
    try expectSingleTag("{\\c}", .{ .color = .{ .target = 1, .short = true } });
    try expectSingleTag("{\\1c}", .{ .color = .{ .target = 1 } });
    try expectSingleTag("{\\2c}", .{ .color = .{ .target = 2 } });
    try expectSingleTag("{\\3c}", .{ .color = .{ .target = 3 } });
    try expectSingleTag("{\\4c}", .{ .color = .{ .target = 4 } });
    try expectSingleTag("{\\alpha&H12&}", .{ .alpha = .{ .value = 0x12, .target = 0 } });
    try expectSingleTag("{\\1a&H12&}", .{ .alpha = .{ .value = 0x12, .target = 1 } });
    try expectSingleTag("{\\2a&H12&}", .{ .alpha = .{ .value = 0x12, .target = 2 } });
    try expectSingleTag("{\\3a&H12&}", .{ .alpha = .{ .value = 0x12, .target = 3 } });
    try expectSingleTag("{\\4a&H12&}", .{ .alpha = .{ .value = 0x12, .target = 4 } });
    try expectSingleTag("{\\alpha}", .{ .alpha = .{ .target = 0 } });
    try expectSingleTag("{\\1a}", .{ .alpha = .{ .target = 1 } });
    try expectSingleTag("{\\2a}", .{ .alpha = .{ .target = 2 } });
    try expectSingleTag("{\\3a}", .{ .alpha = .{ .target = 3 } });
    try expectSingleTag("{\\4a}", .{ .alpha = .{ .target = 4 } });
    try expectSingleTag("{\\k50}", .{ .karaoke = .{ .duration = 500, .karaoke_type = 1 } });
    try expectSingleTag("{\\K50}", .{ .karaoke = .{ .duration = 500, .karaoke_type = 2 } });
    try expectSingleTag("{\\kf50}", .{ .karaoke = .{ .duration = 500, .karaoke_type = 3 } });
    try expectSingleTag("{\\ko50}", .{ .karaoke = .{ .duration = 500, .karaoke_type = 4 } });
    try expectSingleTag("{\\k50.5}", .{ .karaoke = .{ .duration = 505, .karaoke_type = 1 } });
    try expectSingleTag("{\\K50.5}", .{ .karaoke = .{ .duration = 505, .karaoke_type = 2 } });
    try expectSingleTag("{\\kf50.5}", .{ .karaoke = .{ .duration = 505, .karaoke_type = 3 } });
    try expectSingleTag("{\\ko50.5}", .{ .karaoke = .{ .duration = 505, .karaoke_type = 4 } });
    try expectSingleTag("{\\an5}", .{ .alignment = .{ .alignment = 5, .legacy = false } });
    try expectSingleTag("{\\an}", .{ .alignment = .{ .legacy = false } });
    try expectSingleTag("{\\a1}", .{ .alignment = .{ .alignment = 1, .legacy = true } });
    try expectSingleTag("{\\a2}", .{ .alignment = .{ .alignment = 2, .legacy = true } });
    try expectSingleTag("{\\a3}", .{ .alignment = .{ .alignment = 3, .legacy = true } });
    try expectSingleTag("{\\a5}", .{ .alignment = .{ .alignment = 4, .legacy = true } });
    try expectSingleTag("{\\a6}", .{ .alignment = .{ .alignment = 5, .legacy = true } });
    try expectSingleTag("{\\a7}", .{ .alignment = .{ .alignment = 6, .legacy = true } });
    try expectSingleTag("{\\a9}", .{ .alignment = .{ .alignment = 7, .legacy = true } });
    try expectSingleTag("{\\a10}", .{ .alignment = .{ .alignment = 8, .legacy = true } });
    try expectSingleTag("{\\a11}", .{ .alignment = .{ .alignment = 9, .legacy = true } });
    try expectSingleTag("{\\a}", .{ .alignment = .{ .legacy = true } });
    try expectSingleTag("{\\q0}", .{ .wrap_style = .{ .style = 0 } });
    try expectSingleTag("{\\q1}", .{ .wrap_style = .{ .style = 1 } });
    try expectSingleTag("{\\q2}", .{ .wrap_style = .{ .style = 2 } });
    try expectSingleTag("{\\q3}", .{ .wrap_style = .{ .style = 3 } });
    try expectSingleTag("{\\r}", .{ .reset_style = .{} });
    try expectSingleTag("{\\rSome style}", .{ .reset_style = .{ .style = "Some style" } });
    try expectSingleTag("{\\p1}", .{ .draw = .{ .scale = 1 } });
    try expectSingleTag("{\\pbo-50}", .{ .baseline_offset = .{ .y = -50 } });
    try expectSingleTag("{\\pbo1.1}", .{ .baseline_offset = .{ .y = 1.1 } });
    try expectSingleTag("{\\pos(1,2)}", .{ .position = .{ .x = 1, .y = 2 } });
    try expectSingleTag("{\\pos(1.1,2.2)}", .{ .position = .{ .x = 1.1, .y = 2.2 } });
    try expectSingleTag("{\\pos(-1,-2)}", .{ .position = .{ .x = -1, .y = -2 } });
    try expectSingleTag("{\\move(1,2,3,4)}", .{ .move = .{ .x1 = 1, .y1 = 2, .x2 = 3, .y2 = 4 } });
    try expectSingleTag("{\\move(1.1,2.2,3.3,4.4)}", .{ .move = .{ .x1 = 1.1, .y1 = 2.2, .x2 = 3.3, .y2 = 4.4 } });
    try expectSingleTag("{\\move(1.1,2.2,3.3,4.4,5.5,6.6)}", .{ .move = .{ .x1 = 1.1, .y1 = 2.2, .x2 = 3.3, .y2 = 4.4, .time1 = 5.5, .time2 = 6.6 } });
    try expectSingleTag("{\\move(-1,-2,-3,-4)}", .{ .move = .{ .x1 = -1, .y1 = -2, .x2 = -3, .y2 = -4 } });
    try expectSingleTag("{\\move(1,2,3,4,100,300)}", .{ .move = .{ .x1 = 1, .y1 = 2, .x2 = 3, .y2 = 4, .time1 = 100, .time2 = 300 } });
    try expectSingleTag("{\\fad(1.1,2.2)}", .{ .fade = .{ .time1 = 1.1, .time2 = 2.2 } });
    try expectSingleTag("{\\fad(100,200)}", .{ .fade = .{ .time1 = 100, .time2 = 200 } });
    try expectSingleTag("{\\fade(1,2,3,4,5,6,7)}", .{ .fade_complex = .{ .alpha1 = 1, .alpha2 = 2, .alpha3 = 3, .time1 = 4, .time2 = 5, .time3 = 6, .time4 = 7 } });
    try expectSingleTag("{\\fade(1,2,3,4.4,5.5,6.6,7.7)}", .{ .fade_complex = .{ .alpha1 = 1, .alpha2 = 2, .alpha3 = 3, .time1 = 4.4, .time2 = 5.5, .time3 = 6.6, .time4 = 7.7 } });
    try expectSingleTag("{\\t(50,100,1.2,\\be5\\fs40)}", .{ .animation = .{
        .tags = &.{ .{ .blur_edges = .{ .times = 5 } }, .{ .font_size = .{ .size = 40 } } },
        .time1 = 50,
        .time2 = 100,
        .acceleration = 1.2,
    } });
    try expectSingleTag("{\\t(1.2,\\be5\\fs40)}", .{ .animation = .{
        .tags = &.{ .{ .blur_edges = .{ .times = 5 } }, .{ .font_size = .{ .size = 40 } } },
        .acceleration = 1.2,
    } });
    try expectSingleTag("{\\t(50,100,\\be5\\fs40)}", .{ .animation = .{
        .tags = &.{ .{ .blur_edges = .{ .times = 5 } }, .{ .font_size = .{ .size = 40 } } },
        .time1 = 50,
        .time2 = 100,
    } });
    try expectSingleTag("{\\t(\\be5\\fs40)}", .{ .animation = .{
        .tags = &.{ .{ .blur_edges = .{ .times = 5 } }, .{ .font_size = .{ .size = 40 } } },
    } });
    try expectSingleTag("{\\clip(1,2,3,4)}", .{ .clip_rectangle = .{ .x1 = 1, .y1 = 2, .x2 = 3, .y2 = 4 } });
    try expectSingleTag("{\\iclip(1,2,3,4)}", .{ .clip_rectangle = .{ .x1 = 1, .y1 = 2, .x2 = 3, .y2 = 4, .inverse = true } });
    try expectSingleTag("{\\clip(1,m 50 0)}", .{ .clip_vector = .{ .scale = 1, .path = &.{function.move(50, 0)} } });
    try expectSingleTag("{\\iclip(1,m 50 0)}", .{ .clip_vector = .{ .scale = 1, .path = &.{function.move(50, 0)}, .inverse = true } });
    try expectSingleTag("{\\clip(m 50 0)}", .{ .clip_vector = .{ .path = &.{function.move(50, 0)} } });
    try expectSingleTag("{\\iclip(m 50 0)}", .{ .clip_vector = .{ .path = &.{function.move(50, 0)}, .inverse = true } });
}

// ---------------------------------------------------------------------------
// test_ass_parsing.py: test_parsing_invalid_ass_line
// ---------------------------------------------------------------------------

test "parsing invalid ass line" {
    try expectParseError("{", "syntax error at pos 1: unterminated curly brace");
    try expectParseError("}", "syntax error at pos 0: unexpected curly brace");
    try expectParseError("{\\t({)}", "syntax error at pos 4: unexpected curly brace");
    try expectParseError("{\\t(})}", "syntax error at pos 4: unexpected curly brace");
    try expectParseError("test{", "syntax error at pos 5: unterminated curly brace");
    try expectParseError("test}", "syntax error at pos 4: unexpected curly brace");
    try expectParseError("}test{", "syntax error at pos 0: unexpected curly brace");
    try expectParseError("{{asd}", "syntax error at pos 1: unexpected curly brace");
    try expectParseError("{asd}}", "syntax error at pos 5: unexpected curly brace");
    try expectParseError("{{asd}}", "syntax error at pos 1: unexpected curly brace");
    try expectParseError("{\\b-1}", "syntax error at pos 5: \\b takes only positive integers");
    try expectParseError("{\\bord-4}", "syntax error at pos 8: \\bord takes only positive decimals");
    try expectParseError("{\\xbord-4}", "syntax error at pos 9: \\xbord takes only positive decimals");
    try expectParseError("{\\ybord-4}", "syntax error at pos 9: \\ybord takes only positive decimals");
    try expectParseError("{\\shad-4}", "syntax error at pos 8: \\shad takes only positive decimals");
    try expectParseError("{\\xshad-4}", "syntax error at pos 9: \\xshad takes only positive decimals");
    try expectParseError("{\\yshad-4}", "syntax error at pos 9: \\yshad takes only positive decimals");
    try expectParseError("{\\be-2}", "syntax error at pos 6: \\be takes only positive decimals");
    try expectParseError("{\\blur-4}", "syntax error at pos 8: \\blur takes only positive decimals");
    try expectParseError("{\\fe-5}", "syntax error at pos 6: \\fe takes only positive integers");
    try expectParseError("{\\fs-5}", "syntax error at pos 6: \\fs takes only positive decimals");
    try expectParseError("{\\fscx-5.5}", "syntax error at pos 10: \\fscx takes only positive decimals");
    try expectParseError("{\\fscy-5.5}", "syntax error at pos 10: \\fscy takes only positive decimals");
    try expectParseError("{\\org0,0}", "syntax error at pos 6: expected brace");
    try expectParseError("{\\org(0)}", "syntax error at pos 8: \\org takes 2 arguments (got 1)");
    try expectParseError("{\\org(0,0,0)}", "syntax error at pos 12: \\org takes 2 arguments (got 3)");
    try expectParseError("{\\org(garbage,0)}", "syntax error at pos 16: \\org takes only decimal arguments");
    try expectParseError("{\\pos0,0}", "syntax error at pos 6: expected brace");
    try expectParseError("{\\pos(0)}", "syntax error at pos 8: \\pos takes 2 arguments (got 1)");
    try expectParseError("{\\pos(0,0,0)}", "syntax error at pos 12: \\pos takes 2 arguments (got 3)");
    try expectParseError("{\\pos(garbage,0)}", "syntax error at pos 16: \\pos takes only decimal arguments");
    try expectParseError("{\\move0,0,0,0}", "syntax error at pos 7: expected brace");
    try expectParseError("{\\move(0,0,0)}", "syntax error at pos 13: \\move takes 4 or 6 arguments (got 3)");
    try expectParseError("{\\move(garbage,0,0,0)}", "syntax error at pos 21: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,garbage,0,0)}", "syntax error at pos 21: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,0,garbage,0)}", "syntax error at pos 21: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,0,0,garbage)}", "syntax error at pos 21: \\move requires decimal coordinates");
    try expectParseError("{\\move(garbage,0,0,0,0,0)}", "syntax error at pos 25: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,garbage,0,0,0,0)}", "syntax error at pos 25: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,0,garbage,0,0,0)}", "syntax error at pos 25: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,0,0,garbage,0,0)}", "syntax error at pos 25: \\move requires decimal coordinates");
    try expectParseError("{\\move(0,0,0,0,garbage,0)}", "syntax error at pos 25: \\move requires decimal times");
    try expectParseError("{\\move(0,0,0,0,0,garbage)}", "syntax error at pos 25: \\move requires decimal times");
    try expectParseError("{\\move(0,0,0,0,0)}", "syntax error at pos 17: \\move takes 4 or 6 arguments (got 5)");
    try expectParseError("{\\move(0,0,0,0,-5,0)}", "syntax error at pos 20: \\move takes only positive times");
    try expectParseError("{\\move(0,0,0,0,0,-5)}", "syntax error at pos 20: \\move takes only positive times");
    try expectParseError("{\\fad(-1,2)}", "syntax error at pos 11: \\fad takes only positive times");
    try expectParseError("{\\fad(1,-2)}", "syntax error at pos 11: \\fad takes only positive times");
    try expectParseError("{\\fade(1.1,2,3,4,5,6,7)}", "syntax error at pos 23: \\fade requires integer alpha values");
    try expectParseError("{\\fade(1,2.1,3,4,5,6,7)}", "syntax error at pos 23: \\fade requires integer alpha values");
    try expectParseError("{\\fade(1,2,3.1,4,5,6,7)}", "syntax error at pos 23: \\fade requires integer alpha values");
    try expectParseError("{\\fade(1,2,3,garbage,5,6,7)}", "syntax error at pos 27: \\fade requires decimal times");
    try expectParseError("{\\fade(1,2,3,4,garbage,6,7)}", "syntax error at pos 27: \\fade requires decimal times");
    try expectParseError("{\\fade(1,2,3,4,5,garbage,7)}", "syntax error at pos 27: \\fade requires decimal times");
    try expectParseError("{\\fade(1,2,3,4,5,6,garbage)}", "syntax error at pos 27: \\fade requires decimal times");
    try expectParseError("{\\fade(-1,2,3,4,5,6,7)}", "syntax error at pos 22: \\fade takes only positive alpha values");
    try expectParseError("{\\fade(1,-2,3,4,5,6,7)}", "syntax error at pos 22: \\fade takes only positive alpha values");
    try expectParseError("{\\fade(1,2,-3,4,5,6,7)}", "syntax error at pos 22: \\fade takes only positive alpha values");
    try expectParseError("{\\fade(1,2,3,-4,5,6,7)}", "syntax error at pos 22: \\fade takes only positive times");
    try expectParseError("{\\fade(1,2,3,4,-5,6,7)}", "syntax error at pos 22: \\fade takes only positive times");
    try expectParseError("{\\fade(1,2,3,4,5,-6,7)}", "syntax error at pos 22: \\fade takes only positive times");
    try expectParseError("{\\fade(1,2,3,4,5,6,-7)}", "syntax error at pos 22: \\fade takes only positive times");
    try expectParseError("{\\t(garbage,asd)}", "syntax error at pos 16: \\t requires decimal acceleration value");
    try expectParseError("{\\t(garbage,0,asd)}", "syntax error at pos 18: \\t requires decimal times");
    try expectParseError("{\\t(0,garbage,asd)}", "syntax error at pos 18: \\t requires decimal times");
    try expectParseError("{\\t(garbage,0,0,asd)}", "syntax error at pos 20: \\t requires decimal times");
    try expectParseError("{\\t(0,garbage,0,asd)}", "syntax error at pos 20: \\t requires decimal times");
    try expectParseError("{\\t(0,0,garbage,asd)}", "syntax error at pos 20: \\t requires decimal acceleration value");
    try expectParseError("{\\t(-1,asd)}", "syntax error at pos 11: \\t takes only positive acceleration value");
    try expectParseError("{\\t(-1,0,asd)}", "syntax error at pos 13: \\t takes only positive times");
    try expectParseError("{\\t(0,-1,asd)}", "syntax error at pos 13: \\t takes only positive times");
    try expectParseError("{\\t(-1,0,0,asd)}", "syntax error at pos 15: \\t takes only positive times");
    try expectParseError("{\\t(0,-1,0,asd)}", "syntax error at pos 15: \\t takes only positive times");
    try expectParseError("{\\t(0,0,-1,asd)}", "syntax error at pos 15: \\t takes only positive acceleration value");
    try expectParseError("{\\cgarbage)}", "syntax error at pos 4: expected ampersand");
    try expectParseError("{\\c&123456&}", "syntax error at pos 5: expected uppercase H");
    try expectParseError("{\\1c&H12345&}", "syntax error at pos 12: expected hexadecimal number");
    try expectParseError("{\\1c&H1234567&}", "syntax error at pos 13: expected ampersand");
    try expectParseError("{\\1c&H12345G&}", "syntax error at pos 12: expected hexadecimal number");
    try expectParseError("{\\alpha&12&}", "syntax error at pos 9: expected uppercase H");
    try expectParseError("{\\1a&H1&}", "syntax error at pos 8: expected hexadecimal number");
    try expectParseError("{\\1a&H123&}", "syntax error at pos 9: expected ampersand");
    try expectParseError("{\\1a&H1G&}", "syntax error at pos 8: expected hexadecimal number");
    try expectParseError("{\\k-5}", "syntax error at pos 5: \\k takes only positive decimals");
    try expectParseError("{\\K-5}", "syntax error at pos 5: \\K takes only positive decimals");
    try expectParseError("{\\kf-5}", "syntax error at pos 6: \\kf takes only positive decimals");
    try expectParseError("{\\ko-5}", "syntax error at pos 6: \\ko takes only positive decimals");
    try expectParseError("{\\k}", "syntax error at pos 3: \\k requires an argument");
    try expectParseError("{\\K}", "syntax error at pos 3: \\K requires an argument");
    try expectParseError("{\\kf}", "syntax error at pos 4: \\kf requires an argument");
    try expectParseError("{\\ko}", "syntax error at pos 4: \\ko requires an argument");
    try expectParseError("{\\an10}", "syntax error at pos 6: \\an expects 1-9");
    try expectParseError("{\\a4}", "syntax error at pos 4: \\a expects 1-3, 5-7 or 9-11");
    try expectParseError("{\\a8}", "syntax error at pos 4: \\a expects 1-3, 5-7 or 9-11");
    try expectParseError("{\\a12}", "syntax error at pos 5: \\a expects 1-3, 5-7 or 9-11");
    try expectParseError("{\\q5}", "syntax error at pos 4: \\q expects 0, 1, 2 or 3");
    try expectParseError("{\\garbage}", "syntax error at pos 1: unrecognized tag");
    try expectParseError("{\\5c&H123456&}", "syntax error at pos 1: unrecognized tag");
    try expectParseError("{\\5a&H12&}", "syntax error at pos 1: unrecognized tag");
    try expectParseError("{\\1c&HFFFFFF&derp}", "syntax error at pos 13: extra data");
    try expectParseError("{\\1a&HFF&derp}", "syntax error at pos 9: extra data");
    try expectParseError("{\\be2a}", "syntax error at pos 6: \\be requires a decimal");
    try expectParseError("{\\kgarbage}", "syntax error at pos 10: \\k requires a decimal");
    try expectParseError("{\\Kgarbage}", "syntax error at pos 10: \\K requires a decimal");
    try expectParseError("{\\kfgarbage}", "syntax error at pos 11: \\kf requires a decimal");
    try expectParseError("{\\kogarbage}", "syntax error at pos 11: \\ko requires a decimal");
    try expectParseError("{\\i-2}", "syntax error at pos 5: \\i requires a boolean");
    try expectParseError("{\\i2}", "syntax error at pos 4: \\i requires a boolean");
    try expectParseError("{\\u2}", "syntax error at pos 4: \\u requires a boolean");
    try expectParseError("{\\s2}", "syntax error at pos 4: \\s requires a boolean");
    try expectParseError("{\\c(123456)}", "syntax error at pos 3: \\c doesn't take complex arguments");
    try expectParseError("{\\fn(Comic Sans)}", "syntax error at pos 4: \\fn doesn't take complex arguments");
    try expectParseError("{\\a(12)}", "syntax error at pos 3: \\a doesn't take complex arguments");
    try expectParseError("{\\b1comment}", "syntax error at pos 11: \\b requires an integer");
    try expectParseError("{asd\\asd}", "syntax error at pos 8: \\a requires an integer");
    try expectParseError("{\\pbogarbage}", "syntax error at pos 12: \\pbo requires a decimal");
}

// ---------------------------------------------------------------------------
// additional edge cases observed from the Python reference
// ---------------------------------------------------------------------------

test "parsing edge cases from the python reference" {
    try expectParseError("{\\pos(1,2}", "syntax error at pos 9: unterminated brace");
    try expectParseError("{\\pos(1,2", "syntax error at pos 9: unterminated curly brace");
    try expectParseError("{\\b1", "syntax error at pos 4: unterminated curly brace");
    try expectParseError("{\\t(a,b}", "syntax error at pos 7: unterminated brace");
    try expectParseError("{\\t(}", "syntax error at pos 4: unexpected curly brace");
    try expectParseError("{\\clip(1,2", "syntax error at pos 10: unterminated curly brace");
    try expectParseError("{\\t(\\b1}", "syntax error at pos 7: unterminated brace");
    try expectParseError("{\\t(x}", "syntax error at pos 5: unterminated brace");
    try expectParseError("{\\pos(}", "syntax error at pos 6: unexpected curly brace");
    try expectParseError("{\\pos(", "syntax error at pos 6: unterminated curly brace");
    try expectParseError("{\\}", "syntax error at pos 1: unrecognized tag");
    try expectParseError("{\\p-1}", "syntax error at pos 5: \\p takes only positive integers");
    try expectParseError("{\\p1.5}", "syntax error at pos 6: \\p requires an integer");
    try expectParseError("{\\a0}", "syntax error at pos 4: \\a expects 1-3, 5-7 or 9-11");
    try expectParseError("{\\q}", "syntax error at pos 3: \\q expects 0, 1, 2 or 3");
    try expectParseError("{\\1c&h123456&}", "syntax error at pos 6: expected uppercase H");
    try expectParseError("{\\alpha&H12&x}", "syntax error at pos 12: extra data");
    try expectParseError("{\\t(1,2,3,4,\\b1)}", "syntax error at pos 16: \\t takes 1 or 2 or 3 or 4 arguments (got 5)");
    try expectParseError("{\\t(,)}", "syntax error at pos 6: \\t requires decimal acceleration value");
    // `\t()` yields a single empty argument, which is valid Python too.
    try expectSingleTag("{\\t()}", .{ .animation = .{} });
    try expectParseError("{\\an0}", "syntax error at pos 5: \\an expects 1-9");
    try expectParseError("{\\an-1}", "syntax error at pos 6: \\an takes only positive integers");
    try expectParseError("{\\clip(abc,m 0 0)}", "syntax error at pos 17: \\clip scale must be integer");
    try expectParseError("{\\clip(-1,m 0 0)}", "syntax error at pos 16: \\clip scale must be positive integer");
    try expectParseError("{\\clip(1,2,3,4,5)}", "syntax error at pos 17: \\clip takes 1 or 2 or 4 arguments (got 5)");
    try expectParseError("{\\p1}x", "syntax error at pos 0: unknown draw command x");
    try expectParseError("{\\clip(m 0 0 x)}", "syntax error at pos 6: unknown draw command x");
    try expectParseError("{\\p1}{\\p0}x", "syntax error at pos 0: unknown draw command x");
    try expectParseError("a{\\p1}m 1 2 b{\\p0}c", "syntax error at pos 7: expected number");
}

test "parsing draw blocks" {
    // The drawing block after `\p1` is attached to the draw tag, and further
    // `\p0` tags keep empty paths.
    try expectItems("{\\p1}{\\p0}m 0 0", &.{
        open,
        .{ .draw = .{ .scale = 1, .path = &.{function.move(0, 0)} } },
        close,
        open,
        .{ .draw = .{ .scale = 0 } },
        close,
    });
    try expectItems("{\\p1}m 0 0 l 1 2{\\p0}", &.{
        open,
        .{ .draw = .{ .scale = 1, .path = &.{
            function.move(0, 0),
            .{ .line = .{ .points = &.{.{ .x = 1, .y = 2 }} } },
        } } },
        close,
        open,
        .{ .draw = .{ .scale = 0 } },
        close,
    });
    // A draw tag nested in `\t(…)` also captures the following block.
    try expectItems("{\\p1\\t(\\b1)m 0 0}", &.{
        open,
        .{ .draw = .{ .scale = 1 } },
        .{ .animation = .{ .tags = &.{.{ .bold = .{ .enabled = true } }} } },
        function.comment("m 0 0"),
        close,
    });
    try expectItems("{\\t(\\p1)m 0 0}", &.{
        open,
        .{ .animation = .{ .tags = &.{.{ .draw = .{ .scale = 1 } }} } },
        function.comment("m 0 0"),
        close,
    });
    // `\p` without a scale does not capture anything: the text stays text.
    try expectItems("{\\p}m 0 0", &.{
        open,
        .{ .draw = .{} },
        close,
        function.text("m 0 0"),
    });
}

test "parsing number quirks" {
    try expectSingleTag("{\\b1_0}", .{ .bold = .{ .enabled = true, .weight = 10 } });
    try expectSingleTag("{\\b+5}", .{ .bold = .{ .enabled = true, .weight = 5 } });
    try expectSingleTag("{\\b 5 }", .{ .bold = .{ .enabled = true, .weight = 5 } });
    try expectSingleTag("{\\b-0}", .{ .bold = .{ .enabled = false } });
    try expectSingleTag("{\\fs.5}", .{ .font_size = .{ .size = 0.5 } });
    try expectSingleTag("{\\fs+1.5}", .{ .font_size = .{ .size = 1.5 } });
    try expectSingleTag("{\\fs1_0.5}", .{ .font_size = .{ .size = 10.5 } });
    try expectSingleTag("{\\fs1e3}", .{ .font_size = .{ .size = 1000 } });
    try expectSingleTag("{\\fs-0}", .{ .font_size = .{ .size = -0.0 } });
    try expectSingleTag("{\\k1e2}", .{ .karaoke = .{ .duration = 1000, .karaoke_type = 1 } });
    try expectSingleTag("{\\clip(+2,m 0 0)}", .{ .clip_vector = .{ .scale = 2, .path = &.{function.move(0, 0)} } });
    try expectSingleTag("{\\clip( 2 ,m 0 0)}", .{ .clip_vector = .{ .scale = 2, .path = &.{function.move(0, 0)} } });
    try expectSingleTag("{\\fn Arial }", .{ .font_name = .{ .name = " Arial " } });
    try expectItems("{\\fn\\b1}", &.{
        open,
        .{ .font_name = .{} },
        .{ .bold = .{ .enabled = true } },
        close,
    });
}

// ---------------------------------------------------------------------------
// round trips, expectations produced by the Python reference
// ---------------------------------------------------------------------------

fn expectRoundTrip(line: []const u8, expected: []const u8) !void {
    const items = try parseOk(line);
    defer ass_tags.freeItems(testing.allocator, items);
    const actual = try ass_tags.compose(testing.allocator, items);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "compose(parse(line)) matches the python reference" {
    try expectRoundTrip("test", "test");
    try expectRoundTrip("I am {\\b1}not{\\b0} amused.", "I am {\\b1}not{\\b0} amused.");
    try expectRoundTrip("{\\b100}How {\\b300}bold {\\b700}you", "{\\b100}How {\\b300}bold {\\b700}you");
    try expectRoundTrip("{\\an5\\fscx0\\fscy0\\t(0,500,\\fscx100\\fscy100)}Boo!", "{\\an5\\fscx0\\fscy0\\t(0,500,\\fscx100\\fscy100)}Boo!");
    try expectRoundTrip("{\\an5\\t(0,5000,0.5,\\frz3600)}Wheee", "{\\an5\\t(0,5000,0.5,\\frz3600)}Wheee");
    try expectRoundTrip("{\\1c&HFF0000&\\t(\\1c&H0000FF&)}Hello!", "{\\1c&HFF0000&\\t(\\1c&H0000FF&)}Hello!");
    try expectRoundTrip("-Hey\\N{\\rAlternate}-Huh?\\N{\\r}-Who are you?", "-Hey\\N{\\rAlternate}-Huh?\\N{\\r}-Who are you?");
    // A draw tag always closes and reopens the brace, so a following `\p0`
    // produces the doubled `\p0` of the Python composer.
    try expectRoundTrip("{\\p1}m 0 0 l 1 2{\\p0}x", "{\\p1}m 0 0 l 1 2{\\p0\\p0}{\\p0}x");
    try expectRoundTrip("{\\p2}m 3 4{\\p0}", "{\\p2}m 3 4{\\p0\\p0}{\\p0}");
    try expectRoundTrip("{\\p1}m 0 0{\\b1}m 3 4", "{\\p1}m 0 0{\\p0\\b1}m 3 4");
    try expectRoundTrip("{\\p}{\\b1}q", "{\\p}{\\p0\\b1}q");
    try expectRoundTrip("{\\clip(1,m 50 0)}x", "{\\clip(1,m 50 0)}x");
    try expectRoundTrip("{\\iclip(m 50 0)}x", "{\\iclip(m 50 0)}x");
    try expectRoundTrip("{\\pos(1,2)\\org(3,4)}t", "{\\pos(1,2)\\org(3,4)}t");
    try expectRoundTrip("{\\q3\\k50\\K60\\kf70\\ko80}x", "{\\q3\\k50\\K60\\kf70\\ko80}x");
    try expectRoundTrip("{\\a6\\a10}x", "{\\a6\\a10}x");
    try expectRoundTrip("{\\fad(1.1,2.2)\\fade(1,2,3,4.4,5.5,6.6,7.7)}x", "{\\fad(1.1,2.2)\\fade(1,2,3,4.4,5.5,6.6,7.7)}x");
    try expectRoundTrip("{\\move(1,2,3,4,5,6)}x", "{\\move(1,2,3,4,5,6)}x");
    try expectRoundTrip("{\\be2\\blur4.4\\bord1\\xbord2\\ybord3\\shad4\\xshad5\\yshad6}x", "{\\be2\\blur4.4\\bord1\\xbord2\\ybord3\\shad4\\xshad5\\yshad6}x");
    try expectRoundTrip("{\\fs15\\fsp-5.5\\fscx5.5\\fscy6.5\\fe5}x", "{\\fs15\\fsp-5.5\\fscx5.5\\fscy6.5\\fe5}x");
    try expectRoundTrip("{\\fnComic Sans\\frx1\\fry2\\frz3}x", "{\\fnComic Sans\\frx1\\fry2\\frz3}x");
    try expectRoundTrip("{\\fr4}x", "{\\fr4}x");
    try expectRoundTrip("{\\fax1\\fay-1}x", "{\\fax1\\fay-1}x");
    try expectRoundTrip("{\\c&H123456&\\2c&H654321&}x", "{\\c&H123456&\\2c&H654321&}x");
    try expectRoundTrip("{\\pbo-50}x", "{\\pbo-50}x");
    try expectRoundTrip("{\\i1\\u0\\s1\\b1\\b}x", "{\\i1\\u0\\s1\\b1\\b}x");
    try expectRoundTrip("{\\t(\\be5\\fs40)}x", "{\\t(\\be5\\fs40)}x");
    try expectRoundTrip("{\\t(\\t(\\b1))}x", "{\\t(\\t(\\b1))}x");
    try expectRoundTrip("{\\t(a\\t(\\b1)b)}x", "{\\t(a\\t(\\b1)b)}x");
    try expectRoundTrip("{}", "");
    try expectRoundTrip("{comment\\b1}", "{comment\\b1}");
    try expectRoundTrip("{\\b1(}x", "{\\b1(}x");
    try expectRoundTrip("{\\N asd}", "{\\N asd}");
    try expectRoundTrip("{asd\\Nasd\\nasd\\hasd\\\\asd}", "{asd\\Nasd\\nasd\\hasd\\\\asd}");
}

test "ass_to_plaintext matches the python reference" {
    try expectPlain("test", "test");
    try expectPlain("{\\b1}ab", "ab");
    try expectPlain("a\\Nb", "a\nb");
    try expectPlain("a\\nb", "a b");
    try expectPlain("a\\hb", "a b");
    // Draw block text is not part of the plaintext (the draw tag swallows it).
    try expectPlain("{\\p1}m 0 0{\\p0}x", "x");
    // Broken lines fall back to the `{[^}]*}` removal.
    try expectPlain("a{b", "a{b");
    try expectPlain("a{\\b1}", "a");
    try expectPlain("{abc", "{abc");
    try expectPlain("}", "}");
}

fn expectPlain(line: []const u8, expected: []const u8) !void {
    const actual = try ass_tags.toPlaintext(testing.allocator, line);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}
