//! Test fixtures for the command helpers: a real `Api` on a
//! `util.QueueDispatcher` plus a scriptable [`FakeGui`].
//!
//! The Python tests replaced the whole API with `Mock()` objects; here the
//! `Api` is real (so the subtitles list, the config and the video manager
//! behave exactly like in production) and only the GUI — the one thing a test
//! cannot instantiate — is faked.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");
const fmt = @import("fmt");
const util = @import("util");

const testing = std.testing;

/// Scriptable `GuiApi.Impl`.
pub const FakeGui = struct {
    gpa: Allocator = testing.allocator,

    /// Answer of `askTime`; `null` = the dialog was dismissed.
    ask_time: ?api.TimeJumpResult = null,
    /// Requests `askTime` received, in order.
    time_requests: std.ArrayListUnmanaged(api.TimeJumpRequest) = .empty,
    /// Answer of `askNumber`; `null` = dismissed.
    ask_number: ?i64 = null,
    /// Requests `askNumber` received (`title`, `label`, `min`, `max`, `value`).
    number_requests: std.ArrayListUnmanaged(NumberRequest) = .empty,
    /// Path `openFile` returns; `null` = dismissed.
    open_path: ?[]const u8 = null,
    /// Path `saveFile` returns; `null` = dismissed.
    save_path: ?[]const u8 = null,
    /// Directory `openFile`/`saveFile` were called with (`null` when the
    /// dialog is never asked).
    dialog_directory: ?[]u8 = null,
    /// File name `saveFile` was called with.
    save_file_name: ?[]u8 = null,
    /// Text `getClipboard` returns (duped with the caller's `gpa`); `null` is
    /// the empty clipboard.
    clipboard: ?[]const u8 = null,
    /// Text `setClipboard` last received, owned by the fake.
    clipboard_written: ?[]u8 = null,
    /// Answer of `askShift`.
    shift: ?api.ShiftRequest = null,
    /// Number of `askShift` calls.
    shift_requests: usize = 0,
    /// Answer of `askMovePosition`.
    move_position: ?usize = null,
    /// Indexes `askMovePosition` last received (refilled on every call).
    move_indexes: std.ArrayListUnmanaged(usize) = .empty,
    /// Answer `searchRepeat` gives (`false` = nothing found).
    search_repeat_found: bool = false,
    /// `(title, text)` of every `messageBox` call, in order.
    notices: std.ArrayListUnmanaged(Notice) = .empty,

    pub const Notice = struct {
        title: []u8,
        text: []u8,
    };

    pub const NumberRequest = struct {
        title: []const u8,
        label: []const u8,
        min: i64,
        max: i64,
        value: i64,
    };

    pub fn deinit(self: *FakeGui) void {
        self.time_requests.deinit(self.gpa);
        self.number_requests.deinit(self.gpa);
        self.move_indexes.deinit(self.gpa);
        for (self.notices.items) |notice| {
            self.gpa.free(notice.title);
            self.gpa.free(notice.text);
        }
        self.notices.deinit(self.gpa);
        if (self.clipboard_written) |text| self.gpa.free(text);
        if (self.dialog_directory) |dir| self.gpa.free(dir);
        if (self.save_file_name) |name| self.gpa.free(name);
        self.* = undefined;
    }

    pub fn impl(self: *FakeGui) api.gui.Impl {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn cast(ctx: *anyopaque) *FakeGui {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: api.gui.VTable = .{
        .isWidgetVisible = isWidgetVisible,
        .showWidget = showWidget,
        .focusWidget = focusWidget,
        .setView = setView,
        .setTheme = setTheme,
        .messageBox = messageBox,
        .openFile = openFile,
        .saveFile = saveFile,
        .askTime = askTime,
        .askNumber = askNumber,
        .showFileProperties = noop,
        .showStylesManager = noop,
        .showSpellCheck = noopString,
        .showSearch = noopBool,
        .searchRepeat = searchRepeat,
        .askShift = askShift,
        .askMovePosition = askMovePosition,
        .getClipboard = getClipboard,
        .setClipboard = setClipboard,
    };

    fn isWidgetVisible(ctx: *anyopaque, widget: api.TargetWidget) bool {
        _ = ctx;
        _ = widget;
        return false;
    }

    fn showWidget(ctx: *anyopaque, widget: api.TargetWidget, mode: api.ShowMode) void {
        _ = ctx;
        _ = widget;
        _ = mode;
    }

    fn focusWidget(ctx: *anyopaque, widget: api.TargetWidget, select: bool) void {
        _ = ctx;
        _ = widget;
        _ = select;
    }

    fn setView(ctx: *anyopaque, view: api.View) void {
        _ = ctx;
        _ = view;
    }

    fn setTheme(ctx: *anyopaque, name: []const u8) !void {
        _ = ctx;
        _ = name;
    }

    fn messageBox(
        ctx: *anyopaque,
        title: []const u8,
        text: []const u8,
        buttons: []const api.MessageButton,
        default: api.MessageButton,
    ) ?api.MessageButton {
        _ = buttons;
        const self = cast(ctx);
        const title_copy = self.gpa.dupe(u8, title) catch return null;
        errdefer self.gpa.free(title_copy);
        const text_copy = self.gpa.dupe(u8, text) catch return null;
        self.notices.append(self.gpa, .{ .title = title_copy, .text = text_copy }) catch {
            self.gpa.free(title_copy);
            self.gpa.free(text_copy);
            return null;
        };
        return default;
    }

    fn openFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
    ) ?[]u8 {
        _ = title;
        _ = filter;
        const self = cast(ctx);
        self.rememberDirectory(directory);
        const path = self.open_path orelse return null;
        return gpa.dupe(u8, path) catch null;
    }

    fn saveFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        _ = title;
        _ = filter;
        const self = cast(ctx);
        self.rememberDirectory(directory);
        if (self.save_file_name) |old| self.gpa.free(old);
        self.save_file_name = null;
        if (file_name) |name| {
            self.save_file_name = self.gpa.dupe(u8, name) catch null;
        }
        const path = self.save_path orelse return null;
        return gpa.dupe(u8, path) catch null;
    }

    fn askTime(ctx: *anyopaque, request: api.TimeJumpRequest) ?api.TimeJumpResult {
        const self = cast(ctx);
        self.time_requests.append(self.gpa, request) catch {};
        return self.ask_time;
    }

    fn askNumber(
        ctx: *anyopaque,
        title: []const u8,
        label: []const u8,
        min: i64,
        max: i64,
        value: i64,
    ) ?i64 {
        const self = cast(ctx);
        self.number_requests.append(self.gpa, .{
            .title = title,
            .label = label,
            .min = min,
            .max = max,
            .value = value,
        }) catch {};
        return self.ask_number;
    }

    fn noop(ctx: *anyopaque) !void {
        _ = ctx;
    }

    fn noopString(ctx: *anyopaque, text: []const u8) !void {
        _ = ctx;
        _ = text;
    }

    fn noopBool(ctx: *anyopaque, flag: bool) !void {
        _ = ctx;
        _ = flag;
    }

    fn searchRepeat(ctx: *anyopaque, reverse: bool) !bool {
        _ = reverse;
        return cast(ctx).search_repeat_found;
    }

    fn askShift(ctx: *anyopaque, gpa: Allocator) ?api.ShiftRequest {
        _ = gpa;
        const self = cast(ctx);
        self.shift_requests += 1;
        return self.shift;
    }

    fn askMovePosition(ctx: *anyopaque, indexes: []const usize) ?usize {
        const self = cast(ctx);
        self.move_indexes.clearRetainingCapacity();
        self.move_indexes.appendSlice(self.gpa, indexes) catch {};
        return self.move_position;
    }

    fn getClipboard(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self = cast(ctx);
        const text = self.clipboard orelse return null;
        return gpa.dupe(u8, text) catch null;
    }

    fn setClipboard(ctx: *anyopaque, text: []const u8) void {
        const self = cast(ctx);
        if (self.clipboard_written) |old| self.gpa.free(old);
        self.clipboard_written = self.gpa.dupe(u8, text) catch null;
    }

    /// Records the directory the dialog was opened with. The copy is owned by
    /// the fake (`self.gpa`), so it never mixes with the caller's allocator.
    fn rememberDirectory(self: *FakeGui, directory: ?[]const u8) void {
        if (self.dialog_directory) |old| self.gpa.free(old);
        self.dialog_directory = null;
        if (directory) |dir| {
            self.dialog_directory = self.gpa.dupe(u8, dir) catch null;
        }
    }
};

