//! Console panel (port of `bubblesub/ui/console.py`).
//!
//! A read-only log view whose lines are prefixed with `[<level>] [<time>]`
//! and coloured per level, plus a command prompt with history and completion.
//! The prompt runs command lines through `api.cmd`; the log view mirrors
//! `api.log.logged`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const util = @import("util");

const gtk = @import("gtk.zig");
const c = gtk.c;
const themes = @import("themes.zig");
const App = @import("app.zig").App;

/// `MAX_HISTORY_ENTRIES` — how many prompt entries are stored in the options
/// on exit.
pub const MAX_HISTORY_ENTRIES = 100;

/// `Completion` — the state of a tab-completion cycle.
pub const Completion = struct {
    prefix: []const u8,
    suffix: []const u8,
    index: isize = 0,
    start_pos: usize = 0,
    suggestions: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Completion, gpa: Allocator) void {
        for (self.suggestions.items) |item| gpa.free(item);
        self.suggestions.deinit(gpa);
    }
};

/// Port of `collect_command_names`: when the cursor is right after the
/// command name, suggest every registered command whose name starts with it.
pub fn collectCommandNames(gpa: Allocator, compl: *Completion, cmd_api: *api.CommandApi) Allocator.Error!void {
    const text = compl.prefix;
    const space = std.mem.findScalar(u8, text, ' ') orelse text.len;
    // `^(?P<cmd>[^ ]+) ?$`: a command name followed by at most one space.
    if (space != text.len and space + 1 != text.len) return;
    const cmd = text[0..space];

    const commands = try cmd_api.all(gpa);
    defer gpa.free(commands);
    for (commands) |command| {
        for (command.names) |name| {
            if (!std.mem.startsWith(u8, name, cmd)) continue;
            try compl.suggestions.append(gpa, try gpa.print("{s} ", .{name}));
        }
    }
    sortSuggestions(gpa, compl.suggestions.items);
}

/// Port of `collect_command_arguments`: inside a command's arguments, suggest
/// the option that the partially typed `-x` starts. The suggestion replaces
/// the partial option, so `start_pos` moves to its beginning.
pub fn collectCommandArguments(gpa: Allocator, compl: *Completion, cmd_api: *api.CommandApi) Allocator.Error!void {
    const text = compl.prefix;
    const space = std.mem.findScalar(u8, text, ' ') orelse return;
    const cmd_name = text[0..space];
    const command = cmd_api.get(cmd_name) orelse return;

    // `^(?P<cmd>[^ ]+) (?:.*?)(?P<arg>-[^ =]*)$`: the trailing run that starts
    // with `-` and holds no space or `=`.
    var start = text.len;
    while (start > space + 1) : (start -= 1) {
        const ch = text[start - 1];
        if (ch == ' ' or ch == '=') break;
    }
    // `start` is the first character after the last space/`=`.
    if (start >= text.len) return;
    const arg = text[start..];
    if (arg.len == 0 or arg[0] != '-') return;

    var found = false;
    var best: ?[]const u8 = null;
    for (command.args) |spec| {
        for (spec.flags) |flag| {
            if (!std.mem.startsWith(u8, flag, arg)) continue;
            found = true;
            // `list(sorted(action.option_strings, key=len))[-1]`: the longest
            // spelling of an option (`--start` over `-s`), which is also the
            // last one after sorting by length.
            if (best == null or flag.len >= best.?.len) best = flag;
        }
    }
    if (!found) return;
    if (best) |flag| {
        compl.start_pos = start;
        try compl.suggestions.append(gpa, try gpa.print("{s} ", .{flag}));
    }
}

