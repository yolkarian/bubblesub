//! Dialog building blocks of the Shell group (port of the dialog parts of
//! `bubblesub/ui/util.py`).
//!
//! Everything here blocks: it builds a window, presents it through
//! `gtk.runModal` (a nested `GMainLoop`) and returns the answer. That is the
//! replacement for the Python `await dialog.exec()`; commands are synchronous
//! and need the value immediately.
//!
//! The dialogs are plain `GtkWindow`s: `GtkDialog` is deprecated and the
//! original layout (a column of widgets plus a `QDialogButtonBox` strip) is
//! easy to rebuild from boxes.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const gtk = @import("../gtk.zig");
const c = gtk.c;

// ---------------------------------------------------------------------------
// Message box (`async_dialog_exec` on a `QMessageBox`)
// ---------------------------------------------------------------------------

/// Response codes of the message dialog; `0` means "closed without an answer"
/// (`QMessageBox.NoButton`).
pub const MESSAGE_NONE: c_int = 0;

pub fn responseFor(button: api.MessageButton) c_int {
    return switch (button) {
        .ok => 1,
        .cancel => 2,
        .yes => 3,
        .no => 4,
        .save => 5,
        .discard => 6,
    };
}

pub fn buttonForResponse(response: c_int) ?api.MessageButton {
    return switch (response) {
        1 => .ok,
        2 => .cancel,
        3 => .yes,
        4 => .no,
        5 => .save,
        6 => .discard,
        else => null,
    };
}

/// The label of a message box button (`QMessageBox` wording).
pub fn messageButtonLabel(button: api.MessageButton) []const u8 {
    return switch (button) {
        .ok => "OK",
        .cancel => "Cancel",
        .yes => "Yes",
        .no => "No",
        .save => "Save",
        .discard => "Discard",
    };
}

/// Per-button data of a message box. The slice lives on the stack of
/// `messageBox` until the dialog closes, which outlives every callback.
const ButtonData = struct {
    window: gtk.Window,
    value: api.MessageButton,
};

/// `QMessageBox` replacement: title, text and a row of buttons. Returns the
/// button the user picked, null when the dialog was dismissed.
pub fn messageBox(
    gpa: Allocator,
    parent: gtk.OptionalWidget,
    title: []const u8,
    text: []const u8,
    buttons: []const api.MessageButton,
    default_button: api.MessageButton,
) ?api.MessageButton {
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    setModalChrome(window, parent, title);
    c.gtk_window_set_default_size(gtk.asWindow(window), 400, -1);
    c.gtk_window_set_resizable(gtk.asWindow(window), gtk.FALSE);

    const root = gtk.box(c.GTK_ORIENTATION_VERTICAL, 12);
    gtk.setMargins(root, 16, 16, 16, 16);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    const label = gtk.label(text);
    c.gtk_label_set_wrap(@ptrCast(label), gtk.TRUE);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_widget_set_hexpand(label, gtk.TRUE);
    gtk.boxAppend(root, label);

    const row = gtk.buttonRow(8);
    gtk.boxAppend(root, row);

    const data = gpa.alloc(ButtonData, buttons.len) catch return null;
    defer gpa.free(data);
    for (buttons, 0..) |button, i| {
        const widget = gtk.button(messageButtonLabel(button));
        data[i] = .{ .window = window, .value = button };
        _ = gtk.connect(widget, "clicked", onMessageButtonClicked, &data[i]);
        if (button == default_button) gtk.addClass(widget, "suggested-action");
        gtk.boxAppend(row, widget);
    }

    // Escape or the window close button answer `null`, like `QMessageBox`
    // returning `NoButton`.
    _ = gtk.connect(window, "close-request", onModalCloseRequest, null);

    const response = gtk.runModal(gpa, window);
    return buttonForResponse(response);
}

fn onMessageButtonClicked(_: ?*c.GtkButton, ptr: ?*anyopaque) callconv(.c) void {
    const button: *ButtonData = @ptrCast(@alignCast(ptr.?));
    gtk.quitModal(button.window, responseFor(button.value));
}

fn onModalCloseRequest(_: ?*c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    return gtk.FALSE;
}

// ---------------------------------------------------------------------------
// Time prompt (`time_jump_dialog`)
// ---------------------------------------------------------------------------

