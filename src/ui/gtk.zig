//! Thin helpers over the translated GTK 4 API (port of the Qt plumbing the
//! original program relied on).
//!
//! The translated C API does not translate function-like macros, so every
//! helper here calls the underlying function directly (`g_signal_connect_data`
//! instead of `g_signal_connect`, …).  Everything that GTK stores a pointer to
//! (signal handler data, idle dispatcher closures) is heap allocated and
//! freed either by GTK (destroy notifiers) or by the owning object.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const c = @import("c_gtk");
const util = @import("util");

/// A GTK widget pointer in the shape the C API uses.
pub const Widget = [*c]c.GtkWidget;
/// A GTK window, as a widget pointer (`gtk_window_new` returns a widget).
pub const Window = [*c]c.GtkWidget;
/// A widget (or window) that may be absent. Never spell it `?Widget`: an
/// optional C pointer is a pointer-plus-flag pair, and `@ptrCast` into one
/// yields `null` (Zig 0.17), which made the modal dialogs lose their parent
/// window in release builds.
pub const OptionalWidget = ?*c.GtkWidget;

/// The same pointer typed as `GtkWindow*` for the window-specific functions.
pub fn asWindow(window: Window) *c.GtkWindow {
    return @ptrCast(@alignCast(window));
}

pub const TRUE: c.gboolean = 1;
pub const FALSE: c.gboolean = 0;

/// `G_SOURCE_REMOVE` (returned from source callbacks to unregister them).
pub const SOURCE_REMOVE: c.gboolean = 0;
/// `G_SOURCE_CONTINUE`.
pub const SOURCE_CONTINUE: c.gboolean = 1;

/// Casts a `GObject`-derived pointer (or an `anyopaque` user data pointer) to
/// `T`. Never returns null: the caller guarantees the type.
pub fn cast(comptime T: type, ptr: anytype) *T {
    return @ptrCast(@alignCast(ptr));
}

/// Registers `handler` for `signal` on `instance`, exactly like
/// `g_signal_connect(instance, signal, G_CALLBACK(handler), data)`.
/// The handler is `callconv(.c)` and receives a trailing `?*anyopaque` data
/// argument (GTK's `user_data`), as translated callbacks do.
pub fn connect(instance: anytype, comptime signal: [:0]const u8, handler: anytype, data: ?*anyopaque) c.gulong {
    return c.g_signal_connect_data(
        @ptrCast(instance),
        signal,
        @ptrCast(handlerPtr(handler)),
        data,
        null,
        0,
    );
}

/// Function value → function pointer (`&f` for a plain function, the value
/// itself for anything already pointer shaped).
fn handlerPtr(handler: anytype) *const anyopaque {
    return switch (@typeInfo(@TypeOf(handler))) {
        .@"fn" => @ptrCast(&handler),
        else => @ptrCast(handler),
    };
}

/// Turns `text` into a NUL-terminated string (GTK copies most strings it is
/// given; free the result right after the call).
pub fn dupeZ(gpa: Allocator, text: []const u8) Allocator.Error![:0]u8 {
    return gpa.dupeSentinel(u8, text, 0);
}