fn sortSuggestions(gpa: Allocator, items: []const []u8) void {
    _ = gpa;
    std.mem.sort([]u8, @constCast(items), {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
}

/// The three pieces of a console line, as parsed by the syntax highlighter's
/// regex `^(\[(?P<log_level>[ewidc])\] )(\[[^\]]+\]) (?P<text>.*)$`.
pub const LogLine = struct {
    level: u8,
    /// Byte offsets into the line.
    level_start: usize,
    timestamp_start: usize,
    text_start: usize,
};

/// Parses one console log line; null when it does not have the log shape
/// (e.g. multi-line command output).
pub fn parseLogLine(line: []const u8) ?LogLine {
    if (line.len < 6) return null;
    if (line[0] != '[' or line[2] != ']' or line[3] != ' ') return null;
    const level = line[1];
    if (std.mem.findScalar(u8, "ewidc", level) == null) return null;
    const i: usize = 4;
    if (i >= line.len or line[i] != '[') return null;
    const close = std.mem.findScalarPos(u8, line, i + 1, ']') orelse return null;
    if (close + 1 >= line.len or line[close + 1] != ' ') return null;
    return .{
        .level = level,
        .level_start = 0,
        .timestamp_start = i,
        .text_start = close + 2,
    };
}

/// `datetime.datetime.now():%H:%M:%S.%f` — the local wall clock time with
/// microseconds (the console shows the time each line was logged).
pub fn formatTimestamp(w: *std.Io.Writer, microseconds: i64) std.Io.Writer.Error!void {
    const seconds = @divFloor(microseconds, 1_000_000);
    const micros: u64 = @intCast(@mod(microseconds, 1_000_000));
    const day_seconds: u64 = @intCast(@mod(seconds, 86_400));
    const hours = day_seconds / 3600;
    const minutes = (day_seconds % 3600) / 60;
    const secs = day_seconds % 60;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}", .{ hours, minutes, secs, micros });
}

/// `[<level letter>] [<time>] <text>` for one log entry.
pub fn formatLogLine(gpa: Allocator, level: api.LogLevel, text: []const u8, microseconds: i64) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.print(gpa, "[{c}] [", .{level.name()[0]});
    try buf.print(gpa, "{f}", .{TimestampFormatter{ .micros = microseconds }});
    try buf.print(gpa, "] {s}", .{text});
    return buf.toOwnedSlice(gpa);
}

const TimestampFormatter = struct {
    micros: i64,
    pub fn format(self: TimestampFormatter, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return formatTimestamp(w, self.micros);
    }
};