/// `Api` on a `QueueDispatcher`, with the built-in configuration only.
pub const Fixture = struct {
    cfg: cfg.Config,
    queue: util.QueueDispatcher,
    api: api.Api,
    gui: FakeGui = .{},

    pub fn init(self: *Fixture) !void {
        self.gui = .{};
        self.cfg = try cfg.Config.init(testing.allocator, testing.io);
        errdefer self.cfg.deinit();
        self.queue = .init(testing.allocator, testing.io);
        errdefer self.queue.deinit();
        try self.api.init(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .args = .{},
            .cfg = &self.cfg,
            .dispatcher = self.queue.dispatcher(),
            .cache_dir = null,
        });
        self.api.gui.setImpl(self.gui.impl());
    }

    pub fn deinit(self: *Fixture) void {
        self.api.gui.setImpl(null);
        self.api.deinit();
        self.queue.deinit();
        self.cfg.deinit();
        self.gui.deinit();
    }

    /// Replaces the subtitles with `count` events starting every 100 ms
    /// (`start = i * 100`, `end = i * 100 + 50`, `index = i`).
    pub fn fillEvents(self: *Fixture, times: []const [2]i64) !void {
        const events = self.api.subs.events();
        events.clear();
        for (times) |time| {
            const event = try fmt.ass.Event.create(testing.allocator, .{
                .start = time[0],
                .end = time[1],
            });
            try events.append(event);
        }
    }

    /// Makes `stream` the current video stream (the manager takes over the
    /// reference `createForTesting` returned).
    pub fn setVideoStream(self: *Fixture, stream: *api.VideoStream) !void {
        try self.api.video.list.append(testing.allocator, stream);
        self.api.video.current = stream;
    }
};

test "fixture starts empty" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(usize, 0), f.api.subs.events().len());
    try testing.expectEqual(@as(i64, 2000), f.cfg.opt.getInt("subs.default_duration"));
}
