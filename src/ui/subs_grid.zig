//! Subtitles grid (port of `bubblesub/ui/subs_grid.py`).
//!
//! A `GtkColumnView` over the ASS event list, replacing Qt's `QTableView`:
//!
//! * the row numbers plus one column per [`model.events.Column`], all
//!   resizable, widths and visibility persisted in `gui.grid_columns`;
//! * cells are custom `GtkDrawingArea`s so the delegate's painting is
//!   reproduced: ASS override blocks become `＊` and the `\N`/`\n`/`\h`
//!   escapes are painted in `grid/ass-mark`, comment rows use the
//!   `grid/comment` background and the CPS column blends the base colour
//!   towards the highlight;
//! * the selection is mirrored both ways with `api.subs.selected_indexes`,
//!   and a single selection moves the playhead (throttled by
//!   `SEEK_THRESHOLD`, the port of `_sync_api_selection_to_video`);
//! * a right click anywhere in the viewport (the empty space below the last
//!   row included, so an empty document has the menu too) selects the row
//!   under the pointer and opens the `MenuContext.subtitles_grid` menu there,
//!   the column headers carry the show/hide menu, and the `subtitles_grid`
//!   hotkey context applies while the grid has the focus.
//!
//! Keyboard: `GtkColumnView` moves the cursor with the arrow keys and handles
//! `Ctrl+A`/`Home`/`End` through its selection model, so the grid only keeps
//! `api.subs` in step and forwards Tab, which Qt's
//! `setTabKeyNavigation(False)` left to the focus chain.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const ass = fmt.ass;
const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;
const themes = @import("themes.zig");
const menu = @import("menu.zig");
const model = @import("model/root.zig");
const events = model.events;
const proxy = model.proxy;

const App = @import("app.zig").App;

/// `MAGIC_MARGIN` — extra row height on top of the font height.
pub const MAGIC_MARGIN = 2;
/// `HIGHLIGHTABLE_CHUNKS`: the escapes the delegate paints in `grid/ass-mark`
/// next to the `{…}` override blocks.
pub const highlightable_chunks = [_][]const u8{ "\u{FF0A}", "\\N", "\\h", "\\n" };
/// `SEEK_THRESHOLD` — the minimum interval between two selection seeks.
pub const seek_threshold_ms: i64 = 200;
/// Option root of the persisted column layout.
pub const grid_columns_option = "gui.grid_columns";

const GDK_KEY_Tab: c.guint = 0xff09;
const GDK_KEY_ISO_Left_Tab: c.guint = 0xfe20;

/// Start width of a column (`QHeaderView` defaults); `restoreColumns`
/// overrides it with the stored value.
pub fn defaultWidth(column: ?model.Column) c_int {
    return switch (column orelse return 48) {
        // Qt sized these to the `sizeHint` of the timestamp text.
        .start, .end => 124,
        .style => 90,
        .actor => 90,
        .text => 320,
        .note => 180,
        .short_duration => 70,
        .long_duration => 110,
        .chars_per_sec => 60,
        .layer => 50,
        .margin_vertical, .margin_left, .margin_right => 80,
        .is_comment => 80,
    };
}

/// Option path of one column: `gui.grid_columns.<id><suffix>` (`suffix` is
/// empty for the per-column `{width, visible}` dict).
pub fn columnOptionPath(gpa: Allocator, id: []const u8, suffix: []const u8) Allocator.Error![]u8 {
    return gpa.print(grid_columns_option ++ ".{s}{s}", .{ id, suffix });
}

/// Identifier of a grid column (the row number has its own).
pub fn columnId(column: ?model.Column) []const u8 {
    return if (column) |value| value.id() else events.number_id;
}

/// One grid column: the view column plus its persistence data.
const GridColumn = struct {
    column: ?model.Column,
    /// Owned reference (the view holds another), dropped in `destroy`.
    view_column: *c.GtkColumnViewColumn,
    hidden: bool = false,
    /// Borrowed from `header_group`, which owns it.
    action: ?*c.GSimpleAction = null,
};

/// The per-cell state the drawing callback sees.
const CellState = struct {
    grid: *SubsGrid,
    item: *c.GtkListItem,
    area: *c.GtkDrawingArea,
    column: ?model.Column,
    layout: ?*c.PangoLayout = null,
};

/// User data of one column's item factory: the grid and the column the
/// factory paints (GTK does not tell the setup callback which column it
/// belongs to, and each column has its own factory).
const FactoryData = struct {
    grid: *SubsGrid,
    column: ?model.Column,
};

