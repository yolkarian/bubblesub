//! File properties dialog (`file-properties`, port of the Qt dialog in
//! `bubblesub/cmd/file_properties.py`).
//!
//! The window shows the script info keys the ASS format gives meaning to
//! (resolution, YCbCr matrix, wrap style, scaled borders) plus an editable
//! table of every other script-info entry. `OK` and `Apply` both commit; a
//! change of the resolution asks whether the styles and the override tags
//! should be rescaled, which goes through [`cmd.file_properties`]
//! (`rescaleStyles` / `rescaleAssTags` / `resolutionRescaleFactors`).
//!
//! The Qt dialog kept its commit in an `async_slot`; the GTK port does the
//! same work in the button handler (the window is modal, so nothing else runs
//! concurrently).

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");
const cmd = @import("cmd");

const gtk = @import("../gtk.zig");
const c = gtk.c;
const App = @import("../app.zig").App;
const common = @import("common.zig");

const file_properties_cmd = cmd.file_properties;

/// Script-info keys the dialog edits through dedicated widgets; they are not
/// repeated in the metadata table (`_load`).
pub const managed_keys = [_][]const u8{
    "PlayResX",
    "PlayResY",
    "YCbCr Matrix",
    "WrapStyle",
    "ScaledBorderAndShadow",
    "ScriptType",
};

/// The YCbCr matrices of `ycbcr_matrix_combo_box`.
pub const ycbcr_matrices = [_][]const u8{
    "TV.601",
    "PC.601",
    "TV.709",
    "PC.709",
    "TV.FCC",
    "PC.FCC",
    "TV.240M",
    "PC.240M",
};

/// One row of `wrap_mode_combo_box`: the label and the stored key
/// (`userData=key`).
pub const WrapStyle = struct { key: []const u8, label: []const u8 };
pub const wrap_styles = [_]WrapStyle{
    .{ .key = "0", .label = "Smart wrapping, top line is wider" },
    .{ .key = "1", .label = "End-of-line word wrapping, only \\N breaks" },
    .{ .key = "2", .label = "No word wrapping, both \\n and \\N break" },
    .{ .key = "3", .label = "Smart wrapping, bottom line is wider" },
};

fn managed(key: []const u8) bool {
    for (managed_keys) |candidate| {
        if (std.mem.eql(u8, candidate, key)) return true;
    }
    return false;
}

/// `int(script_info.get("PlayResX", "0"))` for the resolution spin boxes: the
/// stored value, or `0` when the key is missing or unparsable.
pub fn resolutionValue(script_info: *const fmt.ass.ScriptInfo, key: []const u8) i64 {
    const raw = script_info.get(key) orelse return 0;
    return std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t"), 10) catch 0;
}

/// `findData(value)`: the row whose stored key equals `value`, -1 when
/// nothing matched.
pub fn findDataIndex(datas: []const []const u8, value: ?[]const u8) i64 {
    const needle = value orelse return -1;
    for (datas, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, needle)) return @intCast(i);
    }
    return -1;
}

/// The selected index to show when the stored value matches no row: Qt's
/// `setCurrentIndex(-1)` left the combo box empty, which GTK expresses with
/// `GTK_INVALID_LIST_POSITION` for drop-downs. `null` means "no selection".
pub fn selectionFor(index: i64) ?u32 {
    if (index < 0) return null;
    return @intCast(index);
}

/// The metadata rows of `_MetadataGroupBox.get_data`: the key/value pairs in
/// *visual* order, skipping rows whose key or value is empty after trimming.
pub const MetadataRow = struct { key: []const u8, value: []const u8 };

pub fn collectMetadata(
    gpa: Allocator,
    rows: []const MetadataRow,
) Allocator.Error![]MetadataRow {
    var out: std.ArrayList(MetadataRow) = .empty;
    errdefer out.deinit(gpa);
    for (rows) |row| {
        const key = std.mem.trim(u8, row.key, " \t\r\n");
        const value = std.mem.trim(u8, row.value, " \t\r\n");
        if (key.len == 0 or value.len == 0) continue;
        try out.append(gpa, .{ .key = key, .value = value });
    }
    return out.toOwnedSlice(gpa);
}

