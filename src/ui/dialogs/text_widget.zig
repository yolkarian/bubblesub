//! Reading and writing the editor widgets the dialogs work with.
//!
//! `cmd/search.py` and `cmd/spellcheck.py` reached into the main window with
//! `findChild(QWidget, "text-editor")` and then switched on the concrete Qt
//! class (`QPlainTextEdit` vs `QLineEdit`). The GTK port keeps the same shape:
//! the widget is looked up through `api.TargetWidget`, and this module
//! provides the `QPlainTextEdit`/`QLineEdit` operations over whichever widget
//! the editor panel exposes.
//!
//! Everything works in **byte** offsets into the widget text (the search
//! helpers are byte based; GTK text iterators count characters, hence the
//! conversion helpers at the bottom).

const std = @import("std");
const Allocator = std.mem.Allocator;

const gtk = @import("../gtk.zig");
const c = gtk.c;

/// Whether the widget is a `GtkTextView` (the `QPlainTextEdit` counterpart).
pub fn isTextView(widget: gtk.Widget) bool {
    return c.g_type_check_instance_is_a(@ptrCast(widget), c.gtk_text_view_get_type()) != 0;
}

/// Whether the widget accepts text like a `QLineEdit` (entry, combo box entry,
/// spin button, …).
pub fn isTextEntry(widget: gtk.Widget) bool {
    return c.g_type_check_instance_is_a(@ptrCast(widget), c.gtk_editable_get_type()) != 0;
}

/// Whether the dialog can read and write text through the widget.
pub fn isTextWidget(widget: gtk.Widget) bool {
    return isTextView(widget) or isTextEntry(widget);
}

/// The widget text (`toPlainText()` / `text()`); `null` for a widget the
/// dialogs cannot edit (a label, a placeholder panel, …). Owned by `gpa`.
pub fn readText(gpa: Allocator, widget: gtk.Widget) ?[]u8 {
    if (isTextView(widget)) {
        const buffer = c.gtk_text_view_get_buffer(@ptrCast(widget));
        if (buffer == null) return gpa.dupe(u8, "") catch null;
        return readBuffer(gpa, buffer);
    }
    if (isTextEntry(widget)) return gpa.dupe(u8, gtk.editableText(widget)) catch null;
    return null;
}

fn readBuffer(gpa: Allocator, buffer: *c.GtkTextBuffer) ?[]u8 {
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buffer, &start, &end);
    const raw = c.gtk_text_buffer_get_text(buffer, &start, &end, gtk.FALSE);
    if (raw == null) return gpa.dupe(u8, "") catch null;
    defer c.g_free(@ptrCast(raw));
    return gpa.dupe(u8, std.mem.span(raw)) catch null;
}

/// Replaces the widget text (`document().setPlainText()` / `setText()`).
pub fn writeText(widget: gtk.Widget, text: []const u8) void {
    if (isTextView(widget)) {
        const buffer = c.gtk_text_view_get_buffer(@ptrCast(widget));
        if (buffer == null) return;
        const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch return;
        defer std.heap.c_allocator.free(z);
        c.gtk_text_buffer_set_text(buffer, z.ptr, @intCast(text.len));
        return;
    }
    if (isTextEntry(widget)) gtk.setEditableText(widget, text);
}

/// Byte range of a text widget selection.
pub const Selection = struct {
    start: usize = 0,
    end: usize = 0,

    pub fn isEmpty(self: Selection) bool {
        return self.start == self.end;
    }
};

/// `get_selection_from_widget`: the selection in bytes. A `GtkTextView`
/// without a selection still reports the cursor position, exactly like
/// `QTextCursor` (the "continue after the cursor" rule needs it).
pub fn readSelection(widget: gtk.Widget) Selection {
    if (isTextView(widget)) {
        const buffer = c.gtk_text_view_get_buffer(@ptrCast(widget));
        if (buffer == null) return .{};
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        if (c.gtk_text_buffer_get_selection_bounds(buffer, &start, &end) == 0) {
            var cursor: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_iter_at_mark(buffer, &cursor, c.gtk_text_buffer_get_insert(buffer));
            const offset = byteOffsetOfIter(buffer, &cursor);
            return .{ .start = offset, .end = offset };
        }
        const first = @min(c.gtk_text_iter_get_offset(&start), c.gtk_text_iter_get_offset(&end));
        const last = @max(c.gtk_text_iter_get_offset(&start), c.gtk_text_iter_get_offset(&end));
        return .{
            .start = byteOffsetOfChar(buffer, @intCast(first)),
            .end = byteOffsetOfChar(buffer, @intCast(last)),
        };
    }
    if (isTextEntry(widget)) {
        var start: c_int = 0;
        var end: c_int = 0;
        _ = c.gtk_editable_get_selection_bounds(@ptrCast(widget), &start, &end);
        const text = gtk.editableText(widget);
        return .{
            .start = charToByte(text, @intCast(@max(@min(start, end), 0))),
            .end = charToByte(text, @intCast(@max(@max(start, end), 0))),
        };
    }
    return .{};
}