/// `SubtitlesGrid`.
pub const SubsGrid = struct {
    app: *App,
    /// The widget `show-widget`/`focus-widget` address (`#subtitles-grid`).
    widget: gtk.Widget,
    overlay: gtk.Widget,
    scrolled: gtk.Widget,
    view: gtk.Widget,
    selection: *c.GtkMultiSelection,
    adapter: events.EventsModel,
    columns: std.ArrayList(GridColumn) = .empty,
    /// Visibility actions (`grid.toggleN`), inserted into the grid widget.
    header_group: ?*c.GSimpleActionGroup = null,
    /// The `MenuContext.subtitles_grid` menu.
    subs_menu: ?*menu.MenuButton = null,
    /// Popover of the subtitles menu (owned by `subs_menu`'s button).
    context_popover: ?*c.GtkPopover = null,
    /// Set while a selection is being propagated, in either direction.
    syncing_selection: bool = false,
    /// Timer of the throttled seek (`_timer`).
    seek_timer: c.guint = 0,
    pending_seek: ?i64 = null,
    /// Monotonic time of the last seek; `0` (never) makes the first
    /// selection seek immediately, like Python's `datetime.min` initial value.
    last_seek_us: i64 = 0,
    /// Arena of the text painted during one cell draw.
    draw_arena: std.heap.ArenaAllocator,
    /// Live cells: they are repainted when the subtitles or the theme change.
    cells: std.ArrayList(*CellState) = .empty,
    /// Colours the delegate paints with, refreshed on theme changes.
    palette: Palette = .{},
    /// Row height from the font metrics
    /// (`verticalHeader().defaultSectionSize`).
    row_height: c_int = 20,
    /// Scratch list for `collectRows`.
    rows_scratch: std.ArrayList(usize) = .empty,

    /// `SubtitlesGridDelegate`'s colour inputs: the theme's base/text and
    /// selection colours plus the palette entry for the ASS marks.
    const Palette = struct {
        text: themes.Color = .{ .red = 0, .green = 0, .blue = 0 },
        background: themes.Color = .{ .red = 0xff, .green = 0xff, .blue = 0xff },
        highlight: themes.Color = .{ .red = 0x2a, .green = 0x82, .blue = 0xda },
        highlighted_text: themes.Color = .{ .red = 0xff, .green = 0xff, .blue = 0xff },
        ass_mark: themes.Color = .{ .red = 0xff, .green = 0x64, .blue = 0x64 },
    };

    // -- construction ------------------------------------------------------

    /// Builds the panel (`SubtitlesGrid.__init__`).
    pub fn create(app: *App) !*SubsGrid {
        const gpa = app.gpa;
        const self = try gpa.create(SubsGrid);
        errdefer gpa.destroy(self);

        self.* = .{
            .app = app,
            .widget = undefined,
            .overlay = undefined,
            .scrolled = undefined,
            .view = undefined,
            .selection = undefined,
            .adapter = undefined,
            .draw_arena = std.heap.ArenaAllocator.init(gpa),
        };
        errdefer self.draw_arena.deinit();

        const list_model = try self.adapter.init(gpa, app.api);

        // Qt's `SelectRows` with a multi selection, which is what the grid had.
        // Both constructors take ownership (transfer full) of their model:
        // pass extra references so the adapter and `self.selection` keep
        // their own.
        self.selection = c.gtk_multi_selection_new(@ptrCast(c.g_object_ref(@ptrCast(list_model)))).?;
        errdefer c.g_object_unref(@ptrCast(self.selection));

        self.view = c.gtk_column_view_new(@ptrCast(c.g_object_ref(@ptrCast(self.selection))));
        c.gtk_column_view_set_show_column_separators(@ptrCast(self.view), gtk.FALSE);
        c.gtk_column_view_set_show_row_separators(@ptrCast(self.view), gtk.FALSE);
        c.gtk_column_view_set_reorderable(@ptrCast(self.view), gtk.TRUE);

        self.scrolled = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(self.scrolled), c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(self.scrolled), self.view);

        self.overlay = c.gtk_overlay_new();
        c.gtk_overlay_set_child(@ptrCast(self.overlay), self.scrolled);

        self.widget = @ptrCast(self.overlay);
        c.gtk_widget_set_name(self.widget, "subtitles-grid");
        c.gtk_widget_set_hexpand(self.widget, gtk.TRUE);
        c.gtk_widget_set_vexpand(self.widget, gtk.TRUE);
        c.gtk_widget_set_focusable(self.widget, gtk.TRUE);

        self.updateMetrics();
        self.refreshPalette();
        try self.buildColumns();
        try self.buildHeaderMenu();
        self.installControllers();
        try self.restoreColumns();

        try app.api.gui.terminated.connect(gpa, self, onTerminated);
        try app.api.subs.loaded.connect(gpa, self, onSubsLoaded);
        try app.api.subs.selection_changed.connect(gpa, self, onApiSelectionChanged);
        try app.api.cmd.commands_loaded.connect(gpa, self, onCommandsLoaded);
        try app.api.cfg.opt.changed.connect(gpa, self, onOptionsChanged);

        const list = app.api.subs.events();
        try list.items_inserted.connect(gpa, self, onItemsInserted);
        try list.items_removed.connect(gpa, self, onItemsRemoved);
        try list.item_modified.connect(gpa, self, onItemModified);

        _ = gtk.connect(self.selection, "selection-changed", onViewSelectionChanged, self);
        // The window may destroy the whole widget tree before `destroy` is
        // called (quitting closes the window first): tear the popover down
        // from the widget's own `destroy`, while its objects are still alive.
        _ = gtk.connect(self.widget, "destroy", onGridWidgetDestroyed, self);

        try self.setupSubsMenu();
        self.scrollToRow(0, true);
        return self;
    }

    pub fn destroy(self: *SubsGrid) void {
        self.stopSeekTimer();
        const a = self.app.api;
        a.gui.terminated.disconnectAll(self);
        a.subs.loaded.disconnectAll(self);
        a.subs.selection_changed.disconnectAll(self);
        a.cmd.commands_loaded.disconnectAll(self);
        a.cfg.opt.changed.disconnectAll(self);
        const list = a.subs.events();
        list.items_inserted.disconnectAll(self);
        list.items_removed.disconnectAll(self);
        list.item_modified.disconnectAll(self);
        _ = c.g_signal_handlers_disconnect_matched(@ptrCast(self.selection), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, @ptrCast(self));

        if (self.subs_menu) |button| {
            button.destroy();
            // `onGridWidgetDestroyed` also runs when the widget tree goes
            // away; it must not see (and destroy) a freed button.
            self.subs_menu = null;
            self.context_popover = null;
        }
        // Detach the grid's own `destroy` handler before the tree is torn
        // down: this destroy() already did the work the handler exists for.
        _ = c.g_signal_handlers_disconnect_matched(self.widget, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, @ptrCast(self));
        // Tear the widget tree down while every cell, column and factory is
        // still alive: finalizing the drawing areas runs their destroy
        // functions, which walk `self.cells`.
        gtk.detach(self.widget);

        if (self.header_group) |group| c.g_object_unref(@ptrCast(group));
        self.rows_scratch.deinit(self.app.gpa);
        self.cells.deinit(self.app.gpa);
        // `appendColumn` kept a reference to every column next to the view's.
        for (self.columns.items) |grid_column| c.g_object_unref(@ptrCast(grid_column.view_column));
        self.columns.deinit(self.app.gpa);
        self.adapter.deinit();
        self.draw_arena.deinit();
        // The view and the scrolled window are widgets owned by their parents.
        c.g_object_unref(@ptrCast(self.selection));
        self.app.gpa.destroy(self);
    }

    pub fn root(self: *SubsGrid) gtk.Widget {
        return self.widget;
    }

    pub fn targetWidget(self: *SubsGrid, target: api.TargetWidget) gtk.OptionalWidget {
        return switch (target) {
            .subtitles_grid => self.widget,
            else => null,
        };
    }

    // -- columns -----------------------------------------------------------

    fn buildColumns(self: *SubsGrid) !void {
        // `QTableView` draws the row numbers in its vertical header.
        try self.appendColumn(null, events.number_title, false);
        for (0..events.Column.count) |index| {
            const column = events.Column.fromIndex(index);
            try self.appendColumn(column, column.title(), column.stretches());
        }
    }

    fn appendColumn(self: *SubsGrid, column: ?model.Column, title: []const u8, expand: bool) !void {
        const gpa = self.app.gpa;
        // `gtk_column_view_column_new` takes ownership of the factory.
        const factory = c.gtk_signal_list_item_factory_new().?;

        // The factory data outlives the local; it dies with the factory.
        const data = std.heap.c_allocator.create(FactoryData) catch return error.OutOfMemory;
        data.* = .{ .grid = self, .column = column };
        c.g_object_set_data_full(@ptrCast(@alignCast(factory)), "bubblesub-grid-factory", @ptrCast(data), factoryDataFree);
        _ = gtk.connect(factory, "setup", onCellSetup, data);
        _ = gtk.connect(factory, "bind", onCellBind, null);

        const title_z = try gtk.dupeZ(gpa, title);
        defer gpa.free(title_z);
        const view_column = c.gtk_column_view_column_new(title_z, factory).?;
        c.gtk_column_view_column_set_resizable(view_column, gtk.TRUE);
        c.gtk_column_view_column_set_expand(view_column, if (expand) gtk.TRUE else gtk.FALSE);
        c.gtk_column_view_column_set_fixed_width(view_column, defaultWidth(column));
        c.gtk_column_view_append_column(@ptrCast(self.view), view_column);
        try self.columns.append(gpa, .{
            .column = column,
            .view_column = view_column,
        });
    }

    /// `_setup_header_menu`: a checkable entry per column in every header.
    fn buildHeaderMenu(self: *SubsGrid) !void {
        const gpa = self.app.gpa;
        self.header_group = c.g_simple_action_group_new();
        c.gtk_widget_insert_action_group(self.widget, "grid", @ptrCast(self.header_group));

        for (self.columns.items, 0..) |_, index| {
            const name = try gpa.print("toggle{d}", .{index});
            defer gpa.free(name);
            const name_z = try gtk.dupeZ(gpa, name);
            defer gpa.free(name_z);
            const action = c.g_simple_action_new_stateful(name_z, null, c.g_variant_new_boolean(gtk.TRUE)).?;
            _ = gtk.connect(action, "activate", onToggleColumnAction, self);
            c.g_action_map_add_action(@ptrCast(self.header_group), @ptrCast(action));
            // The group holds the action from here on, and dies in `destroy`.
            c.g_object_unref(@ptrCast(action));
            self.columns.items[index].action = action;
        }

        // One model lists every column; all headers share it.
        const header_menu = c.g_menu_new().?;
        defer c.g_object_unref(@ptrCast(header_menu));
        for (self.columns.items, 0..) |grid_column, index| {
            const title = if (grid_column.column) |column| column.title() else events.number_title;
            const title_z = try gtk.dupeZ(gpa, title);
            defer gpa.free(title_z);
            const detailed = try gpa.print("grid.toggle{d}", .{index});
            defer gpa.free(detailed);
            const detailed_z = try gtk.dupeZ(gpa, detailed);
            defer gpa.free(detailed_z);
            // `g_menu_append_item` copies the item's attributes.
            const item = c.g_menu_item_new(title_z, detailed_z).?;
            c.g_menu_append_item(header_menu, item);
            c.g_object_unref(@ptrCast(item));
        }
        for (self.columns.items) |grid_column| {
            c.gtk_column_view_column_set_header_menu(grid_column.view_column, @ptrCast(@alignCast(header_menu)));
        }
    }

    /// `toggle_column`: shows or hides one column.
    fn setColumnVisible(self: *SubsGrid, index: usize, visible: bool) void {
        if (index >= self.columns.items.len) return;
        const grid_column = &self.columns.items[index];
        grid_column.hidden = !visible;
        c.gtk_column_view_column_set_visible(grid_column.view_column, if (visible) gtk.TRUE else gtk.FALSE);
        if (grid_column.action) |action| {
            // `set_state` sinks the floating variant the constructor returns.
            c.g_simple_action_set_state(action, c.g_variant_new_boolean(if (visible) gtk.TRUE else gtk.FALSE));
        }
    }

    // -- persisted layout --------------------------------------------------

    /// `_store_grid_columns`: `gui.grid_columns.<id> = {width, visible}`.
    ///
    /// The whole dict is assembled first and stored with a single `put`:
    /// every `Options.put` walks (and may reallocate) the option tree, so
    /// writing column by column would keep re-resolving paths for nothing.
    fn storeColumns(self: *SubsGrid) void {
        const gpa = self.app.gpa;
        // Freed deeply (the keys and every column's map belong to it) unless
        // the option tree takes it over.
        var columns: cfg.yaml.Value = .{ .map = .empty };
        defer columns.deinit(gpa);

        for (self.columns.items) |grid_column| {
            var entry: cfg.yaml.Value = .{ .map = .empty };
            putOwned(gpa, &entry.map, "width", .{
                .integer = c.gtk_column_view_column_get_fixed_width(grid_column.view_column),
            }) catch {
                entry.deinit(gpa);
                continue;
            };
            putOwned(gpa, &entry.map, "visible", .{ .boolean = !grid_column.hidden }) catch {
                entry.deinit(gpa);
                continue;
            };
            putOwned(gpa, &columns.map, columnId(grid_column.column), entry) catch entry.deinit(gpa);
        }

        // Only touch the tree when the layout actually changed: `put` emits
        // `cfg.opt.changed`, and on a plain quit the stored layout is already
        // what the grid holds, so the repaint/menu rebuild every listener
        // would run is pure teardown churn.
        if (self.layoutMatches(&columns.map)) return;
        self.app.cfg.opt.put(grid_columns_option, columns) catch return;
        columns = .null;
    }

    /// Whether `columns` equals the stored `gui.grid_columns` tree.
    fn layoutMatches(self: *SubsGrid, columns: *const cfg.yaml.Value.Map) bool {
        const stored = self.app.cfg.opt.lookup(grid_columns_option) orelse return false;
        if (stored.* != .map) return false;
        if (stored.map.count() != columns.count()) return false;
        for (columns.keys(), columns.values()) |key, value| {
            const other = stored.map.getPtr(key) orelse return false;
            if (other.* != .map) return false;
            const width = other.map.get("width") orelse return false;
            const visible = other.map.get("visible") orelse return false;
            const mine_width = value.map.get("width") orelse return false;
            const mine_visible = value.map.get("visible") orelse return false;
            if (width != .integer or mine_width != .integer) return false;
            if (width.integer != mine_width.integer) return false;
            if (visible != .boolean or mine_visible != .boolean) return false;
            if (visible.boolean != mine_visible.boolean) return false;
        }
        return true;
    }

    /// `_restore_grid_columns`: applies the stored widths and visibilities,
    /// keeping the defaults for columns the user never touched.
    fn restoreColumns(self: *SubsGrid) !void {
        const options = &self.app.cfg.opt;
        const gpa = self.app.gpa;
        for (self.columns.items, 0..) |grid_column, index| {
            const column = grid_column.column;
            const id = columnId(column);
            var visible = if (column) |value| !value.hiddenByDefault() else true;

            const path = try columnOptionPath(gpa, id, "");
            defer gpa.free(path);
            if (options.lookup(path)) |value| {
                if (value.* == .map) {
                    if (value.map.get("width")) |width| {
                        if (width == .integer and width.integer > 0) {
                            const clamped: c_int = @intCast(@min(width.integer, std.math.maxInt(i32)));
                            c.gtk_column_view_column_set_fixed_width(grid_column.view_column, clamped);
                        }
                    }
                    if (value.map.get("visible")) |shown| {
                        if (shown == .boolean) visible = shown.boolean;
                    }
                }
            }
            self.setColumnVisible(index, visible);
        }
    }

    // -- metrics -----------------------------------------------------------

    /// `verticalHeader().defaultSectionSize(fontMetrics().height() + MAGIC_MARGIN)`.
    fn updateMetrics(self: *SubsGrid) void {
        var height: f64 = 0;
        if (c.gtk_widget_get_pango_context(self.widget)) |context| {
            const metrics = c.pango_context_get_metrics(context, null, null);
            if (metrics != null) {
                height = @as(f64, @floatFromInt(c.pango_font_metrics_get_height(metrics))) / c.PANGO_SCALE;
                c.pango_font_metrics_unref(metrics);
            }
        }
        if (height <= 0) height = 14;
        self.row_height = @as(c_int, @intFromFloat(@round(height))) + MAGIC_MARGIN;
        for (self.cells.items) |cell| {
            c.gtk_drawing_area_set_content_height(cell.area, self.row_height);
        }
    }

    // -- controllers -------------------------------------------------------

    fn installControllers(self: *SubsGrid) void {
        // `setTabKeyNavigation(False)`: Tab walks the focus chain instead of
        // moving the cursor.
        const keys = c.gtk_event_controller_key_new().?;
        c.gtk_event_controller_set_propagation_phase(@ptrCast(keys), c.GTK_PHASE_CAPTURE);
        _ = gtk.connect(keys, "key-pressed", onGridKeyPressed, self);
        c.gtk_widget_add_controller(self.view, @ptrCast(keys));

        // `customContextMenuRequested`: the right click of the viewport. It is
        // one gesture on the scrolled window, not one per cell: the empty
        // space below the last row has no cell, and an empty document has
        // nothing else. The bubble phase lets the column headers' own menu
        // gesture run first, and `onRightClick` ignores whatever is not the
        // list body: a capture-phase `GtkGestureClick` claims the sequence as
        // soon as it sees a press, which would keep the header's click from
        // arriving and its column menu from ever opening.
        const click = c.gtk_gesture_click_new().?;
        c.gtk_gesture_single_set_button(@ptrCast(@alignCast(click)), c.GDK_BUTTON_SECONDARY);
        _ = gtk.connect(click, "pressed", onRightClick, self);
        c.gtk_widget_add_controller(self.scrolled, @ptrCast(click));
    }

    /// Rebuilds the delegate's colours (`SubtitlesGridDelegate.on_theme_change`,
    /// run from the grid's `changeEvent` in Qt); called after a theme change.
    pub fn refreshPalette(self: *SubsGrid) void {
        var palette = Palette{};
        if (self.app.theme.color("grid/ass-mark")) |color| palette.ass_mark = color;
        // The row colours come from the GTK theme, the counterpart of
        // `QPalette.Base/Text/Highlight`.
        if (lookupThemeColor(self.view, "theme_base_color")) |color| palette.background = color;
        if (lookupThemeColor(self.view, "theme_text_color")) |color| palette.text = color;
        if (lookupThemeColor(self.view, "theme_selected_bg_color")) |color| palette.highlight = color;
        if (lookupThemeColor(self.view, "theme_selected_fg_color")) |color| palette.highlighted_text = color;
        self.palette = palette;
        self.redrawAll();
    }

    // -- context menu ------------------------------------------------------

    /// `_setup_subs_menu`: builds the `subtitles_grid` menu.
    fn setupSubsMenu(self: *SubsGrid) !void {
        if (self.subs_menu) |button| button.destroy();
        self.subs_menu = try menu.MenuButton.create(
            self.app.gpa,
            self.app.api,
            null,
            .subtitles_grid,
            .subtitles_grid,
            "subsctx",
        );
        // The menu button is the invisible anchor: it sits at the grid's top
        // left, and `pointing_to` places its popover at the click position
        // (`QMenu.exec_(viewport.mapToGlobal(position))`).
        const anchor = self.subs_menu.?.root();
        c.gtk_widget_set_halign(anchor, c.GTK_ALIGN_START);
        c.gtk_widget_set_valign(anchor, c.GTK_ALIGN_START);
        c.gtk_widget_set_size_request(anchor, 1, 1);
        c.gtk_widget_set_opacity(anchor, 0);
        c.gtk_widget_set_can_target(anchor, gtk.FALSE);
        c.gtk_overlay_add_overlay(@ptrCast(self.overlay), anchor);

        const popover = c.gtk_menu_button_get_popover(@ptrCast(anchor));
        if (popover == null) return;
        self.context_popover = @ptrCast(@alignCast(popover));
        c.gtk_popover_set_has_arrow(@ptrCast(@alignCast(popover)), gtk.FALSE);
        // A `QMenu` opens with its corner at the pointer; a popover is
        // centred on the rectangle it points at unless it is start-aligned.
        c.gtk_widget_set_halign(@ptrCast(@alignCast(popover)), c.GTK_ALIGN_START);
    }

    /// `_open_subs_menu`: shows the menu at `x`/`y` in grid coordinates.
    fn openSubsMenu(self: *SubsGrid, x: f64, y: f64) void {
        const popover = self.context_popover orelse return;
        const button = self.subs_menu orelse return;
        const rect = c.GdkRectangle{
            .x = @intFromFloat(@max(x, 0)),
            .y = @intFromFloat(@max(y, 0)),
            .width = 1,
            .height = 1,
        };
        c.gtk_popover_set_pointing_to(popover, &rect);
        c.gtk_menu_button_popup(@ptrCast(button.root()));
    }

    /// What a right click landed on.
    const Hit = struct {
        /// Inside the list, as opposed to the header row, the scrollbars or
        /// anything else around it.
        body: bool = false,
        /// The cell under the pointer, when the click is on a row.
        cell: ?*CellState = null,
    };

    /// Classifies the widget under a right click by walking up to the view.
    fn hitTest(self: *SubsGrid, picked: gtk.Widget) Hit {
        var hit = Hit{};
        var widget = picked;
        while (widget != null) : (widget = c.gtk_widget_get_parent(widget)) {
            if (hit.cell == null) hit.cell = self.cellOf(widget);
            if (isHeaderRow(widget)) return .{};
            if (widget == self.view) {
                hit.body = true;
                return hit;
            }
        }
        return .{};
    }

    fn cellOf(self: *SubsGrid, widget: gtk.Widget) ?*CellState {
        for (self.cells.items) |cell| {
            if (@intFromPtr(cell.area) == @intFromPtr(widget)) return cell;
        }
        return null;
    }

    /// `QAbstractItemView.mousePressEvent` for the right button: the row under
    /// the pointer becomes the selection unless it belongs to it already, and
    /// Shift or Ctrl leave the selection alone.
    fn selectRowUnderPointer(self: *SubsGrid, cell: *CellState, modifiers: c.GdkModifierType) void {
        if ((modifiers & (c.GDK_SHIFT_MASK | c.GDK_CONTROL_MASK)) != 0) return;
        const position = c.gtk_list_item_get_position(cell.item);
        if (position == c.GTK_INVALID_LIST_POSITION) return;
        if (c.gtk_selection_model_is_selected(@ptrCast(self.selection), position) != 0) return;
        _ = c.gtk_selection_model_select_item(@ptrCast(self.selection), position, gtk.TRUE);
    }

    // -- repainting --------------------------------------------------------

    /// Repaints every live cell. The list shrinks when a cell's drawing area
    /// is destroyed, which may happen in the middle of this loop (hiding a
    /// column tears its cells down synchronously), so the loop re-checks the
    /// length and skips cells whose widget is gone.
    fn redrawAll(self: *SubsGrid) void {
        var index: usize = 0;
        while (index < self.cells.items.len) : (index += 1) {
            const area = self.cells.items[index].area;
            if (c.g_type_check_instance_is_a(@ptrCast(area), c.gtk_drawing_area_get_type()) == 0) continue;
            c.gtk_widget_queue_draw(@ptrCast(area));
        }
    }

    // -- selection ---------------------------------------------------------

    /// Selected rows (`_collect_rows`), reusing the scratch list.
    fn collectRows(self: *SubsGrid) []const usize {
        self.rows_scratch.clearRetainingCapacity();
        const count = self.adapter.len();
        if (count == 0) return self.rows_scratch.items;
        const bitset = c.gtk_selection_model_get_selection_in_range(@ptrCast(self.selection), 0, @intCast(count));
        if (bitset == null) return self.rows_scratch.items;
        defer c.gtk_bitset_unref(bitset);
        const size = c.gtk_bitset_get_size(bitset);
        self.rows_scratch.ensureTotalCapacity(self.app.gpa, size) catch return self.rows_scratch.items;
        var i: c_uint = 0;
        while (i < size) : (i += 1) {
            self.rows_scratch.appendAssumeCapacity(@intCast(c.gtk_bitset_get_nth(bitset, i)));
        }
        return self.rows_scratch.items;
    }

    /// `_sync_api_selection_to_grid`.
    fn syncApiSelectionToGrid(self: *SubsGrid) void {
        const indexes = self.app.api.subs.selectedIndexes();
        if (std.mem.eql(usize, self.collectRows(), indexes)) return;

        const bitset = c.gtk_bitset_new_empty();
        defer c.gtk_bitset_unref(bitset);
        for (indexes) |index| {
            if (index < self.adapter.len()) _ = c.gtk_bitset_add(bitset, @intCast(index));
        }
        // The mask names the rows the call may change: all of them, so rows
        // that are no longer selected get unselected.
        const every_row = c.gtk_bitset_new_range(0, @intCast(self.adapter.len()));
        defer c.gtk_bitset_unref(every_row);

        self.syncing_selection = true;
        defer self.syncing_selection = false;
        _ = c.gtk_selection_model_set_selection(@ptrCast(self.selection), bitset, every_row);

        if (indexes.len > 0) {
            // Scroll to the selected row without pulling keyboard focus away
            // from the widget the person (or another CLI user) is working in.
            self.scrollToRow(indexes[0], false);
            c.gtk_widget_queue_draw(self.view);
        }
    }

    /// `_sync_grid_selection_to_api`.
    fn syncGridSelectionToApi(self: *SubsGrid) void {
        if (self.syncing_selection) return;
        const rows = self.collectRows();
        if (std.mem.eql(usize, rows, self.app.api.subs.selectedIndexes())) return;

        self.syncing_selection = true;
        defer self.syncing_selection = false;
        self.app.api.subs.setSelectedIndexes(rows) catch {};
    }

    fn scrollToRow(self: *SubsGrid, index: usize, focus: bool) void {
        if (self.adapter.len() == 0) return;
        const row = @min(index, self.adapter.len() - 1);
        c.gtk_column_view_scroll_to(
            @ptrCast(self.view),
            @intCast(row),
            null,
            if (focus) c.GTK_LIST_SCROLL_FOCUS else c.GTK_LIST_SCROLL_NONE,
            null,
        );
    }

    /// `_sync_api_selection_to_video`: a single selected subtitle moves the
    /// playhead when the option is on, throttled to `SEEK_THRESHOLD`.
    fn seekToSelection(self: *SubsGrid) void {
        const indexes = self.app.api.subs.selectedIndexes();
        if (indexes.len != 1) return;
        if (!self.app.cfg.opt.getBool("video.sync_pos_to_selection")) return;
        if (!self.app.api.playback.isReady()) return;

        const event = self.adapter.eventAt(indexes[0]) orelse return;
        const now = c.g_get_monotonic_time();
        // Saturating: the clock is monotonic, but a zero `last_seek_us` (no
        // seek yet) makes the plain difference overflow in a Debug build.
        if (self.seek_timer == 0 and now -| self.last_seek_us >= seek_threshold_ms * 1000) {
            self.seekNow(event.start);
            return;
        }

        self.pending_seek = event.start;
        if (self.seek_timer == 0) {
            self.seek_timer = c.g_timeout_add(@intCast(seek_threshold_ms), onSeekTimeout, self);
        }
    }

    fn seekNow(self: *SubsGrid, pts: i64) void {
        self.app.api.playback.setPaused(true);
        self.app.api.playback.seek(pts, true);
        self.last_seek_us = c.g_get_monotonic_time();
    }

    fn stopSeekTimer(self: *SubsGrid) void {
        if (self.seek_timer != 0) {
            _ = c.g_source_remove(self.seek_timer);
            self.seek_timer = 0;
        }
        self.pending_seek = null;
    }

    // -- painting ----------------------------------------------------------

    fn paintCell(self: *SubsGrid, state: *CellState, cr_in: ?*c.cairo_t, width: c_int, height: c_int) void {
        const cr = cr_in orelse return;
        const row_object = c.gtk_list_item_get_item(state.item) orelse return;
        const row = proxy.rowOf(@as(*c.GObject, @ptrCast(@alignCast(row_object)))) orelse return;
        const item = row.item orelse return;
        const event: *ass.Event = @ptrCast(@alignCast(item));

        _ = self.draw_arena.reset(.retain_capacity);
        const arena = self.draw_arena.allocator();
        const ctx = self.adapter.paintContext(&self.app.theme, self.palette.background, self.palette.highlight);
        const cell = if (state.column) |column|
            events.format(arena, event, column, ctx) catch events.Cell{}
        else
            events.Cell{
                .text = arena.print("{d}", .{row.index + 1}) catch "",
                .alignment = .right,
            };

        const selected = c.gtk_list_item_get_selected(state.item) != 0;
        setSource(cr, if (selected) self.palette.highlight else (cell.background orelse self.palette.background));
        c.cairo_rectangle(cr, 0, 0, @floatFromInt(@max(width, 0)), @floatFromInt(@max(height, 0)));
        c.cairo_fill(cr);

        if (cell.text.len == 0) return;

        const layout = pangoLayout(state);
        const foreground = if (selected) self.palette.highlighted_text else self.palette.text;
        const use_marks = if (state.column) |column| column.highlightsAssMarks() and !selected else false;
        if (use_marks) {
            self.paintAssText(cr, layout, cell.text, cell.alignment, width, height, foreground);
        } else {
            self.paintPlain(cr, layout, cell.text, cell.alignment, width, height, foreground);
        }
    }

    fn paintPlain(
        self: *SubsGrid,
        cr: *c.cairo_t,
        layout: *c.PangoLayout,
        text: []const u8,
        alignment: events.Alignment,
        width: c_int,
        height: c_int,
        foreground: themes.Color,
    ) void {
        _ = self;
        // Give Pango the cell width so long values ellipsize instead of being
        // cut off at the column edge, and let it do the horizontal alignment
        // (`Qt::AlignLeft` / `AlignCenter` / `AlignRight` of the delegate).
        const padding: c_int = 4;
        const available = @max(width - padding, 1);
        c.pango_layout_set_width(layout, available * c.PANGO_SCALE);
        c.pango_layout_set_alignment(layout, switch (alignment) {
            .left => c.PANGO_ALIGN_LEFT,
            .center => c.PANGO_ALIGN_CENTER,
            .right => c.PANGO_ALIGN_RIGHT,
        });
        c.pango_layout_set_text(layout, text.ptr, @intCast(text.len));
        setSource(cr, foreground);
        const text_height = layoutHeight(layout);
        c.cairo_move_to(cr, @divTrunc(padding, 2), @max(0, (@as(f64, @floatFromInt(height)) - text_height) / 2));
        c.pango_cairo_show_layout(cr, layout);
    }

    /// `_paint_regular`: paints the text in chunks, colouring the override
    /// block placeholder and the line breaks.
    fn paintAssText(
        self: *SubsGrid,
        cr: *c.cairo_t,
        layout: *c.PangoLayout,
        text: []const u8,
        alignment: events.Alignment,
        width: c_int,
        height: c_int,
        foreground: themes.Color,
    ) void {
        const arena = self.draw_arena.allocator();
        const processed = processAssText(arena, text) catch return;

        // The chunks are painted one after another, so the layout must not
        // wrap or ellipsize (it would elide each chunk); the cell rectangle
        // below provides the clipping instead.
        c.pango_layout_set_width(layout, -1);
        c.pango_layout_set_alignment(layout, c.PANGO_ALIGN_LEFT);

        var x: f64 = 2;
        if (alignment != .left) {
            c.pango_layout_set_text(layout, processed.plain.ptr, @intCast(processed.plain.len));
            x = @max(0, (@as(f64, @floatFromInt(width)) - layoutWidth(layout)) / 2);
        }
        const text_height = layoutHeight(layout);
        const y = @max(0, (@as(f64, @floatFromInt(height)) - text_height) / 2);

        c.cairo_save(cr);
        c.cairo_rectangle(cr, 0, 0, @floatFromInt(@max(width, 0)), @floatFromInt(@max(height, 0)));
        c.cairo_clip(cr);

        for (processed.chunks) |chunk| {
            if (chunk.len == 0) continue;
            c.pango_layout_set_text(layout, chunk.ptr, @intCast(chunk.len));
            setSource(cr, if (isHighlightable(chunk)) self.palette.ass_mark else foreground);
            c.cairo_move_to(cr, x, y);
            c.pango_cairo_show_layout(cr, layout);
            x += layoutWidth(layout);
        }
        c.cairo_restore(cr);
    }
};

