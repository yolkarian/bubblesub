//! `sub-merge` (port of `bubblesub/cmd/sub_merge.py`).

const std = @import("std");

const api = @import("api");

const sub_util = @import("sub_util.zig");

/// Separator used to join the texts (`SubtitlesMergeSeparator`).
pub const MergeSeparator = enum {
    none,
    space,
    newline,

    /// `str(separator)` / the argparse choice.
    pub fn name(self: MergeSeparator) []const u8 {
        return switch (self) {
            .none => "none",
            .space => "space",
            .newline => "newline",
        };
    }

    pub fn fromName(text: []const u8) ?MergeSeparator {
        inline for (@typeInfo(MergeSeparator).@"enum".field_names) |field_name| {
            const value: MergeSeparator = @field(MergeSeparator, field_name);
            if (std.mem.eql(u8, text, value.name())) return value;
        }
        return null;
    }
};

/// `strip_whitespace`: `\N` hard breaks become newlines, then the text is
/// trimmed. The result is allocated from `gpa`.
pub fn stripWhitespace(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and index + 1 < text.len and text[index + 1] == 'N') {
            try aw.writer.writeByte('\n');
            index += 2;
            continue;
        }
        try aw.writer.writeByte(text[index]);
        index += 1;
    }
    const joined = try aw.toOwnedSlice();
    defer gpa.free(joined);
    return gpa.dupe(u8, std.mem.trim(u8, joined, " \t\n\r\x0b\x0c"));
}

/// `merge_text(chunks, separator)`; the result is allocated from `gpa`.
pub fn mergeText(gpa: std.mem.Allocator, chunks: []const []const u8, separator: MergeSeparator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    switch (separator) {
        .none => for (chunks) |chunk| try aw.writer.writeAll(chunk),
        .space, .newline => {
            for (chunks, 0..) |chunk, i| {
                if (i != 0) try aw.writer.writeByte(if (separator == .space) ' ' else '\n');
                const stripped = try stripWhitespace(gpa, chunk);
                defer gpa.free(stripped);
                try aw.writer.writeAll(stripped);
            }
        },
    }
    return aw.toOwnedSlice();
}

/// `sub-merge [-t|--target=selected] [--concat] [--separator=newline]`
/// (alias `sub-join`).
pub const sub_merge: api.Command = .{
    .names = &.{ "sub-merge", "sub-join" },
    .category = .edit,
    .kind = .edit,
    .help_text = "Merges given subtitles together.",
    .args = &.{
        .{
            .dest = "target",
            .value_type = .selection,
            .flags = &.{ "-t", "--target" },
            .default = sub_util.default_target,
            .help = "subtitles to merge",
        },
        .{
            .dest = "concat",
            .flags = &.{ "--concat", "--concatenate" },
            .action = .store_true,
            .help = "merge the subtitles text and notes (otherwise keep only the first subtitle)",
        },
        .{
            .dest = "separator",
            .flags = &.{"--separator"},
            .default = "newline",
            .choices = &.{ "none", "space", "newline" },
            .help = "separator to merge the text with",
        },
    },
    .isEnabled = sub_util.targetEnabled,
    .run = runMerge,
};

fn runMerge(ctx: *api.Context) anyerror!void {
    const subs = try sub_util.getSubtitles(ctx, "target");
    if (subs.len == 0) return ctx.unavailable("nothing to merge", .{});

    var targets: std.ArrayListUnmanaged(*sub_util.Event) = .empty;
    defer targets.deinit(ctx.api.gpa);
    try targets.appendSlice(ctx.api.gpa, subs);
    if (targets.items.len == 1) {
        const next = targets.items[0].next() orelse
            return ctx.unavailable("nothing to merge", .{});
        try targets.append(ctx.api.gpa, next);
    }
    const merged = targets.items;

    var capture = ctx.api.undo.capture();
    defer _ = capture.end();

    const first = merged[0];
    first.beginUpdate();
    first.setEnd(merged[merged.len - 1].end);
    if (ctx.flag("concat")) {
        const separator = MergeSeparator.fromName(ctx.str("separator") orelse "newline") orelse .newline;

        const texts = try ctx.arena.alloc([]const u8, merged.len);
        const notes = try ctx.arena.alloc([]const u8, merged.len);
        for (merged, 0..) |sub, i| {
            texts[i] = sub.text;
            notes[i] = sub.note;
        }
        const text = try mergeText(ctx.arena, texts, separator);
        const note = try mergeText(ctx.arena, notes, separator);
        try first.setText(text);
        try first.setNote(note);
    }
    first.endUpdate();

    const index = first.index;
    ctx.api.subs.events().remove(index + 1, merged.len - 1);
    try ctx.api.subs.setSelectedIndexes(&.{index});
}

/// Every command of the module, in the Python `COMMANDS` order.
pub const commands = [_]*const api.Command{&sub_merge};

test {
    std.testing.refAllDecls(@This());
}
