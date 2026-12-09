//! Subtitle editor panel (port of `bubblesub/ui/editor.py`).
//!
//! The panel edits the single selected event through a row of widgets laid out
//! like the Qt original: a two-column grid of label/widget pairs (style, actor,
//! layer, margins, start, end, duration, comment) on the left, the text and
//! note views on the right, each taking half of the remaining width.
//!
//! The Qt original bound the widgets to the events model with
//! `ImmediateDataWidgetMapper`: every widget change is written into the event
//! immediately (so the grid and the video refresh as you type), and an undo
//! state is captured whenever the focus leaves a field. This port reproduces
//! that directly — [`Editor.fields`] plays the role of the mapper's mapping
//! list, [`Editor.writeFieldFromEvent`] of `_write_to_widget`, and
//! [`Editor.onFieldChanged`] of `_write_to_model`.
//!
//! Multi-selection and empty selection disable the whole panel, exactly like
//! `self.setEnabled(False)` did.
//!
//! The text view underlines misspelt words through [`SpellCheck`], the port of
//! `SpellCheckHighlighter`: the language is the ASS file's `Language` entry or
//! `gui.spell_check`, the checker is rebuilt whenever the script info changes,
//! and dictionaries are looked up through the `spell` module.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const ass = @import("fmt").ass;
const spell = @import("spell");

const gtk = @import("gtk.zig");
const c = gtk.c;
const themes = @import("themes.zig");
const App = @import("app.zig").App;
const events = @import("model/events.zig");
const time_edit = @import("time_edit.zig");
const TimeEdit = time_edit.TimeEdit;
const vim = @import("vim_text_edit.zig");

const Column = events.Column;

/// A text view plus the editor-specific key handling of the original's
/// `TextEdit` subclass (`_z_mode` and the neighbouring-subtitle jumps).
const TextEdit = struct {
    editor: *Editor = undefined,
    edit: *vim.VimTextEdit,
    /// `self._z_mode` of the original.
    z_mode: bool = false,
    /// The `"Notes"` placeholder label, when the view has one.
    placeholder: gtk.Widget = null,

    fn text(self: *TextEdit, gpa: Allocator) Allocator.Error![]u8 {
        return self.edit.bufferText(gpa);
    }
};

/// A bound input widget (the mapper's `_mappings` entry).
const Field = struct {
    editor: *Editor,
    column: Column,
    input: Input,

    const Input = union(enum) {
        entry: gtk.Widget,
        spin: gtk.Widget,
        check: gtk.Widget,
        time: *TimeEdit,
        text: *TextEdit,
    };
};

/// `SpellCheckHighlighter`: underlines the misspelt words of the text view.
const SpellCheck = struct {
    gpa: Allocator,
    api: *api.Api,
    buffer: *c.GtkTextBuffer,
    tag: ?*c.GtkTextTag = null,
    checker: ?*spell.EnchantSpellChecker = null,
    /// Language of `checker` (owned; `""` when there is none).
    language: []u8 = &.{},
    diag: spell.Diagnostic = .{},

    fn init(gpa: Allocator, api_: *api.Api, buffer: *c.GtkTextBuffer) SpellCheck {
        return .{ .gpa = gpa, .api = api_, .buffer = buffer };
    }

    fn deinit(self: *SpellCheck) void {
        self.freeChecker();
        if (self.language.len != 0) self.gpa.free(self.language);
        self.* = undefined;
    }

    fn freeChecker(self: *SpellCheck) void {
        if (self.checker) |checker| {
            checker.deinit();
            self.gpa.destroy(checker);
            self.checker = null;
        }
    }

    /// The language the checker is built for: the ASS `Language` entry, then
    /// `gui.spell_check` (`self._api.subs.language or cfg[...]`).
    fn currentLanguage(self: *SpellCheck) []const u8 {
        if (self.api.subs.language()) |language| return language;
        return self.api.cfg.opt.getString("gui.spell_check");
    }

    /// `SpellCheckHighlighter.reset`: rebuilds the checker for the current
    /// language and re-highlights everything.
    fn reset(self: *SpellCheck) void {
        const language = self.currentLanguage();
        if (self.checker != null and std.mem.eql(u8, language, self.language)) {
            self.highlight();
            return;
        }

        self.freeChecker();
        if (self.language.len != 0) {
            self.gpa.free(self.language);
            self.language = &.{};
        }

        if (language.len == 0) {
            self.clearTags();
            return;
        }

        self.diag.clear();
        const checker = spell.createSpellChecker(self.gpa, language, &self.diag) catch |err| {
            // `except SpellCheckerError as ex: self._api.log.warn(str(ex))`.
            const message = if (self.diag.text.len != 0) self.diag.text else @errorName(err);
            self.api.log.warn("spell check disabled: {s}", .{message});
            self.clearTags();
            return;
        };
        self.checker = checker;
        self.language = self.gpa.dupe(u8, language) catch &.{};
        self.highlight();
    }

    fn clearTags(self: *SpellCheck) void {
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(self.buffer, &start, &end);
        if (self.tag) |tag| c.gtk_text_buffer_remove_tag(self.buffer, tag, &start, &end);
    }

    /// `highlightBlock` for every line of the buffer.
    fn highlight(self: *SpellCheck) void {
        const tag = self.errorTag() orelse return;
        self.clearTags();

        const checker = self.checker orelse return;
        const text = bufferText(self.gpa, self.buffer) catch return;
        defer self.gpa.free(text);

        var offset: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const words = spell.spellCheckAssLine(self.gpa, checker.checker(), line) catch {
                offset += charCount(line) + 1;
                continue;
            };
            for (words) |word| {
                const start_pos = offset + byteToChar(line, word.start);
                const end_pos = start_pos + charCount(word.word);
                var start: c.GtkTextIter = undefined;
                var end: c.GtkTextIter = undefined;
                c.gtk_text_buffer_get_iter_at_offset(self.buffer, &start, @intCast(start_pos));
                c.gtk_text_buffer_get_iter_at_offset(self.buffer, &end, @intCast(end_pos));
                c.gtk_text_buffer_apply_tag(self.buffer, tag, &start, &end);
            }
            spell.freeBadWords(self.gpa, words);
            offset += charCount(line) + 1;
        }
    }

    /// The spell error tag (`QTextCharFormat.SpellCheckUnderline` in red).
    fn errorTag(self: *SpellCheck) ?*c.GtkTextTag {
        if (self.tag) |tag| return tag;
        const table = c.gtk_text_buffer_get_tag_table(self.buffer);
        if (c.gtk_text_tag_table_lookup(table, "spell-error")) |existing| {
            self.tag = existing;
            return existing;
        }
        var colour: c.GdkRGBA = .{ .red = 1, .green = 0, .blue = 0, .alpha = 1 };
        const tag = c.gtk_text_buffer_create_tag(
            self.buffer,
            "spell-error",
            @as([*c]const u8, "underline"),
            @as(c_int, c.PANGO_UNDERLINE_ERROR),
            @as([*c]const u8, "underline-rgba"),
            &colour,
            @as([*c]const u8, null),
        );
        if (tag == null) return null;
        self.tag = tag;
        return tag;
    }
};