fn pangoLayout(state: *CellState) *c.PangoLayout {
    if (state.layout) |layout| return layout;
    const layout = c.gtk_widget_create_pango_layout(@ptrCast(state.area), null).?;
    c.pango_layout_set_ellipsize(layout, c.PANGO_ELLIPSIZE_END);
    state.layout = layout;
    return layout;
}

fn layoutWidth(layout: *c.PangoLayout) f64 {
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(layout, &w, &h);
    return @floatFromInt(w);
}

fn layoutHeight(layout: *c.PangoLayout) f64 {
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(layout, &w, &h);
    return @floatFromInt(h);
}

/// A run of text plus the highlight flag (`_paint_regular` splits the cell
/// into alternating chunks).
pub const TextChunk = struct {
    plain: []const u8 = "",
    chunks: []const []const u8 = &.{},
};

/// `SubtitlesGridDelegate._process_text`: every `{…}` block becomes a
/// fullwidth asterisk; the result is then split into the runs painted in the
/// ASS-mark colour (`re.split` over `HIGHLIGHTABLE_CHUNKS`).
pub fn processAssText(arena: Allocator, text: []const u8) Allocator.Error!TextChunk {
    var replaced: std.ArrayList(u8) = .empty;
    errdefer replaced.deinit(arena);

    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '{') {
            // `re.sub("{[^}]+}", "＊", text)`: a `{` runs to the next `}` and
            // needs at least one character in between.
            const close = std.mem.findScalarPos(u8, text, index + 1, '}');
            if (close != null and close.? > index + 1) {
                try replaced.appendSlice(arena, "\u{FF0A}");
                index = close.? + 1;
                continue;
            }
        }
        try replaced.append(arena, text[index]);
        index += 1;
    }

    const plain = try replaced.toOwnedSlice(arena);
    var chunks: std.ArrayList([]const u8) = .empty;
    errdefer chunks.deinit(arena);

    var start: usize = 0;
    var cursor: usize = 0;
    while (cursor < plain.len) {
        const match_len = highlightAt(plain, cursor);
        if (match_len > 0) {
            if (cursor > start) try chunks.append(arena, plain[start..cursor]);
            try chunks.append(arena, plain[cursor..][0..match_len]);
            cursor += match_len;
            start = cursor;
            continue;
        }
        cursor += 1;
    }
    if (start < plain.len) try chunks.append(arena, plain[start..]);

    return .{ .plain = plain, .chunks = try chunks.toOwnedSlice(arena) };
}

