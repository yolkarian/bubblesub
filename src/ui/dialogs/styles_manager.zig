//! Styles manager (`manage-styles`, port of the Qt dialog in
//! `bubblesub/cmd/styles_manager.py`).
//!
//! Three columns, like the original `QHBoxLayout`:
//!
//! * [`StyleList`] — the styles with Add / Remove / Duplicate / Move up /
//!   Move down / Rename. The list operations themselves are
//!   `cmd/styles_manager.zig` ([`styles_cmd.addStyle`], [`styles_cmd.removeStyle`],
//!   …), each recording an undo step exactly like the Python
//!   `with self._api.undo.capture():` blocks;
//! * [`StyleEditor`] — the field groups bound to the one selected style
//!   (`ImmediateDataWidgetMapper`: every edit is written to the style
//!   immediately);
//! * [`StylePreview`] — the libass preview (`media.AssRenderer`) over the
//!   `style_preview_bk` backgrounds, with the preview text and background
//!   chooser.
//!
//! The style editor only enables itself when exactly one style is selected
//! (`_StyleEditor._on_selection_change`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const cmd = @import("cmd");
const fmt = @import("fmt");
const media = @import("media");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const ColorPicker = @import("../color_picker.zig").ColorPicker;
const color_picker = @import("../color_picker.zig");
const FontComboBox = @import("../font_combo_box.zig").FontComboBox;
const text_widget = @import("text_widget.zig");

const styles_cmd = cmd.styles_manager;

/// `_AlignmentGroupBox`'s button labels, indexed by alignment - 1.
pub const alignment_labels = [_][]const u8{
    "\u{2199}", // ↙ south west arrow
    "\u{2193}", // ↓ downwards arrow
    "\u{2198}", // ↘ south east arrow
    "\u{2190}", // ← leftwards arrow
    "\u{25C6}", // ◆ black diamond
    "\u{2192}", // → rightwards arrow
    "\u{2196}", // ↖ north west arrow
    "\u{2191}", // ↑ upwards arrow
    "\u{2197}", // ↗ north east arrow
};

/// The grid positions of the alignment buttons (`layout.addWidget` calls):
/// `{alignment, row, column}`. Rows are top to bottom, so 7/8/9 come first.
pub const alignment_layout = [_]struct { alignment: i32, row: c_int, column: c_int }{
    .{ .alignment = 7, .row = 0, .column = 0 },
    .{ .alignment = 8, .row = 0, .column = 1 },
    .{ .alignment = 9, .row = 0, .column = 2 },
    .{ .alignment = 4, .row = 1, .column = 0 },
    .{ .alignment = 5, .row = 1, .column = 1 },
    .{ .alignment = 6, .row = 1, .column = 2 },
    .{ .alignment = 1, .row = 2, .column = 0 },
    .{ .alignment = 2, .row = 2, .column = 1 },
    .{ .alignment = 3, .row = 2, .column = 2 },
};

/// The `style_preview_bk` assets, in the order `get_assets` yields them for a
/// directory listing (sorted by name).
pub const PreviewBackground = struct { name: []const u8, png: []const u8 };
pub const preview_backgrounds = [_]PreviewBackground{
    .{ .name = "black.png", .png = @embedFile("../assets/style_preview_bk/black.png") },
    .{ .name = "grid.png", .png = @embedFile("../assets/style_preview_bk/grid.png") },
    .{ .name = "white.png", .png = @embedFile("../assets/style_preview_bk/white.png") },
};

/// The index of the background called `name`, or 0 when it is unknown (the
/// combo box then keeps the first entry, like a `QComboBox` without a match).
pub fn backgroundIndex(name: []const u8) usize {
    for (preview_backgrounds, 0..) |background, i| {
        if (std.mem.eql(u8, background.name, name)) return i;
    }
    return 0;
}

/// The text the preview feeds the renderer: newlines become `\N`
/// (`self.preview_text.replace("\n", "\\N")`). Owned by the caller.
pub fn previewEventText(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    return std.mem.replaceOwned(u8, gpa, text, "\n", "\\N");
}

/// The resolution factor applied to the fake style
/// (`fake_style.scale(resolution[1] / current_stream.height)`); 1 when there
/// is no ready video stream.
pub fn previewStyleScale(has_stream: bool, stream_ready: bool, stream_height: u32, preview_height: c_int) f64 {
    if (!has_stream or !stream_ready or stream_height == 0 or preview_height <= 0) return 1;
    return @as(f64, @floatFromInt(preview_height)) / @as(f64, @floatFromInt(stream_height));
}

/// One style field bound to a widget (`AssStylesModelColumn`).
pub const Column = enum {
    font_name,
    font_size,
    bold,
    italic,
    underline,
    strike_out,
    primary_color,
    secondary_color,
    outline_color,
    back_color,
    outline,
    shadow,
    scale_x,
    scale_y,
    angle,
    spacing,
    margin_left,
    margin_right,
    margin_vertical,
    alignment,
};

/// How the widget of a [`Column`] is read and written.
const Kind = enum { text, int_spin, double_spin, check, color, alignment };

/// A widget bound to one style field: the `ImmediateDataWidgetMapper` mapping.
/// `state` is the dialog the binding belongs to (GTK hands the binding to the
/// signal handlers, so the dialog has to be reachable from it).
const Binding = struct {
    state: *DialogState,
    column: Column,
    kind: Kind,
    widget: gtk.Widget,
    /// The colour picker behind a `.color` binding.
    color: ?*ColorPicker = null,
};

const StyleListRow = struct {
    row: *c.GtkListBoxRow,
    label: gtk.Widget,
};

// ---------------------------------------------------------------------------
// The window
// ---------------------------------------------------------------------------

