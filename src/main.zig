//! CLI endpoint (port of `bubblesub/__main__.py`).
//!
//! Parses the CLI arguments, then runs one of the two frontends:
//!
//! * the GTK application: load the configuration, create the core API with
//!   the GLib dispatcher, register the core commands, build the window and,
//!   when the main loop ends, save the configuration back;
//! * `--headless`: the same core API on a plain GLib main loop, without a
//!   window, driven by `bubblesub-cli` through the control socket.
//!
//! Both start the control server (`src/control`) unless `--no-control`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cfg = @import("cfg");
const api = @import("api");
const cmd = @import("cmd");
const control = @import("control");
const protocol = @import("protocol");
const plugin = @import("plugin");
const ui = @import("ui");
const util = @import("util");
const build_info = @import("build_info");
const gtk = ui.gtk;
const c = gtk.c;
const clap = @import("clap");
const main_loop = util.main_loop;

/// Parsed CLI arguments (`parse_args`).
pub const Args = api.CliArgs;

/// The parameters of `__main__.py`'s `argparse.ArgumentParser` plus the
/// control options. zig-clap parses them and renders `--help`. `file` is
/// declared repeatable so that a second file can be refused the way
/// argparse's `nargs="?"` does (zig-clap keeps the last one otherwise).
const cli_params = clap.parseParamsComptime(
    \\-h, --help       Show this help message and exit.
    \\--no-config      Do not read or write the configuration files.
    \\--no-video       Do not load the video streams of the opened file.
    \\--no-media       Do not load the video and audio files of the opened file.
    \\--wipe-cache     Remove cached media indexes before starting.
    \\--headless       Run without a window; drive the session with bubblesub-cli.
    \\--detach         With --headless: run in the background and log to the session log.
    \\--name <name>    Session name for bubblesub-cli (default: gui, or h-<pid> headless).
    \\--no-control     Do not accept bubblesub-cli connections.
    \\<file>...        Subtitle file to open (one at most).
    \\
);
const cli_parsers = .{ .file = clap.parsers.string, .name = clap.parsers.string };

pub const ArgsError = error{
    InvalidArgument,
    /// `--detach` or `--no-control` combined in a way that cannot work.
    InvalidCombination,
};

/// Parses the arguments that follow the program name with zig-clap. Returns
/// null for `--help`; the strings are owned by `gpa` (see [`freeArgs`]).
pub fn parseArgs(gpa: Allocator, argv: []const []const u8, diag: ?*clap.Diagnostic, problem: ?*[]const u8) !?Args {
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
    const headless = result.args.headless != 0;
    const detach = result.args.detach != 0;
    const no_control = result.args.@"no-control" != 0;
    if (detach and !headless) return combination(problem, "--detach only works with --headless");
    if (headless and no_control) return combination(problem, "--headless needs the control server; drop --no-control");
    if (result.args.name) |name| {
        if (!protocol.isValidSessionName(name))
            return combination(problem, "--name: use 1-48 letters, digits, '.', '_' or '-'");
    }
    const file = if (files.len == 1) try gpa.dupe(u8, files[0]) else null;
    errdefer if (file) |f| gpa.free(f);
    return .{
        .file = file,
        .no_config = result.args.@"no-config" != 0,
        .no_video = result.args.@"no-video" != 0,
        .no_media = result.args.@"no-media" != 0,
        .wipe_cache = result.args.@"wipe-cache" != 0,
        .headless = headless,
        .detach = detach,
        .name = if (result.args.name) |name| try gpa.dupe(u8, name) else null,
        .no_control = no_control,
    };
}

fn combination(problem: ?*[]const u8, message: []const u8) ArgsError {
    if (problem) |p| p.* = message;
    return error.InvalidCombination;
}

/// `usage: bubblesub [-h] ...`, the first line of argparse's help and errors.
fn writeUsage(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("usage: bubblesub ");
    try clap.usage(w, clap.Help, &cli_params);
    try w.writeByte('\n');
}

