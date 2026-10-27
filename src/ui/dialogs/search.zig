//! Search and replace dialog (`search`, `search-and-replace`,
//! `search-repeat`; port of the Qt dialog in `bubblesub/cmd/search.py`).
//!
//! The search itself lives in `cmd/search.zig` ([`search_cmd.find`],
//! [`search_cmd.replaceAll`], [`search_cmd.count`], [`search_cmd.narrowMatch`],
//! …); this module is the window: the search text with its history, the
//! replacement text, the mode radio buttons and the buttons, which mirror
//! `_SearchDialog.action`.
//!
//! Two Qt specifics need explicit care:
//!
//! * the search history is a `QComboBox` with `NoInsert` and at most
//!   `MAX_HISTORY_ENTRIES` entries; [`pushHistory`] reproduces
//!   `_push_search_history`;
//! * "Replace selection" needs the text selection of the focused editor
//!   (`_TextSearchModeHandler.get_selection_from_widget`). The editor panel is
//!   owned by another module; the dialog reaches it through
//!   `api.gui.TargetWidget` and reads `GtkText`/`GtkTextView` selection
//!   generically, falling back to "no selection" when the panel is a
//!   placeholder.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cmd = @import("cmd");
const fmt = @import("fmt");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const text_widget = @import("text_widget.zig");

const search_cmd = cmd.search;
const search_regex = cmd.search_regex;

/// `MAX_HISTORY_ENTRIES`.
pub const max_history_entries = search_cmd.MAX_HISTORY_ENTRIES;

/// Every search mode, in the declaration order of `SearchMode`.
pub const all_modes = [_]search_cmd.SearchMode{ .text, .note, .actor, .style };

/// The search options the dialog reads and writes (`cfg.opt["search"]`).
pub const Options = search_cmd.Options;

/// Repeats the last search (`SearchRepeatCommand`), without a dialog.
pub fn repeat(app: *App, reverse: bool) anyerror!bool {
    const gpa = app.gpa;
    var opts = try Options.load(app.api, gpa);
    defer opts.free(gpa);

    const text = opts.lastText() orelse return false;

    var diag: search_regex.Diagnostic = .{};
    var regex = search_cmd.createSearchRegex(text, opts.case_sensitive, opts.use_regexes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Python's `re.error` propagates out of the command; report it.
        error.BadPattern => {
            app.api.log.err("invalid search pattern: {s} at {d}", .{ diag.text, diag.offset });
            return false;
        },
    };
    defer regex.deinit();

    const selection = widgetSelection(app, opts.mode);
    const result = try search_cmd.find(app.api, opts.mode, &regex, reverse, selection, gpa) orelse {
        app.api.log.info("no occurences found.", .{});
        return false;
    };
    try app.api.subs.setSelectedIndexes(&.{result.index});
    selectInWidget(app, opts.mode, result.match);
    return true;
}

// ---------------------------------------------------------------------------
// Widget access (the editor panel is owned by the Subs group)
// ---------------------------------------------------------------------------

/// The text of the widget a search mode edits, or `null` when the panel does
/// not expose an editable widget yet (`get_widget_text`). Owned by `gpa`.
pub fn widgetText(app: *App, gpa: Allocator, mode: search_cmd.SearchMode) ?[]u8 {
    const widget = app.targetWidget(search_cmd.subjectWidgetName(mode)) orelse return null;
    return text_widget.readText(gpa, widget);
}

/// Writes the text back (`set_widget_text`).
pub fn setWidgetText(app: *App, mode: search_cmd.SearchMode, text: []const u8) void {
    const widget = app.targetWidget(search_cmd.subjectWidgetName(mode)) orelse return;
    text_widget.writeText(widget, text);
}

/// `get_selection_from_widget`: the byte range of the widget selection
/// (`QTextCursor` positions / entry selections); `{0, 0}` when the panel has
/// no editable widget.
pub fn widgetSelection(app: *App, mode: search_cmd.SearchMode) search_cmd.WidgetSelection {
    const widget = app.targetWidget(search_cmd.subjectWidgetName(mode)) orelse
        return .{ .start = 0, .end = 0 };
    const selection = text_widget.readSelection(widget);
    return .{ .start = selection.start, .end = selection.end };
}