const DialogState = struct {
    app: *App,
    window: gtk.Window,
    /// Rows of the style list, parallel to `api.subs.styles()`.
    rows: std.ArrayList(StyleListRow) = .empty,
    list: *c.GtkListBox = undefined,
    /// Widgets the list buttons enable/disable.
    remove_button: gtk.Widget = undefined,
    duplicate_button: gtk.Widget = undefined,
    move_up_button: gtk.Widget = undefined,
    move_down_button: gtk.Widget = undefined,
    rename_button: gtk.Widget = undefined,
    /// The editor container; disabled unless exactly one style is selected.
    editor: gtk.Widget = undefined,
    bindings: std.ArrayList(*Binding) = .empty,
    /// Alignment buttons, indexed by alignment - 1.
    align_buttons: [alignment_labels.len]*c.GtkCheckButton = undefined,
    font_combo: ?*FontComboBox = null,
    preview_area: gtk.Widget = undefined,
    preview_text: gtk.Widget = undefined,
    preview_background: gtk.Widget = undefined,
    renderer: ?media.AssRenderer = null,
    preview_pixbuf: ?*c.GdkPixbuf = null,
    /// Size the cached preview was rendered at.
    preview_size: [2]c_int = .{ 0, 0 },
    /// Set while the editor writes the style into the widgets, so the change
    /// handlers do not write it back.
    syncing: bool = false,

    fn selectedRow(self: *DialogState) ?usize {
        const row = c.gtk_list_box_get_selected_row(self.list);
        if (row == null) return null;
        const index = c.gtk_list_box_row_get_index(row);
        if (index < 0) return null;
        const idx: usize = @intCast(index);
        if (idx >= self.app.api.subs.styles().len()) return null;
        return idx;
    }

    fn selectedStyle(self: *DialogState) ?*fmt.ass.Style {
        const idx = self.selectedRow() orelse return null;
        return self.app.api.subs.styles().get(idx);
    }
};

/// Opens the modal styles manager (`ManageStylesCommand`).
pub fn show(app: *App) anyerror!void {
    const gpa = app.gpa;
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    if (app.windowPtr()) |parent| {
        c.gtk_window_set_transient_for(gtk.asWindow(window), gtk.asWindow(parent));
        c.gtk_window_set_destroy_with_parent(gtk.asWindow(window), gtk.TRUE);
    }
    c.gtk_window_set_modal(gtk.asWindow(window), gtk.TRUE);
    c.gtk_window_set_title(gtk.asWindow(window), "Styles manager");
    c.gtk_window_set_default_size(gtk.asWindow(window), 1100, 620);

    var state: DialogState = .{ .app = app, .window = window };
    defer cleanup(&state);

    const root = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 12);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    buildStyleList(&state, root);
    buildEditor(&state, root);
    buildPreview(&state, root);

    // The window is modal, so the only things that can change the style list
    // while it is open are its own buttons — and every one of them refreshes
    // the list, the editor and the preview explicitly. Listening to
    // `styles.changed` as well would rebuild the list *inside* the list
    // mutation that emitted it (`take` + `insert` of move up/down), which
    // re-enters GTK's selection handling; the explicit refreshes avoid that.

    refreshStyleList(&state, null);
    syncEditor(&state);
    _ = gtk.connect(window, "close-request", onCloseRequest, &state);

    _ = gtk.runModal(gpa, window);
}

fn cleanup(state: *DialogState) void {
    const gpa = state.app.gpa;
    for (state.bindings.items) |binding| gpa.destroy(binding);
    state.bindings.deinit(gpa);
    state.rows.deinit(gpa);
    if (state.font_combo) |combo| combo.destroy();
    state.font_combo = null;
    if (state.preview_pixbuf) |pixbuf| c.g_object_unref(@ptrCast(pixbuf));
    state.preview_pixbuf = null;
    if (state.renderer) |*renderer| renderer.deinit();
    state.renderer = null;
}

fn onCloseRequest(_: ?*c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    return gtk.FALSE;
}

// ---------------------------------------------------------------------------
// Style list (`_StyleList`)
// ---------------------------------------------------------------------------

fn buildStyleList(state: *DialogState, parent: gtk.Widget) void {
    const box = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_size_request(box, 200, -1);
    gtk.boxAppend(parent, box);

    const list = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_SINGLE);
    const scrolled = gtk.scrolled(list);
    c.gtk_widget_set_vexpand(scrolled, gtk.TRUE);
    gtk.boxAppend(box, scrolled);
    state.list = @ptrCast(list);
    _ = gtk.connect(list, "row-selected", onRowSelected, state);

    const buttons = c.gtk_grid_new();
    c.gtk_grid_set_column_spacing(@ptrCast(buttons), 6);
    c.gtk_grid_set_row_spacing(@ptrCast(buttons), 6);
    gtk.boxAppend(box, buttons);

    const add = gtk.button("Add");
    const remove = gtk.button("Remove");
    const duplicate = gtk.button("Duplicate");
    const move_up = gtk.button("Move up");
    const move_down = gtk.button("Move down");
    const rename = gtk.button("Rename");
    inline for (.{
        .{ add, 0, 0 },
        .{ remove, 0, 1 },
        .{ duplicate, 0, 2 },
        .{ move_up, 1, 0 },
        .{ move_down, 1, 1 },
        .{ rename, 1, 2 },
    }) |entry| {
        c.gtk_grid_attach(@ptrCast(buttons), entry[0], entry[2], entry[1], 1, 1);
        c.gtk_widget_set_hexpand(entry[0], gtk.TRUE);
    }

    state.remove_button = remove;
    state.duplicate_button = duplicate;
    state.move_up_button = move_up;
    state.move_down_button = move_down;
    state.rename_button = rename;

    _ = gtk.connect(add, "clicked", onAddClicked, state);
    _ = gtk.connect(remove, "clicked", onRemoveClicked, state);
    _ = gtk.connect(duplicate, "clicked", onDuplicateClicked, state);
    _ = gtk.connect(move_up, "clicked", onMoveUpClicked, state);
    _ = gtk.connect(move_down, "clicked", onMoveDownClicked, state);
    _ = gtk.connect(rename, "clicked", onRenameClicked, state);
}