/// The rows `_load` puts into the metadata table: every script-info entry
/// whose key is not managed by a dedicated widget.
pub fn metadataRows(gpa: Allocator, script_info: *const fmt.ass.ScriptInfo) Allocator.Error![]const MetadataRow {
    var out: std.ArrayList(MetadataRow) = .empty;
    errdefer out.deinit(gpa);
    for (script_info.items()) |entry| {
        if (managed(entry.key)) continue;
        try out.append(gpa, .{ .key = entry.key, .value = entry.value });
    }
    return out.toOwnedSlice(gpa);
}

/// `["no", "yes"][border_and_shadow]`.
pub fn scaledBorderAndShadow(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

/// The script info `_commit` writes: the managed keys in the order of the
/// Python dict literal, then the metadata rows (which may override them, like
/// `script_info.update(get_data())`).
pub fn buildScriptInfo(
    gpa: Allocator,
    script_info: *fmt.ass.ScriptInfo,
    resolution: [2]i64,
    ycbcr: []const u8,
    wrap_style: []const u8,
    scale_borders: bool,
    metadata: []const MetadataRow,
) Allocator.Error!void {
    script_info.clear();
    try script_info.set("ScriptType", "v4.00+");
    const res_x = try gpa.print("{d}", .{resolution[0]});
    defer gpa.free(res_x);
    try script_info.set("PlayResX", res_x);
    const res_y = try gpa.print("{d}", .{resolution[1]});
    defer gpa.free(res_y);
    try script_info.set("PlayResY", res_y);
    try script_info.set("YCbCr Matrix", ycbcr);
    try script_info.set("WrapStyle", wrap_style);
    try script_info.set("ScaledBorderAndShadow", scaledBorderAndShadow(scale_borders));
    for (metadata) |row| try script_info.set(row.key, row.value);
}

// ---------------------------------------------------------------------------
// The window
// ---------------------------------------------------------------------------

/// Per-dialog state; every GTK callback receives it as `user_data`. It lives
/// on `show`'s stack while the modal loop runs, which outlives the callbacks.
const DialogState = struct {
    app: *App,
    window: gtk.Window,
    res_x: *c.GtkSpinButton = undefined,
    res_y: *c.GtkSpinButton = undefined,
    ycbcr: *c.GtkDropDown = undefined,
    wrap: *c.GtkDropDown = undefined,
    scale_borders: *c.GtkCheckButton = undefined,
    list: *c.GtkListBox = undefined,
};

/// Opens the modal file properties window (`FilePropertiesCommand`).
pub fn show(app: *App) anyerror!void {
    const gpa = app.gpa;
    const window = c.gtk_window_new();
    defer c.gtk_window_destroy(gtk.asWindow(window));
    if (app.windowPtr()) |parent| {
        c.gtk_window_set_transient_for(gtk.asWindow(window), gtk.asWindow(parent));
        c.gtk_window_set_destroy_with_parent(gtk.asWindow(window), gtk.TRUE);
    }
    c.gtk_window_set_modal(gtk.asWindow(window), gtk.TRUE);
    c.gtk_window_set_title(gtk.asWindow(window), "File properties");
    c.gtk_window_set_default_size(gtk.asWindow(window), 600, 600);

    var state: DialogState = .{ .app = app, .window = window };
    const root = gtk.box(c.GTK_ORIENTATION_VERTICAL, 12);
    gtk.setMargins(root, 12, 12, 12, 12);
    c.gtk_window_set_child(gtk.asWindow(window), root);

    buildOptions(&state, root);
    buildMetadata(&state, root);
    buildButtons(&state, root);

    loadState(&state);
    _ = gtk.connect(window, "close-request", onCloseRequest, &state);

    _ = gtk.runModal(gpa, window);
}

fn groupFrame(title: []const u8) struct { frame: gtk.Widget, body: gtk.Widget } {
    const z = std.heap.c_allocator.dupeSentinel(u8, title, 0) catch @panic("out of memory");
    defer std.heap.c_allocator.free(z);
    const frame = c.gtk_frame_new(z);
    const body = gtk.box(c.GTK_ORIENTATION_VERTICAL, 6);
    gtk.setMargins(body, 8, 8, 8, 8);
    c.gtk_frame_set_child(@ptrCast(frame), body);
    return .{ .frame = frame, .body = body };
}

fn attachLabel(grid: *c.GtkGrid, text: []const u8, row: c_int) void {
    const label = gtk.label(text);
    c.gtk_label_set_xalign(@ptrCast(label), 0);
    c.gtk_grid_attach(grid, label, 0, row, 1, 1);
}

/// Builds a `GtkDropDown` with one entry per label; the selection index is
/// the row index, the caller maps it back to the stored key.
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

fn selectDropDown(dropdown: *c.GtkDropDown, index: ?u32) void {
    c.gtk_drop_down_set_selected(dropdown, index orelse c.GTK_INVALID_LIST_POSITION);
}

fn selectedDropDown(dropdown: *c.GtkDropDown) ?u32 {
    const index = c.gtk_drop_down_get_selected(dropdown);
    if (index == c.GTK_INVALID_LIST_POSITION) return null;
    return index;
}

fn buildOptions(state: *DialogState, parent: gtk.Widget) void {
    const group = groupFrame("Options:");
    gtk.boxAppend(parent, group.frame);
    const grid = c.gtk_grid_new();
    c.gtk_grid_set_column_spacing(@ptrCast(grid), 8);
    c.gtk_grid_set_row_spacing(@ptrCast(grid), 6);
    c.gtk_widget_set_hexpand(grid, gtk.TRUE);
    gtk.boxAppend(group.body, grid);

    attachLabel(@ptrCast(grid), "Resolution:", 0);
    const resolution_row = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const res_x = c.gtk_spin_button_new_with_range(0, 99999, 1);
    const res_y = c.gtk_spin_button_new_with_range(0, 99999, 1);
    c.gtk_spin_button_set_digits(@ptrCast(res_x), 0);
    c.gtk_spin_button_set_digits(@ptrCast(res_y), 0);
    gtk.boxAppend(resolution_row, res_x);
    gtk.boxAppend(resolution_row, res_y);
    const take_from_video = gtk.button("Take from video");
    _ = gtk.connect(take_from_video, "clicked", onTakeResolution, state);
    gtk.boxAppend(resolution_row, take_from_video);
    c.gtk_grid_attach(@ptrCast(grid), resolution_row, 1, 0, 1, 1);
    state.res_x = @ptrCast(res_x);
    state.res_y = @ptrCast(res_y);

    attachLabel(@ptrCast(grid), "YCbCr matrix:", 1);
    const ycbcr = dropDown(&ycbcr_matrices);
    c.gtk_widget_set_hexpand(ycbcr, gtk.TRUE);
    c.gtk_grid_attach(@ptrCast(grid), ycbcr, 1, 1, 1, 1);
    state.ycbcr = @ptrCast(ycbcr);

    attachLabel(@ptrCast(grid), "Wrap style:", 2);
    var wrap_labels: [wrap_styles.len][]const u8 = undefined;
    for (wrap_styles, 0..) |wrap, i| wrap_labels[i] = wrap.label;
    const wrap = dropDown(&wrap_labels);
    c.gtk_widget_set_hexpand(wrap, gtk.TRUE);
    c.gtk_grid_attach(@ptrCast(grid), wrap, 1, 2, 1, 1);
    state.wrap = @ptrCast(wrap);

    const scale = gtk.checkButton("Scale borders and shadows");
    c.gtk_grid_attach(@ptrCast(grid), scale, 1, 3, 1, 1);
    state.scale_borders = @ptrCast(scale);
}

fn buildMetadata(state: *DialogState, parent: gtk.Widget) void {
    const group = groupFrame("Meta data:");
    c.gtk_widget_set_vexpand(group.frame, gtk.TRUE);
    gtk.boxAppend(parent, group.frame);

    const header = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 8);
    const key_header = gtk.label("Key");
    c.gtk_widget_set_hexpand(key_header, gtk.TRUE);
    c.gtk_label_set_xalign(@ptrCast(key_header), 0);
    const value_header = gtk.label("Value");
    c.gtk_widget_set_hexpand(value_header, gtk.TRUE);
    c.gtk_label_set_xalign(@ptrCast(value_header), 0);
    gtk.boxAppend(header, key_header);
    gtk.boxAppend(header, value_header);
    gtk.boxAppend(group.body, header);

    const list = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_MULTIPLE);
    const scrolled = gtk.scrolled(list);
    c.gtk_widget_set_vexpand(scrolled, gtk.TRUE);
    gtk.boxAppend(group.body, scrolled);
    state.list = @ptrCast(list);

    const strip = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const add = gtk.button("Add new row");
    const remove = gtk.button("Remove selected rows");
    _ = gtk.connect(add, "clicked", onAddRow, state);
    _ = gtk.connect(remove, "clicked", onRemoveRows, state);
    gtk.boxAppend(strip, add);
    gtk.boxAppend(strip, remove);
    gtk.boxAppend(group.body, strip);
}