/// `select_text_on_widget`: highlights `match` (byte offsets into the subject
/// text) and focuses the widget.
pub fn selectInWidget(app: *App, mode: search_cmd.SearchMode, match: search_cmd.FoundMatch) void {
    const widget = app.targetWidget(search_cmd.subjectWidgetName(mode)) orelse return;
    text_widget.select(widget, match.start, match.end);
}

// ---------------------------------------------------------------------------
// `_replace_selection` / `_replace_all`
// ---------------------------------------------------------------------------

/// `_replace_selection(handler, new_text)`: splice the replacement into the
/// widget text at the current selection.
pub fn replaceSelection(app: *App, mode: search_cmd.SearchMode, new_text: []const u8) bool {
    const gpa = app.gpa;
    const widget = app.targetWidget(search_cmd.subjectWidgetName(mode)) orelse return false;
    const subject = text_widget.readText(gpa, widget) orelse return false;
    defer gpa.free(subject);

    const range = text_widget.readSelection(widget);
    const replaced = search_cmd.replaceInText(
        gpa,
        subject,
        .{ .start = range.start, .end = range.end },
        new_text,
    ) catch return false;
    defer gpa.free(replaced);
    text_widget.writeText(widget, replaced);
    return true;
}

// ---------------------------------------------------------------------------
// History (`_push_search_history`)
// ---------------------------------------------------------------------------