/// Length of the highlightable chunk starting at `pos`, or zero.
fn highlightAt(text: []const u8, pos: usize) usize {
    for (highlightable_chunks) |chunk| {
        if (std.mem.startsWith(u8, text[pos..], chunk)) return chunk.len;
    }
    return 0;
}

fn isHighlightable(chunk: []const u8) bool {
    for (highlightable_chunks) |candidate| {
        if (std.mem.eql(u8, candidate, chunk)) return true;
    }
    return false;
}

/// Adds a copy of `key` → `value` to `map`; on failure the map keeps neither
/// and `value` stays the caller's.
fn putOwned(gpa: Allocator, map: *cfg.yaml.Value.Map, key: []const u8, value: cfg.yaml.Value) Allocator.Error!void {
    const owned_key = try gpa.dupe(u8, key);
    errdefer gpa.free(owned_key);
    try map.put(gpa, owned_key, value);
}

fn setSource(cr: *c.cairo_t, color: themes.Color) void {
    c.cairo_set_source_rgba(
        cr,
        @as(f64, @floatFromInt(color.red)) / 255.0,
        @as(f64, @floatFromInt(color.green)) / 255.0,
        @as(f64, @floatFromInt(color.blue)) / 255.0,
        1.0,
    );
}

/// Reads a named GTK theme colour (`theme_selected_bg_color`, …); null when
/// the theme does not define it.
fn lookupThemeColor(widget: gtk.Widget, name: [:0]const u8) ?themes.Color {
    const style = c.gtk_widget_get_style_context(widget);
    if (style == null) return null;
    var rgba: c.GdkRGBA = undefined;
    if (c.gtk_style_context_lookup_color(style, name.ptr, &rgba) == 0) return null;
    return .{
        .red = @intFromFloat(@round(rgba.red * 255.0)),
        .green = @intFromFloat(@round(rgba.green * 255.0)),
        .blue = @intFromFloat(@round(rgba.blue * 255.0)),
    };
}