fn buildButtons(state: *DialogState, parent: gtk.Widget) void {
    const row = gtk.buttonRow(8);
    const cancel = gtk.button("Cancel");
    const apply = gtk.button("Apply");
    const ok = gtk.button("OK");
    gtk.addClass(ok, "suggested-action");
    gtk.boxAppend(row, cancel);
    gtk.boxAppend(row, apply);
    gtk.boxAppend(row, ok);
    gtk.boxAppend(parent, row);

    _ = gtk.connect(cancel, "clicked", onCancel, state);
    _ = gtk.connect(apply, "clicked", onApply, state);
    _ = gtk.connect(ok, "clicked", onOk, state);
}

/// `_load`: fills the widgets from the script info.
fn loadState(state: *DialogState) void {
    const script_info = state.app.api.subs.scriptInfo();
    c.gtk_spin_button_set_value(state.res_x, @floatFromInt(resolutionValue(script_info, "PlayResX")));
    c.gtk_spin_button_set_value(state.res_y, @floatFromInt(resolutionValue(script_info, "PlayResY")));

    selectDropDown(state.ycbcr, selectionFor(findDataIndex(&ycbcr_matrices, script_info.get("YCbCr Matrix"))));

    var wrap_keys: [wrap_styles.len][]const u8 = undefined;
    for (wrap_styles, 0..) |wrap, i| wrap_keys[i] = wrap.key;
    selectDropDown(state.wrap, selectionFor(findDataIndex(&wrap_keys, script_info.get("WrapStyle"))));

    const scaled = if (script_info.get("ScaledBorderAndShadow")) |value|
        std.mem.eql(u8, value, "yes")
    else
        true;
    c.gtk_check_button_set_active(state.scale_borders, if (scaled) gtk.TRUE else gtk.FALSE);

    c.gtk_list_box_remove_all(state.list);
    const rows = metadataRows(state.app.gpa, script_info) catch return;
    defer state.app.gpa.free(rows);
    for (rows) |row| appendRow(state, row.key, row.value);
}

