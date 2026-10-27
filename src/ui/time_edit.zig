//! Time edit widget (port of `bubblesub/ui/time_edit.py`).
//!
//! The Qt original is a `QLineEdit` with the input mask `99:99:99.999` (or
//! `X99:99:99.999` when negative values are allowed) guarded by a
//! `QRegExpValidator`; the up/down arrow keys step the value by 10 ms.
//!
//! The GTK port keeps the same behaviour with a plain `GtkEntry`:
//!
//! * keystrokes that could not appear in the masked text are swallowed by a
//!   capture-phase key controller (instead of being rejected by a mask),
//! * `changed` parses the text with [`util.strToMs`] and commits it, exactly
//!   like `_on_text_edit`,
//! * [`TimeEdit.setValue`] normalizes the text with [`util.msToStr`], moves the
//!   cursor to the beginning and emits `value_changed`, like the Qt setter.
//!
//! Values are milliseconds; [`Step`] holds the arrow-key increment.

const std = @import("std");
const Allocator = std.mem.Allocator;

const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;

/// Arrow-key increment (`delta = 10` in `_TimeLineEdit.keyPressEvent`).
pub const arrow_step_ms: i64 = 10;

/// `QRegExp(r"[+-]\d\d:\d\d:\d\d\.\d\d\d")`: the characters the masked
/// negative time field can hold in its first position.
const negative_signs = "+-";

/// Whether `ch` may be typed into a time field.
///
/// Mirrors the characters of the masks `99:99:99.999` / `X99:99:99.999`:
/// digits, the `:` and `.` separators and — only when negative values are
/// allowed — a sign. The sign is limited to the leading position, like the
/// `X` mask slot combined with the validator.
pub fn acceptsChar(ch: u8, allow_negative: bool, at_start: bool) bool {
    if (ch >= '0' and ch <= '9') return true;
    if (ch == ':' or ch == '.') return true;
    if (allow_negative and at_start and std.mem.findScalar(u8, negative_signs, ch) != null) return true;
    return false;
}

/// The text [`TimeEdit.setValue`] writes for `value`.
///
/// `ms_to_str` plus the `+` prefix `set_value` adds for non-negative values of
/// a negative-capable field. Returned slice is owned by the caller.
pub fn formatValue(gpa: Allocator, value: i64, allow_negative: bool) Allocator.Error![]u8 {
    const text = try util.msToStrAlloc(gpa, value);
    if (!allow_negative or value < 0) return text;
    defer gpa.free(text);
    return gpa.print("+{s}", .{text});
}

/// The initial text of the field (`_reset_text`).
pub fn initialText(allow_negative: bool) []const u8 {
    return if (allow_negative) "+00:00:00.000" else "00:00:00.000";
}

/// New value after an up (`direction = 1`) or down (`direction = -1`) arrow
/// key press.
pub fn stepped(value: i64, direction: i8) i64 {
    return value + arrow_step_ms * @as(i64, direction);
}

/// Handler of a committed value.
pub const ValueCallback = fn (ctx: *anyopaque, value: i64) void;

/// A `TimeEdit`: an entry holding `[-]HH:MM:SS.mmm`.
pub const TimeEdit = struct {
    gpa: Allocator,
    /// The `GtkEntry` (the focusable widget and the `TargetWidget`).
    entry: gtk.Widget,
    value: i64 = 0,
    allow_negative: bool = false,
    /// Set while the widget writes its own text, so the `changed` handler does
    /// not feed the normalized text back into itself.
    updating: bool = false,
    ctx: ?*anyopaque = null,
    on_value_changed: ?*const ValueCallback = null,

    /// Creates the widget (`TimeEdit(parent)`); free it with [`destroy`].
    pub fn create(gpa: Allocator, allow_negative: bool) !*TimeEdit {
        const self = try gpa.create(TimeEdit);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .entry = c.gtk_entry_new(),
            .allow_negative = allow_negative,
        };
        c.gtk_entry_set_max_length(@ptrCast(self.entry), 16);
        c.gtk_widget_set_size_request(self.entry, 108, -1);
        c.gtk_widget_set_hexpand(self.entry, gtk.FALSE);

        _ = gtk.connect(self.entry, "changed", onEntryChanged, self);

        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
        _ = gtk.connect(keys, "key-pressed", onKeyPressed, self);
        c.gtk_widget_add_controller(self.entry, keys);

        self.resetText();
        return self;
    }

    /// Unparents the entry and frees the widget state.
    pub fn destroy(self: *TimeEdit) void {
        if (c.gtk_widget_get_parent(self.entry) != null) c.gtk_widget_unparent(self.entry);
        self.gpa.destroy(self);
    }

    pub fn root(self: *TimeEdit) gtk.Widget {
        return self.entry;
    }

    /// Registers the `value_changed` listener (one at a time, like the single
    /// Qt connection the editor makes).
    pub fn connectValueChanged(self: *TimeEdit, ctx: *anyopaque, func: *const ValueCallback) void {
        self.ctx = ctx;
        self.on_value_changed = func;
    }

    pub fn getValue(self: *const TimeEdit) i64 {
        return self.value;
    }

    /// `TimeEdit.set_value`: stores `value`, normalizes the text and emits.
    pub fn setValue(self: *TimeEdit, value: i64) void {
        if (value == self.value) return;
        self.value = value;
        const text = formatValue(self.gpa, value, self.allow_negative) catch return;
        defer self.gpa.free(text);
        if (!std.mem.eql(u8, text, gtk.editableText(self.entry))) {
            self.updating = true;
            gtk.setEditableText(self.entry, text);
            c.gtk_editable_set_position(@ptrCast(self.entry), 0);
            self.updating = false;
        }
        if (self.on_value_changed) |func| {
            if (self.ctx) |ctx| func(ctx, self.value);
        }
    }

    /// `TimeEdit.set_allow_negative`: switches the mask, resets the value and
    /// rewrites the text.
    pub fn setAllowNegative(self: *TimeEdit, allow: bool) void {
        self.allow_negative = allow;
        self.setValue(0);
        self.resetText();
    }

    /// `_reset_text`: writes the zero timestamp and puts the cursor in front.
    pub fn resetText(self: *TimeEdit) void {
        self.value = 0;
        self.updating = true;
        gtk.setEditableText(self.entry, initialText(self.allow_negative));
        c.gtk_editable_set_position(@ptrCast(self.entry), 0);
        self.updating = false;
    }

    /// `_on_text_edit`: commits the parsed text; unparseable text is ignored
    /// (the Qt validator never lets such a text reach the slot).
    pub fn commitText(self: *TimeEdit, text: []const u8) void {
        const value = util.strToMs(text) catch return;
        self.setValue(value);
    }

    /// Handles the arrow keys and filters characters; returns whether the key
    /// was consumed.
    pub fn handleKey(self: *TimeEdit, keyval: c.guint, unicode: u32) bool {
        switch (keyval) {
            c.GDK_KEY_Up => {
                self.setValue(stepped(self.value, 1));
                return true;
            },
            c.GDK_KEY_Down => {
                self.setValue(stepped(self.value, -1));
                return true;
            },
            else => {},
        }
        if (unicode < 0x20 or unicode == 0x7f) return false;
        if (unicode > 0x7f) return true; // the mask holds ASCII only
        const at_start = c.gtk_editable_get_position(@ptrCast(self.entry)) == 0;
        return !acceptsChar(@intCast(unicode), self.allow_negative, at_start);
    }
};