// ---------------------------------------------------------------------------
// Cell factories
// ---------------------------------------------------------------------------

fn factoryDataFree(data: ?*anyopaque) callconv(.c) void {
    std.heap.c_allocator.destroy(@as(*FactoryData, @ptrCast(@alignCast(data.?))));
}

fn onCellSetup(_: ?*c.GObject, item: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const factory_data: *FactoryData = @ptrCast(@alignCast(data.?));
    const self = factory_data.grid;
    const list_item: *c.GtkListItem = @ptrCast(@alignCast(item.?));
    const state = self.app.gpa.create(CellState) catch return;
    state.* = .{
        .grid = self,
        .item = list_item,
        .area = undefined,
        .column = factory_data.column,
    };
    const area: *c.GtkDrawingArea = @ptrCast(@alignCast(c.gtk_drawing_area_new()));
    state.area = area;
    c.gtk_drawing_area_set_content_height(area, self.row_height);
    c.gtk_drawing_area_set_draw_func(area, onCellDraw, state, onCellDestroy);
    c.gtk_list_item_set_child(list_item, @ptrCast(area));
    self.cells.append(self.app.gpa, state) catch {
        c.gtk_list_item_set_child(list_item, null);
        self.app.gpa.destroy(state);
    };
}

fn onCellDestroy(data: ?*anyopaque) callconv(.c) void {
    const state: *CellState = @ptrCast(@alignCast(data.?));
    const self = state.grid;
    for (self.cells.items, 0..) |cell, index| {
        if (cell == state) {
            _ = self.cells.swapRemove(index);
            break;
        }
    }
    if (state.layout) |layout| c.g_object_unref(@ptrCast(layout));
    self.app.gpa.destroy(state);
}