/// Response code of the time dialog's OK button.
pub const TIME_OK: c_int = 1;

const TimeDialogState = struct {
    window: gtk.Window,
    edit: gtk.Widget,
    label: gtk.Widget,
    radio_rel: gtk.Widget,
    show_radio: bool,
    relative_label: []const u8,
    absolute_label: []const u8,
    /// Set while the dialog rewrites the text field itself, so the "toggled"
    /// handler does not treat it as a user edit.
    updating: bool = false,
};

/// `time_jump_dialog`: the time field plus the relative/absolute choice.
/// `request.show_radio == false` hides the choice and keeps
/// `request.relative_checked`.
pub fn timeJumpDialog(
    gpa: Allocator,
    parent: gtk.OptionalWidget,
    request: api.TimeJumpRequest,
    relative_label: []const u8,
    absolute_label: []const u8,
) ?api.TimeJumpResult {
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    setModalChrome(window, parent, "Select time...");

    const root = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    const label = gtk.label(if (request.relative_checked) relative_label else absolute_label);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    gtk.boxAppend(root, label);

    const edit = c.gtk_entry_new();
    gtk.boxAppend(root, edit);

    const radio_rel = gtk.checkButton("Relative");
    const radio_abs = gtk.checkButton("Absolute");
    // Two check buttons behave like radio buttons once grouped.
    c.gtk_check_button_set_group(@ptrCast(radio_abs), @ptrCast(radio_rel));
    c.gtk_check_button_set_active(@ptrCast(radio_rel), if (request.relative_checked) gtk.TRUE else gtk.FALSE);
    if (request.show_radio) {
        gtk.boxAppend(root, radio_rel);
        gtk.boxAppend(root, radio_abs);
    }

    const row = gtk.buttonRow(8);
    const cancel = gtk.button("Cancel");
    const ok = gtk.button("OK");
    gtk.addClass(ok, "suggested-action");
    gtk.boxAppend(row, cancel);
    gtk.boxAppend(row, ok);
    gtk.boxAppend(root, row);

    const state = gpa.create(TimeDialogState) catch return null;
    defer gpa.destroy(state);
    state.* = .{
        .window = window,
        .edit = edit,
        .label = label,
        .radio_rel = radio_rel,
        .show_radio = request.show_radio,
        .relative_label = relative_label,
        .absolute_label = absolute_label,
    };

    // `TimeEdit(allow_negative = relative)`, then `set_value(value)`.
    applyTimeValue(state, request.relative_checked, request.value);

    _ = gtk.connect(cancel, "clicked", onCancelClicked, state);
    _ = gtk.connect(ok, "clicked", onTimeOkClicked, state);
    if (request.show_radio) _ = gtk.connect(radio_rel, "toggled", onTimeRadioToggled, state);

    const response = gtk.runModal(gpa, window);
    if (response != TIME_OK) return null;

    const text = gtk.editableText(edit);
    const value = util.time.strToMs(text) catch request.value;
    const is_relative = if (request.show_radio)
        (c.gtk_check_button_get_active(@ptrCast(state.radio_rel)) != 0)
    else
        request.relative_checked;
    return .{ .value = value, .is_relative = is_relative };
}

/// Mirrors `TimeEdit.set_allow_negative` + `set_value`: a relative field
/// always shows a sign, an absolute one never does.
fn applyTimeValue(state: *TimeDialogState, relative: bool, value: i64) void {
    state.updating = true;
    defer state.updating = false;

    gtk.setLabelText(state.label, if (relative) state.relative_label else state.absolute_label);

    var buf: [40]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (relative and value >= 0) w.writeAll("+") catch {};
    util.time.msToStr(&w, value) catch {};
    gtk.setEditableText(state.edit, w.buffered());
    c.gtk_editable_set_position(@ptrCast(state.edit), 0);
}

fn onCancelClicked(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *TimeDialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 0);
}

fn onTimeOkClicked(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *TimeDialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, TIME_OK);
}

fn onTimeRadioToggled(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *TimeDialogState = @ptrCast(@alignCast(data.?));
    if (state.updating) return;
    const relative = c.gtk_check_button_get_active(@ptrCast(state.radio_rel)) != 0;
    // `set_allow_negative` resets the value to 0 and its text to `+0`/`0`.
    applyTimeValue(state, relative, 0);
}