/// Rebuilds the rows from the style list, restoring the selection at
/// `keep` (or the first row).
fn refreshStyleList(state: *DialogState, keep: ?usize) void {
    const styles = state.app.api.subs.styles();
    c.gtk_list_box_remove_all(state.list);
    state.rows.clearRetainingCapacity();

    for (styles.slice()) |style| {
        const row = c.gtk_list_box_row_new();
        const label = gtk.label(style.name);
        c.gtk_label_set_xalign(@ptrCast(label), 0);
        c.gtk_list_box_row_set_child(@ptrCast(row), label);
        c.gtk_list_box_append(state.list, row);
        state.rows.append(state.app.gpa, .{ .row = @ptrCast(row), .label = label }) catch {};
    }

    if (styles.len() == 0) {
        updateButtons(state);
        return;
    }
    const target = @min(keep orelse 0, styles.len() - 1);
    const row = c.gtk_list_box_get_row_at_index(state.list, @intCast(target));
    if (row != null) c.gtk_list_box_select_row(state.list, row);
    updateButtons(state);
}

/// `_on_selection_change`: enable the buttons and the editor.
fn onRowSelected(_: ?*c.GtkListBox, _: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    updateButtons(state);
    syncEditor(state);
    invalidatePreview(state);
}

fn updateButtons(state: *DialogState) void {
    const has_selection = state.selectedRow() != null;
    const total = state.app.api.subs.styles().len();
    const row = state.selectedRow();

    c.gtk_widget_set_sensitive(state.remove_button, if (has_selection) gtk.TRUE else gtk.FALSE);
    c.gtk_widget_set_sensitive(state.rename_button, if (has_selection) gtk.TRUE else gtk.FALSE);
    c.gtk_widget_set_sensitive(state.duplicate_button, if (has_selection) gtk.TRUE else gtk.FALSE);
    const can_up = has_selection and row.? > 0;
    const can_down = has_selection and row.? + 1 < total;
    c.gtk_widget_set_sensitive(state.move_up_button, if (can_up) gtk.TRUE else gtk.FALSE);
    c.gtk_widget_set_sensitive(state.move_down_button, if (can_down) gtk.TRUE else gtk.FALSE);
    c.gtk_widget_set_sensitive(state.editor, if (has_selection) gtk.TRUE else gtk.FALSE);
}

fn selectRow(state: *DialogState, index: usize) void {
    const row = c.gtk_list_box_get_row_at_index(state.list, @intCast(index));
    if (row != null) c.gtk_list_box_select_row(state.list, row);
}

// -- list buttons -----------------------------------------------------------

/// The dialog's text prompt loop (`_prompt_for_unique_style_name`) plus
/// `QInputDialog` in text mode.
fn promptForUniqueStyleName(state: *DialogState, initial: []const u8) ?[]u8 {
    const gpa = state.app.gpa;
    var name = gpa.dupe(u8, initial) catch return null;
    var prompt = gpa.dupe(u8, "Name of the new style:") catch {
        gpa.free(name);
        return null;
    };
    defer gpa.free(prompt);

    while (true) {
        const answer = askText(gpa, state.window, prompt, name) orelse {
            gpa.free(name);
            return null;
        };
        gpa.free(name);
        name = answer;

        if (!styles_cmd.uniqueNameExists(state.app.api, name)) return name;

        const message = styles_cmd.nameTakenMessage(gpa, name) catch return name;
        gpa.free(prompt);
        prompt = message;
    }
}

fn onAddClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const gpa = state.app.gpa;
    const name = promptForUniqueStyleName(state, "") orelse return;
    defer gpa.free(name);
    if (name.len == 0) return;

    styles_cmd.addStyle(state.app.api, name) catch return;
    const idx = state.app.api.subs.styles().len() - 1;
    refreshStyleList(state, idx);
    selectRow(state, idx);
    syncEditor(state);
    invalidatePreview(state);
}

fn onRemoveClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const style = state.selectedStyle() orelse return;
    const idx = style.index;

    // `show_prompt(f'Are you sure you want to remove style "{name}"?')`.
    const message = state.app.gpa.print("Are you sure you want to remove style \"{s}\"?", .{style.name}) catch return;
    defer state.app.gpa.free(message);
    const answer = state.app.api.gui.messageBox("Question", message, &.{ .yes, .no }, .yes);
    if (answer != .yes) return;

    c.gtk_list_box_unselect_all(state.list);
    styles_cmd.removeStyle(state.app.api, idx);
    refreshStyleList(state, if (idx > 0) idx - 1 else 0);
    syncEditor(state);
    invalidatePreview(state);
}

fn onDuplicateClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const style = state.selectedStyle() orelse return;
    const idx = style.index;
    const new_idx = styles_cmd.duplicateStyle(state.app.api, idx) catch return;
    refreshStyleList(state, new_idx);
    selectRow(state, new_idx);
    syncEditor(state);
    invalidatePreview(state);
}

fn onMoveUpClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const idx = state.selectedRow() orelse return;
    if (!(styles_cmd.moveStyleUp(state.app.api, idx) catch false)) return;
    refreshStyleList(state, idx - 1);
    selectRow(state, idx - 1);
    syncEditor(state);
    invalidatePreview(state);
}

fn onMoveDownClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const idx = state.selectedRow() orelse return;
    if (!(styles_cmd.moveStyleDown(state.app.api, idx) catch false)) return;
    refreshStyleList(state, idx + 1);
    selectRow(state, idx + 1);
    syncEditor(state);
    invalidatePreview(state);
}

fn onRenameClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const gpa = state.app.gpa;
    const style = state.selectedStyle() orelse return;
    const idx = style.index;
    const old_name = gpa.dupe(u8, style.name) catch return;
    defer gpa.free(old_name);

    const new_name = promptForUniqueStyleName(state, old_name) orelse return;
    defer gpa.free(new_name);
    if (new_name.len == 0) return;

    styles_cmd.renameStyle(state.app.api, idx, new_name) catch return;
    refreshStyleList(state, idx);
    selectRow(state, idx);
    syncEditor(state);
    invalidatePreview(state);
}

// ---------------------------------------------------------------------------
// Style editor (`_StyleEditor` + the field group boxes)
// ---------------------------------------------------------------------------

fn groupFrame(title: []const u8) gtk.Widget {
    const z = std.heap.c_allocator.dupeSentinel(u8, title, 0) catch @panic("out of memory");
    defer std.heap.c_allocator.free(z);
    const frame = c.gtk_frame_new(z);
    const body = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    gtk.setMargins(body, 8, 8, 8, 8);
    c.gtk_frame_set_child(@ptrCast(frame), body);
    return frame;
}