fn onCellBind(_: ?*c.GObject, item: ?*c.GObject, _: ?*anyopaque) callconv(.c) void {
    const list_item: *c.GtkListItem = @ptrCast(@alignCast(item.?));
    const child = c.gtk_list_item_get_child(list_item);
    if (child != null) c.gtk_widget_queue_draw(child);
}

fn onCellDraw(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state: *CellState = @ptrCast(@alignCast(data.?));
    _ = area;
    state.grid.paintCell(state, cr, width, height);
}

// ---------------------------------------------------------------------------
// Signal handlers
// ---------------------------------------------------------------------------

fn onToggleColumnAction(action: ?*c.GObject, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const self: *SubsGrid = @ptrCast(@alignCast(data.?));
    const target: *c.GSimpleAction = @ptrCast(@alignCast(action.?));
    for (self.columns.items, 0..) |grid_column, index| {
        if (grid_column.action) |column_action| {
            if (column_action != target) continue;
        } else continue;
        const state = c.g_action_get_state(@ptrCast(target));
        const current = if (state != null) c.g_variant_get_boolean(state) != 0 else false;
        if (state != null) c.g_variant_unref(state);
        self.setColumnVisible(index, !current);
        return;
    }
}

/// The column view's header row (`columnview > header` in GTK's CSS tree).
fn isHeaderRow(widget: gtk.Widget) bool {
    const name = c.gtk_widget_get_css_name(widget);
    return name != null and std.mem.eql(u8, std.mem.span(name), "header");
}

