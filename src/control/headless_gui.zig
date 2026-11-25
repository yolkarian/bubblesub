//! `api.gui` implementation of the headless session.
//!
//! There is no window, but the GUI-related state the commands depend on is
//! kept, so a command behaves the same headless as in the GUI:
//!
//! * a virtual layout: which widgets are "visible" and the current view.
//!   Commands gated on visibility (`audio-zoom-view`, `video-pan`, …) work,
//!   and `show-widget … --mode hide` disables them like in the GUI;
//! * a clipboard of its own, so `sub-copy`/`sub-paste` work;
//! * the theme name, stored in the options like the GUI does.
//!
//! Prompts never reach this implementation: CLI requests run with the
//! non-interactive policy of `api.gui`, which refuses them before calling
//! the vtable. The prompt entries answer "dismissed" for safety.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");

pub const HeadlessGui = struct {
    gpa: Allocator,
    api: *api.Api,
    /// Widgets hidden with `show-widget`; everything else is visible.
    hidden: std.EnumSet(api.TargetWidget) = .empty,
    view: api.View = .full,
    focused: ?api.TargetWidget = null,
    clipboard: ?[]u8 = null,

    pub fn init(gpa: Allocator, a: *api.Api) HeadlessGui {
        return .{ .gpa = gpa, .api = a };
    }

    pub fn deinit(self: *HeadlessGui) void {
        if (self.clipboard) |text| self.gpa.free(text);
        self.* = undefined;
    }

    pub fn impl(self: *HeadlessGui) api.gui.Impl {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn cast(ctx: *anyopaque) *HeadlessGui {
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
        .showFileProperties = noDialog,
        .showStylesManager = noDialog,
        .showSpellCheck = noDialogLanguage,
        .showSearch = noDialogReplace,
        .searchRepeat = searchRepeat,
        .askShift = askShift,
        .askMovePosition = askMovePosition,
        .getClipboard = getClipboard,
        .setClipboard = setClipboard,
    };

    fn isWidgetVisible(ctx: *anyopaque, widget: api.TargetWidget) bool {
        return !cast(ctx).hidden.contains(widget);
    }

    fn showWidget(ctx: *anyopaque, widget: api.TargetWidget, mode: api.ShowMode) void {
        const self = cast(ctx);
        const visible = mode.apply(!self.hidden.contains(widget));
        self.hidden.setPresent(widget, !visible);
    }

    fn focusWidget(ctx: *anyopaque, widget: api.TargetWidget, select: bool) void {
        _ = select;
        cast(ctx).focused = widget;
    }

    fn setView(ctx: *anyopaque, view: api.View) void {
        const self = cast(ctx);
        // The GUI pauses playback when the layout changes.
        self.api.playback.setPaused(true);
        self.view = view;
    }

    fn setTheme(ctx: *anyopaque, name: []const u8) anyerror!void {
        const self = cast(ctx);
        // `put` takes ownership of the string.
        const copy = try self.gpa.dupe(u8, name);
        self.api.cfg.opt.put("gui.current_theme", .{ .string = copy }) catch {
            self.gpa.free(copy);
            return error.OutOfMemory;
        };
    }

    fn messageBox(
        ctx: *anyopaque,
        title: []const u8,
        text: []const u8,
        buttons: []const api.MessageButton,
        default: api.MessageButton,
    ) ?api.MessageButton {
        _ = ctx;
        _ = title;
        _ = text;
        _ = buttons;
        return default;
    }

    fn openFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
    ) ?[]u8 {
        _ = ctx;
        _ = gpa;
        _ = title;
        _ = filter;
        _ = directory;
        return null;
    }

    fn saveFile(
        ctx: *anyopaque,
        gpa: Allocator,
        title: []const u8,
        filter: ?api.FileFilter,
        directory: ?[]const u8,
        file_name: ?[]const u8,
    ) ?[]u8 {
        _ = ctx;
        _ = gpa;
        _ = title;
        _ = filter;
        _ = directory;
        _ = file_name;
        return null;
    }

    fn askTime(ctx: *anyopaque, request: api.TimeJumpRequest) ?api.TimeJumpResult {
        _ = ctx;
        _ = request;
        return null;
    }

    fn askNumber(ctx: *anyopaque, title: []const u8, label: []const u8, min: i64, max: i64, value: i64) ?i64 {
        _ = ctx;
        _ = title;
        _ = label;
        _ = min;
        _ = max;
        _ = value;
        return null;
    }

    fn noDialog(ctx: *anyopaque) anyerror!void {
        _ = ctx;
        return error.GuiUnavailable;
    }

    fn noDialogLanguage(ctx: *anyopaque, language: []const u8) anyerror!void {
        _ = ctx;
        _ = language;
        return error.GuiUnavailable;
    }

    fn noDialogReplace(ctx: *anyopaque, replace: bool) anyerror!void {
        _ = ctx;
        _ = replace;
        return error.GuiUnavailable;
    }

    fn searchRepeat(ctx: *anyopaque, reverse: bool) anyerror!bool {
        _ = ctx;
        _ = reverse;
        return error.GuiUnavailable;
    }

    fn askShift(ctx: *anyopaque, gpa: Allocator) ?api.ShiftRequest {
        _ = ctx;
        _ = gpa;
        return null;
    }

    fn askMovePosition(ctx: *anyopaque, indexes: []const usize) ?usize {
        _ = ctx;
        _ = indexes;
        return null;
    }

    fn getClipboard(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self = cast(ctx);
        const text = self.clipboard orelse return null;
        return gpa.dupe(u8, text) catch null;
    }

    fn setClipboard(ctx: *anyopaque, text: []const u8) void {
        const self = cast(ctx);
        const copy = self.gpa.dupe(u8, text) catch return;
        if (self.clipboard) |old| self.gpa.free(old);
        self.clipboard = copy;
    }
};