fn frameBody(frame: gtk.Widget) gtk.Widget {
    const child = c.gtk_frame_get_child(@ptrCast(frame));
    return if (child) |value| @ptrCast(value) else null;
}

fn grid() struct { widget: gtk.Widget, ptr: *c.GtkGrid } {
    const value = c.gtk_grid_new();
    c.gtk_grid_set_column_spacing(@ptrCast(value), 8);
    c.gtk_grid_set_row_spacing(@ptrCast(value), 6);
    return .{ .widget = value, .ptr = @ptrCast(value) };
}

fn gridLabel(g: *c.GtkGrid, text: []const u8, row: c_int) void {
    const label = gtk.label(text);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_grid_attach(g, label, 0, row, 1, 1);
}

fn buildEditor(state: *DialogState, parent: gtk.Widget) void {
    const columns = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 12);
    gtk.boxAppend(parent, columns);
    state.editor = columns;

    const left = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    const right = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    gtk.boxAppend(columns, left);
    gtk.boxAppend(columns, right);

    buildFontGroup(state, left);
    buildColorsGroup(state, left);
    buildOutlineGroup(state, left);
    buildMiscGroup(state, right);
    buildMarginGroup(state, right);
    buildAlignmentGroup(state, right);
}

fn bind(state: *DialogState, column: Column, kind: Kind, widget: gtk.Widget, picker: ?*ColorPicker) void {
    const binding = state.app.gpa.create(Binding) catch return;
    binding.* = .{
        .state = state,
        .column = column,
        .kind = kind,
        .widget = widget,
        .color = picker,
    };
    state.bindings.append(state.app.gpa, binding) catch {
        state.app.gpa.destroy(binding);
        return;
    };

    switch (kind) {
        .text => if (state.font_combo) |combo| combo.setChangeHandler(binding, onTextBindingChanged),
        .int_spin, .double_spin => _ = gtk.connect(widget, "value-changed", onSpinBindingChanged, binding),
        .check => _ = gtk.connect(widget, "toggled", onCheckBindingChanged, binding),
        .color => if (picker) |value| value.setChangeHandler(binding, onColorBindingChanged),
        .alignment => {},
    }
}

fn onTextBindingChanged(ctx: ?*anyopaque) callconv(.c) void {
    writeBinding(@ptrCast(@alignCast(ctx.?)));
}

fn onColorBindingChanged(ctx: ?*anyopaque) callconv(.c) void {
    writeBinding(@ptrCast(@alignCast(ctx.?)));
}

fn onSpinBindingChanged(_: ?*c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    const binding: *Binding = @ptrCast(@alignCast(data.?));
    writeBinding(binding);
}

fn onCheckBindingChanged(_: ?*c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    const binding: *Binding = @ptrCast(@alignCast(data.?));
    writeBinding(binding);
}

fn buildFontGroup(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Font");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);
    const g = grid();
    gtk.boxAppend(body, g.widget);

    gridLabel(g.ptr, "Name:", 0);
    const combo = FontComboBox.create(state.app.api, state.app.gpa) catch return;
    state.font_combo = combo;
    c.gtk_widget_set_hexpand(combo.root(), gtk.TRUE);
    c.gtk_grid_attach(g.ptr, combo.root(), 1, 0, 2, 1);
    bind(state, .font_name, .text, combo.root(), null);

    gridLabel(g.ptr, "Size:", 1);
    const size = c.gtk_spin_button_new_with_range(0, 999, 1);
    c.gtk_grid_attach(g.ptr, size, 1, 1, 2, 1);
    bind(state, .font_size, .int_spin, size, null);

    gridLabel(g.ptr, "Style:", 2);
    const bold = gtk.checkButton("Bold");
    const italic = gtk.checkButton("Italic");
    const underline = gtk.checkButton("Underline");
    const strike_out = gtk.checkButton("Strike-out");
    c.gtk_grid_attach(g.ptr, bold, 1, 2, 1, 1);
    c.gtk_grid_attach(g.ptr, italic, 1, 3, 1, 1);
    c.gtk_grid_attach(g.ptr, underline, 2, 2, 1, 1);
    c.gtk_grid_attach(g.ptr, strike_out, 2, 3, 1, 1);
    bind(state, .bold, .check, bold, null);
    bind(state, .italic, .check, italic, null);
    bind(state, .underline, .check, underline, null);
    bind(state, .strike_out, .check, strike_out, null);
}

fn buildColorsGroup(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Colors");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);
    const g = grid();
    gtk.boxAppend(body, g.widget);

    const entries = [_]struct { label: []const u8, column: Column }{
        .{ .label = "Primary:", .column = .primary_color },
        .{ .label = "Secondary:", .column = .secondary_color },
        .{ .label = "Outline:", .column = .outline_color },
        .{ .label = "Shadow:", .column = .back_color },
    };
    for (entries, 0..) |entry, i| {
        gridLabel(g.ptr, entry.label, @intCast(i));
        const picker = ColorPicker.create(state.app.gpa) catch continue;
        c.gtk_widget_set_hexpand(picker.root(), gtk.TRUE);
        c.gtk_grid_attach(g.ptr, picker.root(), 1, @intCast(i), 1, 1);
        bind(state, entry.column, .color, picker.root(), picker);
    }
}

fn buildOutlineGroup(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Outline");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);
    const g = grid();
    gtk.boxAppend(body, g.widget);

    gridLabel(g.ptr, "Outline:", 0);
    const outline = c.gtk_spin_button_new_with_range(0, 999, 0.1);
    c.gtk_spin_button_set_digits(@ptrCast(outline), 2);
    c.gtk_widget_set_hexpand(outline, gtk.TRUE);
    c.gtk_grid_attach(g.ptr, outline, 1, 0, 1, 1);
    bind(state, .outline, .double_spin, outline, null);

    gridLabel(g.ptr, "Shadow:", 1);
    const shadow = c.gtk_spin_button_new_with_range(0, 999, 0.1);
    c.gtk_spin_button_set_digits(@ptrCast(shadow), 2);
    c.gtk_widget_set_hexpand(shadow, gtk.TRUE);
    c.gtk_grid_attach(g.ptr, shadow, 1, 1, 1, 1);
    bind(state, .shadow, .double_spin, shadow, null);
}