fn appendRow(state: *DialogState, key: []const u8, value: []const u8) void {
    const row = c.gtk_list_box_row_new();
    const box = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 8);
    const key_entry = c.gtk_entry_new();
    const value_entry = c.gtk_entry_new();
    c.gtk_widget_set_hexpand(key_entry, gtk.TRUE);
    c.gtk_widget_set_hexpand(value_entry, gtk.TRUE);
    gtk.setEditableText(key_entry, key);
    gtk.setEditableText(value_entry, value);
    gtk.boxAppend(box, key_entry);
    gtk.boxAppend(box, value_entry);
    c.gtk_list_box_row_set_child(@ptrCast(row), box);
    c.gtk_list_box_append(state.list, row);
}

/// Reads the table back in *visual* order (`get_data`). The returned rows and
/// their strings are owned by `gpa`.
fn readMetadata(state: *DialogState, gpa: Allocator) Allocator.Error![]MetadataRow {
    var raw: std.ArrayList(MetadataRow) = .empty;
    defer {
        for (raw.items) |row| {
            gpa.free(row.key);
            gpa.free(row.value);
        }
        raw.deinit(gpa);
    }

    var index: c_int = 0;
    while (c.gtk_list_box_get_row_at_index(state.list, index)) |row| : (index += 1) {
        const child = c.gtk_list_box_row_get_child(row);
        if (child == null) continue;
        const key_entry = c.gtk_widget_get_first_child(child) orelse continue;
        const value_entry = c.gtk_widget_get_next_sibling(key_entry) orelse continue;
        try raw.append(gpa, .{
            .key = try gpa.dupe(u8, gtk.editableText(key_entry)),
            .value = try gpa.dupe(u8, gtk.editableText(value_entry)),
        });
    }

    const collected = try collectMetadata(gpa, raw.items);
    defer gpa.free(collected);
    const out = try gpa.alloc(MetadataRow, collected.len);
    errdefer gpa.free(out);
    for (collected, 0..) |row, i| {
        out[i] = .{
            .key = try gpa.dupe(u8, row.key),
            .value = try gpa.dupe(u8, row.value),
        };
    }
    return out;
}

fn freeRows(gpa: Allocator, rows: []const MetadataRow) void {
    for (rows) |row| {
        gpa.free(row.key);
        gpa.free(row.value);
    }
    gpa.free(rows);
}