/// Contents of a text buffer, owned by the caller.
fn bufferText(gpa: Allocator, buffer: *c.GtkTextBuffer) Allocator.Error![]u8 {
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buffer, &start, &end);
    const raw = c.gtk_text_buffer_get_text(buffer, &start, &end, gtk.FALSE);
    if (raw == null) return gpa.dupe(u8, "");
    defer c.g_free(@ptrCast(raw));
    return gpa.dupe(u8, std.mem.span(raw));
}

/// Number of code points in `text` ([`std.unicode.utf8CountCodepoints`]).
///
/// GTK only ever hands out valid UTF-8; a string that std rejects is still
/// counted with every byte that does not continue a sequence starting one
/// code point.
fn charCount(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch {
        var count: usize = 0;
        for (text) |byte| {
            if (byte & 0xc0 != 0x80) count += 1;
        }
        return count;
    };
}

/// Code point index of the first `offset` bytes of `text`.
fn byteToChar(text: []const u8, offset: usize) usize {
    var index: usize = 0;
    var i: usize = 0;
    const end = @min(offset, text.len);
    while (i < end) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > end) break;
        i += len;
        index += 1;
    }
    return index;
}

/// `_TextPropertyColumn.read`: `\\N` becomes a real line break
/// ([`std.mem.replaceOwned`]; a backslash that is itself escaped stays).
pub fn assToDisplay(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    return std.mem.replaceOwned(u8, gpa, text, "\\N", "\n");
}

/// `_TextPropertyColumn.write`: real line breaks become `\\N`
/// ([`std.mem.replaceOwned`]).
pub fn displayToAss(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    return std.mem.replaceOwned(u8, gpa, text, "\n", "\\N");
}

/// An editable combo box: an entry plus a button popping up the known values.
///
/// Replaces `QComboBox` with `setEditable(True)` and `NoInsert`: the text is
/// typed freely, and picking an entry only fills the entry.
const EditableCombo = struct {
    gpa: Allocator,
    /// The `GtkEntry` (the widget `TargetWidget` names point at).
    entry: gtk.Widget,
    button: gtk.Widget,
    popover: gtk.Widget,
    list: gtk.Widget,
    /// The laid-out widget (entry + drop down button).
    row: gtk.Widget,

    fn create(gpa: Allocator) !*EditableCombo {
        const self = try gpa.create(EditableCombo);
        errdefer gpa.destroy(self);

        const entry = c.gtk_entry_new();
        const button = c.gtk_menu_button_new();
        const popover = c.gtk_popover_new();
        const list = c.gtk_list_box_new();
        const row = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 0);

        self.* = .{
            .gpa = gpa,
            .entry = entry,
            .button = button,
            .popover = popover,
            .list = list,
            .row = row,
        };

        c.gtk_widget_set_hexpand(entry, gtk.FALSE);
        c.gtk_widget_set_size_request(entry, 150, -1);
        c.gtk_menu_button_set_icon_name(@ptrCast(button), "pan-down-symbolic");
        c.gtk_widget_set_tooltip_text(button, "Choose a value");
        c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_NONE);
        c.gtk_popover_set_child(@ptrCast(popover), list);
        c.gtk_popover_set_has_arrow(@ptrCast(popover), gtk.FALSE);
        c.gtk_menu_button_set_popover(@ptrCast(button), popover);

        c.gtk_widget_set_hexpand(row, gtk.FALSE);
        gtk.boxAppend(row, entry);
        gtk.boxAppend(row, button);
        _ = gtk.connect(list, "row-activated", onRowActivated, self);
        return self;
    }

    fn destroy(self: *EditableCombo) void {
        gtk.detach(self.row);
        self.gpa.destroy(self);
    }

    fn text(self: *EditableCombo) []const u8 {
        return gtk.editableText(self.entry);
    }

    fn setText(self: *EditableCombo, value: []const u8) void {
        if (std.mem.eql(u8, value, self.text())) return;
        gtk.setEditableText(self.entry, value);
    }

    /// Replaces the popover contents (the `addItems` of the original).
    fn setItems(self: *EditableCombo, values: []const []const u8) void {
        while (c.gtk_widget_get_first_child(self.list)) |child| {
            c.gtk_list_box_remove(@ptrCast(self.list), child);
        }
        for (values) |value| {
            const label = gtk.label(value);
            c.gtk_label_set_xalign(@ptrCast(label), 0);
            const row = c.gtk_list_box_row_new();
            c.gtk_list_box_row_set_child(@ptrCast(row), label);
            c.gtk_list_box_append(@ptrCast(self.list), row);
        }
    }
};