fn buildMiscGroup(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Transformations");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);
    const g = grid();
    gtk.boxAppend(body, g.widget);

    const entries = [_]struct { label: []const u8, column: Column }{
        .{ .label = "Scale X:", .column = .scale_x },
        .{ .label = "Scale Y:", .column = .scale_y },
        .{ .label = "Angle:", .column = .angle },
        .{ .label = "Spacing:", .column = .spacing },
    };
    for (entries, 0..) |entry, i| {
        gridLabel(g.ptr, entry.label, @intCast(i));
        const spin = c.gtk_spin_button_new_with_range(0, 999, 0.1);
        c.gtk_spin_button_set_digits(@ptrCast(spin), 2);
        c.gtk_widget_set_hexpand(spin, gtk.TRUE);
        c.gtk_grid_attach(g.ptr, spin, 1, @intCast(i), 1, 1);
        bind(state, entry.column, .double_spin, spin, null);
    }
}

fn buildMarginGroup(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Margins");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);
    const g = grid();
    gtk.boxAppend(body, g.widget);

    const entries = [_]struct { label: []const u8, column: Column }{
        .{ .label = "Left:", .column = .margin_left },
        .{ .label = "Right:", .column = .margin_right },
        .{ .label = "Vertical:", .column = .margin_vertical },
    };
    for (entries, 0..) |entry, i| {
        gridLabel(g.ptr, entry.label, @intCast(i));
        const spin = c.gtk_spin_button_new_with_range(0, 999, 1);
        c.gtk_widget_set_hexpand(spin, gtk.TRUE);
        c.gtk_grid_attach(g.ptr, spin, 1, @intCast(i), 1, 1);
        bind(state, entry.column, .int_spin, spin, null);
    }
}

fn buildAlignmentGroup(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Alignment");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);
    const g = grid();
    c.gtk_widget_set_hexpand(g.widget, gtk.TRUE);
    gtk.boxAppend(body, g.widget);

    var group: ?*c.GtkCheckButton = null;
    for (alignment_layout) |entry| {
        const index: usize = @intCast(entry.alignment - 1);
        const button = gtk.checkButton(alignment_labels[index]);
        const ptr: *c.GtkCheckButton = @ptrCast(button);
        if (group) |existing| c.gtk_check_button_set_group(ptr, existing) else group = ptr;
        c.gtk_widget_set_hexpand(button, gtk.TRUE);
        c.gtk_grid_attach(g.ptr, button, entry.column, entry.row, 1, 1);
        state.align_buttons[index] = ptr;
        _ = gtk.connect(button, "toggled", onAlignmentToggled, state);
    }
}

fn onAlignmentToggled(_: ?*c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    if (state.syncing) return;
    const style = state.selectedStyle() orelse return;
    style.setAlignment(currentAlignment(state));
    invalidatePreview(state);
}

fn currentAlignment(state: *DialogState) i32 {
    for (state.align_buttons, 0..) |button, i| {
        if (c.gtk_check_button_get_active(button) != 0) return @intCast(i + 1);
    }
    return -1;
}

/// `_on_selection_change`: enable/disable the editor and write the style into
/// the widgets.
fn syncEditor(state: *DialogState) void {
    const style = state.selectedStyle() orelse {
        c.gtk_widget_set_sensitive(state.editor, gtk.FALSE);
        return;
    };
    c.gtk_widget_set_sensitive(state.editor, gtk.TRUE);

    state.syncing = true;
    defer state.syncing = false;

    for (state.bindings.items) |binding| writeWidget(binding, style);
    // The alignment group has no `Binding`: its buttons are read together.
    const alignment = style.alignment;
    for (state.align_buttons, 0..) |button, i| {
        const active = alignment == @as(i32, @intCast(i + 1));
        c.gtk_check_button_set_active(button, if (active) gtk.TRUE else gtk.FALSE);
    }
}

/// Writes the style field into the widget (`_write_to_widget`).
fn writeWidget(binding: *Binding, style: *const fmt.ass.Style) void {
    switch (binding.kind) {
        .text => if (binding.column == .font_name) {
            const combo = fontComboOf(binding) orelse return;
            combo.setText(style.font_name);
        },
        .int_spin => switch (binding.column) {
            .font_size => c.gtk_spin_button_set_value(@ptrCast(binding.widget), @floatFromInt(style.font_size)),
            .margin_left => c.gtk_spin_button_set_value(@ptrCast(binding.widget), @floatFromInt(style.margin_left)),
            .margin_right => c.gtk_spin_button_set_value(@ptrCast(binding.widget), @floatFromInt(style.margin_right)),
            .margin_vertical => c.gtk_spin_button_set_value(@ptrCast(binding.widget), @floatFromInt(style.margin_vertical)),
            else => {},
        },
        .double_spin => c.gtk_spin_button_set_value(@ptrCast(binding.widget), doubleField(style, binding.column)),
        .check => c.gtk_check_button_set_active(@ptrCast(binding.widget), if (boolField(style, binding.column)) gtk.TRUE else gtk.FALSE),
        .color => if (binding.color) |picker| picker.setColorQuiet(colorField(style, binding.column)),
        .alignment => {},
    }
}