pub fn freeArgs(gpa: Allocator, args: *Args) void {
    if (args.file) |file| gpa.free(file);
    if (args.name) |name| gpa.free(name);
    args.file = null;
    args.name = null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    var diag: clap.Diagnostic = .{};
    var problem: []const u8 = "";
    const parsed = parseArgs(arena, if (argv.len > 1) argv[1..] else &.{}, &diag, &problem) catch |err| {
        // Streaming writers: the positional ones of `clap.*ToFile` start at
        // offset 0 and overwrite each other when the output is a file.
        var buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
        if (err == error.InvalidCombination) {
            stderr.interface.print("bubblesub: {s}\n", .{problem}) catch {};
        } else {
            diag.report(&stderr.interface, err) catch {};
        }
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
    if (builtin.os.tag == .macos) ui.macos.useAppBundle(gpa, io);

    if (args.wipe_cache) wipeCache(gpa, io, init.environ_map.*);

    if (args.headless) {
        const status = runHeadless(gpa, io, init.environ_map, args) catch |err| {
            std.debug.print("bubblesub: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        if (status != 0) std.process.exit(status);
        return;
    }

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

/// Loads the user configuration unless `--no-config`; returns the owned
/// configuration directory.
fn loadConfig(gpa: Allocator, config: *cfg.Config, environ: *const std.process.Environ.Map, args: Args) ?[]const u8 {
    if (args.no_config) return null;
    const config_dir = cfg.Config.defaultPath(gpa, environ.*) catch return null;
    config.load(config_dir) catch logConfigError(config);
    return config_dir;
}

fn logConfigError(config: *cfg.Config) void {
    const diagnostics = [_][]const u8{
        config.opt.diagnostic.message,
        config.hotkeys.diagnostic.message,
        config.menu.diagnostic.message,
    };
    for (diagnostics) |message| {
        if (message.len > 0) std.debug.print("bubblesub: {s}\n", .{message});
    }
}

fn unixSeconds(io: Io) i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
}

fn currentPid() i64 {
    return std.c.getpid();
}

// ---------------------------------------------------------------------------
// GUI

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
    dispatcher: ?*main_loop.IdleDispatcher = null,
    /// The control session (null with `--no-control` or when it failed).
    registration: ?control.session.Registration = null,
    server: ?*control.Server = null,
    started: bool = false,
};

var startup: ?*Startup = null;

/// The running application, so the signal handler below can stop it. GTK keeps
/// no global list of applications (the Python program had the same problem with
/// `QApplication.quit`).
var running_application: ?*c.GtkApplication = null;

/// SIGINT/SIGTERM handler: quits the GTK loop so the regular shutdown path
/// runs — `g_application_run` returns, the configuration is saved and the
/// panels are torn down. Without it, SIGTERM kills the process outright,
/// which is what a container stop does. Open dialogs run nested loops that
/// `g_application_quit` does not end; they are answered as dismissed first.
fn onQuitSignal(_: ?*anyopaque) callconv(.c) c.gboolean {
    ui.gtk.terminateWaits();
    if (running_application) |application| c.g_application_quit(@ptrCast(application));
    return main_loop.SOURCE_REMOVE;
}

fn runGtk(state: *Startup) !c_int {
    const gpa = state.gpa;

    // `QApplication(sys.argv)` + `setApplicationName("bubblesub")`: GTK's
    // counterpart is a `GtkApplication`, non-unique like the Python program
    // (several instances are possible).
    const application = c.gtk_application_new("net.marcinkurczewski.bubblesub", c.G_APPLICATION_NON_UNIQUE);
    defer c.g_object_unref(@ptrCast(application));
    c.g_set_prgname("bubblesub");
    c.gtk_window_set_default_icon_name("bubblesub");
    if (builtin.os.tag == .macos) ui.macos.suppressEditMenuExtras();
    _ = gtk.connect(application, "startup", onStartup, state);
    _ = gtk.connect(application, "activate", onActivate, state);
    _ = gtk.connect(application, "shutdown", onShutdown, state);

    // A container stops the editor with SIGTERM; turn both termination signals
    // into `g_application_quit` so the configuration is saved and the media
    // threads are joined instead of the process dying mid-write.
    running_application = application;
    _ = main_loop.addSignalHandler(@backingInt(std.posix.SIG.INT), onQuitSignal, null);
    _ = main_loop.addSignalHandler(@backingInt(std.posix.SIG.TERM), onQuitSignal, null);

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
fn onStartup(application: ?*c.GObject, data: ?*anyopaque) callconv(.c) void {
    const state: *Startup = @ptrCast(@alignCast(data.?));
    const gpa = state.gpa;

    state.config_dir = loadConfig(gpa, &state.config, state.environ, state.args);
    state.cache_dir = cfg.paths.appCacheDir(gpa, state.environ.*) catch null;

    const dispatcher = gpa.create(main_loop.IdleDispatcher) catch @panic("out of memory");
    dispatcher.* = main_loop.IdleDispatcher.init(gpa);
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

    // The plugin host lives as long as the API: it holds the scripts' Lua
    // states and the menu the UI reads.
    state.plugins = plugin.Host.create(gpa, state.io, &state.api, .{}) catch |err| blk: {
        state.api.log.err("cannot create the plugin host: {s}", .{@errorName(err)});
        break :blk null;
    };

    // `api.cmd.reload_commands()`: the reload hook registers the core commands
    // (and the user plugins), then emits `commands_loaded`.
    state.api.cmd.setReloadHook(.{ .ctx = state, .call = registerCommands(Startup) });
    state.api.cmd.reloadCommands() catch |err| {
        state.api.log.err("problem loading commands: {s}", .{@errorName(err)});
    };

    // `app.quit`: the Quit item (Cmd+Q) of the application menu GTK builds on
    // macOS activates it. It runs the `quit` command, which asks about unsaved
    // changes like every other way of quitting.
    const quit_action = c.g_simple_action_new("quit", null);
    _ = gtk.connect(quit_action, "activate", onQuitAction, state);
    c.g_action_map_add_action(@ptrCast(application), @ptrCast(quit_action));
    c.g_object_unref(@ptrCast(quit_action));
}

fn onQuitAction(_: ?*c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const state: *Startup = @ptrCast(@alignCast(data.?));
    state.api.cmd.runCmdline("quit");
}

/// Reload hook of the command API: (re)registers the core command list, then
/// rescans the user plugins (`CommandApi.reload_commands` in Python).
/// `Frontend` is `Startup` or `Headless`: both own `api` and `plugins`.
fn registerCommands(comptime Frontend: type) *const fn (ctx: *anyopaque) anyerror!void {
    return &struct {
        fn call(ctx: *anyopaque) anyerror!void {
            const frontend: *Frontend = @ptrCast(@alignCast(ctx));
            try cmd.registerCore(&frontend.api);
            if (frontend.plugins) |plugins| plugins.reload();
        }
    }.call;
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
    try app.theme.apply(gpa, ui.themes.ThemeKind.fromName(theme_name) orelse .system);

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
    ui.themes.watchDesktop(ui.app.App.onDesktopChange, app);
    if (builtin.os.tag == .macos) ui.macos.setDockIconOutsideBundle();

    // `api.cfg.opt.changed.connect(save_config)`.
    try state.api.cfg.opt.changed.connect(gpa, state, onOptionsChanged);

    state.api.session = .{ .mode = .gui, .pid = currentPid() };
    if (!state.args.no_control) startGuiControl(state);

    // `if args.file: api.cmd.run_cmdline([["open", "--path", file]])`.
    if (state.args.file) |file| {
        const cmdline = try gpa.print("open --path={s}", .{file});
        defer gpa.free(cmdline);
        state.api.cmd.runCmdline(cmdline);
    }
}

/// Starts the control server of the GUI session. A failure only costs the
/// CLI access: the editor itself runs on.
fn startGuiControl(state: *Startup) void {
    const gpa = state.gpa;
    var registration = control.session.register(gpa, state.io, state.environ, .{
        .name = state.args.name,
        .mode = .gui,
        .pid = currentPid(),
        .file = state.args.file,
        .app_version = build_info.version,
        .started = unixSeconds(state.io),
    }) catch |err| {
        state.api.log.err("bubblesub-cli control is off: cannot register the session: {s}", .{@errorName(err)});
        return;
    };
    const server = control.Server.start(gpa, state.io, &state.api, .{
        .socket_path = registration.socket_path,
        .gui_session = true,
        .app_version = build_info.version,
        .busy = .{ .ctx = null, .isBusy = guiBusy },
    }) catch |err| {
        state.api.log.err("bubblesub-cli control is off: cannot listen on {s}: {s}", .{ registration.socket_path, @errorName(err) });
        registration.remove();
        registration.deinit();
        return;
    };
    state.registration = registration;
    state.server = server;
    state.api.session.name = state.registration.?.name;
}

fn guiBusy(_: ?*anyopaque) bool {
    return ui.gtk.isWaiting();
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
    // No new requests during the teardown; the watchers learn the session
    // closes.
    if (state.server) |server| {
        server.stop();
        state.server = null;
    }
    if (state.registration) |*registration| {
        registration.remove();
        registration.deinit();
        state.registration = null;
    }
    state.api.session = .{};
    state.api.cfg.opt.changed.disconnectAll(state);
    ui.themes.unwatchDesktop();
    if (state.window) |window| {
        window.destroy();
        state.window = null;
    }
    // The GUI implementation points into `app`, which is freed below: the
    // callbacks run by `drainPending` must find no GUI.
    state.api.gui.setImpl(null);
    if (state.app) |app| {
        app.theme.deinit();
        state.gpa.destroy(app);
        state.app = null;
    }
    // Before the plugin host is freed: a deferred `reload-cmds` still queued
    // refers to it. The windows are gone, so no input is processed any more.
    main_loop.drainPending(10_000);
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

// ---------------------------------------------------------------------------
// Headless

/// The headless session: the core API on a plain GLib main loop.
///
/// The configuration is read but never written: a headless session must
/// not overwrite the settings of the person's GUI.
const Headless = struct {
    gpa: Allocator,
    io: Io,
    config: cfg.Config,
    api: api.Api = undefined,
    dispatcher: main_loop.IdleDispatcher,
    plugins: ?*plugin.Host = null,
    gui: control.HeadlessGui = undefined,
    player: control.VirtualPlayer = undefined,
    loop: main_loop.MainLoop,
};

/// `bubblesub --headless`. With `--detach` the process forks: the parent
/// waits until the session accepts connections (or failed), prints the
/// session as one JSON line and exits; the child runs the session in a new
/// terminal session with its output going to the session log.
fn runHeadless(gpa: Allocator, io: Io, environ: *std.process.Environ.Map, args: Args) !u8 {
    var ready_fd: ?c_int = null;
    if (args.detach) {
        var fds: [2]c_int = undefined;
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid > 0) {
            _ = std.c.close(fds[1]);
            return awaitDetachedChild(io, fds[0]);
        }
        _ = std.c.close(fds[0]);
        _ = std.c.setsid();
        ready_fd = fds[1];
    }
    errdefer if (ready_fd) |fd| reportFailure(fd, "the session failed to start; see the message above");

    const session = try gpa.create(Headless);
    defer gpa.destroy(session);
    session.* = .{
        .gpa = gpa,
        .io = io,
        .config = try cfg.Config.init(gpa, io),
        .dispatcher = main_loop.IdleDispatcher.init(gpa),
        .loop = main_loop.MainLoop.create(),
    };
    defer session.loop.destroy();
    defer session.config.deinit();

    const config_dir = loadConfig(gpa, &session.config, environ, args);
    defer if (config_dir) |dir| gpa.free(dir);
    const cache_dir = cfg.paths.appCacheDir(gpa, environ.*) catch null;
    defer if (cache_dir) |dir| gpa.free(dir);

    const a = &session.api;
    try a.init(.{
        .gpa = gpa,
        .io = io,
        .args = args,
        .cfg = &session.config,
        .dispatcher = session.dispatcher.dispatcher(),
        .cache_dir = cache_dir,
    });
    defer a.deinit();

    session.plugins = plugin.Host.create(gpa, io, a, .{}) catch |err| blk: {
        a.log.err("cannot create the plugin host: {s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (session.plugins) |plugins| plugins.destroy();
    a.cmd.setReloadHook(.{ .ctx = session, .call = registerCommands(Headless) });
    a.cmd.reloadCommands() catch |err| a.log.err("problem loading commands: {s}", .{@errorName(err)});

    session.gui = .init(gpa, a);
    defer session.gui.deinit();
    a.gui.setImpl(session.gui.impl());
    // Queued callbacks may still reach the GUI: unset it first, then run
    // them while everything else is alive.
    defer main_loop.drainPending(10_000);
    defer a.gui.setImpl(null);

    try session.player.init(a, io);
    defer session.player.deinit();

    try a.subs.unload();

    var registration = try control.session.register(gpa, io, environ, .{
        .name = args.name,
        .mode = .headless,
        .pid = currentPid(),
        .file = args.file,
        .with_log = args.detach,
        .app_version = build_info.version,
        .started = unixSeconds(io),
    });
    defer registration.deinit();
    defer registration.remove();
    a.session = .{ .mode = .headless, .name = registration.name, .pid = currentPid() };
    defer a.session = .{};

    if (registration.log_path) |log_path| try redirectOutput(io, log_path);

    const server = try control.Server.start(gpa, io, a, .{
        .socket_path = registration.socket_path,
        .gui_session = false,
        .app_version = build_info.version,
    });
    defer server.stop();

    if (args.file) |file| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var runner: control.Runner = .{ .api = a, .gui_session = false };
        const envelope = try runner.run(arena_state.allocator(), &.{ "open", "--path", file }, .{ .unsaved = .discard });
        if (!std.mem.startsWith(u8, envelope, "{\"ok\":true")) {
            const message = try std.fmt.allocPrint(arena_state.allocator(), "cannot open {s}: {s}", .{ file, envelope });
            if (ready_fd) |fd| {
                reportFailure(fd, message);
                ready_fd = null;
            }
            std.debug.print("bubblesub: {s}\n", .{message});
            return 1;
        }
    }

    try a.gui.request_quit.connect(gpa, session, onHeadlessQuit);
    const sigint = main_loop.addSignalHandler(@backingInt(std.posix.SIG.INT), onHeadlessSignal, session);
    const sigterm = main_loop.addSignalHandler(@backingInt(std.posix.SIG.TERM), onHeadlessSignal, session);
    defer main_loop.removeSource(sigint);
    defer main_loop.removeSource(sigterm);

    const ready = try std.json.Stringify.valueAlloc(gpa, .{
        .name = registration.name,
        .pid = currentPid(),
        .socket = registration.socket_path,
        .log = registration.log_path,
    }, .{});
    defer gpa.free(ready);
    if (ready_fd) |fd| {
        writeAllFd(fd, "ok ");
        writeAllFd(fd, ready);
        writeAllFd(fd, "\n");
        _ = std.c.close(fd);
        ready_fd = null;
    } else {
        var buffer: [512]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buffer);
        stdout.interface.print("{s}\n", .{ready}) catch {};
        stdout.interface.flush() catch {};
    }

    session.loop.run();
    a.gui.request_quit.disconnectAll(session);
    return 0;
}

fn onHeadlessQuit(session: *Headless, _: api.gui.QuitRequest) void {
    session.loop.quit();
}

fn onHeadlessSignal(data: ?*anyopaque) callconv(.c) c.gboolean {
    const session: *Headless = @ptrCast(@alignCast(data.?));
    session.loop.quit();
    return main_loop.SOURCE_CONTINUE;
}

/// Detached child: stdout and stderr go to the session log, stdin is empty.
fn redirectOutput(io: Io, log_path: []const u8) !void {
    const log = try Io.Dir.cwd().createFile(io, log_path, .{});
    defer log.close(io);
    const null_input = try Io.Dir.cwd().openFile(io, "/dev/null", .{});
    defer null_input.close(io);
    if (std.c.dup2(null_input.handle, 0) < 0) return error.RedirectFailed;
    if (std.c.dup2(log.handle, 1) < 0) return error.RedirectFailed;
    if (std.c.dup2(log.handle, 2) < 0) return error.RedirectFailed;
}

fn reportFailure(fd: c_int, message: []const u8) void {
    writeAllFd(fd, "error ");
    writeAllFd(fd, message);
    writeAllFd(fd, "\n");
    _ = std.c.close(fd);
}

fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

/// Parent of `--detach`: relays the child's readiness line. `ok <json>` is
/// printed to stdout (exit 0), `error <message>` to stderr (exit 1).
fn awaitDetachedChild(io: Io, fd: c_int) u8 {
    defer _ = std.c.close(fd);
    var buffer: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buffer.len) {
        const n = std.c.read(fd, buffer[len..].ptr, buffer.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    const line = std.mem.trimEnd(u8, buffer[0..len], "\n");
    var out_buffer: [512]u8 = undefined;
    if (std.mem.startsWith(u8, line, "ok ")) {
        var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
        stdout.interface.print("{s}\n", .{line["ok ".len..]}) catch {};
        stdout.interface.flush() catch {};
        return 0;
    }
    var stderr = Io.File.stderr().writerStreaming(io, &out_buffer);
    const message = if (std.mem.startsWith(u8, line, "error ")) line["error ".len..] else "the session exited before it was ready";
    stderr.interface.print("bubblesub: {s}\n", .{message}) catch {};
    stderr.interface.flush() catch {};
    return 1;
}

const testing = std.testing;

test "argument parsing" {
    const gpa = testing.allocator;
    var args = (try parseArgs(gpa, &.{}, null, null)).?;
    defer freeArgs(gpa, &args);
    try testing.expectEqual(@as(?[]const u8, null), args.file);
    try testing.expect(!args.no_config);
    try testing.expect(!args.headless);

    var args2 = (try parseArgs(gpa, &.{ "subs.ass", "--no-config", "--no-video", "--wipe-cache" }, null, null)).?;
    defer freeArgs(gpa, &args2);
    try testing.expectEqualStrings("subs.ass", args2.file.?);
    try testing.expect(args2.no_config);
    try testing.expect(args2.no_video);
    try testing.expect(args2.wipe_cache);

    // `nargs="?"`: one file at most; unknown options are rejected.
    try testing.expectError(error.InvalidArgument, parseArgs(gpa, &.{"--bogus"}, null, null));
    try testing.expectError(error.InvalidArgument, parseArgs(gpa, &.{ "a.ass", "b.ass" }, null, null));
    try testing.expectEqual(@as(?Args, null), try parseArgs(gpa, &.{"--help"}, null, null));
}

test "control arguments" {
    const gpa = testing.allocator;
    var args = (try parseArgs(gpa, &.{ "--headless", "--detach", "--name", "ep01", "--no-media", "ep01.ass" }, null, null)).?;
    defer freeArgs(gpa, &args);
    try testing.expect(args.headless);
    try testing.expect(args.detach);
    try testing.expect(args.no_media);
    try testing.expectEqualStrings("ep01", args.name.?);
    try testing.expectEqualStrings("ep01.ass", args.file.?);

    var problem: []const u8 = "";
    try testing.expectError(error.InvalidCombination, parseArgs(gpa, &.{"--detach"}, null, &problem));
    try testing.expect(std.mem.indexOf(u8, problem, "--headless") != null);
    try testing.expectError(error.InvalidCombination, parseArgs(gpa, &.{ "--headless", "--no-control" }, null, null));
    try testing.expectError(error.InvalidCombination, parseArgs(gpa, &.{ "--name", "a/b" }, null, null));
}
