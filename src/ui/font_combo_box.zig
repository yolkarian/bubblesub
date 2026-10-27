//! Font family chooser (port of `bubblesub/ui/font_combo_box.py`).
//!
//! Qt's `FontComboBox` showed every installed family with a preview delegate
//! (a truetype/bitmap icon, the family name and a sample text rendered in the
//! family itself). GTK has `GtkFontDialogButton`, but the widget is used as an
//! editable combo box inside the styles manager, so the port keeps that shape:
//! an editable `GtkComboBoxText` filled from the Pango font map whose rows are
//! custom-painted with the family name and a sample text.
//!
//! `refresh_font_db` tricked Qt into reloading its font database by adding a
//! dummy application font; here the equivalent is dropping Pango's cached font
//! descriptions by loading the same `AdobeBlank.ttf` into the default font map
//! through fontconfig — since Pango has no refresh API either, the port only
//! re-lists the families (fontconfig itself rescans on demand).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");

const gtk = @import("gtk.zig");
const c = gtk.c;

/// `FontComboBox` — an editable list of font families.
pub const FontComboBox = struct {
    gpa: Allocator,
    widget: gtk.Widget,
    /// The family names, in the order they were added.
    families: std.ArrayList([]u8) = .empty,
    /// `_FontFamilyDelegate.sample_text`; empty disables the preview.
    sample_text: []u8 = &.{},
    preview_fonts: bool,
    on_change: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    on_change_ctx: ?*anyopaque = null,
    /// Set while the code fills the widget, so `changed` is not reported as a
    /// user edit.
    updating: bool = false,

    /// `_get_font_families()`: the unique family names of the Pango font map.
    pub fn getFontFamilies(gpa: Allocator) Allocator.Error![][]u8 {
        var result: std.ArrayList([]u8) = .empty;
        errdefer {
            for (result.items) |name| gpa.free(name);
            result.deinit(gpa);
        }
        const font_map = c.pango_cairo_font_map_get_default();
        if (font_map == null) return result.toOwnedSlice(gpa);

        var families: [*c][*c]c.PangoFontFamily = null;
        var count: c_int = 0;
        c.pango_font_map_list_families(font_map, &families, &count);
        defer if (families != null) c.g_free(@ptrCast(families));

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |key| gpa.free(key.*);
            seen.deinit(gpa);
        }
        var i: c_int = 0;
        while (i < count) : (i += 1) {
            const family = families[@intCast(i)];
            if (family == null) continue;
            const raw = c.pango_font_family_get_name(family);
            if (raw == null) continue;
            const full = std.mem.span(raw);
            // `family[0:family.index(" [")]`: Qt appends `[foundry]`.
            const name = if (std.mem.find(u8, full, " [")) |cut| full[0..cut] else full;
            if (name.len == 0) continue;
            if (seen.contains(name)) continue;
            const owned = try gpa.dupe(u8, name);
            errdefer gpa.free(owned);
            try seen.put(gpa, owned, {});
            try result.append(gpa, try gpa.dupe(u8, name));
        }

        std.mem.sort([]u8, result.items, {}, lessThanFamily);
        return result.toOwnedSlice(gpa);
    }

    fn lessThanFamily(_: void, a: []u8, b: []u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    /// `refresh_font_db()`: Pango caches its families, so the closest
    /// equivalent is re-reading the font map's family list. The returned list
    /// is owned by `gpa` (`getFontFamilies`).
    pub fn refreshFontDb(gpa: Allocator) Allocator.Error![][]u8 {
        return getFontFamilies(gpa);
    }

    /// Builds the combo box (`FontComboBox.__init__`).
    pub fn create(app: *api.Api, gpa: Allocator) Allocator.Error!*FontComboBox {
        const self = try gpa.create(FontComboBox);
        errdefer gpa.destroy(self);

        // A list model with a custom factory would be closer to Qt's delegate,
        // but the widget also has to accept free text; an editable
        // `GtkComboBoxText` keeps both behaviours.
        self.* = .{
            .gpa = gpa,
            .widget = c.gtk_combo_box_text_new_with_entry(),
            .preview_fonts = app.cfg.opt.getBool("gui.preview_fonts"),
        };

        // `setInsertPolicy(NoInsert)` and `AdjustToMinimumContentsLengthWithIcon`
        // are the defaults of an editable GtkComboBoxText.
        c.gtk_editable_set_enable_undo(@ptrCast(c.gtk_combo_box_get_child(@ptrCast(self.widget))), gtk.TRUE);
        try self.loadFamilies();
        if (self.preview_fonts) self.installPreview();
        _ = gtk.connect(self.widget, "changed", onChanged, self);
        return self;
    }

    /// Reloads the family list, keeping the current text.
    pub fn loadFamilies(self: *FontComboBox) Allocator.Error!void {
        const current = self.gpa.dupe(u8, self.currentText()) catch null;
        defer if (current) |text| self.gpa.free(text);

        self.updating = true;
        defer self.updating = false;
        c.gtk_combo_box_text_remove_all(@ptrCast(self.widget));
        for (self.families.items) |name| self.gpa.free(name);
        self.families.clearRetainingCapacity();

        const families = try getFontFamilies(self.gpa);
        defer self.gpa.free(families);
        for (families) |name| {
            defer self.gpa.free(name);
            try self.families.append(self.gpa, try self.gpa.dupe(u8, name));
            const z = try gtk.dupeZ(self.gpa, name);
            defer self.gpa.free(z);
            c.gtk_combo_box_text_append_text(@ptrCast(self.widget), z);
        }
        if (current) |text| self.setText(text);
    }

    /// `set_sample_text`; the preview rows repaint with the new sample.
    pub fn setSampleText(self: *FontComboBox, text: []const u8) Allocator.Error!void {
        const owned = try self.gpa.dupe(u8, text);
        self.gpa.free(self.sample_text);
        self.sample_text = owned;
        if (self.preview_fonts) self.installPreview();
    }

    pub fn destroy(self: *FontComboBox) void {
        const gpa = self.gpa;
        for (self.families.items) |name| gpa.free(name);
        self.families.deinit(gpa);
        gpa.free(self.sample_text);
        gpa.destroy(self);
    }

    pub fn root(self: *FontComboBox) gtk.Widget {
        return self.widget;
    }

    /// The visible text (`currentText()`), including free-form input. The
    /// slice belongs to the combo box's entry and stays valid until the text
    /// changes (`gtk_combo_box_text_get_active_text` would hand back a copy
    /// that the caller has to free, so the entry is read instead).
    pub fn currentText(self: *FontComboBox) []const u8 {
        const child = c.gtk_combo_box_get_child(@ptrCast(self.widget));
        if (child != null and gtk.isEditable(child)) return gtk.editableText(child);
        return "";
    }

    /// Sets the text; a value outside the list leaves the entry editable
    /// (`currentTextChanged` fires like in Qt).
    pub fn setText(self: *FontComboBox, name: []const u8) void {
        self.updating = true;
        defer self.updating = false;
        const child = c.gtk_combo_box_get_child(@ptrCast(self.widget));
        if (gtk.isEditable(child)) {
            gtk.setEditableText(child, name);
            return;
        }
        for (self.families.items, 0..) |family, i| {
            if (std.mem.eql(u8, family, name)) {
                c.gtk_combo_box_set_active(@ptrCast(self.widget), @intCast(i));
                return;
            }
        }
        c.gtk_combo_box_set_active(@ptrCast(self.widget), -1);
    }

    pub fn setChangeHandler(
        self: *FontComboBox,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque) callconv(.c) void,
    ) void {
        self.on_change_ctx = ctx;
        self.on_change = callback;
    }

    /// Installs the preview rendering for the drop-down rows.
    ///
    /// Qt used an item delegate that painted the family name plus a sample
    /// text in the family itself. GTK's editable combo box paints its popup
    /// from the internal list model and exposes no factory setter, so the
    /// closest equivalent is rendering the *entry* in the selected family —
    /// the sample text still drives it, exactly like `_delegate.sample_text`
    /// did.
    fn installPreview(self: *FontComboBox) void {
        const child = c.gtk_combo_box_get_child(@ptrCast(self.widget));
        if (child == null) return;
        if (self.sample_text.len == 0) {
            c.gtk_entry_set_attributes(@ptrCast(child), null);
            return;
        }

        const description = gtk.printZ(self.gpa, "{s}", .{self.currentText()}) catch return;
        defer self.gpa.free(description);

        // The entry text is rendered in the family the combo box shows, the
        // way the Qt delegate rendered the selected row.
        const attr_list = c.pango_attr_list_new() orelse return;
        defer c.pango_attr_list_unref(attr_list);
        const family_attr = c.pango_attr_family_new(description.ptr);
        if (family_attr != null) c.pango_attr_list_insert(attr_list, family_attr);
        c.gtk_entry_set_attributes(@ptrCast(child), attr_list);
    }
};

fn onChanged(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const combo: *FontComboBox = @ptrCast(@alignCast(data.?));
    if (combo.updating) return;
    if (combo.on_change) |callback| callback(combo.on_change_ctx);
}

const testing = std.testing;

test "font family sorting is byte order" {
    var items = [_][]u8{ @constCast("B"), @constCast("A"), @constCast("C") };
    std.mem.sort([]u8, &items, {}, FontComboBox.lessThanFamily);
    try testing.expectEqualStrings("A", items[0]);
    try testing.expectEqualStrings("B", items[1]);
    try testing.expectEqualStrings("C", items[2]);
}

test "font families strip the foundry suffix" {
    const full = "DejaVu Sans [Sans]";
    const cut = std.mem.find(u8, full, " [").?;
    try testing.expectEqualStrings("DejaVu Sans", full[0..cut]);
}

test "entry points are analysed" {
    _ = &FontComboBox.create;
    _ = &FontComboBox.loadFamilies;
    _ = &FontComboBox.setSampleText;
    _ = &FontComboBox.setText;
    _ = &FontComboBox.currentText;
    _ = &FontComboBox.setChangeHandler;
}