/// Writes the widget value into the style (`_write_to_model`).
fn writeBinding(binding: *Binding) void {
    // The editor is writing the style into the widgets; their signals are not
    // user edits. `syncing` is held while writing so the `item_modified` the
    // style emits does not bounce back into the widgets
    // (`ImmediateDataWidgetMapper._ignore_signals`).
    if (binding.state.syncing) return;
    const style = styleOfBinding(binding) orelse return;

    binding.state.syncing = true;
    defer binding.state.syncing = false;
    switch (binding.kind) {
        .text => if (binding.column == .font_name) {
            const combo = fontComboOf(binding) orelse return;
            style.setFontName(combo.currentText()) catch return;
        },
        .int_spin => switch (binding.column) {
            .font_size => style.setFontSize(c.gtk_spin_button_get_value_as_int(@ptrCast(binding.widget))),
            .margin_left => style.setMarginLeft(c.gtk_spin_button_get_value_as_int(@ptrCast(binding.widget))),
            .margin_right => style.setMarginRight(c.gtk_spin_button_get_value_as_int(@ptrCast(binding.widget))),
            .margin_vertical => style.setMarginVertical(c.gtk_spin_button_get_value_as_int(@ptrCast(binding.widget))),
            else => {},
        },
        .double_spin => setDoubleField(style, binding.column, c.gtk_spin_button_get_value(@ptrCast(binding.widget))),
        .check => setBoolField(style, binding.column, c.gtk_check_button_get_active(@ptrCast(binding.widget)) != 0),
        .color => if (binding.color) |picker| setColorField(style, binding.column, picker.getColor()),
        .alignment => {},
    }
    invalidatePreview(binding.state);
}

fn styleOfBinding(binding: *Binding) ?*fmt.ass.Style {
    return binding.state.selectedStyle();
}

fn fontComboOf(binding: *Binding) ?*FontComboBox {
    return binding.state.font_combo;
}

fn doubleField(style: *const fmt.ass.Style, column: Column) f64 {
    return switch (column) {
        .outline => style.outline,
        .shadow => style.shadow,
        .scale_x => style.scale_x,
        .scale_y => style.scale_y,
        .angle => style.angle,
        .spacing => style.spacing,
        else => 0,
    };
}

fn setDoubleField(style: *fmt.ass.Style, column: Column, value: f64) void {
    switch (column) {
        .outline => style.setOutline(value),
        .shadow => style.setShadow(value),
        .scale_x => style.setScaleX(value),
        .scale_y => style.setScaleY(value),
        .angle => style.setAngle(value),
        .spacing => style.setSpacing(value),
        else => {},
    }
}

fn boolField(style: *const fmt.ass.Style, column: Column) bool {
    return switch (column) {
        .bold => style.bold,
        .italic => style.italic,
        .underline => style.underline,
        .strike_out => style.strike_out,
        else => false,
    };
}

fn setBoolField(style: *fmt.ass.Style, column: Column, value: bool) void {
    switch (column) {
        .bold => style.setBold(value),
        .italic => style.setItalic(value),
        .underline => style.setUnderline(value),
        .strike_out => style.setStrikeOut(value),
        else => {},
    }
}

fn colorField(style: *const fmt.ass.Style, column: Column) fmt.ass.Color {
    return switch (column) {
        .primary_color => style.primary_color,
        .secondary_color => style.secondary_color,
        .outline_color => style.outline_color,
        .back_color => style.back_color,
        else => color_picker.transparent,
    };
}