/// Inserts `text` at the front of the history, dropping an older identical
/// entry (`QComboBox.removeItem` + `insertItem(0, …)`). The returned list owns
/// its strings and is freed with [`freeHistory`].
pub fn pushHistory(gpa: Allocator, history: []const []const u8, text: []const u8) Allocator.Error![]const []u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| gpa.free(item);
        out.deinit(gpa);
    }
    if (text.len > 0) try out.append(gpa, try gpa.dupe(u8, text));
    // `findText` returns the first match and only that entry is removed; a
    // second identical entry (which the widget never produces) would stay.
    var removed = text.len == 0;
    for (history) |entry| {
        if (out.items.len >= max_history_entries) break;
        if (!removed and std.mem.eql(u8, entry, text)) {
            removed = true;
            continue;
        }
        try out.append(gpa, try gpa.dupe(u8, entry));
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeHistory(gpa: Allocator, history: []const []u8) void {
    for (history) |entry| gpa.free(entry);
    gpa.free(history);
}

// ---------------------------------------------------------------------------
// The window
// ---------------------------------------------------------------------------

const DialogState = struct {
    app: *App,
    window: gtk.Window,
    show_replace: bool,
    /// Search text entry (an editable combo box with the history).
    search_text: gtk.Widget,
    replace_text: gtk.Widget,
    case_checkbox: gtk.Widget,
    regex_checkbox: gtk.Widget,
    /// One check button per mode, grouped in a vertical box.
    mode_buttons: [all_modes.len]*c.GtkCheckButton = undefined,
    find_next: gtk.Widget,
    find_prev: gtk.Widget,
    count_button: gtk.Widget,
    replace_sel: gtk.Widget,
    replace_all: gtk.Widget,
    /// Items of the search combo box (`QComboBox.count()`), newest first.
    /// `_push_search_history` keeps it in sync with the widget.
    history: std.ArrayList([]u8) = .empty,
};

/// Opens the modal search window (`SearchCommand` / `SearchAndReplaceCommand`).
pub fn show(app: *App, replace: bool) anyerror!void {
    const gpa = app.gpa;
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    if (app.windowPtr()) |parent| {
        c.gtk_window_set_transient_for(gtk.asWindow(window), gtk.asWindow(parent));
        c.gtk_window_set_destroy_with_parent(gtk.asWindow(window), gtk.TRUE);
    }
    c.gtk_window_set_modal(gtk.asWindow(window), gtk.TRUE);
    c.gtk_window_set_title(gtk.asWindow(window), if (replace) "Search and replace..." else "Search...");
    c.gtk_window_set_default_size(gtk.asWindow(window), 560, -1);

    var state: DialogState = .{
        .app = app,
        .window = window,
        .show_replace = replace,
        .search_text = undefined,
        .replace_text = undefined,
        .case_checkbox = undefined,
        .regex_checkbox = undefined,
        .find_next = undefined,
        .find_prev = undefined,
        .count_button = undefined,
        .replace_sel = undefined,
        .replace_all = undefined,
    };

    const root = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 24);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    const settings = gtk.box(c.GTK_ORIENTATION_VERTICAL, 16);
    c.gtk_widget_set_hexpand(settings, gtk.TRUE);
    gtk.boxAppend(root, settings);

    gtk.boxAppend(settings, gtk.label("Text to search for:"));
    // `_SearchTextEdit`: an editable combo box that keeps the history.
    const search_text = c.gtk_combo_box_text_new_with_entry();
    c.gtk_widget_set_hexpand(search_text, gtk.TRUE);
    gtk.boxAppend(settings, search_text);
    state.search_text = search_text;

    const replace_label = gtk.label("Text to replace with:");
    gtk.boxAppend(settings, replace_label);
    const replace_text = c.gtk_entry_new();
    c.gtk_widget_set_hexpand(replace_text, gtk.TRUE);
    gtk.boxAppend(settings, replace_text);
    state.replace_text = replace_text;

    const case_checkbox = gtk.checkButton("Case sensitivity");
    gtk.boxAppend(settings, case_checkbox);
    state.case_checkbox = case_checkbox;

    const regex_checkbox = gtk.checkButton("Use regular expressions");
    gtk.boxAppend(settings, regex_checkbox);
    state.regex_checkbox = regex_checkbox;

    // `_SearchModeGroupBox`.
    const mode_frame = c.gtk_frame_new("Search mode:");
    const mode_box = gtk.box(c.GTK_ORIENTATION_VERTICAL, 2);
    gtk.setMargins(mode_box, 8, 8, 8, 8);
    c.gtk_frame_set_child(@ptrCast(mode_frame), mode_box);
    gtk.boxAppend(settings, mode_frame);
    var first: ?*c.GtkCheckButton = null;
    for (all_modes, 0..) |mode, i| {
        const button = gtk.checkButton(modeLabel(mode));
        const ptr: *c.GtkCheckButton = @ptrCast(button);
        if (first) |group| {
            c.gtk_check_button_set_group(ptr, group);
        } else {
            first = ptr;
        }
        gtk.boxAppend(mode_box, button);
        state.mode_buttons[i] = ptr;
    }

    const strip = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_valign(strip, c.GTK_ALIGN_START);
    gtk.boxAppend(root, strip);

    state.find_next = actionButton(strip, "Find next", &state);
    gtk.addClass(state.find_next, "suggested-action");
    state.find_prev = actionButton(strip, "Find previous", &state);
    state.count_button = actionButton(strip, "Count occurences", &state);
    state.replace_sel = actionButton(strip, "Replace selection", &state);
    state.replace_all = actionButton(strip, "Replace all", &state);
    const cancel = gtk.button("Cancel");
    gtk.boxAppend(strip, cancel);
    _ = gtk.connect(cancel, "clicked", onCancel, &state);

    if (!replace) {
        c.gtk_widget_set_visible(replace_label, gtk.FALSE);
        c.gtk_widget_set_visible(replace_text, gtk.FALSE);
        c.gtk_widget_set_visible(state.replace_sel, gtk.FALSE);
        c.gtk_widget_set_visible(state.replace_all, gtk.FALSE);
    }

    // `find_next_btn.setDefault(True)`: Enter in either text field searches.
    const search_entry = c.gtk_combo_box_get_child(@ptrCast(search_text));
    if (search_entry != null) _ = gtk.connect(search_entry, "activate", onSearchEntryActivate, &state);
    _ = gtk.connect(replace_text, "activate", onSearchEntryActivate, &state);

    _ = gtk.connect(window, "close-request", onCloseRequest, &state);

    loadOptions(&state);
    updateReplacementEnabled(&state);
    if (gtk.isEditable(search_text)) {
        const entry = c.gtk_combo_box_get_child(@ptrCast(search_text));
        if (gtk.isEditable(entry)) c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
    }

    defer {
        for (state.history.items) |entry| gpa.free(entry);
        state.history.deinit(gpa);
    }

    _ = gtk.runModal(gpa, window);
    // `reject()` stores the options; so does closing the window.
    saveOptions(&state);
}