fn onEntryChanged(entry: ?*c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    _ = entry;
    const self: *TimeEdit = @ptrCast(@alignCast(data));
    if (self.updating) return;
    self.commitText(gtk.editableText(self.entry));
}

fn onKeyPressed(
    controller: ?*c.GtkEventControllerKey,
    keyval: c.guint,
    keycode: c.guint,
    state: c.GdkModifierType,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    _ = controller;
    _ = keycode;
    _ = state;
    const self: *TimeEdit = @ptrCast(@alignCast(data));
    const unicode = c.gdk_keyval_to_unicode(keyval);
    return if (self.handleKey(keyval, unicode)) gtk.TRUE else gtk.FALSE;
}

const testing = std.testing;

test "accepted characters follow the input mask" {
    try testing.expect(acceptsChar('0', false, false));
    try testing.expect(acceptsChar('9', true, true));
    try testing.expect(acceptsChar(':', false, false));
    try testing.expect(acceptsChar('.', false, false));
    // Signs only at the start of a negative-capable field.
    try testing.expect(!acceptsChar('+', false, true));
    try testing.expect(!acceptsChar('-', true, false));
    try testing.expect(acceptsChar('+', true, true));
    try testing.expect(acceptsChar('-', true, true));
    // Everything else is rejected.
    try testing.expect(!acceptsChar('a', true, true));
    try testing.expect(!acceptsChar(' ', true, true));
    try testing.expect(!acceptsChar('\t', true, true));
}

test "formatValue writes the masked timestamp" {
    const gpa = testing.allocator;

    const plain = try formatValue(gpa, 3_723_456, false);
    defer gpa.free(plain);
    try testing.expectEqualStrings("01:02:03.456", plain);

    const signed = try formatValue(gpa, 3_723_456, true);
    defer gpa.free(signed);
    try testing.expectEqualStrings("+01:02:03.456", signed);

    const negative = try formatValue(gpa, -3_723_456, true);
    defer gpa.free(negative);
    try testing.expectEqualStrings("-01:02:03.456", negative);
}

test "initial text and arrow keys" {
    try testing.expectEqualStrings("00:00:00.000", initialText(false));
    try testing.expectEqualStrings("+00:00:00.000", initialText(true));

    try testing.expectEqual(@as(i64, 10), stepped(0, 1));
    try testing.expectEqual(@as(i64, -10), stepped(0, -1));
    try testing.expectEqual(@as(i64, 1_000), stepped(990, 1));
    // A negative value stays negative after a step.
    try testing.expectEqual(@as(i64, -20), stepped(-30, 1));
}

test "committed text round trips through the value" {
    // `strToMs` accepts `[[+-]HH:]MM:SS.mmm`; the mask produces exactly that.
    try testing.expectEqual(@as(i64, 3_723_456), try util.strToMs("01:02:03.456"));
    try testing.expectEqual(@as(i64, -3_723_456), try util.strToMs("-01:02:03.456"));
    try testing.expectEqual(@as(i64, 3_723_456), try util.strToMs("+01:02:03.456"));
    try testing.expectError(error.InvalidTimeFormat, util.strToMs("01:0"));
}