fn setColorField(style: *fmt.ass.Style, column: Column, value: fmt.ass.Color) void {
    switch (column) {
        .primary_color => style.setPrimaryColor(value),
        .secondary_color => style.setSecondaryColor(value),
        .outline_color => style.setOutlineColor(value),
        .back_color => style.setBackColor(value),
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Preview (`_StylePreview`)
// ---------------------------------------------------------------------------

fn buildPreview(state: *DialogState, parent: gtk.Widget) void {
    const frame = groupFrame("Preview");
    gtk.boxAppend(parent, frame);
    const body = frameBody(frame);

    // The preview text (`QPlainTextEdit`, two rows high, 400 px wide).
    const text_view = c.gtk_text_view_new();
    c.gtk_text_view_set_wrap_mode(@ptrCast(text_view), c.GTK_WRAP_WORD_CHAR);
    c.gtk_text_view_set_left_margin(@ptrCast(text_view), 4);
    c.gtk_text_view_set_top_margin(@ptrCast(text_view), 4);
    c.gtk_text_view_set_accepts_tab(@ptrCast(text_view), gtk.FALSE);
    c.gtk_widget_set_size_request(text_view, 400, 52);
    const text_buffer = c.gtk_text_view_get_buffer(@ptrCast(text_view));
    const text_z = gtk.dupeZ(state.app.gpa, state.app.cfg.opt.getString("styles.preview_test_text")) catch null;
    if (text_z) |z| {
        c.gtk_text_buffer_set_text(text_buffer, z.ptr, @intCast(z.len));
        state.app.gpa.free(z);
    }
    gtk.boxAppend(body, text_view);
    state.preview_text = text_view;
    _ = gtk.connect(text_buffer, "changed", onPreviewTextChanged, state);

    // The background chooser.
    var names: [preview_backgrounds.len][]const u8 = undefined;
    for (preview_backgrounds, 0..) |background, i| names[i] = background.name;
    const dropdown = dropDown(&names);
    c.gtk_drop_down_set_selected(
        @ptrCast(dropdown),
        @intCast(backgroundIndex(state.app.cfg.opt.getString("styles.preview_background"))),
    );
    gtk.boxAppend(body, dropdown);
    state.preview_background = dropdown;
    _ = gtk.connect(dropdown, "notify::selected", onPreviewBackgroundChanged, state);

    // The rendered preview.
    const area = c.gtk_drawing_area_new();
    c.gtk_widget_set_vexpand(area, gtk.TRUE);
    c.gtk_widget_set_hexpand(area, gtk.TRUE);
    c.gtk_widget_set_size_request(area, 320, 200);
    c.gtk_drawing_area_set_content_width(@ptrCast(area), 320);
    c.gtk_drawing_area_set_content_height(@ptrCast(area), 200);
    c.gtk_drawing_area_set_draw_func(@ptrCast(area), drawPreview, state, null);
    gtk.boxAppend(body, area);
    state.preview_area = area;
}

fn dropDown(labels: []const []const u8) gtk.Widget {
    const z_strings = std.heap.c_allocator.alloc([*c]const u8, labels.len + 1) catch @panic("out of memory");
    defer std.heap.c_allocator.free(z_strings);
    const owned = std.heap.c_allocator.alloc([:0]u8, labels.len) catch @panic("out of memory");
    defer {
        for (owned) |text| std.heap.c_allocator.free(text);
        std.heap.c_allocator.free(owned);
    }
    for (labels, 0..) |label, i| {
        owned[i] = std.heap.c_allocator.dupeSentinel(u8, label, 0) catch @panic("out of memory");
        z_strings[i] = owned[i].ptr;
    }
    z_strings[labels.len] = null;
    return c.gtk_drop_down_new_from_strings(z_strings.ptr);
}

fn invalidatePreview(state: *DialogState) void {
    state.preview_size = .{ 0, 0 };
    c.gtk_widget_queue_draw(state.preview_area);
}

/// `_on_text_change`: store the preview text and refresh.
fn onPreviewTextChanged(_: *c.GtkTextBuffer, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const gpa = state.app.gpa;
    // `Options.put` takes ownership of the string, so the copy handed over is
    // not freed here (the option tree frees it when it is replaced).
    const text = text_widget.readText(gpa, state.preview_text) orelse return;
    state.app.cfg.opt.put("styles.preview_test_text", .{ .string = text }) catch gpa.free(text);
    if (state.font_combo) |combo| combo.setSampleText(text) catch {};
    invalidatePreview(state);
}

/// `_on_background_change`: store the background name and refresh.
fn onPreviewBackgroundChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    const selected = c.gtk_drop_down_get_selected(@ptrCast(state.preview_background));
    if (selected < preview_backgrounds.len) {
        // The option tree owns (and frees) the string it stores, so a static
        // asset name has to be copied first.
        const name = state.app.gpa.dupe(u8, preview_backgrounds[selected].name) catch return;
        state.app.cfg.opt.put("styles.preview_background", .{ .string = name }) catch state.app.gpa.free(name);
    }
    invalidatePreview(state);
}

/// The preview text (`toPlainText()`), owned by the caller.
fn previewText(state: *DialogState, gpa: Allocator) ?[]u8 {
    return text_widget.readText(gpa, state.preview_text);
}

/// `update_preview`: renders the selected style over the background.
fn renderPreview(state: *DialogState, width: c_int, height: c_int) ?*c.GdkPixbuf {
    if (width <= 0 or height <= 0) return null;
    const style = state.selectedStyle() orelse return null;
    const gpa = state.app.gpa;

    const w: u32 = @intCast(width);
    const h: u32 = @intCast(height);

    // A one-style, one-event ASS file (`fake_file`).
    var file = fmt.ass.AssFile.init(gpa) catch return null;
    defer file.deinit();

    const fake_style = style.clone(gpa) catch return null;
    fake_style.setName("Default") catch {
        fake_style.destroy();
        return null;
    };

    const api_video = &state.app.api.video;
    const has_stream = api_video.hasCurrentStream();
    var stream_height: u32 = 0;
    var stream_ready = false;
    if (has_stream) {
        if (api_video.currentStream()) |stream| {
            stream_ready = stream.isReady();
            if (stream_ready) stream_height = stream.height() catch 0;
        } else |_| {}
    }
    const scale = previewStyleScale(has_stream, stream_ready, stream_height, height);
    if (scale != 1) fake_style.scale(scale);
    file.styles.append(fake_style) catch {
        fake_style.destroy();
        return null;
    };

    const text = previewText(state, gpa) orelse return null;
    defer gpa.free(text);
    const event_text = previewEventText(gpa, text) catch return null;
    defer gpa.free(event_text);

    const event = fmt.ass.Event.create(gpa, .{
        .start = 0,
        .end = 1000,
        .text = event_text,
        .style_name = "Default",
    }) catch return null;
    file.events.append(event) catch {
        event.destroy();
        return null;
    };

    const ass_text = file.toOwnedString(gpa) catch return null;
    defer gpa.free(ass_text);

    if (state.renderer == null) {
        state.renderer = media.AssRenderer.init(gpa) catch return null;
    }
    const renderer = &state.renderer.?;
    renderer.setSource(ass_text, w, h) catch return null;

    var aspect_ratio: f64 = 1;
    if (has_stream and stream_ready) {
        if (api_video.currentStream()) |stream| {
            aspect_ratio = stream.aspectRatioFloat() catch 1;
        } else |_| {}
    }

    const pixel_count = @as(usize, w) * @as(usize, h);
    const subs = gpa.alloc(u8, pixel_count * 4) catch return null;
    defer gpa.free(subs);
    renderer.render(0, aspect_ratio, subs, w, h) catch return null;

    return compositePreview(state, gpa, subs, w, h);
}

/// Tiles the background and composites the (premultiplied) subtitle bitmap on
/// top (`PIL.Image.composite(subs_image, image, subs_image)`).
fn compositePreview(state: *DialogState, gpa: Allocator, subs: []const u8, w: u32, h: u32) ?*c.GdkPixbuf {
    const background_index = c.gtk_drop_down_get_selected(@ptrCast(state.preview_background));
    const background = if (background_index < preview_backgrounds.len)
        color_picker.loadPng(preview_backgrounds[background_index].png)
    else
        null;
    defer if (background) |pixbuf| c.g_object_unref(@ptrCast(pixbuf));

    const pixbuf = c.gdk_pixbuf_new(c.GDK_COLORSPACE_RGB, gtk.TRUE, 8, @intCast(w), @intCast(h)) orelse return null;
    errdefer c.g_object_unref(@ptrCast(pixbuf));

    const rowstride: usize = @intCast(c.gdk_pixbuf_get_rowstride(pixbuf));
    const pixels = c.gdk_pixbuf_get_pixels(pixbuf);
    const channels: usize = @intCast(c.gdk_pixbuf_get_n_channels(pixbuf));
    const data = pixels[0 .. rowstride * h];

    // Background: sampled from the tiled pixmap, or black when it is missing.
    var bg_width: usize = 0;
    var bg_height: usize = 0;
    var bg_rowstride: usize = 0;
    var bg_channels: usize = 0;
    var bg_data: []const u8 = &.{};
    if (background) |bg| {
        bg_width = @intCast(c.gdk_pixbuf_get_width(bg));
        bg_height = @intCast(c.gdk_pixbuf_get_height(bg));
        bg_rowstride = @intCast(c.gdk_pixbuf_get_rowstride(bg));
        bg_channels = @intCast(c.gdk_pixbuf_get_n_channels(bg));
        const raw = c.gdk_pixbuf_get_pixels(bg);
        if (bg_width > 0 and bg_height > 0 and bg_rowstride > 0) {
            bg_data = raw[0 .. bg_rowstride * bg_height];
        }
    }

    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            var color = [3]u8{ 0, 0, 0 };
            if (bg_data.len > 0) {
                const sx = x % bg_width;
                const sy = y % bg_height;
                const offset = sy * bg_rowstride + sx * bg_channels;
                color = .{ bg_data[offset], bg_data[offset + 1], bg_data[offset + 2] };
            }

            const index = (y * w + x) * 4;
            const mask: u32 = subs[index + 3];
            if (mask != 0) {
                const inverse: u32 = 255 - mask;
                inline for (0..3) |channel| {
                    // Premultiplied source over an opaque destination.
                    const value: u32 = @as(u32, subs[index + channel]) + color[channel] * inverse / 255;
                    color[channel] = @intCast(@min(value, 255));
                }
            }

            const offset = y * rowstride + x * channels;
            data[offset] = color[0];
            data[offset + 1] = color[1];
            data[offset + 2] = color[2];
            if (channels > 3) data[offset + 3] = 255;
        }
    }
    _ = gpa;
    return pixbuf;
}