/// The console panel: log view + prompt strip (`Console`).
pub const Console = struct {
    app: *App,
    /// `console-container` (the panel root).
    container: gtk.Widget,
    scroller: gtk.Widget,
    /// `console-window` (the read-only log view).
    view: gtk.Widget,
    buffer: *c.GtkTextBuffer,
    mark: *c.GtkTextMark,
    /// `console-input`.
    entry: gtk.Widget,
    auto_scroll: gtk.Widget,
    clear_button: gtk.Widget,

    /// `ConsoleLogWindow._scroll_lock`.
    scroll_lock: bool = false,
    empty: bool = true,
    /// Tags for the level colours, keyed by level letter.
    tags: [5]?*c.GtkTextTag = .{ null, null, null, null, null },
    timestamp_tag: ?*c.GtkTextTag = null,
    /// Completion state; owned.
    compl: ?Completion = null,
    /// Prompt history (`gui.console_history`), newest last.
    history: std.ArrayList([]u8) = .empty,
    history_pos: usize = 0,
    edited: bool = false,

    pub fn create(app: *App) !*Console {
        const gpa = app.gpa;
        const self = try gpa.create(Console);
        errdefer gpa.destroy(self);
        self.* = .{
            .app = app,
            .container = gtk.box(c.GTK_ORIENTATION_VERTICAL, 4),
            .scroller = undefined,
            .view = c.gtk_text_view_new(),
            .buffer = undefined,
            .mark = undefined,
            .entry = c.gtk_entry_new(),
            .auto_scroll = gtk.checkButton("Auto scroll"),
            .clear_button = gtk.button("Clear"),
        };
        c.gtk_widget_set_name(self.container, "console-container");

        // --- log view -----------------------------------------------------
        self.buffer = c.gtk_text_view_get_buffer(@ptrCast(self.view));
        c.gtk_text_view_set_editable(@ptrCast(self.view), gtk.FALSE);
        c.gtk_text_view_set_cursor_visible(@ptrCast(self.view), gtk.FALSE);
        c.gtk_text_view_set_wrap_mode(@ptrCast(self.view), c.GTK_WRAP_NONE);
        c.gtk_text_view_set_monospace(@ptrCast(self.view), gtk.TRUE);
        c.gtk_widget_set_name(self.view, "console-window");
        c.gtk_widget_set_vexpand(self.view, gtk.TRUE);
        self.scroller = gtk.scrolled(self.view);
        c.gtk_widget_set_vexpand(self.scroller, gtk.TRUE);
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_end_iter(self.buffer, &end);
        self.mark = c.gtk_text_buffer_create_mark(self.buffer, "console-end", &end, gtk.FALSE);
        c.gtk_text_mark_set_visible(self.mark, gtk.FALSE);

        // --- prompt strip -------------------------------------------------
        c.gtk_widget_set_name(self.entry, "console-input");
        c.gtk_widget_set_hexpand(self.entry, gtk.TRUE);
        c.gtk_entry_set_activates_default(@ptrCast(self.entry), gtk.FALSE);
        const strip = gtk.box(c.GTK_ORIENTATION_HORIZONTAL, 4);
        gtk.boxAppend(strip, self.entry);
        gtk.boxAppend(strip, self.auto_scroll);
        gtk.boxAppend(strip, self.clear_button);
        c.gtk_check_button_set_active(@ptrCast(self.auto_scroll), gtk.TRUE);

        gtk.boxAppend(self.container, self.scroller);
        gtk.boxAppend(self.container, strip);

        // --- signals ------------------------------------------------------
        _ = gtk.connect(self.clear_button, "clicked", onClearClicked, self);
        _ = gtk.connect(self.entry, "activate", onEntryActivated, self);
        _ = gtk.connect(self.entry, "changed", onEntryChanged, self);
        _ = gtk.connect(self.view, "notify::visible", onVisibleChanged, self);
        const key_controller = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(key_controller, c.GTK_PHASE_CAPTURE);
        _ = gtk.connect(key_controller, "key-pressed", onEntryKeyPressed, self);
        c.gtk_widget_add_controller(self.entry, key_controller);
        _ = gtk.connect(self.auto_scroll, "toggled", onAutoScrollToggled, self);
        const scroll_controller = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
        _ = gtk.connect(scroll_controller, "scroll", onViewScrolled, self);
        c.gtk_widget_add_controller(self.view, scroll_controller);

        try self.updateStyleMap();

        try app.api.log.logged.connect(gpa, self, onLogged);
        try app.api.gui.terminated.connect(gpa, self, onTerminated);
        try app.api.cfg.opt.changed.connect(gpa, self, onOptionsChanged);
        try self.loadHistory();

        return self;
    }

    pub fn destroy(self: *Console) void {
        const gpa = self.app.gpa;
        self.app.api.log.logged.disconnectAll(self);
        self.app.api.gui.terminated.disconnectAll(self);
        self.app.api.cfg.opt.changed.disconnectAll(self);
        self.storeHistory();
        // Unparent the widget tree before the bookkeeping dies: the widgets'
        // `::destroy` handlers run during the teardown and must find `self`
        // intact.
        gtk.detach(self.container);
        if (self.compl) |*compl| compl.deinit(gpa);
        for (self.history.items) |item| gpa.free(item);
        self.history.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn root(self: *Console) gtk.Widget {
        return self.container;
    }

    /// `Console.targetWidget` (names match `api.TargetWidget`).
    pub fn targetWidget(self: *Console, target: api.TargetWidget) gtk.OptionalWidget {
        return switch (target) {
            .console_container => self.container,
            .console_window => self.view,
            .console_input => self.entry,
            else => null,
        };
    }

    /// `Console.log_window.log`: appends one line, honouring scroll lock.
    pub fn log(self: *Console, level: api.LogLevel, text: []const u8) void {
        // `if level == LogLevel.DEBUG: return`
        if (level == .debug) return;
        if (self.empty and text.len == 0) return;

        const now = std.Io.Timestamp.now(self.app.io, .real);
        const micros: i64 = @intCast(@divFloor(now.nanoseconds, 1000));
        if (!self.empty) {
            var end: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_end_iter(self.buffer, &end);
            c.gtk_text_buffer_insert(self.buffer, &end, "\n", 1);
        }
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_end_iter(self.buffer, &end);

        const line = formatLogLine(self.app.gpa, level, text, micros) catch return;
        defer self.app.gpa.free(line);

        const tag = self.levelTag(level);
        const z = self.app.gpa.dupeSentinel(u8, line, 0) catch return;
        defer self.app.gpa.free(z);
        if (tag) |t| {
            c.gtk_text_buffer_insert_with_tags(self.buffer, &end, z, @intCast(line.len), t, @as(?*c.GtkTextTag, null));
        } else {
            c.gtk_text_buffer_insert(self.buffer, &end, z, @intCast(line.len));
        }
        self.empty = false;
        self.applyScroll();
    }

    fn levelTag(self: *Console, level: api.LogLevel) ?*c.GtkTextTag {
        const index: usize = switch (level) {
            .err => 0,
            .warning => 1,
            .info => 2,
            .debug => 3,
            .cmd_echo => 4,
        };
        return self.tags[index];
    }

    /// Recreates the level tags after a theme change
    /// (`ConsoleSyntaxHighlight.update_style_map`). The tag table owns the
    /// tags and a name can be created once, so an existing tag only gets its
    /// new colour.
    fn updateStyleMap(self: *Console) !void {
        const levels = [_]struct { name: []const u8, color: []const u8 }{
            .{ .name = "console-error", .color = "console/error" },
            .{ .name = "console-warning", .color = "console/warning" },
            .{ .name = "console-info", .color = "console/info" },
            .{ .name = "console-debug", .color = "console/debug" },
            .{ .name = "console-command", .color = "console/command" },
        };
        for (levels, 0..) |level, i| {
            self.tags[i] = try self.colorTag(self.tags[i], level.name, level.color);
        }
        self.timestamp_tag = try self.colorTag(self.timestamp_tag, "console-timestamp", "console/timestamp");

        // Reapply the colours to the existing text.
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(self.buffer, &start, &end);
        const text = c.gtk_text_buffer_get_text(self.buffer, &start, &end, gtk.FALSE);
        if (text == null) return;
        defer c.g_free(@ptrCast(text));
        const span = std.mem.span(text);
        var it = std.mem.splitScalar(u8, span, '\n');
        var offset: usize = 0;
        while (it.next()) |line| {
            self.applyLineTags(offset, line);
            offset += line.len + 1;
        }
    }

    /// `existing` recoloured from the palette, or a new tag `name` in the
    /// buffer's tag table (which owns it).
    fn colorTag(self: *Console, existing: ?*c.GtkTextTag, name: []const u8, palette_name: []const u8) !*c.GtkTextTag {
        const gpa = self.app.gpa;
        const color = self.app.theme.color(palette_name) orelse themes.Color{ .red = 0, .green = 0, .blue = 0 };
        const css = try gpa.print("#{x:0>2}{x:0>2}{x:0>2}", .{ color.red, color.green, color.blue });
        defer gpa.free(css);
        const css_z = try gpa.dupeSentinel(u8, css, 0);
        defer gpa.free(css_z);
        if (existing) |tag| {
            c.g_object_set(@ptrCast(tag), "foreground", css_z.ptr, @as(?[*:0]const u8, null));
            return tag;
        }
        const name_z = try gpa.dupeSentinel(u8, name, 0);
        defer gpa.free(name_z);
        // `first_property_name`/value pairs, then a null name terminator.
        return c.gtk_text_buffer_create_tag(
            self.buffer,
            name_z.ptr,
            "foreground",
            css_z.ptr,
            @as(?[*:0]const u8, null),
        );
    }

    /// Applies the level and timestamp tags to one line that starts at
    /// `offset` (byte offset into the buffer).
    fn applyLineTags(self: *Console, offset: usize, line: []const u8) void {
        const parsed = parseLogLine(line) orelse return;
        const tag = self.tags[
            switch (parsed.level) {
                'e' => 0,
                'w' => 1,
                'i' => 2,
                'd' => 3,
                else => 4,
            }
        ] orelse return;
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(self.buffer, &start, @intCast(offset + parsed.timestamp_start));
        c.gtk_text_buffer_get_iter_at_offset(self.buffer, &end, @intCast(offset + line.len));
        c.gtk_text_buffer_apply_tag(self.buffer, tag, &start, &end);
        if (self.timestamp_tag) |timestamp| {
            var ts_start: c.GtkTextIter = undefined;
            var ts_end: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_iter_at_offset(self.buffer, &ts_start, @intCast(offset + parsed.timestamp_start));
            c.gtk_text_buffer_get_iter_at_offset(self.buffer, &ts_end, @intCast(offset + parsed.text_start));
            c.gtk_text_buffer_apply_tag(self.buffer, timestamp, &ts_start, &ts_end);
        }
    }

    /// Scroll lock and autoscroll behaviour of `ConsoleLogWindow.log`.
    fn applyScroll(self: *Console) void {
        if (!self.scroll_lock) self.scrollToLastLine();
    }

    /// Scrolls to the start of the last line, so long lines do not drag the
    /// view sideways and hide the timestamps.
    fn scrollToLastLine(self: *Console) void {
        var iter: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_end_iter(self.buffer, &iter);
        c.gtk_text_iter_set_line_offset(&iter, 0);
        c.gtk_text_buffer_move_mark(self.buffer, self.mark, &iter);
        c.gtk_text_view_scroll_mark_onscreen(@ptrCast(self.view), self.mark);
    }

    /// `Console._on_clear_btn_click`.
    fn clearLog(self: *Console) void {
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(self.buffer, &start, &end);
        c.gtk_text_buffer_delete(self.buffer, &start, &end);
        self.empty = true;
    }

    // --- prompt ----------------------------------------------------------

    fn loadHistory(self: *Console) !void {
        if (self.history.items.len > 0) return;
        const values = self.app.cfg.opt.getStringList(self.app.gpa, "gui.console_history") catch return;
        defer self.app.gpa.free(values);
        for (values) |value| {
            try self.history.append(self.app.gpa, try self.app.gpa.dupe(u8, value));
        }
        self.history_pos = self.history.items.len;
    }

    /// `ConsoleInput._on_quit`: keeps the last `MAX_HISTORY_ENTRIES` entries.
    pub fn storeHistory(self: *Console) void {
        const gpa = self.app.gpa;
        const total = self.history.items.len;
        const start = if (total > MAX_HISTORY_ENTRIES) total - MAX_HISTORY_ENTRIES else 0;

        var list: cfg.Value = .{ .list = .empty };
        for (self.history.items[start..]) |item| {
            const copy = gpa.dupe(u8, item) catch continue;
            list.list.append(gpa, .{ .string = copy }) catch gpa.free(copy);
        }
        // `put` takes ownership of the value; only a failed write leaves the
        // list with us.
        self.app.cfg.opt.put("gui.console_history", list) catch list.deinit(gpa);
    }

    /// `ConsoleInput._on_return_press`.
    fn submit(self: *Console) void {
        const text = gtk.editableText(self.entry);
        if (text.len == 0) return;
        const gpa = self.app.gpa;

        // Move the entry to the end of the history, dropping an older copy.
        var i: usize = 0;
        while (i < self.history.items.len) {
            if (std.mem.eql(u8, self.history.items[i], text)) {
                gpa.free(self.history.orderedRemove(i));
                continue;
            }
            i += 1;
        }
        const copy = gpa.dupe(u8, text) catch return;
        self.history.append(gpa, copy) catch gpa.free(copy);
        self.history_pos = self.history.items.len;

        // `parse_cmdline` errors are logged; otherwise each command is
        // scheduled (`api.cmd.run` → `asyncio.ensure_future`).
        self.app.api.cmd.runCmdline(text);

        gtk.setEditableText(self.entry, "");
        self.edited = false;
    }

    /// `ConsoleInput._make_autocomplete` + the tab handling in `event`.
    fn complete(self: *Console, backwards: bool) bool {
        const gpa = self.app.gpa;
        const text = gtk.editableText(self.entry);
        if (text.len == 0) return false;
        const position: usize = @intCast(@max(0, c.gtk_editable_get_position(@ptrCast(self.entry))));
        const split = @min(position, text.len);

        if (self.compl == null) {
            var compl: Completion = .{
                .prefix = gpa.dupe(u8, text[0..split]) catch return false,
                .suffix = gpa.dupe(u8, text[split..]) catch return false,
            };
            collectCommandNames(gpa, &compl, &self.app.api.cmd) catch {};
            collectCommandArguments(gpa, &compl, &self.app.api.cmd) catch {};
            if (compl.suggestions.items.len == 0) {
                compl.deinit(gpa);
                return true;
            }
            compl.index = if (backwards) -1 else 0;
            self.compl = compl;
        } else {
            self.compl.?.index += 1;
        }

        const compl = &self.compl.?;
        const count: isize = @intCast(compl.suggestions.items.len);
        compl.index = @mod(compl.index, count);

        const prefix_part = compl.prefix[0..@min(compl.start_pos, compl.prefix.len)];
        const suggestion = compl.suggestions.items[@intCast(compl.index)];
        const new_text = gpa.print("{s}{s}", .{ prefix_part, suggestion }) catch return true;
        defer gpa.free(new_text);
        gtk.setEditableText(self.entry, new_text);
        c.gtk_editable_set_position(@ptrCast(self.entry), @intCast(new_text.len));
        return true;
    }

    /// Up/down history navigation of `ConsoleInput.keyPressEvent`.
    fn historyStep(self: *Console, delta: isize) bool {
        if (self.edited and gtk.editableText(self.entry).len > 0) return false;
        if (self.history.items.len == 0) return false;
        const new_pos = @as(isize, @intCast(self.history_pos)) + delta;
        if (new_pos < 0 or new_pos >= @as(isize, @intCast(self.history.items.len))) return false;
        self.history_pos = @intCast(new_pos);
        gtk.setEditableText(self.entry, self.history.items[self.history_pos]);
        c.gtk_editable_set_position(@ptrCast(self.entry), -1);
        self.edited = false;
        return true;
    }
};

fn onLogged(ctx: *Console, entry: api.LogEntry) void {
    ctx.log(entry.level, entry.text);
}

fn onTerminated(ctx: *Console) void {
    ctx.storeHistory();
}

fn onOptionsChanged(ctx: *Console) void {
    ctx.loadHistory() catch {};
}

fn onClearClicked(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    gtk.cast(Console, data.?).clearLog();
}

fn onEntryActivated(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    gtk.cast(Console, data.?).submit();
}

fn onEntryChanged(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self = gtk.cast(Console, data.?);
    self.edited = true;
    if (self.compl) |*compl| {
        compl.deinit(self.app.gpa);
        self.compl = null;
    }
}

fn onEntryKeyPressed(
    _: ?*c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self = gtk.cast(Console, data.?);
    // Hotkeys first: the window's controller has already run, so this handler
    // only sees keys nobody claimed.
    switch (keyval) {
        c.GDK_KEY_Tab => return if (self.complete(false)) gtk.TRUE else gtk.FALSE,
        c.GDK_KEY_ISO_Left_Tab => return if (self.complete(true)) gtk.TRUE else gtk.FALSE,
        c.GDK_KEY_Up => {
            if (state & c.GDK_CONTROL_MASK != 0) return gtk.FALSE;
            return if (self.historyStep(-1)) gtk.TRUE else gtk.FALSE;
        },
        c.GDK_KEY_Down => {
            if (state & c.GDK_CONTROL_MASK != 0) return gtk.FALSE;
            return if (self.historyStep(1)) gtk.TRUE else gtk.FALSE;
        },
        else => return gtk.FALSE,
    }
}

fn onVisibleChanged(_: ?*c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = gtk.cast(Console, data.?);
    self.updateStyleMap() catch {};
}

fn onAutoScrollToggled(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self = gtk.cast(Console, data.?);
    const active = c.gtk_check_button_get_active(@ptrCast(self.auto_scroll)) != 0;
    self.scroll_lock = !active;
    if (active) self.scrollToLastLine();
}

fn onViewScrolled(
    _: ?*c.GtkEventControllerScroll,
    _: c.gdouble,
    _: c.gdouble,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self = gtk.cast(Console, data.?);
    // The Qt widget compares the distance of the vertical scrollbar from its
    // maximum with 5 pixels; GTK adjusts the "auto scroll" toggle whenever the
    // user scrolls away from the end.
    const adjustment = c.gtk_scrolled_window_get_vadjustment(@ptrCast(self.scroller));
    if (adjustment == null) return gtk.FALSE;
    const upper = c.gtk_adjustment_get_upper(adjustment);
    const page = c.gtk_adjustment_get_page_size(adjustment);
    const value = c.gtk_adjustment_get_value(adjustment);
    const at_bottom = value + page >= upper - 5;
    if (at_bottom != !self.scroll_lock) {
        self.scroll_lock = !at_bottom;
        c.gtk_check_button_set_active(@ptrCast(self.auto_scroll), if (at_bottom) gtk.TRUE else gtk.FALSE);
    }
    return gtk.FALSE;
}

const testing = std.testing;

test "log line parsing" {
    const line = "[i] [12:34:56.123456] hello";
    const parsed = parseLogLine(line).?;
    try testing.expectEqual(@as(u8, 'i'), parsed.level);
    try testing.expectEqual(@as(usize, 4), parsed.timestamp_start);
    try testing.expectEqualStrings("[12:34:56.123456] ", line[parsed.timestamp_start..parsed.text_start]);
    try testing.expectEqualStrings("hello", line[parsed.text_start..]);

    try testing.expectEqual(@as(?LogLine, null), parseLogLine("plain text"));
    try testing.expectEqual(@as(?LogLine, null), parseLogLine("[x] [1] text"));
    try testing.expectEqual(@as(?LogLine, null), parseLogLine("[i] 12:00 text"));
    // A command's multi-line output has no prefix.
    try testing.expectEqual(@as(?LogLine, null), parseLogLine("    usage: sub-set"));
}

test "log line formatting" {
    const gpa = testing.allocator;
    // 1970-01-01 00:00:01.000500 UTC as a local time is environment
    // dependent, so only the shape is checked.
    const line = try formatLogLine(gpa, .warning, "something broke", 0);
    defer gpa.free(line);
    try testing.expectEqualStrings("[w] [", line[0..5]);
    try testing.expect(std.mem.endsWith(u8, line, "] something broke"));

    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{TimestampFormatter{ .micros = 3_600_000_000 + 61_000_000 + 123_456 }});
    try testing.expectEqualStrings("01:01:01.123456", w.buffered());
}

test "timestamp formatting pads the fields" {
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatTimestamp(&w, 5_000);
    try testing.expectEqualStrings("00:00:00.005000", w.buffered());
}

test "suggestion sorting" {
    var list = [_][]u8{
        @constCast("sub-set "),
        @constCast("new "),
        @constCast("open "),
    };
    sortSuggestions(testing.allocator, &list);
    try testing.expectEqualStrings("new ", list[0]);
    try testing.expectEqualStrings("open ", list[1]);
    try testing.expectEqualStrings("sub-set ", list[2]);
}