/// Replaces the combo box contents with `state.history`.
fn refreshHistoryWidget(state: *DialogState) void {
    const gpa = state.app.gpa;
    c.gtk_combo_box_text_remove_all(@ptrCast(state.search_text));
    for (state.history.items) |entry| {
        if (entry.len == 0) continue;
        const z = gtk.dupeZ(gpa, entry) catch continue;
        defer gpa.free(z);
        c.gtk_combo_box_text_append_text(@ptrCast(state.search_text), z.ptr);
    }
}

fn modeLabel(mode: search_cmd.SearchMode) []const u8 {
    return switch (mode) {
        .text => "Text",
        .note => "Note",
        .actor => "Actor",
        .style => "Style",
    };
}

fn actionButton(parent: gtk.Widget, text: []const u8, state: *DialogState) gtk.Widget {
    const button = gtk.button(text);
    _ = gtk.connect(button, "clicked", onAction, state);
    gtk.boxAppend(parent, button);
    return button;
}

//// `_load_opt`.
fn loadOptions(state: *DialogState) void {
    const gpa = state.app.gpa;
    var opts = Options.load(state.app.api, gpa) catch return;
    defer opts.free(gpa);

    for (state.history.items) |entry| gpa.free(entry);
    state.history.clearRetainingCapacity();
    for (opts.history) |entry| {
        if (entry.len == 0) continue;
        state.history.append(gpa, gpa.dupe(u8, entry) catch continue) catch {};
    }
    refreshHistoryWidget(state);
    c.gtk_check_button_set_active(@ptrCast(state.case_checkbox), if (opts.case_sensitive) gtk.TRUE else gtk.FALSE);
    c.gtk_check_button_set_active(@ptrCast(state.regex_checkbox), if (opts.use_regexes) gtk.TRUE else gtk.FALSE);
    selectMode(state, opts.mode);
}

/// `_save_opt`: stores the history, the flags and the mode.
fn saveOptions(state: *DialogState) void {
    const gpa = state.app.gpa;
    const opt = &state.app.cfg.opt;

    // `[itemText(i) for i in range(count())]` — the items `_push_search_history`
    // maintains, in widget order (newest first). `Options.put` takes ownership
    // of the value, so the strings are allocated with the option allocator and
    // only freed here when the write itself fails.
    var list: cfg.Value = .{ .list = .empty };
    for (state.history.items) |entry| {
        if (entry.len == 0) continue;
        const copy = gpa.dupe(u8, entry) catch continue;
        list.list.append(gpa, .{ .string = copy }) catch gpa.free(copy);
    }
    opt.put("search.history", list) catch list.deinit(gpa);

    opt.put("search.case_sensitive", .{ .boolean = c.gtk_check_button_get_active(@ptrCast(state.case_checkbox)) != 0 }) catch {};
    opt.put("search.use_regexes", .{ .boolean = c.gtk_check_button_get_active(@ptrCast(state.regex_checkbox)) != 0 }) catch {};
    opt.put("search.mode", .{ .integer = currentMode(state).toInt() }) catch {};
}

/// `self._text` (`search_text_edit.currentText()`).
fn searchText(state: *DialogState) []const u8 {
    const entry = c.gtk_combo_box_get_child(@ptrCast(state.search_text));
    if (entry != null and gtk.isEditable(entry)) return gtk.editableText(entry);
    return "";
}

fn targetText(state: *DialogState) []const u8 {
    return gtk.editableText(state.replace_text);
}