fn drawPreview(
    _: [*c]c.GtkDrawingArea,
    cr: ?*c.cairo_t,
    width: c_int,
    height: c_int,
    data: ?*anyopaque,
) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    if (cr == null) return;

    if (state.preview_size[0] != width or state.preview_size[1] != height) {
        state.preview_size = .{ width, height };
        if (state.preview_pixbuf) |old| c.g_object_unref(@ptrCast(old));
        state.preview_pixbuf = renderPreview(state, width, height);
    }

    if (state.preview_pixbuf) |pixbuf| {
        c.gdk_cairo_set_source_pixbuf(cr, pixbuf, 0, 0);
        c.cairo_paint(cr);
        return;
    }
    // `self._preview_box.clear()`.
    c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.5, 1);
    c.cairo_paint(cr);
}

// ---------------------------------------------------------------------------
// Text prompt (`QInputDialog` in text mode)
// ---------------------------------------------------------------------------

const TextPromptState = struct {
    window: gtk.Window,
    entry: gtk.Widget,
};

/// A modal one-line text prompt. `null` when cancelled; the result is owned by
/// `gpa`.
pub fn askText(gpa: Allocator, parent: gtk.OptionalWidget, label: []const u8, initial: []const u8) ?[]u8 {
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    if (parent) |p| {
        c.gtk_window_set_transient_for(gtk.asWindow(window), gtk.asWindow(p));
        c.gtk_window_set_destroy_with_parent(gtk.asWindow(window), gtk.TRUE);
    }
    c.gtk_window_set_modal(gtk.asWindow(window), gtk.TRUE);

    const root = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    const text = gtk.label(label);
    c.gtk_label_set_xalign(@ptrCast(text), 0);
    gtk.boxAppend(root, text);

    const entry = c.gtk_entry_new();
    gtk.setEditableText(entry, initial);
    c.gtk_editable_select_region(@ptrCast(entry), 0, -1);
    c.gtk_widget_set_hexpand(entry, gtk.TRUE);
    gtk.boxAppend(root, entry);

    const row = gtk.buttonRow(8);
    const cancel = gtk.button("Cancel");
    const ok = gtk.button("OK");
    gtk.addClass(ok, "suggested-action");
    gtk.boxAppend(row, cancel);
    gtk.boxAppend(row, ok);
    gtk.boxAppend(root, row);

    var state: TextPromptState = .{ .window = window, .entry = entry };
    _ = gtk.connect(cancel, "clicked", onTextCancel, &state);
    _ = gtk.connect(ok, "clicked", onTextOk, &state);
    _ = gtk.connect(entry, "activate", onTextActivate, &state);

    if (gtk.runModal(gpa, window) != 1) return null;
    return gpa.dupe(u8, gtk.editableText(entry)) catch null;
}

fn onTextCancel(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *TextPromptState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 0);
}

fn onTextOk(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *TextPromptState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 1);
}

fn onTextActivate(_: ?*c.GtkEntry, data: ?*anyopaque) callconv(.c) void {
    const state: *TextPromptState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 1);
}

const testing = std.testing;

test "background index matches the asset name" {
    try testing.expectEqual(@as(usize, 0), backgroundIndex("black.png"));
    try testing.expectEqual(@as(usize, 1), backgroundIndex("grid.png"));
    try testing.expectEqual(@as(usize, 2), backgroundIndex("white.png"));
    try testing.expectEqual(@as(usize, 0), backgroundIndex("missing.png"));
}

test "preview text turns newlines into ass breaks" {
    const text = try previewEventText(testing.allocator, "a\nb");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("a\\Nb", text);
}

test "the fake style scales by the preview height over the video height" {
    try testing.expectEqual(@as(f64, 1), previewStyleScale(false, false, 0, 200));
    try testing.expectEqual(@as(f64, 1), previewStyleScale(true, false, 720, 200));
    try testing.expectEqual(@as(f64, 1), previewStyleScale(true, true, 0, 200));
    try testing.expectEqual(@as(f64, 1), previewStyleScale(true, true, 720, 0));
    try testing.expectEqual(@as(f64, 0.25), previewStyleScale(true, true, 800, 200));
}

test "alignment layout covers every position once" {
    var seen: [9]bool = @splat(false);
    for (alignment_layout) |entry| {
        try testing.expect(entry.alignment >= 1 and entry.alignment <= 9);
        const index: usize = @intCast(entry.alignment - 1);
        try testing.expect(!seen[index]);
        seen[index] = true;
        try testing.expect(entry.row >= 0 and entry.row < 3);
        try testing.expect(entry.column >= 0 and entry.column < 3);
    }
    for (seen) |value| try testing.expect(value);
    // Top row is 7, 8, 9 like the Python layout.
    try testing.expectEqual(@as(i32, 7), alignment_layout[0].alignment);
    try testing.expectEqual(@as(i32, 9), alignment_layout[2].alignment);
}

test "entry points are analysed" {
    _ = &show;
    _ = &askText;
    _ = &promptForUniqueStyleName;
}