/// `_commit`: rewrites the script info and rescales when the resolution
/// changed. Returns whether the commit went through (the rescale prompt may be
/// cancelled, in which case the metadata is already written — exactly like the
/// Python code, which has no way back either).
fn commit(state: *DialogState) void {
    const app = state.app;
    const gpa = app.gpa;
    const script_info = app.api.subs.scriptInfo();

    const old_res = [2]i64{
        resolutionValue(script_info, "PlayResX"),
        resolutionValue(script_info, "PlayResY"),
    };

    const metadata = readMetadata(state, gpa) catch return;
    defer freeRows(gpa, metadata);

    const ycbcr_index = selectedDropDown(state.ycbcr);
    const ycbcr = if (ycbcr_index) |index|
        (if (index < ycbcr_matrices.len) ycbcr_matrices[index] else "")
    else
        "";
    const wrap_index = selectedDropDown(state.wrap);
    const wrap_style = if (wrap_index) |index|
        (if (index < wrap_styles.len) wrap_styles[index].key else "")
    else
        "";
    const requested_res = [2]i64{
        c.gtk_spin_button_get_value_as_int(state.res_x),
        c.gtk_spin_button_get_value_as_int(state.res_y),
    };
    const scale_borders = c.gtk_check_button_get_active(state.scale_borders) != 0;

    buildScriptInfo(
        gpa,
        script_info,
        requested_res,
        ycbcr,
        wrap_style,
        scale_borders,
        metadata,
    ) catch return;

    // The new resolution is read back from the script info, so a metadata row
    // that sets `PlayResX`/`PlayResY` overrides the spin boxes here too,
    // exactly like `int(script_info.get("PlayResX", "0"))` in `_commit`.
    const new_res = [2]i64{
        resolutionValue(script_info, "PlayResX"),
        resolutionValue(script_info, "PlayResY"),
    };
    const factors = file_properties_cmd.resolutionRescaleFactors(old_res, new_res) orelse return;

    const answer = app.api.gui.messageBox(
        "Question",
        "The resolution was changed. Do you want to rescale all the styles now?",
        &.{ .yes, .no },
        .yes,
    );
    if (answer != .yes) return;

    file_properties_cmd.rescaleStyles(app.api, factors[1]);
    file_properties_cmd.rescaleAssTags(app.api, factors[0], factors[1]) catch |err| {
        app.api.log.err("problem rescaling the override tags: {s}", .{@errorName(err)});
    };
}

// -- callbacks --------------------------------------------------------------

fn onTakeResolution(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    if (state.app.api.video.hasCurrentStream()) {
        const stream = state.app.api.video.currentStream() catch {
            c.gtk_spin_button_set_value(state.res_x, 0);
            c.gtk_spin_button_set_value(state.res_y, 0);
            return;
        };
        if (stream.isReady()) {
            const width = stream.width() catch 0;
            const height = stream.height() catch 0;
            c.gtk_spin_button_set_value(state.res_x, @floatFromInt(width));
            c.gtk_spin_button_set_value(state.res_y, @floatFromInt(height));
            return;
        }
    }
    c.gtk_spin_button_set_value(state.res_x, 0);
    c.gtk_spin_button_set_value(state.res_y, 0);
}

fn onAddRow(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    appendRow(state, "", "");
}

fn onRemoveRows(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    // `selectedIndexes()` → rows; remove from the bottom so the indexes stay
    // valid.
    var indexes: std.ArrayList(usize) = .empty;
    defer indexes.deinit(state.app.gpa);
    var index: c_int = 0;
    while (c.gtk_list_box_get_row_at_index(state.list, index)) |row| : (index += 1) {
        if (c.gtk_list_box_row_is_selected(row) != 0) {
            indexes.append(state.app.gpa, @intCast(index)) catch return;
        }
    }
    var i = indexes.items.len;
    while (i > 0) {
        i -= 1;
        if (c.gtk_list_box_get_row_at_index(state.list, @intCast(indexes.items[i]))) |row| {
            c.gtk_list_box_remove(state.list, @ptrCast(row));
        }
    }
}

fn onCancel(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    gtk.quitModal(state.window, 0);
}

fn onApply(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    var capture = state.app.api.undo.capture();
    commit(state);
    _ = capture.end();
}