/// `customContextMenuRequested`: a right click in the list selects the row
/// under the pointer and opens the subtitles menu there.
fn onRightClick(gesture: ?*c.GtkGestureClick, _: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    const self: *SubsGrid = @ptrCast(@alignCast(data.?));
    const hit = self.hitTest(c.gtk_widget_pick(self.scrolled, x, y, c.GTK_PICK_DEFAULT));
    if (!hit.body) return;
    if (hit.cell) |cell| {
        self.selectRowUnderPointer(cell, c.gtk_event_controller_get_current_event_state(@ptrCast(gesture)));
    }

    const point = c.graphene_point_t{ .x = @floatCast(x), .y = @floatCast(y) };
    var out: c.graphene_point_t = undefined;
    if (c.gtk_widget_compute_point(self.scrolled, self.widget, &point, &out) == 0) {
        self.openSubsMenu(x, y);
        return;
    }
    self.openSubsMenu(@floatCast(out.x), @floatCast(out.y));
}

fn onGridKeyPressed(
    _: ?*c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *SubsGrid = @ptrCast(@alignCast(data.?));
    if (keyval == GDK_KEY_Tab or keyval == GDK_KEY_ISO_Left_Tab) {
        const direction: c.GtkDirectionType = if ((state & c.GDK_SHIFT_MASK) != 0)
            c.GTK_DIR_TAB_BACKWARD
        else
            c.GTK_DIR_TAB_FORWARD;
        _ = c.gtk_widget_child_focus(self.widget, direction);
        return gtk.TRUE;
    }
    return gtk.FALSE;
}