fn selectMode(state: *DialogState, mode: search_cmd.SearchMode) void {
    for (all_modes, 0..) |candidate, i| {
        const active = candidate == mode;
        c.gtk_check_button_set_active(state.mode_buttons[i], if (active) gtk.TRUE else gtk.FALSE);
    }
}

fn currentMode(state: *DialogState) search_cmd.SearchMode {
    for (all_modes, 0..) |mode, i| {
        if (c.gtk_check_button_get_active(state.mode_buttons[i]) != 0) return mode;
    }
    return .text;
}

/// `_update_replacement_enabled`: the selection decides.
fn updateReplacementEnabled(state: *DialogState) void {
    if (!state.show_replace) return;
    const selection = widgetSelection(state.app, currentMode(state));
    c.gtk_widget_set_sensitive(
        state.replace_sel,
        if (selection.start != selection.end) gtk.TRUE else gtk.FALSE,
    );
}

/// The compiled pattern of the dialog (`_search_regex`); `null` when the
/// pattern is invalid (Python's `re.error` would propagate, here the error is
/// reported and the action is skipped).
fn compileSearch(state: *DialogState) ?search_regex.Regex {
    var diag: search_regex.Diagnostic = .{};
    const regex = search_cmd.createSearchRegex(
        searchText(state),
        c.gtk_check_button_get_active(@ptrCast(state.case_checkbox)) != 0,
        c.gtk_check_button_get_active(@ptrCast(state.regex_checkbox)) != 0,
        &diag,
    ) catch |err| switch (err) {
        error.OutOfMemory => return null,
        error.BadPattern => {
            state.app.api.log.err("invalid search pattern: {s} at {d}", .{ diag.text, diag.offset });
            return null;
        },
    };
    return regex;
}

/// `_save_opt` + `action(sender)`.
fn onAction(sender: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const button: gtk.Widget = @ptrCast(sender);
    saveOptions(state);

    if (button == state.replace_sel) {
        if (replaceSelection(state.app, currentMode(state), targetText(state))) {
            updateReplacementEnabled(state);
        }
    } else if (button == state.replace_all) {
        runReplaceAll(state);
    } else if (button == state.find_prev) {
        _ = runSearch(state, true);
        updateReplacementEnabled(state);
    } else if (button == state.find_next) {
        _ = runSearch(state, false);
        updateReplacementEnabled(state);
    } else if (button == state.count_button) {
        runCount(state);
    }
}

/// `_push_search_history`: moves the current search text to the top of the
/// combo box, dropping an older identical entry.
fn pushSearchHistory(state: *DialogState) void {
    const gpa = state.app.gpa;
    const text = searchText(state);
    if (text.len == 0) return;

    const top = gpa.dupe(u8, text) catch return;
    var updated: std.ArrayList([]u8) = .empty;
    errdefer {
        for (updated.items) |entry| gpa.free(entry);
        updated.deinit(gpa);
    }
    updated.append(gpa, top) catch {
        gpa.free(top);
        return;
    };
    for (state.history.items) |entry| {
        if (updated.items.len >= max_history_entries) break;
        if (std.mem.eql(u8, entry, text)) continue;
        updated.append(gpa, gpa.dupe(u8, entry) catch continue) catch {};
    }

    for (state.history.items) |entry| gpa.free(entry);
    state.history.deinit(gpa);
    state.history = updated;
    refreshHistoryWidget(state);
    saveOptions(state);
}

fn runSearch(state: *DialogState, reverse: bool) bool {
    pushSearchHistory(state);
    var regex = compileSearch(state) orelse return false;
    defer regex.deinit();

    const selection = widgetSelection(state.app, currentMode(state));
    const result = search_cmd.find(
        state.app.api,
        currentMode(state),
        &regex,
        reverse,
        selection,
        state.app.gpa,
    ) catch return false;

    if (result) |found| {
        state.app.api.subs.setSelectedIndexes(&.{found.index}) catch {};
        selectInWidget(state.app, currentMode(state), found.match);
        return true;
    }

    _ = state.app.api.gui.messageBox("Information", "No occurences found.", &.{.ok}, .ok);
    return false;
}

