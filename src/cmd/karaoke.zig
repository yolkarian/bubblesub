//! Karaoke commands (port of `bubblesub/cmd/karaoke.py`).
//!
//! `sub-split-karaoke` explodes a line whose text carries `\k` timing tags
//! into one line per syllable, `sub-merge-karaoke` joins lines back together
//! and inserts the `\k` (or alpha fade) tags between them.
//!
//! The syllable extraction is a pure function of the text ([`getSyllables`]);
//! the GUI dialogs can reuse it through [`splitText`].

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass_tags = @import("ass_tags");

const sub_util = @import("sub_util.zig");

/// One syllable of a karaoke line: its text (with the remaining ASS tags) and
/// its duration in milliseconds (the `\k` argument times ten, like Python's
/// `_Syllable`).
pub const Syllable = struct {
    text: []const u8,
    duration: f64,
};

/// The result of [`getSyllables`]: composed syllable texts and their
/// durations, both owned by `gpa` and freed by [`Syllables.deinit`].
pub const Syllables = struct {
    gpa: Allocator,
    durations: std.ArrayListUnmanaged(f64) = .empty,
    texts: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn deinit(self: *Syllables) void {
        for (self.texts.items) |text| self.gpa.free(text);
        self.texts.deinit(self.gpa);
        self.durations.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn len(self: *const Syllables) usize {
        return self.texts.items.len;
    }

    pub fn at(self: *const Syllables, index: usize) Syllable {
        return .{ .text = self.texts.items[index], .duration = self.durations.items[index] };
    }
};

/// `_get_syllables`: splits the ASS text at every karaoke tag. The chunks keep
/// all other tags; the brace tags (`{` / `}`) are dropped, like Python dropped
/// `AssTagListOpening` / `AssTagListEnding`. The karaoke tags themselves never
/// reach the output text.
///
/// A parse error is recorded in `diag` and returned as `error.ParseError`,
/// mirroring the `ass_tag_parser.ParseError` the Python code re-raised as a
/// `CommandError`.
pub fn getSyllables(
    gpa: Allocator,
    text: []const u8,
    diag: ?*ass_tags.Diagnostic,
) !Syllables {
    const items = try ass_tags.parse(gpa, text, diag);
    // The chunk copies below point into the items; the parsed array owns the
    // payloads and is freed once the texts have been composed.
    defer ass_tags.freeItems(gpa, items);

    var chunks: std.ArrayListUnmanaged(std.ArrayListUnmanaged(ass_tags.Item)) = .empty;
    defer {
        for (chunks.items) |*chunk| chunk.deinit(gpa);
        chunks.deinit(gpa);
    }
    var durations: std.ArrayListUnmanaged(f64) = .empty;
    defer durations.deinit(gpa);

    try chunks.append(gpa, .empty);
    try durations.append(gpa, 0);

    for (items) |item| {
        switch (item) {
            .karaoke => |karaoke| {
                try durations.append(gpa, karaoke.duration);
                try chunks.append(gpa, .empty);
            },
            .list_opening, .list_ending => {},
            else => try chunks.items[chunks.items.len - 1].append(gpa, item),
        }
    }

    // Drop the text before the first karaoke tag when it is empty and untimed
    // (`while chunks and durations and not chunks[0] and not durations[0]`).
    while (chunks.items.len > 0 and
        durations.items.len > 0 and
        chunks.items[0].items.len == 0 and
        durations.items[0] == 0)
    {
        var first = chunks.orderedRemove(0);
        first.deinit(gpa);
        _ = durations.orderedRemove(0);
    }

    var result: Syllables = .{ .gpa = gpa };
    errdefer result.deinit();

    const count = @min(durations.items.len, chunks.items.len);
    try result.texts.ensureTotalCapacity(gpa, count);
    try result.durations.ensureTotalCapacity(gpa, count);
    for (0..count) |i| {
        const composed = ass_tags.compose(gpa, chunks.items[i].items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // `compose_ass` cannot fail on parsed items; report an
                // unexpected failure like a parse error at the line end.
                if (diag) |d| {
                    d.pos = text.len;
                    d.setMessage("unexpected tag", .{});
                }
                return error.ParseError;
            },
        };
        result.texts.appendAssumeCapacity(composed);
        result.durations.appendAssumeCapacity(durations.items[i]);
    }

    return result;
}

/// Splits `text` at its karaoke tags; the entry point the GUI dialogs use.
pub fn splitText(gpa: Allocator, text: []const u8, diag: ?*ass_tags.Diagnostic) !Syllables {
    return getSyllables(gpa, text, diag);
}

/// `sub-split-karaoke [-t|--target=selected]`.
pub const sub_split_karaoke: api.Command = .{
    .names = &.{"sub-split-karaoke"},
    .category = .edit,
    .kind = .edit,
    .help_text = "Splits given subtitles according to the karaoke tags inside.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to split",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runSplitKaraoke,
};

