//! CLI endpoint (port of `bubblesub/__main__.py`).
//!
//! Parses the CLI arguments, then hands over to the GTK application: load the
//! configuration, create the core API with the GLib dispatcher, register the
//! core commands, build the window and, when the main loop ends, save the
//! configuration back.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cfg = @import("cfg");
const api = @import("api");
const cmd = @import("cmd");
const plugin = @import("plugin");
const ui = @import("ui");
const gtk = ui.gtk;
const c = gtk.c;
const clap = @import("clap");

/// Parsed CLI arguments (`parse_args`).
pub const Args = api.CliArgs;

/// The parameters of `__main__.py`'s `argparse.ArgumentParser`: an optional
/// `file` and three switches. zig-clap parses them and renders `--help`.
/// `file` is declared repeatable so that a second file can be refused the
/// way argparse's `nargs="?"` does (zig-clap keeps the last one otherwise).
const cli_params = clap.parseParamsComptime(
    \\-h, --help     Show this help message and exit.
    \\--no-config    Do not read or write the configuration files.
    \\--no-video     Do not load the video streams of the opened file.
    \\--wipe-cache   Remove cached media indexes before starting.
    \\<file>...      Subtitle file to open (one at most).
    \\
);
const cli_parsers = .{ .file = clap.parsers.string };

/// Parses the arguments that follow the program name with zig-clap. Returns
/// null for `--help`; the file name is owned by `gpa` (see [`freeArgs`]).
pub fn parseArgs(gpa: Allocator, argv: []const []const u8, diag: ?*clap.Diagnostic) !?Args {
    var iter: clap.args.SliceIterator = .{ .args = argv };
    var result = try clap.parseEx(clap.Help, &cli_params, cli_parsers, &iter, .{
        .allocator = gpa,
        .diagnostic = diag,
    });
    defer result.deinit();
    if (result.args.help != 0) return null;
    const files = result.positionals[0];
    if (files.len > 1) {
        // Reported by zig-clap's diagnostic as "Invalid argument '<file>'".
        if (diag) |d| d.* = .{ .arg = files[1] };
        return error.InvalidArgument;
    }
    return .{
        .file = if (files.len == 1) try gpa.dupe(u8, files[0]) else null,
        .no_config = result.args.@"no-config" != 0,
        .no_video = result.args.@"no-video" != 0,
        .wipe_cache = result.args.@"wipe-cache" != 0,
    };
}

/// `usage: bubblesub [-h] ...`, the first line of argparse's help and errors.
fn writeUsage(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("usage: bubblesub ");
    try clap.usage(w, clap.Help, &cli_params);
    try w.writeByte('\n');
}

pub fn freeArgs(gpa: Allocator, args: *Args) void {
    if (args.file) |file| gpa.free(file);
    args.file = null;
}

/// State shared by the GTK callbacks; lives for the whole run.
const Startup = struct {
    gpa: Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    args: Args,
    config: cfg.Config,
    api: api.Api,
    /// Owned configuration root; null with `--no-config`.
    config_dir: ?[]const u8 = null,
    /// Owned cache root; null when unavailable.
    cache_dir: ?[]const u8 = null,
    app: ?*ui.app.App = null,
    window: ?*ui.main_window.MainWindow = null,
    /// The plugin host: owns the loaded user plugins and their menu. Created
    /// with the API, reloaded by the command reload hook.
    plugins: ?*plugin.Host = null,
    /// GLib main-loop dispatcher handed to the API; freed after the API.
    dispatcher: ?*gtk.IdleDispatcher = null,
    started: bool = false,
};

var startup: ?*Startup = null;

/// The running application, so the signal handler below can stop it. GTK keeps
/// no global list of applications (the Python program had the same problem with
/// `QApplication.quit`).
var running_application: ?*c.GtkApplication = null;