fn runReplaceAll(state: *DialogState) void {
    pushSearchHistory(state);
    var regex = compileSearch(state) orelse return;
    defer regex.deinit();

    const count = search_cmd.replaceAll(
        state.app.api,
        currentMode(state),
        &regex,
        targetText(state),
        state.app.gpa,
    ) catch return;

    const message = if (count > 0)
        state.app.gpa.print("Replaced {d} occurences.", .{count}) catch return
    else
        state.app.gpa.dupe(u8, "No occurences found.") catch return;
    defer state.app.gpa.free(message);
    _ = state.app.api.gui.messageBox("Information", message, &.{.ok}, .ok);
}

fn runCount(state: *DialogState) void {
    pushSearchHistory(state);
    var regex = compileSearch(state) orelse return;
    defer regex.deinit();

    const count = search_cmd.count(
        state.app.api,
        currentMode(state),
        &regex,
        state.app.gpa,
    ) catch return;

    const message = if (count > 0)
        state.app.gpa.print("Found {d} occurences.", .{count}) catch return
    else
        state.app.gpa.dupe(u8, "No occurences found.") catch return;
    defer state.app.gpa.free(message);
    _ = state.app.api.gui.messageBox("Information", message, &.{.ok}, .ok);
}

/// Enter in the search or replacement field behaves like the default button.
fn onSearchEntryActivate(_: ?*c.GtkEntry, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    saveOptions(state);
    _ = runSearch(state, false);
    updateReplacementEnabled(state);
}

fn onCancel(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 0);
}

fn onCloseRequest(_: ?*c.GtkWindow, data: ?*anyopaque) callconv(.c) c.gboolean {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    saveOptions(state);
    return gtk.FALSE;
}

const cfg = @import("cfg");

const testing = std.testing;

test "history pushes the newest entry and drops the older copy" {
    const gpa = testing.allocator;
    const updated = try pushHistory(gpa, &.{ "a", "b" }, "a");
    defer freeHistory(gpa, updated);
    try testing.expectEqual(@as(usize, 2), updated.len);
    try testing.expectEqualStrings("a", updated[0]);
    try testing.expectEqualStrings("b", updated[1]);

    // Only the first match is removed, like `QComboBox.findText`.
    const repeated = try pushHistory(gpa, &.{ "a", "b", "a" }, "a");
    defer freeHistory(gpa, repeated);
    try testing.expectEqual(@as(usize, 3), repeated.len);
    try testing.expectEqualStrings("a", repeated[0]);
    try testing.expectEqualStrings("b", repeated[1]);
    try testing.expectEqualStrings("a", repeated[2]);
}

test "history keeps at most MAX_HISTORY_ENTRIES" {
    const gpa = testing.allocator;
    var source: std.ArrayList([]const u8) = .empty;
    defer source.deinit(gpa);
    var buffers: [40][4]u8 = undefined;
    for (0..40) |i| {
        const text = try std.fmt.bufPrint(&buffers[i], "{d:0>3}", .{i});
        try source.append(gpa, text);
    }
    const updated = try pushHistory(gpa, source.items, "new");
    defer freeHistory(gpa, updated);
    try testing.expectEqual(max_history_entries, updated.len);
    try testing.expectEqualStrings("new", updated[0]);
    try testing.expectEqualStrings("000", updated[1]);
}

test "search modes have the widget and label of the python handlers" {
    try testing.expectEqualStrings("Text", modeLabel(.text));
    try testing.expectEqualStrings("Note", modeLabel(.note));
    try testing.expectEqualStrings("Actor", modeLabel(.actor));
    try testing.expectEqualStrings("Style", modeLabel(.style));
    try testing.expectEqual(api.TargetWidget.text_editor, search_cmd.subjectWidgetName(.text));
    try testing.expectEqual(api.TargetWidget.style_editor, search_cmd.subjectWidgetName(.style));
}

test "entry points are analysed" {
    _ = &show;
    _ = &repeat;
    _ = &widgetText;
    _ = &setWidgetText;
    _ = &widgetSelection;
    _ = &selectInWidget;
    _ = &replaceSelection;
}