fn onViewSelectionChanged(_: ?*c.GObject, _: c.guint, _: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *SubsGrid = @ptrCast(@alignCast(data.?));
    // The cells paint the selection themselves (`paintCell`); the rows'
    // `:selected` state does not make GTK redraw their drawing areas.
    self.redrawAll();
    self.syncGridSelectionToApi();
}

fn onApiSelectionChanged(ctx: *SubsGrid, _: api.SelectionChange) void {
    // `_sync_api_selection_to_video` is not muted while the grid pushes its
    // own selection, but `_sync_api_selection_to_grid` is.
    ctx.seekToSelection();
    if (ctx.syncing_selection) return;
    ctx.syncApiSelectionToGrid();
}

fn onSubsLoaded(ctx: *SubsGrid) void {
    ctx.redrawAll();
    ctx.scrollToRow(0, true);
    ctx.syncApiSelectionToGrid();
}

fn onCommandsLoaded(ctx: *SubsGrid) void {
    ctx.setupSubsMenu() catch |err| {
        ctx.app.api.log.err("problem building the subtitles menu: {s}", .{@errorName(err)});
    };
}

fn onOptionsChanged(ctx: *SubsGrid) void {
    ctx.refreshPalette();
    ctx.updateMetrics();
}

fn onItemsInserted(ctx: *SubsGrid, _: ass.Range) void {
    ctx.redrawAll();
}

fn onItemsRemoved(ctx: *SubsGrid, _: ass.Range) void {
    ctx.redrawAll();
}

fn onItemModified(ctx: *SubsGrid, _: usize) void {
    ctx.redrawAll();
}

fn onSeekTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *SubsGrid = @ptrCast(@alignCast(data.?));
    self.seek_timer = 0;
    if (self.app.api.subs.selectedIndexes().len == 1) {
        if (self.pending_seek) |pts| self.seekNow(pts);
    }
    self.pending_seek = null;
    return gtk.SOURCE_REMOVE;
}

/// `GtkWidget::destroy` of the panel: releases the popover and the column
/// actions while the widgets still exist.
fn onGridWidgetDestroyed(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self: *SubsGrid = @ptrCast(@alignCast(data.?));
    if (self.subs_menu) |button| {
        button.destroy();
        self.subs_menu = null;
    }
    self.context_popover = null;
    self.cells.clearRetainingCapacity();
}

fn onTerminated(ctx: *SubsGrid) void {
    // Storing the layout emits `cfg.opt.changed` thirty times; the grid is
    // about to be destroyed, so stop repainting first.
    ctx.app.api.cfg.opt.changed.disconnectAll(ctx);
    ctx.storeColumns();
    ctx.stopSeekTimer();
}

// ---------------------------------------------------------------------------
// Tests (headless: no GTK objects are created)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectChunks(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "ass override blocks become a fullwidth asterisk" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try processAssText(arena, "a{\\b1}b");
    try testing.expectEqualStrings("a\u{FF0A}b", plain.plain);
    try expectChunks(&.{ "a", "\u{FF0A}", "b" }, plain.chunks);

    // An unmatched brace is kept, and an empty block is not a tag.
    try testing.expectEqualStrings("a{", (try processAssText(arena, "a{")).plain);
    try testing.expectEqualStrings("{}", (try processAssText(arena, "{}")).plain);
    try testing.expectEqualStrings("a}b", (try processAssText(arena, "a}b")).plain);
}

test "line breaks are highlighted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const processed = try processAssText(arena, "one\\Ntwo");
    try testing.expectEqualStrings("one\\Ntwo", processed.plain);
    try expectChunks(&.{ "one", "\\N", "two" }, processed.chunks);

    // `\h` and `\n` as well, back to back.
    const both = try processAssText(arena, "\\h\\n");
    try expectChunks(&.{ "\\h", "\\n" }, both.chunks);

    // Plain text is one chunk.
    const plain = try processAssText(arena, "hello");
    try expectChunks(&.{"hello"}, plain.chunks);

    // Nothing to paint.
    const empty = try processAssText(arena, "");
    try testing.expectEqual(@as(usize, 0), empty.plain.len);
    try testing.expectEqual(@as(usize, 0), empty.chunks.len);
}

test "column option paths" {
    const gpa = testing.allocator;
    const path = try columnOptionPath(gpa, "start", "");
    defer gpa.free(path);
    try testing.expectEqualStrings("gui.grid_columns.start", path);

    const visible = try columnOptionPath(gpa, "text", ".visible");
    defer gpa.free(visible);
    try testing.expectEqualStrings("gui.grid_columns.text.visible", visible);

    try testing.expectEqualStrings("number", columnId(null));
    try testing.expectEqualStrings("cps", columnId(.chars_per_sec));
}

test "default widths are positive" {
    try testing.expect(defaultWidth(null) > 0);
    for (0..events.Column.count) |index| {
        try testing.expect(defaultWidth(events.Column.fromIndex(index)) > 0);
    }
}
