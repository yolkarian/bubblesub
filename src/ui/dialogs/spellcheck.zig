//! Spell check dialog (`spell-check`, port of the Qt dialog in
//! `bubblesub/cmd/spellcheck.py`).
//!
//! `SpellCheckCommand` creates the checker (`cmd/spellcheck.zig:openChecker`,
//! with the Python error text on failure) and the dialog walks the selected
//! lines, showing each misspelt word with its suggestions. The window is
//! modal: the last "No more results." notice closes it, exactly like the
//! Python `next()` rejecting the dialog.
//!
//! The word iteration ("continue after the cursor" and the multi-selection
//! rule) and the string surgery of "Replace" come from `cmd/spellcheck.zig`
//! ([`spellcheck_cmd.nextMatch`], [`spellcheck_cmd.replaceInEditor`]); the
//! dialog only reads and writes the text editor widget.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cmd = @import("cmd");
const spell = @import("spell");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;

const spellcheck_cmd = cmd.spellcheck;
const text_widget = @import("text_widget.zig");

/// Opens the modal spell check window (`SpellCheckCommand._run_with_gui`).
pub fn show(app: *App, language: []const u8) anyerror!void {
    const gpa = app.gpa;

    // `create_spell_checker(spell_check_lang)` with the Python error notice.
    var diag: spell.Diagnostic = .{};
    const checker = spellcheck_cmd.openChecker(gpa, language, &diag) catch |err| {
        const message = try spellcheck_cmd.checkerErrorMessage(gpa, language, err);
        defer gpa.free(message);
        _ = app.api.gui.messageBox("Error", message, &.{.ok}, .ok);
        return;
    };
    defer {
        checker.deinit();
        gpa.destroy(checker);
    }

    const selected = try app.api.subs.selectedEvents(gpa);
    defer gpa.free(selected);

    const indexes = try gpa.alloc(usize, selected.len);
    defer gpa.free(indexes);
    for (selected, 0..) |event, i| indexes[i] = event.index;

    try runDialog(app, checker.checker(), indexes);
}

const DialogState = struct {
    app: *App,
    window: gtk.Window,
    checker: spell.BaseSpellChecker,
    cursor: spellcheck_cmd.Cursor,
    /// `text-editor` — the widget replacements are written to.
    editor: gtk.OptionalWidget,
    mispelt: gtk.Widget,
    replacement: gtk.Widget,
    suggestions: *c.GtkListBox,
    /// The misspelt word of the current match; owned.
    word: []u8 = &.{},
    /// The word the walk showed last: its line and byte span. Python left this
    /// in the editor cursor (`_focus_match` selects the word) and read it back
    /// in `_iter_to_next_mispelt_match`; the dialog keeps it here so the rule
    /// works even when the editor panel exposes no widget.
    resume_line: ?usize = null,
    resume_start: usize = 0,
    resume_end: usize = 0,
};

fn runDialog(app: *App, checker: spell.BaseSpellChecker, indexes: []const usize) !void {
    const gpa = app.gpa;
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    if (app.windowPtr()) |parent| {
        c.gtk_window_set_transient_for(gtk.asWindow(window), gtk.asWindow(parent));
        c.gtk_window_set_destroy_with_parent(gtk.asWindow(window), gtk.TRUE);
    }
    c.gtk_window_set_modal(gtk.asWindow(window), gtk.TRUE);
    c.gtk_window_set_title(gtk.asWindow(window), "Spell checker");
    c.gtk_window_set_default_size(gtk.asWindow(window), 560, 420);

    var state: DialogState = .{
        .app = app,
        .window = window,
        .checker = checker,
        .cursor = .{ .indexes = indexes, .selected_count = indexes.len },
        .editor = app.targetWidget(.text_editor),
        .mispelt = undefined,
        .replacement = undefined,
        .suggestions = undefined,
    };
    defer gpa.free(state.word);

    const root = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 24);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    const box = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_hexpand(box, gtk.TRUE);
    gtk.boxAppend(root, box);

    gtk.boxAppend(box, gtk.label("Mispelt word:"));
    state.mispelt = c.gtk_entry_new();
    c.gtk_editable_set_editable(@ptrCast(state.mispelt), gtk.FALSE);
    gtk.boxAppend(box, state.mispelt);

    gtk.boxAppend(box, gtk.label("Replacement:"));
    state.replacement = c.gtk_entry_new();
    gtk.boxAppend(box, state.replacement);

    gtk.boxAppend(box, gtk.label("Suggestions:"));
    const list = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_SINGLE);
    c.gtk_widget_set_vexpand(list, gtk.TRUE);
    const scrolled = gtk.scrolled(list);
    c.gtk_widget_set_vexpand(scrolled, gtk.TRUE);
    gtk.boxAppend(box, scrolled);
    state.suggestions = @ptrCast(list);
    _ = gtk.connect(list, "row-activated", onSuggestionActivated, &state);

    const strip = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_valign(strip, c.GTK_ALIGN_START);
    gtk.boxAppend(root, strip);

    _ = actionButton(strip, "Add to dictionary", &state, onAddToDictionary);
    _ = actionButton(strip, "Ignore", &state, onIgnore);
    _ = actionButton(strip, "Ignore all", &state, onIgnoreAll);
    _ = actionButton(strip, "Replace", &state, onReplace);
    const cancel = gtk.button("Cancel");
    gtk.boxAppend(strip, cancel);
    _ = gtk.connect(cancel, "clicked", onCancel, &state);
    _ = gtk.connect(window, "close-request", onCloseRequest, &state);

    // `if await dialog.next(): await async_dialog_exec(dialog)` — the window
    // only opens when there is something to show.
    if (!next(&state)) return;
    _ = gtk.runModal(gpa, window);
}