// ---------------------------------------------------------------------------
// Integer prompt (`QInputDialog.IntInput`)
// ---------------------------------------------------------------------------

/// Response code of the integer prompt's OK button.
pub const NUMBER_OK: c_int = 1;

const NumberDialogState = struct {
    window: gtk.Window,
};

/// `ask_number`: a label and a bounded integer field. Null when cancelled.
pub fn askNumber(
    gpa: Allocator,
    parent: gtk.OptionalWidget,
    title: []const u8,
    label_text: []const u8,
    min: i64,
    max: i64,
    value: i64,
) ?i64 {
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    setModalChrome(window, parent, title);

    const root = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    const label = gtk.label(label_text);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    gtk.boxAppend(root, label);

    // The Python code sets an integer range and step 1; a single value range
    // would be an invalid spin button, so the step shrinks instead.
    const lo: f64 = @floatFromInt(min);
    const hi: f64 = @floatFromInt(@max(min, max));
    const step: f64 = if (hi - lo > 1) 1 else 0.5;
    const spin = c.gtk_spin_button_new_with_range(lo, hi, step);
    c.gtk_spin_button_set_value(@ptrCast(spin), @floatFromInt(std.math.clamp(value, min, @max(min, max))));
    gtk.boxAppend(root, spin);

    const row = gtk.buttonRow(8);
    const cancel = gtk.button("Cancel");
    const ok = gtk.button("OK");
    gtk.addClass(ok, "suggested-action");
    gtk.boxAppend(row, cancel);
    gtk.boxAppend(row, ok);
    gtk.boxAppend(root, row);

    const state = gpa.create(NumberDialogState) catch return null;
    defer gpa.destroy(state);
    state.* = .{ .window = window };
    _ = gtk.connect(cancel, "clicked", onNumberCancelClicked, state);
    _ = gtk.connect(ok, "clicked", onNumberOkClicked, state);

    if (gtk.runModal(gpa, window) != NUMBER_OK) return null;
    return c.gtk_spin_button_get_value_as_int(@ptrCast(spin));
}

fn onNumberCancelClicked(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *NumberDialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 0);
}

fn onNumberOkClicked(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *NumberDialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, NUMBER_OK);
}

// ---------------------------------------------------------------------------
// Shared window chrome
// ---------------------------------------------------------------------------

/// Common window setup: transient for `parent`, modal, titled.
fn setModalChrome(window: gtk.Window, parent: gtk.OptionalWidget, title: []const u8) void {
    if (parent) |p| {
        c.gtk_window_set_transient_for(gtk.asWindow(window), gtk.asWindow(p));
        c.gtk_window_set_destroy_with_parent(gtk.asWindow(window), gtk.TRUE);
    }
    c.gtk_window_set_modal(gtk.asWindow(window), gtk.TRUE);
    if (title.len > 0) {
        const title_z = std.heap.c_allocator.dupeSentinel(u8, title, 0) catch return;
        defer std.heap.c_allocator.free(title_z);
        c.gtk_window_set_title(gtk.asWindow(window), title_z);
    }
}

const testing = std.testing;

test "message button labels and responses round trip" {
    for ([_]api.MessageButton{ .ok, .cancel, .yes, .no, .save, .discard }) |button| {
        try testing.expectEqual(button, buttonForResponse(responseFor(button)).?);
        try testing.expect(messageButtonLabel(button).len > 0);
    }
    try testing.expectEqual(@as(?api.MessageButton, null), buttonForResponse(MESSAGE_NONE));
    try testing.expectEqualStrings("Save", messageButtonLabel(.save));
    try testing.expectEqualStrings("Discard", messageButtonLabel(.discard));
}

test "time text formatting matches TimeEdit" {
    var buf: [40]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("+");
    try util.time.msToStr(&w, 65_432);
    try testing.expectEqualStrings("+00:01:05.432", w.buffered());

    var negative: [40]u8 = undefined;
    var nw: std.Io.Writer = .fixed(&negative);
    try util.time.msToStr(&nw, -1_234);
    try testing.expectEqualStrings("-00:00:01.234", nw.buffered());
}