fn onOk(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state: *DialogState = @ptrCast(@alignCast(data.?));
    var capture = state.app.api.undo.capture();
    commit(state);
    _ = capture.end();
    gtk.quitModal(state.window, 1);
}

fn onCloseRequest(_: ?*c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    return gtk.FALSE;
}

const testing = std.testing;

test "managed keys are the ones with dedicated widgets" {
    try testing.expect(managed("PlayResX"));
    try testing.expect(managed("ScaledBorderAndShadow"));
    try testing.expect(!managed("Title"));
    try testing.expect(!managed("Language"));
}

test "resolution values tolerate missing and unparsable entries" {
    var info = fmt.ass.ScriptInfo.init(testing.allocator, fmt.ass.script_info_name);
    defer info.deinit();
    try testing.expectEqual(@as(i64, 0), resolutionValue(&info, "PlayResX"));
    try info.set("PlayResX", "1920");
    try testing.expectEqual(@as(i64, 1920), resolutionValue(&info, "PlayResX"));
    try info.set("PlayResY", " 1080 ");
    try testing.expectEqual(@as(i64, 1080), resolutionValue(&info, "PlayResY"));
    try info.set("PlayResY", "abc");
    try testing.expectEqual(@as(i64, 0), resolutionValue(&info, "PlayResY"));
}

test "find data index matches the stored key" {
    try testing.expectEqual(@as(i64, 2), findDataIndex(&ycbcr_matrices, "TV.709"));
    try testing.expectEqual(@as(i64, -1), findDataIndex(&ycbcr_matrices, "nope"));
    try testing.expectEqual(@as(i64, -1), findDataIndex(&ycbcr_matrices, null));
    try testing.expectEqual(@as(?u32, null), selectionFor(-1));
    try testing.expectEqual(@as(?u32, 3), selectionFor(3));
}

test "metadata collection trims and drops empty rows" {
    const rows = try collectMetadata(testing.allocator, &.{
        .{ .key = " Title ", .value = " x " },
        .{ .key = "", .value = "y" },
        .{ .key = "a", .value = "   " },
        .{ .key = "Language", .value = "en" },
    });
    defer testing.allocator.free(rows);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("Title", rows[0].key);
    try testing.expectEqualStrings("x", rows[0].value);
    try testing.expectEqualStrings("Language", rows[1].key);
}

test "metadata rows skip managed keys" {
    var info = fmt.ass.ScriptInfo.init(testing.allocator, fmt.ass.script_info_name);
    defer info.deinit();
    try info.set("PlayResX", "640");
    try info.set("Title", "hello");
    try info.set("ScriptType", "v4.00+");

    const rows = try metadataRows(testing.allocator, &info);
    defer testing.allocator.free(rows);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("Title", rows[0].key);
    try testing.expectEqualStrings("hello", rows[0].value);
}

test "the commit writes the managed keys before the metadata" {
    var info = fmt.ass.ScriptInfo.init(testing.allocator, fmt.ass.script_info_name);
    defer info.deinit();
    try info.set("PlayResX", "640");
    try info.set("Unrelated", "gone");

    try buildScriptInfo(
        testing.allocator,
        &info,
        .{ 1280, 720 },
        "TV.709",
        "1",
        true,
        &.{.{ .key = "Title", .value = "x" }},
    );

    try testing.expectEqualStrings("v4.00+", info.get("ScriptType").?);
    try testing.expectEqualStrings("1280", info.get("PlayResX").?);
    try testing.expectEqualStrings("720", info.get("PlayResY").?);
    try testing.expectEqualStrings("TV.709", info.get("YCbCr Matrix").?);
    try testing.expectEqualStrings("1", info.get("WrapStyle").?);
    try testing.expectEqualStrings("yes", info.get("ScaledBorderAndShadow").?);
    try testing.expectEqualStrings("x", info.get("Title").?);
    try testing.expectEqual(@as(?[]const u8, null), info.get("Unrelated"));
}

test "scaled border and shadow uses the ass spelling" {
    try testing.expectEqualStrings("yes", scaledBorderAndShadow(true));
    try testing.expectEqualStrings("no", scaledBorderAndShadow(false));
}

test "entry points are analysed" {
    // Taking the address forces the compiler to analyse the callbacks, which
    // `test-ui` would otherwise skip (the GUI is exercised under Xvfb).
    _ = &show;
    _ = &collectMetadata;
    _ = &metadataRows;
    _ = &buildScriptInfo;
}