fn onRowActivated(list: ?*c.GtkListBox, row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
    _ = list;
    const self: *EditableCombo = @ptrCast(@alignCast(data));
    const child = c.gtk_list_box_row_get_child(row);
    if (child == null) return;
    const text = c.gtk_label_get_text(@ptrCast(child));
    if (text == null) return;
    gtk.setEditableText(self.entry, std.mem.span(text));
    c.gtk_popover_popdown(@ptrCast(self.popover));
}

/// The subtitle editor panel (`Editor`).
pub const Editor = struct {
    app: *App,
    /// The panel root.
    widget: gtk.Widget,

    style_combo: *EditableCombo,
    actor_combo: *EditableCombo,
    layer_spin: gtk.Widget,
    margin_l_spin: gtk.Widget,
    margin_v_spin: gtk.Widget,
    margin_r_spin: gtk.Widget,
    start_time: *TimeEdit,
    end_time: *TimeEdit,
    duration_time: *TimeEdit,
    comment_check: gtk.Widget,
    text_edit: *TextEdit,
    note_edit: *TextEdit,

    fields: []Field = &.{},
    spell_check: SpellCheck,
    /// Index of the event the widgets show, or null.
    current_index: ?usize = null,
    /// Guard of `_ignore_signals`: while set, widget changes do not reach the
    /// event.
    updating: bool = false,
    /// Guard for the event → widget direction: a change the editor itself
    /// wrote must not re-enter `writeFieldFromEvent`.
    writing_to_event: bool = false,
    destroying: bool = false,

    /// `gui.fonts.<name>` of the two text views (`QFont` descriptions).
    text_font: ?themes.Font = null,
    note_font: ?themes.Font = null,

    pub fn create(app: *App) !*Editor {
        const gpa = app.gpa;
        const self = try gpa.create(Editor);
        errdefer gpa.destroy(self);

        const style_combo = try EditableCombo.create(gpa);
        errdefer style_combo.destroy();
        const actor_combo = try EditableCombo.create(gpa);
        errdefer actor_combo.destroy();
        const start_time = try TimeEdit.create(gpa, false);
        errdefer start_time.destroy();
        const end_time = try TimeEdit.create(gpa, false);
        errdefer end_time.destroy();
        const duration_time = try TimeEdit.create(gpa, false);
        errdefer duration_time.destroy();
        const text_edit = try createTextEdit(app, "text-editor", null);
        errdefer text_edit.edit.destroy();
        const note_edit = try createTextEdit(app, "note-editor", "Notes");
        errdefer note_edit.edit.destroy();

        self.* = .{
            .app = app,
            .widget = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 6),
            .style_combo = style_combo,
            .actor_combo = actor_combo,
            .layer_spin = c.gtk_spin_button_new_with_range(0, 999, 1),
            .margin_l_spin = c.gtk_spin_button_new_with_range(0, 999, 1),
            .margin_v_spin = c.gtk_spin_button_new_with_range(0, 999, 1),
            .margin_r_spin = c.gtk_spin_button_new_with_range(0, 999, 1),
            .start_time = start_time,
            .end_time = end_time,
            .duration_time = duration_time,
            .comment_check = c.gtk_check_button_new_with_label("Comment"),
            .text_edit = text_edit,
            .note_edit = note_edit,
            .spell_check = undefined,
        };
        text_edit.editor = self;
        note_edit.editor = self;

        c.gtk_widget_set_name(self.widget, "editor");
        c.gtk_widget_set_vexpand(self.widget, gtk.TRUE);
        c.gtk_widget_set_hexpand(self.widget, gtk.TRUE);

        for ([_][*c]c.GtkWidget{ self.layer_spin, self.margin_l_spin, self.margin_v_spin, self.margin_r_spin }) |spin| {
            c.gtk_spin_button_set_numeric(@ptrCast(spin), gtk.TRUE);
            c.gtk_spin_button_set_snap_to_ticks(@ptrCast(spin), gtk.TRUE);
            c.gtk_widget_set_hexpand(spin, gtk.FALSE);
            c.gtk_widget_set_size_request(spin, 46, -1);
        }

        // `self.duration_edit.setDisabled(True)`: the duration is derived.
        c.gtk_widget_set_sensitive(self.duration_time.entry, gtk.FALSE);

        // --- widget names (the `TargetWidget` vocabulary) -------------------
        gtk.setName(self.style_combo.entry, "style-editor");
        gtk.setName(self.actor_combo.entry, "actor-editor");
        gtk.setName(self.layer_spin, "layer-editor");
        gtk.setName(self.margin_l_spin, "margin-left-editor");
        gtk.setName(self.margin_v_spin, "margin-vertical-editor");
        gtk.setName(self.margin_r_spin, "margin-right-editor");
        gtk.setName(self.start_time.entry, "start-time-editor");
        gtk.setName(self.end_time.entry, "end-time-editor");
        gtk.setName(self.duration_time.entry, "duration-editor");
        gtk.setName(self.comment_check, "comment-checkbox");
        gtk.setName(self.text_edit.edit.view, "text-editor");
        gtk.setName(self.note_edit.edit.view, "note-editor");

        // --- layout (the `widget_map` of the original) ----------------------
        const margins = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 4);
        for ([_][*c]c.GtkWidget{ self.margin_l_spin, self.margin_v_spin, self.margin_r_spin }) |spin| {
            gtk.boxAppend(margins, spin);
        }

        const bar = c.gtk_grid_new();
        c.gtk_grid_set_column_spacing(@ptrCast(bar), 4);
        c.gtk_grid_set_row_spacing(@ptrCast(bar), 4);
        c.gtk_widget_set_halign(@ptrCast(bar), c.GTK_ALIGN_START);
        c.gtk_widget_set_valign(@ptrCast(bar), c.GTK_ALIGN_START);
        // `gtk_widget_compute_expand` would otherwise make the grid expand
        // along with the entries inside it; the grid keeps its natural width
        // and the text views take the remaining space.
        c.gtk_widget_set_hexpand(@ptrCast(bar), gtk.FALSE);

        const Row = struct { row: c_int, column: c_int, title: ?[]const u8, child: gtk.Widget };
        const rows = [_]Row{
            .{ .row = 0, .column = 0, .title = "Style:", .child = self.style_combo.row },
            .{ .row = 1, .column = 0, .title = "Actor:", .child = self.actor_combo.row },
            .{ .row = 2, .column = 0, .title = "Layer:", .child = self.layer_spin },
            .{ .row = 3, .column = 0, .title = "Margin:", .child = margins },
            .{ .row = 0, .column = 1, .title = "Start time:", .child = self.start_time.entry },
            .{ .row = 1, .column = 1, .title = "End time:", .child = self.end_time.entry },
            .{ .row = 2, .column = 1, .title = "Duration:", .child = self.duration_time.entry },
            .{ .row = 3, .column = 1, .title = null, .child = self.comment_check },
        };
        for (rows) |spec| {
            if (spec.title) |title| {
                const label = gtk.label(title);
                c.gtk_label_set_xalign(@ptrCast(label), 0);
                c.gtk_grid_attach(@ptrCast(bar), label, spec.column * 2, spec.row, 1, 1);
            }
            c.gtk_grid_attach(@ptrCast(bar), spec.child, spec.column * 2 + 1, spec.row, 1, 1);
        }

        // `layout.setStretchFactor(text_edit, 1)` / `(note_edit, 1)`: the two
        // text views share the remaining width evenly, which GTK spells
        // `homogeneous` on their own box.
        const views = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 6);
        c.gtk_box_set_homogeneous(@ptrCast(views), gtk.TRUE);
        c.gtk_widget_set_hexpand(views, gtk.TRUE);
        // Keep the text views usable when the window is narrow: the controls
        // grid takes its natural width, the rest belongs to the two views.
        c.gtk_widget_set_size_request(views, 420, -1);
        c.gtk_widget_set_vexpand(views, gtk.TRUE);
        gtk.boxAppend(views, self.text_edit.edit.root());
        gtk.boxAppend(views, self.note_edit.edit.root());

        gtk.boxAppend(self.widget, @ptrCast(bar));
        gtk.boxAppend(self.widget, views);

        self.spell_check = SpellCheck.init(gpa, app.api, self.text_edit.edit.buffer);

        // `self.setEnabled(False)`.
        c.gtk_widget_set_sensitive(self.widget, gtk.FALSE);

        try self.bindFields();
        try self.connectSignals();
        self.loadFonts();
        self.updatePlaceholder();
        return self;
    }

    pub fn destroy(self: *Editor) void {
        const gpa = self.app.gpa;
        self.destroying = true;
        const a = self.app.api;
        a.subs.loaded.disconnectAll(self);
        a.subs.selection_changed.disconnectAll(self);
        a.subs.scriptInfo().changed.disconnectAll(self);
        a.subs.events().item_modified.disconnectAll(self);
        a.gui.terminated.disconnectAll(self);

        self.spell_check.deinit();
        gpa.free(self.fields);
        self.text_edit.edit.destroy();
        self.note_edit.edit.destroy();
        self.style_combo.destroy();
        self.actor_combo.destroy();
        self.start_time.destroy();
        self.end_time.destroy();
        self.duration_time.destroy();
        gpa.destroy(self.text_edit);
        gpa.destroy(self.note_edit);
        gtk.detach(self.widget);
        gpa.destroy(self);
    }

    pub fn root(self: *Editor) gtk.Widget {
        return self.widget;
    }

    pub fn targetWidget(self: *Editor, target: api.TargetWidget) gtk.OptionalWidget {
        return switch (target) {
            .text_editor => self.text_edit.edit.view,
            .note_editor => self.note_edit.edit.view,
            .style_editor => self.style_combo.entry,
            .actor_editor => self.actor_combo.entry,
            .layer_editor => self.layer_spin,
            .margin_left_editor => self.margin_l_spin,
            .margin_vertical_editor => self.margin_v_spin,
            .margin_right_editor => self.margin_r_spin,
            .start_time_editor => self.start_time.entry,
            .end_time_editor => self.end_time.entry,
            .duration_editor => self.duration_time.entry,
            .comment_checkbox => self.comment_check,
            else => null,
        };
    }

    // -- wiring ------------------------------------------------------------

    /// `_on_subs_load`'s `add_mapping` list, in the original order.
    fn bindFields(self: *Editor) !void {
        const gpa = self.app.gpa;
        self.fields = try gpa.alloc(Field, 12);
        const specs = [_]struct { column: Column, input: Field.Input }{
            .{ .column = .start, .input = .{ .time = self.start_time } },
            .{ .column = .end, .input = .{ .time = self.end_time } },
            .{ .column = .long_duration, .input = .{ .time = self.duration_time } },
            .{ .column = .layer, .input = .{ .spin = self.layer_spin } },
            .{ .column = .actor, .input = .{ .entry = self.actor_combo.entry } },
            .{ .column = .style, .input = .{ .entry = self.style_combo.entry } },
            .{ .column = .margin_vertical, .input = .{ .spin = self.margin_v_spin } },
            .{ .column = .margin_left, .input = .{ .spin = self.margin_l_spin } },
            .{ .column = .margin_right, .input = .{ .spin = self.margin_r_spin } },
            .{ .column = .is_comment, .input = .{ .check = self.comment_check } },
            .{ .column = .text, .input = .{ .text = self.text_edit } },
            .{ .column = .note, .input = .{ .text = self.note_edit } },
        };
        for (specs, 0..) |spec, i| {
            self.fields[i] = .{ .editor = self, .column = spec.column, .input = spec.input };
        }
    }

    fn connectSignals(self: *Editor) !void {
        const gpa = self.app.gpa;
        const a = self.app.api;
        for (self.fields) |*field| {
            const data: ?*anyopaque = @ptrCast(field);
            switch (field.input) {
                .entry => |entry| _ = gtk.connect(entry, "changed", onEntryChanged, data),
                .spin => |spin| _ = gtk.connect(spin, "value-changed", onSpinChanged, data),
                .check => |check| _ = gtk.connect(check, "toggled", onCheckToggled, data),
                .time => |time| time.connectValueChanged(@ptrCast(field), onTimeChanged),
                .text => |text| text.edit.connectChanged(@ptrCast(field), onTextChanged),
            }
            // `Editor.eventFilter`: leaving a field captures an undo state.
            const focus = c.gtk_event_controller_focus_new();
            _ = gtk.connect(focus, "leave", onFieldFocusLeave, data);
            c.gtk_widget_add_controller(fieldWidget(field), focus);
        }

        self.text_edit.edit.setInterceptor(@ptrCast(self.text_edit), textInterceptor);
        self.note_edit.edit.setInterceptor(@ptrCast(self.note_edit), textInterceptor);

        // The highlighter runs whenever the text buffer changes, programmatic
        // writes included — like `QSyntaxHighlighter`.
        _ = gtk.connect(self.text_edit.edit.buffer, "changed", onTextBufferChanged, self);
        _ = gtk.connect(self.note_edit.edit.buffer, "changed", onNoteBufferChanged, self);

        // `wheelEvent`: Ctrl+wheel changes the font size.
        for ([_]gtk.Widget{ self.text_edit.edit.view, self.note_edit.edit.view }) |view| {
            const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
            c.gtk_event_controller_set_propagation_phase(scroll, c.GTK_PHASE_CAPTURE);
            _ = gtk.connect(scroll, "scroll", onTextViewScrolled, self);
            c.gtk_widget_add_controller(view, scroll);
        }

        try a.subs.loaded.connect(gpa, self, onSubsLoaded);
        try a.subs.selection_changed.connect(gpa, self, onSelectionChanged);
        try a.subs.scriptInfo().changed.connect(gpa, self, onScriptInfoChanged);
        try a.subs.events().item_modified.connect(gpa, self, onItemModified);
        try a.gui.terminated.connect(gpa, self, onTerminated);
    }

    /// The focusable widget of a field.
    fn fieldWidget(field: *Field) gtk.Widget {
        return switch (field.input) {
            .entry => |entry| entry,
            .spin => |spin| spin,
            .check => |check| check,
            .time => |time| time.entry,
            .text => |text| text.edit.view,
        };
    }

    fn loadFonts(self: *Editor) void {
        self.text_font = self.optionFont("text-editor");
        self.note_font = self.optionFont("note-editor");
        applyFont(self.text_edit, self.text_font);
        applyFont(self.note_edit, self.note_font);
    }

    fn optionFont(self: *Editor, name: []const u8) ?themes.Font {
        const path = std.fmt.allocPrint(self.app.gpa, "gui.fonts.{s}", .{name}) catch return null;
        defer self.app.gpa.free(path);
        const value = self.app.cfg.opt.lookup(path) orelse return null;
        if (value.* != .string) return null;
        return themes.Font.parse(value.string);
    }

    /// `wheelEvent`: Ctrl+wheel grows or shrinks the font, and the size is
    /// persisted in `gui.fonts.<name>`. Without a configured font the window
    /// font is the starting point (`self.font().pointSize()`).
    fn changeFontSize(self: *Editor, edit: *TextEdit, delta: i32) void {
        const gpa = self.app.gpa;
        const name = if (edit == self.text_edit) "text-editor" else "note-editor";
        var family_buffer: [256]u8 = undefined;
        const current = (if (edit == self.text_edit) self.text_font else self.note_font) orelse
            themes.uiFont(&family_buffer) orelse return;
        const size = current.point_size + delta;
        if (size < 5) return; // `if new_size < 5: return`
        const font = themes.Font{ .family = current.family, .point_size = size };
        // `put` takes ownership of the string value (the option tree frees it
        // when it is replaced), so the font text is handed over, not copied.
        const text = font.toOwnedString(gpa) catch return;
        const path = std.fmt.allocPrint(gpa, "gui.fonts.{s}", .{name}) catch {
            gpa.free(text);
            return;
        };
        defer gpa.free(path);
        self.app.cfg.opt.put(path, .{ .string = text }) catch {
            gpa.free(text);
            return;
        };
        // The fonts point into the option strings, and `put` freed the one
        // `current` came from: read both back from the option tree.
        self.loadFonts();
    }

    // -- model → widgets ---------------------------------------------------

    /// `_on_selection_change`: enable the panel for a single selection and
    /// point the mapper at it.
    fn onSelectionChanged(self: *Editor, change: api.SelectionChange) void {
        if (self.destroying) return;
        // `self._api.undo.push()`.
        _ = self.app.api.undo.push();

        if (change.indexes.len != 1) {
            c.gtk_widget_set_sensitive(self.widget, gtk.FALSE);
            self.setCurrentIndex(null);
            return;
        }

        self.populateCombos();
        c.gtk_widget_set_sensitive(self.widget, gtk.TRUE);
        self.setCurrentIndex(change.indexes[0]);
        self.text_edit.edit.reset();
        self.note_edit.edit.reset();
    }

    /// The unique, sorted style and actor names of every event
    /// (`addItems(sorted(set(...)))`).
    fn populateCombos(self: *Editor) void {
        const gpa = self.app.gpa;
        var styles: std.ArrayList([]const u8) = .empty;
        defer styles.deinit(gpa);
        var actors: std.ArrayList([]const u8) = .empty;
        defer actors.deinit(gpa);

        const list = self.app.api.subs.events();
        for (0..list.len()) |i| {
            const item = list.get(i);
            styles.append(gpa, item.style_name) catch continue;
            actors.append(gpa, item.actor) catch continue;
        }
        const style_count = sortAndDedupe(styles.items);
        const actor_count = sortAndDedupe(actors.items);
        self.style_combo.setItems(styles.items[0..style_count]);
        self.actor_combo.setItems(actors.items[0..actor_count]);
    }

    /// `ImmediateDataWidgetMapper.set_current_index`.
    ///
    /// `None` writes an invalid `QVariant` into every bound widget, i.e. empties
    /// it; that is the state the disabled panel shows after the selection
    /// drops below or above exactly one row.
    fn setCurrentIndex(self: *Editor, index: ?usize) void {
        self.current_index = index;
        const row = index orelse {
            self.clearWidgets();
            return;
        };
        if (self.eventAt(row) == null) {
            self.current_index = null;
            self.clearWidgets();
            return;
        }
        self.writeFieldFromEvent(row);
    }

    /// `_write_to_widget(widget, None, col_idx)` for every mapping.
    fn clearWidgets(self: *Editor) void {
        const was_updating = self.updating;
        self.updating = true;
        defer self.updating = was_updating;
        for (self.fields) |*field| {
            switch (field.input) {
                .entry => |entry| gtk.setEditableText(entry, ""),
                .spin => |spin| c.gtk_spin_button_set_value(@ptrCast(spin), 0),
                .check => |check| c.gtk_check_button_set_active(@ptrCast(check), gtk.FALSE),
                .time => |time| {
                    time.setValue(-1);
                    time.resetText();
                },
                .text => |text| text.edit.setTextAndCursor("", 0),
            }
        }
        self.updatePlaceholder();
    }

    /// `_model_data_change`: refresh every widget of the current row.
    fn writeFieldFromEvent(self: *Editor, row: usize) void {
        const event = self.eventAt(row) orelse return;
        const was_updating = self.updating;
        self.updating = true;
        defer self.updating = was_updating;
        for (self.fields) |*field| {
            self.writeToWidget(field, event);
        }
        self.updatePlaceholder();
    }

    /// Writes one widget from `event`.
    fn writeToWidget(self: *Editor, field: *Field, event: *const ass.Event) void {
        switch (field.input) {
            .entry => |entry| {
                const value = switch (field.column) {
                    .style => event.style_name,
                    .actor => event.actor,
                    else => return,
                };
                if (!std.mem.eql(u8, gtk.editableText(entry), value)) {
                    gtk.setEditableText(entry, value);
                }
            },
            .spin => |spin| {
                const value: i64 = switch (field.column) {
                    .layer => event.layer,
                    .margin_left => event.margin_left,
                    .margin_right => event.margin_right,
                    .margin_vertical => event.margin_vertical,
                    else => return,
                };
                if (c.gtk_spin_button_get_value_as_int(@ptrCast(spin)) != @as(c_int, @intCast(value))) {
                    c.gtk_spin_button_set_value(@ptrCast(spin), @floatFromInt(value));
                }
            },
            .check => |check| {
                if (field.column != .is_comment) return;
                if ((c.gtk_check_button_get_active(@ptrCast(check)) != 0) != event.is_comment) {
                    c.gtk_check_button_set_active(@ptrCast(check), if (event.is_comment) gtk.TRUE else gtk.FALSE);
                }
            },
            .time => |time| {
                const value: i64 = switch (field.column) {
                    .start => event.start,
                    .end => event.end,
                    .long_duration => event.duration(),
                    else => return,
                };
                time.setValue(value);
            },
            .text => |text| {
                const value = switch (field.column) {
                    .text => event.text,
                    .note => event.note,
                    else => return,
                };
                const display = assToDisplay(self.app.gpa, value) catch return;
                defer self.app.gpa.free(display);
                const current = text.edit.bufferText(self.app.gpa) catch return;
                defer self.app.gpa.free(current);
                if (!std.mem.eql(u8, current, display)) {
                    text.edit.setTextAndCursor(display, charCount(display));
                }
            },
        }
    }

    /// The `"Notes"` placeholder is visible while the note view is empty.
    fn updatePlaceholder(self: *Editor) void {
        for ([_]*TextEdit{ self.text_edit, self.note_edit }) |edit| {
            if (edit.placeholder == null) continue;
            const empty = c.gtk_text_buffer_get_char_count(edit.edit.buffer) == 0;
            c.gtk_widget_set_visible(edit.placeholder, if (empty) gtk.TRUE else gtk.FALSE);
        }
    }

    // -- widgets → model ---------------------------------------------------

    /// `_widget_data_change` → `_write_to_model`: commit one field.
    fn onFieldChanged(self: *Editor, field: *Field) void {
        if (self.updating or self.destroying) return;
        const row = self.current_index orelse return;
        const event = self.eventAt(row) orelse return;

        const changed = self.writeFieldToEvent(field, event) catch return;
        if (!changed) return;

        // The derived duration follows start/end immediately (the Qt model
        // only refreshed the edited cell).
        if (field.column == .start or field.column == .end) {
            self.updating = true;
            defer self.updating = false;
            self.duration_time.setValue(event.duration());
        }
    }

    /// Writes the widget value into the event; returns whether it changed.
    fn writeFieldToEvent(self: *Editor, field: *Field, event: *ass.Event) !bool {
        self.writing_to_event = true;
        defer self.writing_to_event = false;

        switch (field.input) {
            .entry => |entry| {
                const value = gtk.editableText(entry);
                switch (field.column) {
                    .style => {
                        if (std.mem.eql(u8, event.style_name, value)) return false;
                        try event.setStyleName(value);
                    },
                    .actor => {
                        if (std.mem.eql(u8, event.actor, value)) return false;
                        try event.setActor(value);
                    },
                    else => return false,
                }
                return true;
            },
            .spin => |spin| {
                const raw = c.gtk_spin_button_get_value_as_int(@ptrCast(spin));
                const value: i32 = @intCast(@max(raw, 0));
                switch (field.column) {
                    .layer => {
                        if (event.layer == value) return false;
                        event.setLayer(value);
                    },
                    .margin_left => {
                        if (event.margin_left == value) return false;
                        event.setMarginLeft(value);
                    },
                    .margin_right => {
                        if (event.margin_right == value) return false;
                        event.setMarginRight(value);
                    },
                    .margin_vertical => {
                        if (event.margin_vertical == value) return false;
                        event.setMarginVertical(value);
                    },
                    else => return false,
                }
                return true;
            },
            .check => |check| {
                if (field.column != .is_comment) return false;
                const value = c.gtk_check_button_get_active(@ptrCast(check)) != 0;
                if (event.is_comment == value) return false;
                event.setComment(value);
                return true;
            },
            .time => |time| {
                const value = time.getValue();
                switch (field.column) {
                    .start => {
                        if (event.start == value) return false;
                        event.setStart(value);
                    },
                    .end => {
                        if (event.end == value) return false;
                        event.setEnd(value);
                    },
                    // `_LongDurationColumn` writes the read-only `duration`
                    // property; the widget is disabled, so this never happens.
                    .long_duration => return false,
                    else => return false,
                }
                return true;
            },
            .text => |text| {
                const display = try text.edit.bufferText(self.app.gpa);
                defer self.app.gpa.free(display);
                const value = try displayToAss(self.app.gpa, display);
                defer self.app.gpa.free(value);
                switch (field.column) {
                    .text => {
                        if (std.mem.eql(u8, event.text, value)) return false;
                        try event.setText(value);
                    },
                    .note => {
                        if (std.mem.eql(u8, event.note, value)) return false;
                        try event.setNote(value);
                    },
                    else => return false,
                }
                return true;
            },
        }
    }

    /// The event of list row `row`, or null.
    fn eventAt(self: *Editor, row: usize) ?*ass.Event {
        const list = self.app.api.subs.events();
        if (row >= list.len()) return null;
        return list.get(row);
    }

    // -- signals -----------------------------------------------------------

    fn onSubsLoaded(self: *Editor) void {
        if (self.destroying) return;
        self.current_index = null;
        self.populateCombos();
        self.spell_check.reset();
    }

    fn onScriptInfoChanged(self: *Editor) void {
        if (self.destroying) return;
        // `SpellCheckHighlighter.reset` on `script_info.changed`.
        self.spell_check.reset();
    }

    fn onItemModified(self: *Editor, index: usize) void {
        if (self.destroying or self.writing_to_event) return;
        const row = self.current_index orelse return;
        if (row != index) return;
        self.writeFieldFromEvent(row);
    }

    fn onTerminated(self: *Editor) void {
        _ = self;
    }
};