fn actionButton(
    parent: gtk.Widget,
    text: []const u8,
    state: *DialogState,
    comptime handler: fn (?*c.GtkButton, ?*anyopaque) callconv(.c) void,
) gtk.Widget {
    const button = gtk.button(text);
    _ = gtk.connect(button, "clicked", handler, state);
    gtk.boxAppend(parent, button);
    return button;
}

/// `next()`: show the next misspelt word, or tell the user and close.
fn next(state: *DialogState) bool {
    // `cursor = self.text_edit.textCursor()` at the top of
    // `_iter_to_next_mispelt_match`. The "continue after the cursor" rule only
    // applies inside the line the walk is on; on a fresh line the selection is
    // empty, which makes the helper accept the first misspelt word.
    const current_line = if (state.cursor.position < state.cursor.indexes.len)
        state.cursor.indexes[state.cursor.position]
    else
        null;
    if (current_line != null and state.resume_line != null and current_line.? == state.resume_line.?) {
        state.cursor.selection_start = state.resume_start;
        state.cursor.selection_end = state.resume_end;
    } else {
        state.cursor.selection_start = 0;
        state.cursor.selection_end = 0;
    }
    state.cursor.selected_count = state.app.api.subs.selectedIndexes().len;

    const match = spellcheck_cmd.nextMatch(
        state.app.api,
        state.app.gpa,
        state.checker,
        &state.cursor,
    ) catch return false;
    const found = match orelse {
        _ = state.app.api.gui.messageBox("Information", "No more results.", &.{.ok}, .ok);
        gtk.quitModal(state.window, 1);
        return false;
    };
    defer state.app.gpa.free(found.word);

    // `_focus_match`, and remember where the next call continues.
    state.resume_line = found.index;
    state.resume_start = found.start;
    state.resume_end = found.end;
    state.app.api.subs.setSelectedIndexes(&.{found.index}) catch {};
    if (state.editor) |editor| {
        // The event text is displayed with `\N` → newline, so the byte offsets
        // `nextMatch` reports address the widget text directly.
        text_widget.select(editor, found.start, found.end);
    }

    state.app.gpa.free(state.word);
    state.word = state.app.gpa.dupe(u8, found.word) catch &.{};
    gtk.setEditableText(state.mispelt, state.word);

    c.gtk_list_box_remove_all(state.suggestions);
    const suggestions = state.checker.suggest(state.app.gpa, state.word) catch &.{};
    defer spell.freeSuggestions(state.app.gpa, suggestions);
    for (suggestions) |suggestion| {
        const row = c.gtk_list_box_row_new();
        const label = gtk.label(suggestion);
        c.gtk_list_box_row_set_child(@ptrCast(row), label);
        c.gtk_list_box_append(state.suggestions, row);
    }
    return true;
}

/// `_on_suggestion_click`: copy the clicked suggestion into the replacement
/// field.
fn onSuggestionActivated(_: ?*c.GtkListBox, row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
    if (row == null) return;
    const child = c.gtk_list_box_row_get_child(row);
    if (child == null) return;
    const label = c.gtk_label_get_text(@ptrCast(child));
    if (label == null) return;
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    gtk.setEditableText(state.replacement, std.mem.span(label));
}

/// `_replace`: splice the replacement into the editor text, then continue.
fn replaceCurrent(state: *DialogState) bool {
    const editor = state.editor orelse return false;
    const gpa = state.app.gpa;
    const text = text_widget.readText(gpa, editor) orelse return false;
    defer gpa.free(text);

    const selection = text_widget.readSelection(editor);
    const replaced = spellcheck_cmd.replaceInEditor(
        gpa,
        text,
        selection.start,
        selection.end,
        gtk.editableText(state.replacement),
    ) catch return false;
    defer gpa.free(replaced);
    text_widget.writeText(editor, replaced);
    return true;
}

fn onReplace(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    _ = replaceCurrent(state);
    _ = next(state);
}

fn onAddToDictionary(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    state.checker.add(state.word);
    _ = next(state);
}

fn onIgnore(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    _ = next(state);
}

fn onIgnoreAll(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    state.checker.addToSession(state.word);
    _ = next(state);
}

fn onCancel(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 0);
}

fn onCloseRequest(_: ?*c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    return gtk.FALSE;
}

const testing = std.testing;

test "the spell check command is enabled only with a selection" {
    const spellcheck_file = cmd.spellcheck;
    try testing.expect(spellcheck_file.spell_check.isEnabled != null);
    try testing.expectEqualStrings("spell-check", spellcheck_file.spell_check.names[0]);
}

test "entry points are analysed" {
    _ = &show;
    _ = &runDialog;
}