/// Formats `fmt`/`args` into a NUL-terminated string owned by the caller.
pub fn printZ(gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![:0]u8 {
    const text = try gpa.print(fmt, args);
    defer gpa.free(text);
    return dupeZ(gpa, text);
}

/// `g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, …)` with a heap allocated closure.
/// This is the UI implementation of `util.Dispatcher`: it is thread safe, so
/// background workers may call it from any thread.
pub const IdleDispatcher = struct {
    gpa: Allocator,

    const Closure = struct {
        gpa: Allocator,
        task: util.Dispatcher.Task,
    };

    pub fn init(gpa: Allocator) IdleDispatcher {
        return .{ .gpa = gpa };
    }

    pub fn dispatcher(self: *IdleDispatcher) util.Dispatcher {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: util.Dispatcher.VTable = .{ .post = post };

    fn post(ctx: *anyopaque, task: util.Dispatcher.Task) void {
        const self: *IdleDispatcher = @ptrCast(@alignCast(ctx));
        const closure = self.gpa.create(Closure) catch @panic("out of memory queueing a main-loop task");
        closure.* = .{ .gpa = self.gpa, .task = task };
        _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, idleCallback, closure, closureDestroy);
    }

    fn idleCallback(data: ?*anyopaque) callconv(.c) c.gboolean {
        const closure: *Closure = @ptrCast(@alignCast(data));
        const task = closure.task;
        // The closure is freed by `closureDestroy` when GLib finalizes the
        // source (which happens right after a `SOURCE_REMOVE` return);
        // freeing it here as well would be a double free.
        task.run(task.ctx);
        return SOURCE_REMOVE;
    }

    fn closureDestroy(data: ?*anyopaque) callconv(.c) void {
        // Only runs when the source is removed before firing.
        const closure: *Closure = @ptrCast(@alignCast(data));
        closure.gpa.destroy(closure);
    }
};

/// State of a modal window while `runModal` spins its nested loop.
const ModalState = struct {
    gpa: Allocator,
    loop: *c.GMainLoop,
    response: c_int = 0,
    answered: bool = false,
};

const MODAL_KEY = "bubblesub-modal-state";

/// Response code `runModal` answers with when the window itself is closed
/// (every dialog treats `0` as "dismissed").
pub const MODAL_DISMISSED: c_int = 0;

/// `close-request` handler installed by [`runModal`]: GTK would destroy the
/// window while the nested loop keeps running (the loop only ends in
/// [`quitModal`]), freezing the application. Answering the modal and
/// returning `TRUE` keeps the window alive for the caller, which destroys it
/// right after [`runModal`] returns.
fn onModalWindowCloseRequest(window: *c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    quitModal(@ptrCast(window), MODAL_DISMISSED);
    return TRUE;
}

/// A nested main loop waiting for an answer: a modal window, an async GTK
/// dialog or a clipboard read. Nested loops end in reverse order of their
/// start, so the waiting stack frames form a stack linked through `outer`.
pub const PendingAnswer = struct {
    /// Makes the loop end promptly with a "no answer" result.
    dismiss: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,
    outer: ?*PendingAnswer = null,
};

/// Innermost waiting loop (main thread only).
var innermost_wait: ?*PendingAnswer = null;
/// Set by [`terminateWaits`]: later waits return "no answer" immediately.
var terminating = false;

/// Registers a nested loop for the duration of its wait; pair with
/// [`endWait`].
pub fn beginWait(pending: *PendingAnswer) void {
    pending.outer = innermost_wait;
    innermost_wait = pending;
}

pub fn endWait(pending: *PendingAnswer) void {
    std.debug.assert(innermost_wait == pending);
    innermost_wait = pending.outer;
}

/// SIGINT/SIGTERM: `g_application_quit` only ends the outermost loop, so
/// every waiting nested loop is answered as dismissed, and dialogs opened
/// while the program winds down return at once.
pub fn terminateWaits() void {
    terminating = true;
    var it = innermost_wait;
    while (it) |pending| : (it = pending.outer) pending.dismiss(pending.ctx);
}

pub fn isTerminating() bool {
    return terminating;
}

/// [`PendingAnswer.dismiss`] for async GIO operations: `ctx` is the
/// operation's `GCancellable`, whose callback then ends the loop.
pub fn cancelPending(ctx: *anyopaque) void {
    c.g_cancellable_cancel(@ptrCast(@alignCast(ctx)));
}

fn dismissModal(ctx: *anyopaque) void {
    quitModal(@ptrCast(@alignCast(ctx)), MODAL_DISMISSED);
}

/// Presents `window` and runs a nested main loop until `quitModal` is called.
/// This replaces `await dialog.exec()` of the Python program: commands run
/// synchronously and need the answer right away. The caller destroys the
/// window afterwards.
pub fn runModal(gpa: Allocator, window: Window) c_int {
    if (terminating) return MODAL_DISMISSED;
    const state = gpa.create(ModalState) catch @panic("out of memory opening a dialog");
    const loop = c.g_main_loop_new(null, FALSE);
    state.* = .{ .gpa = gpa, .loop = loop.? };
    c.g_object_set_data(@ptrCast(window), MODAL_KEY, state);

    // Closing the window (Escape, the window close button, `gtk_window_close`)
    // must answer the modal, not destroy the window under the running loop.
    _ = connect(window, "close-request", onModalWindowCloseRequest, null);
    // `QDialog` rejects on Escape; a GTK window has no such binding, so
    // Escape triggers the window's built-in `window.close` action. The
    // shortcut, its trigger and action, and the controller are all owned by
    // the window.
    const shortcuts = c.gtk_shortcut_controller_new();
    c.gtk_shortcut_controller_add_shortcut(@ptrCast(shortcuts), c.gtk_shortcut_new(
        c.gtk_keyval_trigger_new(c.GDK_KEY_Escape, 0),
        c.gtk_named_action_new("window.close"),
    ));
    c.gtk_widget_add_controller(window, shortcuts);

    var pending: PendingAnswer = .{ .dismiss = dismissModal, .ctx = @ptrCast(window) };
    beginWait(&pending);
    c.gtk_window_present(asWindow(window));
    c.g_main_loop_run(loop);
    endWait(&pending);
    c.g_main_loop_unref(loop);

    const response = state.response;
    c.g_object_set_data(@ptrCast(window), MODAL_KEY, null);
    gpa.destroy(state);
    return response;
}

/// Answers a modal window opened with `runModal` (no-op when it was already
/// answered, so double clicks are harmless).
pub fn quitModal(window: Window, response: c_int) void {
    const raw = c.g_object_get_data(@ptrCast(window), MODAL_KEY);
    const state: ?*ModalState = @ptrCast(@alignCast(raw));
    if (state) |s| {
        if (s.answered) return;
        s.answered = true;
        s.response = response;
        c.g_main_loop_quit(s.loop);
    }
}

/// Whether a modal loop is running for this window (used to answer from
/// asynchronous callbacks).
pub fn isModal(window: Window) bool {
    return c.g_object_get_data(@ptrCast(window), MODAL_KEY) != null;
}

/// Installs `css` for the default display at application priority. Returns
/// the provider so the caller can remove it later with
/// `gtk_style_context_remove_provider_for_display`.
pub fn applyCss(css: []const u8) *c.GtkCssProvider {
    const provider = c.gtk_css_provider_new();
    const text = std.heap.c_allocator.dupeSentinel(u8, css, 0) catch @panic("out of memory loading CSS");
    defer std.heap.c_allocator.free(text);
    c.gtk_css_provider_load_from_string(provider, text);
    const display = c.gdk_display_get_default();
    c.gtk_style_context_add_provider_for_display(display, @ptrCast(provider), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    return provider;
}

/// Same as `applyCss`, but removes a previously installed provider.
pub fn removeCss(provider: *c.GtkCssProvider) void {
    const display = c.gdk_display_get_default();
    c.gtk_style_context_remove_provider_for_display(display, @ptrCast(provider));
    c.g_object_unref(@ptrCast(provider));
}

// ---------------------------------------------------------------------------
// Widget construction helpers
// ---------------------------------------------------------------------------

/// Removes `widget` from its parent, going through the parent's own API.
///
/// `gtk_widget_unparent` alone is not enough for containers that keep the
/// child in a *slot*: `GtkPaned` stores `start_child`/`end_child` next to the
/// child list, `GtkWindow` stores `child`, and so on. Unparenting the child
/// directly frees it while the slot still points at it, and the container's
/// own dispose then calls `gtk_widget_unparent` on the freed pointer (a
/// `GTK_IS_WIDGET` critical and, with a fresh allocation at that address, a
/// use-after-free). Clearing the slot also drops the parent's reference; the
/// caller must therefore be done with the widget.
pub fn detach(widget: Widget) void {
    if (widget == null) return;
    const parent = c.gtk_widget_get_parent(widget);
    // An unparented widget has nothing to detach; `gtk_widget_unparent` would
    // be a no-op as well.
    if (parent == null) return;
    if (c.g_type_check_instance_is_a(@ptrCast(parent), c.gtk_paned_get_type()) != 0) {
        const paned: *c.GtkPaned = @ptrCast(@alignCast(parent));
        if (@as(?*c.GtkWidget, c.gtk_paned_get_start_child(paned)) == @as(?*c.GtkWidget, @ptrCast(widget))) {
            c.gtk_paned_set_start_child(paned, null);
            return;
        }
        if (@as(?*c.GtkWidget, c.gtk_paned_get_end_child(paned)) == @as(?*c.GtkWidget, @ptrCast(widget))) {
            c.gtk_paned_set_end_child(paned, null);
            return;
        }
    }
    if (c.g_type_check_instance_is_a(@ptrCast(parent), c.gtk_window_get_type()) != 0) {
        c.gtk_window_set_child(@ptrCast(parent), null);
        return;
    }
    c.gtk_widget_unparent(widget);
}

/// Queues a redraw of `widget` and every descendant. GTK 4 reuses the render
/// nodes of children that did not change, so custom-drawn widgets whose colours
/// come from the theme palette have to be invalidated explicitly after a theme
/// change.
pub fn queueDrawTree(widget: Widget) void {
    if (widget == null) return;
    c.gtk_widget_queue_draw(widget);
    var child = c.gtk_widget_get_first_child(widget);
    while (child != null) : (child = c.gtk_widget_get_next_sibling(child)) {
        queueDrawTree(child);
    }
}

pub fn box(orientation: c.GtkOrientation, spacing: c_int) Widget {
    return c.gtk_box_new(orientation, spacing);
}

pub fn boxAppend(parent: Widget, child: Widget) void {
    c.gtk_box_append(@ptrCast(parent), child);
}

pub fn setVisible(widget: Widget, visible: bool) void {
    c.gtk_widget_set_visible(widget, if (visible) TRUE else FALSE);
}

pub fn isVisible(widget: Widget) bool {
    return c.gtk_widget_get_visible(widget) != 0;
}

/// `QWidget.isVisible` semantics: the widget and every ancestor are visible.
/// (GTK's `gtk_widget_get_visible` only reports the widget's own flag.)
pub fn isEffectivelyVisible(widget: Widget) bool {
    var current = widget;
    while (true) {
        if (c.gtk_widget_get_visible(current) == 0) return false;
        const parent = c.gtk_widget_get_parent(current);
        if (parent == null) return true;
        current = parent;
    }
}

pub fn setName(widget: Widget, name: []const u8) void {
    const z = std.heap.c_allocator.dupeSentinel(u8, name, 0) catch @panic("out of memory naming a widget");
    defer std.heap.c_allocator.free(z);
    c.gtk_widget_set_name(widget, z);
}

pub fn addClass(widget: Widget, class: []const u8) void {
    const z = std.heap.c_allocator.dupeSentinel(u8, class, 0) catch @panic("out of memory adding a CSS class");
    defer std.heap.c_allocator.free(z);
    c.gtk_widget_add_css_class(widget, z);
}

pub fn setMargins(widget: Widget, start: c_int, top: c_int, end: c_int, bottom: c_int) void {
    c.gtk_widget_set_margin_start(widget, start);
    c.gtk_widget_set_margin_top(widget, top);
    c.gtk_widget_set_margin_end(widget, end);
    c.gtk_widget_set_margin_bottom(widget, bottom);
}

pub fn expand(widget: Widget) void {
    c.gtk_widget_set_hexpand(widget, TRUE);
    c.gtk_widget_set_vexpand(widget, TRUE);
}

pub fn label(text: []const u8) Widget {
    const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory creating a label");
    defer std.heap.c_allocator.free(z);
    return c.gtk_label_new(z);
}

pub fn button(text: []const u8) Widget {
    const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory creating a button");
    defer std.heap.c_allocator.free(z);
    return c.gtk_button_new_with_label(z);
}

pub fn checkButton(text: []const u8) Widget {
    const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory creating a check box");
    defer std.heap.c_allocator.free(z);
    return c.gtk_check_button_new_with_label(z);
}

/// Replaces the text of a `GtkLabel`.
pub fn setLabelText(widget: Widget, text: []const u8) void {
    const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory setting a label");
    defer std.heap.c_allocator.free(z);
    c.gtk_label_set_text(@ptrCast(widget), z);
}

/// Replaces the contents of a `GtkEditable` (entry, search entry, …).
/// `GTK_IS_EDITABLE`: whether the widget implements `GtkEditable`. The
/// translated `GTK_IS_EDITABLE` macro refers to a non-comptime
/// `GTK_TYPE_EDITABLE`, so the type check is spelled out here.
pub fn isEditable(widget: Widget) bool {
    return c.g_type_check_instance_is_a(@ptrCast(widget), c.gtk_editable_get_type()) != 0;
}

pub fn setEditableText(widget: Widget, text: []const u8) void {
    const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory setting entry text");
    defer std.heap.c_allocator.free(z);
    c.gtk_editable_set_text(@ptrCast(widget), z);
}

/// Contents of a `GtkEditable`; the slice is owned by GTK and stays valid
/// until the widget's text changes.
pub fn editableText(widget: Widget) []const u8 {
    const ptr = c.gtk_editable_get_text(@ptrCast(widget));
    if (ptr == null) return "";
    return std.mem.span(ptr);
}

pub fn scrolled(child: OptionalWidget) Widget {
    const window = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(@ptrCast(window), c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    if (child) |ch| c.gtk_scrolled_window_set_child(@ptrCast(window), ch);
    return window;
}

/// A vertically stacked, `QDialogButtonBox`-like strip of buttons.
pub fn buttonRow(spacing: c_int) Widget {
    const row = box(c.GTK_ORIENTATION_HORIZONTAL, spacing);
    c.gtk_widget_set_halign(row, c.GTK_ALIGN_END);
    return row;
}

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

/// Port of `Path.name` for the title bar and confirmation dialogs.
pub fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

/// Port of the Qt accelerator convention: `&File` mnemonics become GTK's
/// `_File`. Labels without `&` are returned unchanged.
pub fn mnemonicLabel(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (text) |ch| {
        try out.append(gpa, if (ch == '&') '_' else ch);
    }
    return out.toOwnedSlice(gpa);
}

/// Same as `mnemonicLabel`, NUL terminated for the C API.
pub fn mnemonicLabelZ(gpa: Allocator, text: []const u8) Allocator.Error![:0]u8 {
    const plain = try mnemonicLabel(gpa, text);
    defer gpa.free(plain);
    return dupeZ(gpa, plain);
}

const testing = std.testing;

test "baseName" {
    try testing.expectEqualStrings("a.ass", baseName("/x/y/a.ass"));
    try testing.expectEqualStrings("a.ass", baseName("a.ass"));
}

test "mnemonicLabel" {
    const gpa = testing.allocator;
    const got = try mnemonicLabel(gpa, "&File");
    defer gpa.free(got);
    try testing.expectEqualStrings("_File", got);

    const plain = try mnemonicLabel(gpa, "Open");
    defer gpa.free(plain);
    try testing.expectEqualStrings("Open", plain);
}

test "printZ produces a NUL terminated copy" {
    const gpa = testing.allocator;
    const z = try printZ(gpa, "{s}-{d}", .{ "x", 7 });
    defer gpa.free(z);
    try testing.expectEqualStrings("x-7", z);
}