fn runSplitKaraoke(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to split", .{});

    var new_selection: std.ArrayListUnmanaged(*sub_util.Event) = .empty;
    defer new_selection.deinit(ctx.api.gpa);

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    sub_util.throttle(ctx);
    defer ctx.api.gui.endUpdate();

    for (subs) |sub| {
        if (std.mem.find(u8, sub.text, "\\k") == null) continue;

        const start = sub.start;
        const end = sub.end;

        var diag: ass_tags.Diagnostic = .{};
        var syllables = getSyllables(ctx.api.gpa, sub.text, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError, error.InvalidNumber => {
                var buffer: [ass_tags.errors.message_capacity + 64]u8 = undefined;
                return ctx.fail("{s}", .{diag.fullMessage(&buffer)});
            },
        };
        defer syllables.deinit();

        const index = sub.index;
        // `del events[idx]` destroys the item in Zig (Python kept a reference
        // through the local variable), so the copies are made first.
        var new_subs: std.ArrayListUnmanaged(*sub_util.Event) = .empty;
        defer new_subs.deinit(ctx.api.gpa);

        var chunk_start = start;
        for (0..syllables.len()) |i| {
            const syllable = syllables.at(i);
            const copy = try sub.clone(ctx.api.gpa);
            errdefer copy.destroy();
            copy.setStart(chunk_start);
            // `min(end, start + duration)`: Python's float arithmetic, then
            // `std.math.lossyCast` truncating the sum toward zero.
            copy.setEnd(@min(
                end,
                std.math.lossyCast(i64, @as(f64, @floatFromInt(chunk_start)) + syllable.duration),
            ));
            try copy.setText(syllable.text);
            if (i > 0) try copy.setNote("");
            chunk_start = copy.end;
            try new_subs.append(ctx.api.gpa, copy);
        }

        ctx.api.subs.events().remove(index, 1);
        try ctx.api.subs.events().insertDetached(index, new_subs.items);
        try new_selection.appendSlice(ctx.api.gpa, new_subs.items);
    }

    const selection = try ctx.arena.alloc(usize, new_selection.items.len);
    for (new_selection.items, 0..) |event, i| selection[i] = event.index;
    try ctx.api.subs.setSelectedIndexes(selection);
}

/// `sub-merge-karaoke [-t|--target=selected] [--invisible]`
/// (alias `sub-join-karaoke`).
pub const sub_merge_karaoke: api.Command = .{
    .names = &.{ "sub-merge-karaoke", "sub-join-karaoke" },
    .category = .edit,
    .kind = .edit,
    .help_text = "Merges given subtitles adding karaoke timing tags inbetween.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to merge",
        },
        .{
            .dest = "invisible",
            .flags = &.{"--invisible"},
            .action = .store_true,
            .help = "use alternative karaoke transformation",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runMergeKaraoke,
};

fn runMergeKaraoke(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to merge", .{});

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    const first = subs[0];
    first.beginUpdate();

    var text_writer: std.Io.Writer.Allocating = .init(ctx.arena);
    errdefer text_writer.deinit();
    const text = try mergeKaraokeText(&text_writer, subs, ctx.flag("invisible"));
    try first.setText(text);

    var note_writer: std.Io.Writer.Allocating = .init(ctx.arena);
    errdefer note_writer.deinit();
    for (subs) |sub| try note_writer.writer.writeAll(sub.note);
    const note = try note_writer.toOwnedSlice();
    try first.setNote(note);

    first.setEnd(subs[subs.len - 1].end);
    first.endUpdate();

    const index = first.index;
    ctx.api.subs.events().remove(index + 1, subs.len - 1);
    try ctx.api.subs.setSelectedIndexes(&.{index});
}

/// The merged text of `sub-merge-karaoke`; the writer's contents are returned
/// as an owned slice. Exposed for the tests and the GUI karaoke dialogs.
pub fn mergeKaraokeText(
    writer: *std.Io.Writer.Allocating,
    subs: []const *sub_util.Event,
    invisible: bool,
) ![]const u8 {
    if (invisible) {
        for (subs, 0..) |sub, i| {
            try writer.writer.writeAll(sub.text);
            if (i != subs.len - 1) {
                const pos = subs[i + 1].start - subs[0].start;
                if (pos != 0) {
                    try writer.writer.print(
                        "{{\\alpha&HFF&\\t({d},{d},\\alpha&H00&)}}",
                        .{ pos, pos },
                    );
                }
            }
        }
    } else {
        for (subs) |sub| {
            // `"{\\k%.01f}" % (sub.duration / 10)`: the duration in
            // centiseconds with exactly one decimal.
            try writer.writer.print("{{\\k{d:.1}}}", .{
                @as(f64, @floatFromInt(sub.duration())) / 10.0,
            });
            try writer.writer.writeAll(sub.text);
        }
    }
    return writer.toOwnedSlice();
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{ &sub_split_karaoke, &sub_merge_karaoke };

test {
    std.testing.refAllDecls(@This());
}

test "karaoke syllables split at the tags" {
    const testing = std.testing;
    var diag: ass_tags.Diagnostic = .{};

    var syllables = try getSyllables(testing.allocator, "{\\k10}a{\\k20}b", &diag);
    defer syllables.deinit();
    try testing.expectEqual(@as(usize, 2), syllables.len());
    try testing.expectEqualStrings("a", syllables.at(0).text);
    try testing.expectEqual(@as(f64, 100), syllables.at(0).duration);
    try testing.expectEqualStrings("b", syllables.at(1).text);
    try testing.expectEqual(@as(f64, 200), syllables.at(1).duration);

    // Text before the first tag is dropped when it is empty; tags in between
    // keep their formatting but lose the karaoke ones.
    var more = try getSyllables(testing.allocator, "pre{\\k5}{\\i1}x{\\k5}y", &diag);
    defer more.deinit();
    try testing.expectEqual(@as(usize, 3), more.len());
    try testing.expectEqualStrings("pre", more.at(0).text);
    try testing.expectEqualStrings("{\\i1}x", more.at(1).text);
    try testing.expectEqual(@as(f64, 50), more.at(1).duration);
}

test "karaoke split rejects malformed tags" {
    const testing = std.testing;
    var diag: ass_tags.Diagnostic = .{};
    try testing.expectError(error.ParseError, getSyllables(testing.allocator, "{\\k10}a{\\bogus}", &diag));
    try testing.expect(std.mem.find(u8, diag.text, "\\b requires an integer") != null);
}