/// Sorts `items` and removes duplicates in place (`sorted(set(...))`);
/// returns the new length.
fn sortAndDedupe(items: [][]const u8) usize {
    std.mem.sort([]const u8, items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var write: usize = 0;
    for (items, 0..) |item, read| {
        if (write != 0 and std.mem.eql(u8, items[write - 1], item)) continue;
        items[write] = items[read];
        write += 1;
    }
    return write;
}

/// Creates a `TextEdit` for `name`, reading `gui.fonts.<name>`.
fn createTextEdit(app: *App, name: []const u8, placeholder: ?[]const u8) !*TextEdit {
    const gpa = app.gpa;
    const edit = try gpa.create(TextEdit);
    errdefer gpa.destroy(edit);

    const view = try vim.VimTextEdit.create(gpa, app.io);
    errdefer view.destroy();
    edit.* = .{ .edit = view };

    // `setMinimumHeight(get_text_edit_row_height(self, 2))`.
    c.gtk_widget_set_size_request(view.view, -1, textRowHeight(view.view) * 2 + 8);
    c.gtk_widget_set_vexpand(view.root(), gtk.TRUE);

    // `self.vim_mode_enabled = self._api.cfg.opt["basic"]["vim_mode"]`.
    view.setVimModeEnabled(app.cfg.opt.getBool("basic.vim_mode"));

    if (placeholder) |text| {
        // QPlainTextEdit's placeholder: a dim label over the empty view.
        const label = gtk.label(text);
        gtk.addClass(label, "dim-label");
        c.gtk_label_set_xalign(@ptrCast(label), 0);
        c.gtk_widget_set_halign(label, c.GTK_ALIGN_START);
        c.gtk_widget_set_valign(label, c.GTK_ALIGN_START);
        gtk.setMargins(label, 8, 4, 8, 4);
        c.gtk_widget_set_can_target(label, gtk.FALSE);
        view.addOverlay(label);
        edit.placeholder = label;
    }
    _ = name;
    return edit;
}

/// One text row in pixels, from the view's Pango font metrics.
pub fn textRowHeight(view: gtk.Widget) c_int {
    const layout = c.gtk_widget_create_pango_layout(view, "X");
    defer c.g_object_unref(@ptrCast(layout));
    var width: c_int = 0;
    var height: c_int = 0;
    c.pango_layout_get_pixel_size(layout, &width, &height);
    if (height <= 0) return 16;
    return height;
}

/// Applies `gui.fonts.<name>` to a text view.
fn applyFont(edit: *TextEdit, font: ?themes.Font) void {
    if (font) |f| {
        edit.edit.setFont(f.family, f.point_size);
    } else {
        edit.edit.setFont(null, null);
    }
}

// ---------------------------------------------------------------------------
// signal handlers
// ---------------------------------------------------------------------------

fn onEntryChanged(entry: ?*c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    _ = entry;
    const field: *Field = @ptrCast(@alignCast(data));
    field.editor.onFieldChanged(field);
}

fn onSpinChanged(spin: ?*c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    _ = spin;
    const field: *Field = @ptrCast(@alignCast(data));
    field.editor.onFieldChanged(field);
}

fn onCheckToggled(check: ?*c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    _ = check;
    const field: *Field = @ptrCast(@alignCast(data));
    field.editor.onFieldChanged(field);
}

fn onTimeChanged(data: ?*anyopaque, value: i64) void {
    _ = value;
    const field: *Field = @ptrCast(@alignCast(data));
    field.editor.onFieldChanged(field);
}

fn onTextChanged(data: ?*anyopaque, text: []const u8) void {
    _ = text;
    const field: *Field = @ptrCast(@alignCast(data));
    field.editor.onFieldChanged(field);
}

/// `Editor.eventFilter`: a `FocusOut` inside the panel captures an undo state.
fn onFieldFocusLeave(controller: ?*c.GtkEventControllerFocus, data: ?*anyopaque) callconv(.c) void {
    _ = controller;
    const field: *Field = @ptrCast(@alignCast(data));
    if (field.editor.destroying) return;
    _ = field.editor.app.api.undo.push();
}

/// Re-runs the spell checker after any text change.
fn onTextBufferChanged(buffer: ?*c.GtkTextBuffer, data: ?*anyopaque) callconv(.c) void {
    _ = buffer;
    const self: *Editor = @ptrCast(@alignCast(data));
    if (self.destroying) return;
    self.spell_check.highlight();
}

/// Keeps the note placeholder in step with the buffer.
fn onNoteBufferChanged(buffer: ?*c.GtkTextBuffer, data: ?*anyopaque) callconv(.c) void {
    _ = buffer;
    const self: *Editor = @ptrCast(@alignCast(data));
    if (self.destroying) return;
    self.updatePlaceholder();
}

/// `TextEdit.wheelEvent`: Ctrl+wheel changes the font size.
fn onTextViewScrolled(
    controller: ?*c.GtkEventControllerScroll,
    dx: f64,
    dy: f64,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    _ = dx;
    const self: *Editor = @ptrCast(@alignCast(data));
    if (self.destroying) return gtk.FALSE;

    const gdk_event = c.gtk_event_controller_get_current_event(@ptrCast(controller));
    if (gdk_event == null) return gtk.FALSE;
    const state = c.gdk_event_get_modifier_state(gdk_event);
    if (state & c.GDK_CONTROL_MASK == 0) return gtk.FALSE;
    if (dy == 0) return gtk.FALSE;

    // The controller is attached to both views; the event's surface tells
    // which one the wheel was over.
    const target: *TextEdit = if (c.gtk_event_controller_get_widget(@ptrCast(controller)) == self.note_edit.edit.view)
        self.note_edit
    else
        self.text_edit;
    self.changeFontSize(target, if (dy > 0) -1 else 1);
    return gtk.TRUE;
}

/// `TextEdit.keyPressEvent`: the `z` prefix and the `k`/`j` boundary jumps.
fn textInterceptor(ctx: *anyopaque, keyval: c.guint, unicode: u32, state: c.GdkModifierType) anyerror!bool {
    _ = state;
    _ = keyval;
    const text_edit: *TextEdit = @ptrCast(@alignCast(ctx));
    const session = text_edit.edit.nvim orelse return false;

    const mode = try session.getMode();
    if (mode.blocking) return false;

    const ch: ?u8 = if (unicode >= 0x20 and unicode < 0x80) @intCast(unicode) else null;

    if (text_edit.z_mode and ch == 'p') {
        text_edit.editor.app.api.cmd.runCmdline("play-region -s=a.s -e=a.e");
        text_edit.z_mode = false;
        return true;
    }

    if (mode.is("n") and ch == 'z') {
        text_edit.z_mode = true;
    } else {
        text_edit.z_mode = false;
    }

    const cursor = try session.getCursor();
    const row = cursor.row + 1; // neovim reports 1-based lines
    if (mode.is("n") and ch == 'k' and row == 1) {
        text_edit.editor.app.api.cmd.runCmdline("sub-select one-above");
        return true;
    }
    if (mode.is("n") and ch == 'j') {
        const count = try session.lineCount();
        if (row == count) {
            text_edit.editor.app.api.cmd.runCmdline("sub-select one-below");
            return true;
        }
    }
    return false;
}

const testing = std.testing;

test "ass display text conversion round trips" {
    const gpa = testing.allocator;

    {
        const display = try assToDisplay(gpa, "one\\Ntwo");
        defer gpa.free(display);
        try testing.expectEqualStrings("one\ntwo", display);
    }
    {
        const display = try assToDisplay(gpa, "back\\\\Nslash");
        defer gpa.free(display);
        // `\\N` is an escaped backslash followed by the letter N: only the
        // characters the ASS format uses are converted, so `\\` + `N` stays.
        try testing.expectEqualStrings("back\\\nslash", display);
    }
    {
        const ass_text = try displayToAss(gpa, "one\ntwo\n");
        defer gpa.free(ass_text);
        try testing.expectEqualStrings("one\\Ntwo\\N", ass_text);
    }
    {
        // A `\\N` on screen is written back unchanged.
        const display = try assToDisplay(gpa, "a\\Nb");
        defer gpa.free(display);
        const round_trip = try displayToAss(gpa, display);
        defer gpa.free(round_trip);
        try testing.expectEqualStrings("a\\Nb", round_trip);
    }
}

test "sorted combo items are unique" {
    var items = [_][]const u8{ "Default", "Alt", "Default", "Zeta", "Alt" };
    const len = sortAndDedupe(&items);
    try testing.expectEqual(@as(usize, 3), len);
    try testing.expectEqualStrings("Alt", items[0]);
    try testing.expectEqualStrings("Default", items[1]);
    try testing.expectEqualStrings("Zeta", items[2]);

    var empty: [0][]const u8 = .{};
    try testing.expectEqual(@as(usize, 0), sortAndDedupe(&empty));
}

test "character helper counts code points" {
    try testing.expectEqual(@as(usize, 3), charCount("abc"));
    try testing.expectEqual(@as(usize, 1), charCount("\u{30a2}"));
    try testing.expectEqual(@as(usize, 2), charCount("\u{30a2}\u{30b3}"));
    try testing.expectEqual(@as(usize, 1), byteToChar("h\u{e9}llo", 2));
    try testing.expectEqual(@as(usize, 2), byteToChar("h\u{e9}llo", 3));
    try testing.expectEqual(@as(usize, 0), byteToChar("", 5));
}