/// `select_text_on_widget` + `setFocus()`: highlights the byte range in the
/// widget.
pub fn select(widget: gtk.Widget, start: usize, end: usize) void {
    const gpa = std.heap.c_allocator;
    if (isTextView(widget)) {
        const buffer = c.gtk_text_view_get_buffer(@ptrCast(widget));
        if (buffer == null) return;
        const text = readBuffer(gpa, buffer) orelse return;
        defer gpa.free(text);
        const first = byteToChar(text, start);
        const last = byteToChar(text, end);
        var start_iter: c.GtkTextIter = undefined;
        var end_iter: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(buffer, &start_iter, @intCast(first));
        c.gtk_text_buffer_get_iter_at_offset(buffer, &end_iter, @intCast(last));
        c.gtk_text_buffer_select_range(buffer, &end_iter, &start_iter);
        _ = c.gtk_widget_grab_focus(widget);
        return;
    }
    if (isTextEntry(widget)) {
        const text = gtk.editableText(widget);
        c.gtk_editable_select_region(
            @ptrCast(widget),
            @intCast(byteToChar(text, start)),
            @intCast(byteToChar(text, end)),
        );
        _ = c.gtk_widget_grab_focus(widget);
    }
}

/// Byte offset of a text-buffer position.
fn byteOffsetOfIter(buffer: *c.GtkTextBuffer, iter: *const c.GtkTextIter) usize {
    return byteOffsetOfChar(buffer, @intCast(c.gtk_text_iter_get_offset(iter)));
}

/// Byte offset of a character offset in a text buffer.
fn byteOffsetOfChar(buffer: *c.GtkTextBuffer, char_offset: usize) usize {
    var begin: c.GtkTextIter = undefined;
    var iter: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(buffer, &begin);
    c.gtk_text_buffer_get_iter_at_offset(buffer, &iter, @intCast(char_offset));
    const prefix = c.gtk_text_buffer_get_text(buffer, &begin, &iter, gtk.TRUE);
    if (prefix == null) return 0;
    defer c.g_free(@ptrCast(prefix));
    return std.mem.span(prefix).len;
}

/// Character offset → byte offset of a UTF-8 string.
pub fn charToByte(text: []const u8, char_offset: usize) usize {
    var view = std.unicode.Utf8View.init(text) catch return @min(char_offset, text.len);
    var it = view.iterator();
    var count: usize = 0;
    var byte: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        if (count == char_offset) return byte;
        byte += slice.len;
        count += 1;
    }
    return byte;
}

/// Byte offset → character offset of a UTF-8 string.
pub fn byteToChar(text: []const u8, byte_offset: usize) usize {
    const limit = @min(byte_offset, text.len);
    var view = std.unicode.Utf8View.init(text) catch return limit;
    var it = view.iterator();
    var count: usize = 0;
    var byte: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        if (byte >= limit) break;
        byte += slice.len;
        count += 1;
    }
    return count;
}

const testing = std.testing;

test "character and byte offsets convert both ways" {
    const text = "aé漢z";
    try testing.expectEqual(@as(usize, 0), charToByte(text, 0));
    try testing.expectEqual(@as(usize, 1), charToByte(text, 1));
    try testing.expectEqual(@as(usize, 3), charToByte(text, 2));
    try testing.expectEqual(@as(usize, 6), charToByte(text, 3));
    try testing.expectEqual(@as(usize, 7), charToByte(text, 4));
    try testing.expectEqual(@as(usize, 7), charToByte(text, 9));

    try testing.expectEqual(@as(usize, 0), byteToChar(text, 0));
    try testing.expectEqual(@as(usize, 1), byteToChar(text, 1));
    try testing.expectEqual(@as(usize, 2), byteToChar(text, 3));
    try testing.expectEqual(@as(usize, 3), byteToChar(text, 6));
    try testing.expectEqual(@as(usize, 4), byteToChar(text, 7));
    try testing.expectEqual(@as(usize, 4), byteToChar(text, 99));
}

test "invalid utf8 falls back to byte offsets" {
    const text = "a\xffb";
    try testing.expectEqual(@as(usize, 2), charToByte(text, 2));
    try testing.expectEqual(@as(usize, 2), byteToChar(text, 2));
}

test "selections know when they are empty" {
    try testing.expect((Selection{ .start = 3, .end = 3 }).isEmpty());
    try testing.expect(!(Selection{ .start = 3, .end = 5 }).isEmpty());
}

test "entry points are analysed" {
    _ = &isTextView;
    _ = &isTextEntry;
    _ = &isTextWidget;
    _ = &readText;
    _ = &writeText;
    _ = &readSelection;
    _ = &select;
}
