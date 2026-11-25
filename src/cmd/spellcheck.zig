//! `spell-check` command (port of `bubblesub/cmd/spellcheck.py`).
//!
//! The Python file is a Qt dialog; the parts the dialog needs and that are
//! not widget code live here:
//!
//! * [`languageFor`] — the language resolution of `_run_with_gui`
//!   (`subs.language or cfg.opt["gui"]["spell_check"]`);
//! * [`openChecker`] — `create_spell_checker(lang)` with the Python error
//!   text of `SpellCheckerError`;
//! * [`nextMatch`] — the iterator of `_iter_to_next_mispelt_match`: the next
//!   misspelt word of the selected lines, honouring the "continue after the
//!   cursor" rule;
//! * [`replaceInEditor`] — the string surgery of `_replace`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const spell = @import("spell");
const util = @import("util");

/// `self.api.subs.language or self.api.cfg.opt["gui"]["spell_check"]`.
/// Empty when neither is set (the Python `if not spell_check_lang:` case).
pub fn languageFor(a: *api.Api) []const u8 {
    if (a.subs.language()) |language| return language;
    return a.cfg.opt.getString("gui.spell_check");
}

/// `create_spell_checker(language)`; on failure the Python
/// `ucfirst(str(ex)) + "."` message is written into `diag`.
pub fn openChecker(
    gpa: Allocator,
    language: []const u8,
    diag: *spell.Diagnostic,
) spell.Error!*spell.EnchantSpellChecker {
    return spell.createSpellChecker(gpa, language, diag);
}

/// The message `show_error` displays when the checker cannot be created
/// (`ucfirst(str(ex)) + "."`), owned by `gpa`.
pub fn checkerErrorMessage(
    gpa: Allocator,
    language: []const u8,
    err: anyerror,
) Allocator.Error![]u8 {
    var diag: spell.Diagnostic = .{};
    diag.set(switch (err) {
        error.DictNotFound => error.DictNotFound,
        else => error.SpellCheckerNotFound,
    }, language);
    const upper = try util.ucfirst(gpa, diag.text);
    defer gpa.free(upper);
    return gpa.print("{s}.", .{upper});
}

/// What the dialog is looking for: the line to check, the byte range of the
/// word and the word itself (borrowed from the checker's result).
pub const SpellMatch = struct {
    /// Event index (`line.index`).
    index: usize,
    /// Byte offsets into the event text *after* `\N` → newline translation.
    start: usize,
    end: usize,
    /// The misspelt word, owned by the allocator handed to [`nextMatch`].
    word: []u8,
};

/// The dialog state of `_iter_to_next_mispelt_match`.
pub const Cursor = struct {
    /// Events left to check (`self._lines_to_spellcheck`); it is consumed
    /// from the front.
    indexes: []const usize,
    /// Index of the next entry of `indexes` to inspect.
    position: usize = 0,
    /// `textCursor().selectionStart()` and `selectionEnd()` of the text
    /// editor.
    selection_start: usize = 0,
    selection_end: usize = 0,
    /// `len(self._api.subs.selected_indexes)` — the `> 1` test.
    selected_count: usize = 1,
};

/// Advances the cursor to the next misspelt word, or returns `null` when the
/// dialog is done (`show_notice("No more results.")` + reject).
///
/// The word is owned by `gpa`.
pub fn nextMatch(
    a: *api.Api,
    gpa: Allocator,
    checker: spell.BaseSpellChecker,
    cursor: *Cursor,
) Allocator.Error!?SpellMatch {
    while (cursor.position < cursor.indexes.len) {
        const index = cursor.indexes[cursor.position];
        const event = a.subs.events().get(index);
        const subject = try replaceNewlines(gpa, event.text);
        defer gpa.free(subject);

        const words = try spell.spellCheckAssLine(gpa, checker, subject);
        defer spell.freeBadWords(gpa, words);

        for (words) |word| {
            if (cursor.selected_count > 1 or
                index > cursor.selection_start or
                word.start > cursor.selection_start or
                cursor.selection_start == cursor.selection_end)
            {
                return .{
                    .index = index,
                    .start = word.start,
                    .end = word.end,
                    .word = try gpa.dupe(u8, word.word),
                };
            }
        }
        cursor.position += 1;
    }
    return null;
}

/// `line.text.replace("\\N", "\n")`.
fn replaceNewlines(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    return std.mem.replaceOwned(u8, gpa, text, "\\N", "\n");
}

/// `_replace`: splices the replacement into the editor text.
pub fn replaceInEditor(
    gpa: Allocator,
    text: []const u8,
    selection_start: usize,
    selection_end: usize,
    replacement: []const u8,
) Allocator.Error![]u8 {
    const start = @min(selection_start, text.len);
    const end = @min(@max(selection_end, start), text.len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, text[0..start]);
    try out.appendSlice(gpa, replacement);
    try out.appendSlice(gpa, text[end..]);
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------

fn isEnabled(ctx: *api.Context) bool {
    return ctx.api.subs.hasSelection();
}

fn run(ctx: *api.Context) anyerror!void {
    const language = languageFor(ctx.api);
    if (language.len == 0) return ctx.fail("spell check was disabled in config.", .{});
    try ctx.api.gui.showSpellCheck(language);
}

pub const spell_check: api.Command = .{
    .names = &.{"spell-check"},
    .category = .spell,
    .kind = .interactive,
    .help_text = "Opens up the spell check dialog.",
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&spell_check};

const testing = std.testing;

test "language falls back to the config" {
    const cfg_mod = @import("cfg");
    var config = try cfg_mod.Config.init(testing.allocator, testing.io);
    defer config.deinit();
    var queue: util.QueueDispatcher = .init(testing.allocator, testing.io);
    defer queue.deinit();

    var a: api.Api = undefined;
    try a.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .args = .{},
        .cfg = &config,
        .dispatcher = queue.dispatcher(),
        .cache_dir = null,
    });
    defer a.deinit();

    const expected = config.opt.getString("gui.spell_check");
    try testing.expectEqualStrings(expected, languageFor(&a));

    try a.subs.setLanguage("pl");
    try testing.expectEqualStrings("pl", languageFor(&a));

    try a.subs.setLanguage(null);
    try testing.expectEqualStrings(expected, languageFor(&a));
}

test "replace in editor splices the selection" {
    const text = try replaceInEditor(testing.allocator, "teh cat", 0, 3, "the");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("the cat", text);
}

test "checker error message uppercases the first letter" {
    const message = try checkerErrorMessage(
        testing.allocator,
        "xx_YY",
        error.DictNotFound,
    );
    defer testing.allocator.free(message);
    try testing.expect(message.len > 0);
    try testing.expectEqual(@as(u8, std.ascii.toUpper(message[0])), message[0]);
    try testing.expectEqual(@as(u8, '.'), message[message.len - 1]);
}