/// `GSourceFunc` for SIGINT/SIGTERM (see [`gUnixSignalAdd`]): quits the GTK
/// loop so the regular shutdown path runs — `g_application_run` returns, the
/// configuration is saved and the panels are torn down. Without it, SIGTERM
/// kills the process outright, which is what a container stop does. Open
/// dialogs run nested loops that `g_application_quit` does not end; they are
/// answered as dismissed first.
fn onQuitSignal(_: ?*anyopaque) callconv(.c) c.gboolean {
    ui.gtk.terminateWaits();
    if (running_application) |application| c.g_application_quit(@ptrCast(application));
    return gtk.SOURCE_REMOVE;
}

/// `g_unix_signal_add` from `glib-unix.h`, which the translated GTK header does
/// not include (the app is Linux-only, and the symbol lives in libglib).
extern fn g_unix_signal_add(
    signum: c.gint,
    handler: *const fn (?*anyopaque) callconv(.c) c.gboolean,
    user_data: ?*anyopaque,
) c.guint;

fn gUnixSignalAdd(signum: c.gint, handler: *const fn (?*anyopaque) callconv(.c) c.gboolean) c.guint {
    return g_unix_signal_add(signum, handler, null);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    var diag: clap.Diagnostic = .{};
    const parsed = parseArgs(arena, if (argv.len > 1) argv[1..] else &.{}, &diag) catch |err| {
        // Streaming writers: the positional ones of `clap.*ToFile` start at
        // offset 0 and overwrite each other when the output is a file.
        var buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
        diag.report(&stderr.interface, err) catch {};
        writeUsage(&stderr.interface) catch {};
        stderr.interface.flush() catch {};
        // argparse's exit status for usage errors.
        std.process.exit(2);
    };
    var args = parsed orelse {
        var buffer: [1024]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try writeUsage(&stdout.interface);
        try stdout.interface.writeByte('\n');
        try clap.help(&stdout.interface, clap.Help, &cli_params, .{});
        try stdout.interface.flush();
        return;
    };
    defer freeArgs(arena, &args);

    if (args.wipe_cache) wipeCache(gpa, io, init.environ_map.*);

    const state = try gpa.create(Startup);
    state.* = .{
        .gpa = gpa,
        .io = io,
        .environ = init.environ_map,
        .args = args,
        .config = try cfg.Config.init(gpa, io),
        .api = undefined,
    };
    startup = state;

    const status = runGtk(state) catch |err| {
        std.debug.print("bubblesub: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (status != 0) std.process.exit(1);
}

/// `wipe_cache()` from `cache.py`.
fn wipeCache(gpa: Allocator, io: Io, environ: std.process.Environ.Map) void {
    const cache_dir = cfg.paths.appCacheDir(gpa, environ) catch return;
    defer gpa.free(cache_dir);
    api.cache.wipe(io, cache_dir) catch |err| {
        std.debug.print("bubblesub: cannot wipe the cache: {s}\n", .{@errorName(err)});
    };
}

fn runGtk(state: *Startup) !c_int {
    const gpa = state.gpa;

    // `QApplication(sys.argv)` + `setApplicationName("bubblesub")`: GTK's
    // counterpart is a `GtkApplication`, non-unique like the Python program
    // (several instances are possible).
    const application = c.gtk_application_new("net.marcinkurczewski.bubblesub", c.G_APPLICATION_NON_UNIQUE);
    defer c.g_object_unref(@ptrCast(application));
    c.g_set_prgname("bubblesub");
    _ = gtk.connect(application, "startup", onStartup, state);
    _ = gtk.connect(application, "activate", onActivate, state);
    _ = gtk.connect(application, "shutdown", onShutdown, state);

    // A container stops the editor with SIGTERM; turn both termination signals
    // into `g_application_quit` so the configuration is saved and the media
    // threads are joined instead of the process dying mid-write.
    running_application = application;
    _ = gUnixSignalAdd(@backingInt(std.posix.SIG.INT), onQuitSignal);
    _ = gUnixSignalAdd(@backingInt(std.posix.SIG.TERM), onQuitSignal);

    var argvv = [_:null]?[*:0]const u8{"bubblesub"};
    const status = c.g_application_run(@ptrCast(application), 1, @ptrCast(&argvv));
    running_application = null;

    // `save_config()` after the loop, then tear everything down.
    saveConfig(state);
    destroy(state);
    gpa.destroy(state);
    startup = null;
    return status;
}

/// `Application.__init__` + `Api(args)` + `Logger(api)`.
fn onStartup(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *Startup = @ptrCast(@alignCast(data.?));
    const gpa = state.gpa;

    if (!state.args.no_config) {
        if (cfg.Config.defaultPath(gpa, state.environ.*) catch null) |config_dir| {
            state.config_dir = config_dir;
            state.config.load(config_dir) catch {
                logConfigError(state);
            };
        }
    }
    state.cache_dir = cfg.paths.appCacheDir(gpa, state.environ.*) catch null;

    const dispatcher = gpa.create(gtk.IdleDispatcher) catch @panic("out of memory");
    dispatcher.* = gtk.IdleDispatcher.init(gpa);
    state.dispatcher = dispatcher;

    state.api.init(.{
        .gpa = gpa,
        .io = state.io,
        .args = state.args,
        .cfg = &state.config,
        .dispatcher = dispatcher.dispatcher(),
        .cache_dir = state.cache_dir,
    }) catch |err| {
        std.debug.print("bubblesub: cannot initialize the API: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    // The plugin host lives as long as the API: it holds the loaded libraries
    // and the menu the UI reads.
    state.plugins = plugin.Host.create(gpa, state.io, &state.api, .{}) catch |err| blk: {
        state.api.log.err("cannot create the plugin host: {s}", .{@errorName(err)});
        break :blk null;
    };

    // `api.cmd.reload_commands()`: the reload hook registers the core commands
    // (and the user plugins), then emits `commands_loaded`.
    state.api.cmd.setReloadHook(.{ .ctx = state, .call = registerCommands });
    state.api.cmd.reloadCommands() catch |err| {
        state.api.log.err("problem loading commands: {s}", .{@errorName(err)});
    };
}

/// Reload hook of the command API: (re)registers the core command list, then
/// rescans the user plugins (`CommandApi.reload_commands` in Python).
fn registerCommands(ctx: *anyopaque) anyerror!void {
    const state: *Startup = @ptrCast(@alignCast(ctx));
    try cmd.registerCore(&state.api);
    if (state.plugins) |plugins| plugins.reload();
}

fn logConfigError(state: *Startup) void {
    const diagnostics = [_][]const u8{
        state.config.opt.diagnostic.message,
        state.config.hotkeys.diagnostic.message,
        state.config.menu.diagnostic.message,
    };
    for (diagnostics) |message| {
        if (message.len > 0) std.debug.print("bubblesub: {s}\n", .{message});
    }
}

/// `Application.run`: build the window, load the empty file, open the file
/// argument.
fn onActivate(application: ?*c.GtkApplication, data: ?*anyopaque) callconv(.c) void {
    const state: *Startup = @ptrCast(@alignCast(data.?));
    if (state.started) return;
    state.started = true;

    initApp(state, application.?) catch |err| {
        std.debug.print("bubblesub: cannot start the UI: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn initApp(state: *Startup, application: *c.GtkApplication) !void {
    const gpa = state.gpa;

    const app = try gpa.create(ui.app.App);
    errdefer gpa.destroy(app);
    app.* = .{
        .gpa = gpa,
        .io = state.io,
        .api = &state.api,
        .cfg = &state.config,
    };
    state.app = app;
    // `ThemeManager.__init__`: `apply_theme(opt["gui"]["current_theme"],
    // force=True)`.
    const theme_name = state.config.opt.getString("gui.current_theme");
    try app.theme.apply(gpa, ui.themes.ThemeKind.fromName(theme_name) orelse .system_light);

    const window = try ui.main_window.MainWindow.create(app, application);
    state.window = window;
    app.main_window = window;

    // `api.gui.set_main_window(main_window)`.
    state.api.gui.impl = ui.gui_impl.GuiImpl.init(app);

    // `api.subs.unload()` — load the empty file.
    state.api.subs.unload() catch |err| {
        state.api.log.err("problem loading the empty file: {s}", .{@errorName(err)});
    };

    c.gtk_window_present(@ptrCast(window.window));

    // `api.cfg.opt.changed.connect(save_config)`.
    try state.api.cfg.opt.changed.connect(gpa, state, onOptionsChanged);

    // `if args.file: api.cmd.run_cmdline([["open", "--path", file]])`.
    if (state.args.file) |file| {
        const cmdline = try gpa.print("open --path={s}", .{file});
        defer gpa.free(cmdline);
        state.api.cmd.runCmdline(cmdline);
    }
}

fn onOptionsChanged(state: *Startup) void {
    saveConfig(state);
}

fn onShutdown(_: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *Startup = @ptrCast(@alignCast(data.?));
    if (state.window) |window| {
        // The window is already closing; mark the confirmation as answered so
        // `close-request` does not run it again during teardown.
        window.closing = .confirmed;
    }
}

fn saveConfig(state: *Startup) void {
    if (state.args.no_config) return;
    const config_dir = state.config_dir orelse return;
    state.config.save(config_dir) catch |err| {
        std.debug.print("bubblesub: cannot save the configuration: {s}\n", .{@errorName(err)});
    };
}

fn destroy(state: *Startup) void {
    state.api.cfg.opt.changed.disconnectAll(state);
    if (state.window) |window| {
        window.destroy();
        state.window = null;
    }
    // The GUI implementation points into `app`, which is freed below: the
    // callbacks run by `drainMainLoop` must find no GUI.
    state.api.gui.setImpl(null);
    if (state.app) |app| {
        app.theme.deinit();
        state.gpa.destroy(app);
        state.app = null;
    }
    // Before the plugin host is freed: a deferred `reload-cmds` still queued
    // refers to it.
    drainMainLoop();
    if (state.plugins) |plugins| {
        plugins.destroy();
        state.plugins = null;
    }
    state.api.deinit();
    if (state.dispatcher) |dispatcher| {
        state.gpa.destroy(dispatcher);
        state.dispatcher = null;
    }
    state.config.deinit();
    if (state.config_dir) |dir| state.gpa.free(dir);
    if (state.cache_dir) |dir| state.gpa.free(dir);
}

/// Runs the main-loop callbacks queued after `g_application_run` returned:
/// repaint notifications of the stopped media workers, events of the
/// terminated player, log lines and results of background threads. Each owns
/// a heap closure (and references) that is only released when it runs. The
/// windows are gone, so no input is processed any more; the bound guards
/// against a source that keeps rescheduling itself.
fn drainMainLoop() void {
    var budget: usize = 10_000;
    while (budget > 0 and c.g_main_context_iteration(null, gtk.FALSE) != 0) : (budget -= 1) {}
}

const testing = std.testing;

test "argument parsing" {
    const gpa = testing.allocator;
    var args = (try parseArgs(gpa, &.{}, null)).?;
    defer freeArgs(gpa, &args);
    try testing.expectEqual(@as(?[]const u8, null), args.file);
    try testing.expect(!args.no_config);

    var args2 = (try parseArgs(gpa, &.{ "subs.ass", "--no-config", "--no-video", "--wipe-cache" }, null)).?;
    defer freeArgs(gpa, &args2);
    try testing.expectEqualStrings("subs.ass", args2.file.?);
    try testing.expect(args2.no_config);
    try testing.expect(args2.no_video);
    try testing.expect(args2.wipe_cache);

    // `nargs="?"`: one file at most; unknown options are rejected.
    try testing.expectError(error.InvalidArgument, parseArgs(gpa, &.{"--bogus"}, null));
    try testing.expectError(error.InvalidArgument, parseArgs(gpa, &.{ "a.ass", "b.ass" }, null));
    try testing.expectEqual(@as(?Args, null), try parseArgs(gpa, &.{"--help"}, null));
}
