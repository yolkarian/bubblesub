//! Plugin loader and registry: the replacement of `pluginbase` + the plugin
//! halves of `api/cmd.py` (`_load_commands`, `_load_module`,
//! `_unload_commands`, `get_plugin_menu_items`).
//!
//! Python plugins were `.py` modules in `$XDG_CONFIG_HOME/bubblesub/scripts`
//! exporting `COMMANDS`, `MENU`, `on_load` and `on_unload`. Zig plugins are
//! shared libraries in the same directory exporting `bubblesub_plugin_init`
//! (and optionally `bubblesub_plugin_unload`); the C ABI they speak lives in
//! [`abi`] and in `bubblesub_plugin.h`.
//!
//! [`Host.reload`] rescans the directory, sorted by file name, and replaces
//! the previously loaded plugins: their unload hooks run, their commands leave
//! the registry and the "Plugins" menu is rebuilt. A plugin that fails to load
//! (not a library, missing symbol, foreign ABI version, failing `init`) is
//! reported with the two log lines the Python loader used:
//!
//! ```text
//! problem loading module <module name>:
//! <reason>
//! ```
//!
//! and never aborts the scan: the remaining plugins still load.
//!
//! Everything a plugin hands over is copied into a per-plugin arena, so
//! unloading a plugin frees its command descriptions in one step; the menu the
//! UI reads is a separate `cfg.MenuItem` tree owned by the host.
//!
//! The current host is also reachable process-wide ([`currentMenuItems`]) for
//! the menu builder: there is exactly one plugin host per program run, the way
//! there was exactly one `CommandApi`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cfg = @import("cfg");
const fmt = @import("fmt");
const api = @import("api");
const cmd_mod = @import("cmd");

pub const abi = @import("abi.zig");

const ass = fmt.ass;
const SubtitlesSelection = cmd_mod.common.SubtitlesSelection;
const Pts = cmd_mod.common.Pts;

/// Directory inside the configuration root the plugins are loaded from
/// (`Config.root_dir / "scripts"` in the Python code).
pub const scripts_dir_name = "scripts";

/// Largest plugin file accepted (a plugin is a small shared library; the limit
/// keeps a runaway `readFileAlloc` from eating the address space).
const max_plugin_size: usize = 64 * 1024 * 1024;

/// Options of [`Host.create`].
pub const Options = struct {
    /// Directory scanned for plugin files (`*.so`, `*.dylib` on macOS)
    /// instead of `<configuration root>/scripts`. Tests point this at a
    /// temporary directory.
    scripts_dir: ?[]const u8 = null,
};

/// One registered plugin command: the `api.Command` the registry holds plus
/// the ABI callbacks it forwards to.
///
/// [`runThunk`] recovers the `PluginCommand` from `ctx.command` with
/// `@fieldParentPtr`, so the struct must not be copied after registration (it
/// lives in the plugin's arena).
const PluginCommand = struct {
    host: *Host,
    /// Copies of the ABI callbacks: the plugin may release its description as
    /// soon as `add_command` returns.
    run_fn: *const fn (host: *const abi.Host, cmd_ctx: ?*anyopaque) callconv(.c) c_int,
    is_enabled_fn: ?*const fn (host: *const abi.Host, cmd_ctx: ?*anyopaque) callconv(.c) c_int,
    spec: api.Command,
};

/// One menu entry a plugin asked for: a `/`-separated path plus the command
/// line it runs (empty for separators).
const MenuDecl = struct {
    path: []const u8,
    cmdline: []const u8,
};

/// A loaded plugin: the arena owning every copy of its description, and the
/// commands/menu entries it registered.
const Plugin = struct {
    arena: std.heap.ArenaAllocator,
    /// `bubblesub_plugin_unload`, when the library exports it (`on_unload`).
    unload: ?abi.UnloadFn,
    /// File name without the extension; used in log messages (Python module
    /// name).
    module_name: []const u8,
    commands: std.ArrayListUnmanaged(*PluginCommand) = .empty,
    menu_decls: std.ArrayListUnmanaged(MenuDecl) = .empty,

    /// Frees the arena, the command descriptions and the menu declarations.
    /// The caller must have removed the commands from the registry and run the
    /// unload hook.
    fn freeData(self: *Plugin, gpa: Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};

/// The plugin host: scans the directory, owns the loaded plugins, their
/// commands and the "Plugins" menu.
pub const Host = struct {
    gpa: Allocator,
    io: Io,
    api: *api.Api,
    /// Directory override given to [`create`]; `null` = derive from the
    /// configuration root on every reload (owned when set).
    scripts_dir: ?[]const u8 = null,
    plugins: std.ArrayListUnmanaged(*Plugin) = .empty,
    /// Whether [`reload`] must run again before any other host entry point
    /// (set when `reload-cmds` was requested from inside a plugin command —
    /// see [`reload`]).
    reload_pending: bool = false,
    /// Nesting depth of plugin command execution; see [`reload`].
    plugin_call_depth: u32 = 0,
    /// Monotonic counter making every private library copy uniquely named.
    load_counter: usize = 0,
    /// Whether a deferred reload is already queued with the dispatcher.
    reload_scheduled: bool = false,
    /// Set by [`destroy`]: a deferred reload that fires afterwards does
    /// nothing.
    destroyed: bool = false,
    /// Root of the plugin menu; `children` are the entries the `!plugins!`
    /// placeholder expands to.
    root: cfg.MenuItem = .{ .type = .submenu },
    /// Bump arenas backing the strings handed to plugins; see [`beginCall`].
    call_arenas: [2]std.heap.ArenaAllocator = undefined,
    call_index: usize = 1,
    /// The vtable handed to every plugin (`ctx` is the host).
    abi_host: abi.Host = undefined,
    abi_registrar: abi.Registrar = undefined,
    /// Plugin whose `init` is running, if any.
    current_plugin: ?*Plugin = null,
    /// First registration error of the running `init`; owned by `gpa`.
    registration_error: ?[]u8 = null,

    /// Creates the host and makes it the process-wide one. Loads nothing;
    /// call [`reload`] once the configuration is available.
    pub fn create(gpa: Allocator, io: Io, api_: *api.Api, options: Options) Allocator.Error!*Host {
        const self = try gpa.create(Host);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .api = api_,
            .scripts_dir = null,
            .call_arenas = .{
                std.heap.ArenaAllocator.init(gpa),
                std.heap.ArenaAllocator.init(gpa),
            },
        };
        errdefer {
            for (&self.call_arenas) |*arena| arena.deinit();
        }

        if (options.scripts_dir) |dir| {
            self.scripts_dir = try gpa.dupe(u8, dir);
        }

        self.abi_host = .{
            .abi_version = abi.ABI_VERSION,
            .ctx = self,
            .log = hostLog,
            .run_cmdline = hostRunCmdline,
            .event_count = hostEventCount,
            .event_get = hostEventGet,
            .event_set_text = hostEventSetText,
            .event_set_note = hostEventSetNote,
            .event_set_actor = hostEventSetActor,
            .event_set_style = hostEventSetStyle,
            .event_set_effect = hostEventSetEffect,
            .event_set_times = hostEventSetTimes,
            .event_set_layer = hostEventSetLayer,
            .event_set_margins = hostEventSetMargins,
            .event_set_comment = hostEventSetComment,
            .event_insert = hostEventInsert,
            .event_remove = hostEventRemove,
            .selection_count = hostSelectionCount,
            .selection_get = hostSelectionGet,
            .selection_set = hostSelectionSet,
            .undo_push = hostUndoPush,
            .current_pts = hostCurrentPts,
            .audio_selection = hostAudioSelection,
            .default_style_name = hostDefaultStyleName,
            .eval_subtitles = hostEvalSubtitles,
            .eval_pts = hostEvalPts,
            .arg_str = hostArgStr,
            .arg_flag = hostArgFlag,
            .fail = hostFail,
            .set_result = hostSetResult,
        };
        self.abi_registrar = .{
            .ctx = self,
            .add_command = hostAddCommand,
            .add_menu_item = hostAddMenuItem,
        };

        setCurrent(self);
        return self;
    }

    /// Unloads every plugin (running the unload hooks) and frees the host.
    pub fn destroy(self: *Host) void {
        self.destroyed = true;
        self.unloadAll();
        self.plugins.deinit(self.gpa);
        // The libraries stay mapped (see [`openPrivate`]).
        self.clearMenu();
        self.clearRegistrationError();
        for (&self.call_arenas) |*arena| arena.deinit();
        if (self.scripts_dir) |dir| self.gpa.free(dir);
        if (current == self) current = null;
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// The plugin menu entries (`get_plugin_menu_items`): the children of the
    /// menu root, sorted by label with the `&` mnemonics removed.
    pub fn menuItems(self: *Host) []const cfg.MenuItem {
        return self.root.children.items;
    }

    /// Number of successfully loaded plugins.
    pub fn pluginCount(self: *const Host) usize {
        return self.plugins.items.len;
    }

    /// Rescans the plugin directory: unloads the current plugins, loads the
    /// libraries found (sorted by file name) and registers their commands and
    /// menu items. Errors are logged and never abort the scan.
    ///
    /// Calling this while plugin code is on the stack (`reload-cmds` from a
    /// plugin command, or from a command line the plugin ran through
    /// `hostRunCmdline`) would unload the library that is currently
    /// executing and free the `api.Command` the command runner is using. The
    /// rescan is therefore deferred to the dispatcher: it runs after the
    /// command line finished, when no plugin frame is live. The commands of
    /// the rest of a `runCmdlineSync` batch stay valid in the meantime.
    pub fn reload(self: *Host) void {
        if (self.plugin_call_depth > 0) {
            // Nothing was unloaded yet: the commands and menu entries of the
            // currently loaded plugins are still valid, so the registry (which
            // `reload-cmds` just emptied) is refilled from them right away and
            // the rest of the command line keeps working. The rescan itself —
            // the only part that frees plugin code — waits for the dispatcher.
            self.registerCommands() catch |err| {
                self.api.log.err("problem registering the plugin commands: {s}", .{@errorName(err)});
            };
            self.rebuildMenu() catch |err| {
                self.api.log.err("problem building the plugin menu: {s}", .{@errorName(err)});
            };
            self.requestDeferredReload();
            return;
        }
        self.reloadNow();
    }

    /// Queues one [`reloadNow`] on the main loop for a reload requested from
    /// inside a plugin call. Repeated requests coalesce.
    fn requestDeferredReload(self: *Host) void {
        self.reload_pending = true;
        if (self.reload_scheduled) return;
        self.reload_scheduled = true;
        self.api.dispatcher.call(self.gpa, Host.runDeferredReload, .{self}) catch |err| {
            self.reload_scheduled = false;
            self.reload_pending = false;
            self.api.log.err("cannot schedule the plugin reload: {s}", .{@errorName(err)});
        };
    }

    fn runDeferredReload(self: *Host) void {
        self.reload_scheduled = false;
        if (self.destroyed) return;
        const pending = self.reload_pending;
        self.reload_pending = false;
        // Another plugin command may have started between the request and this
        // dispatch; defer again rather than unloading code on the stack.
        if (self.plugin_call_depth > 0) {
            if (pending) self.requestDeferredReload();
            return;
        }
        self.reloadNow();
        // The command registry was already rebuilt (and `commands_loaded`
        // emitted) when the reload was requested; the menu entries only exist
        // now, so let the UI rebuild its menus a second time.
        self.api.cmd.commands_loaded.emit({});
    }

    fn reloadNow(self: *Host) void {
        self.reload_pending = false;
        self.unloadAll();
        const dir_path = self.scriptsPath() catch {
            self.api.log.err("cannot resolve the plugin directory: out of memory", .{});
            return;
        };
        if (dir_path) |path| {
            defer self.gpa.free(path);
            self.api.log.debug("loading plugins from {s}", .{path});
            const files = self.listPluginFiles(path) catch {
                self.api.log.err("cannot list the plugins in {s}: out of memory", .{path});
                return;
            };
            defer {
                for (files) |name| self.gpa.free(name);
                self.gpa.free(files);
            }
            for (files) |name| self.loadPlugin(path, name);
        }

        self.registerCommands() catch |err| {
            self.api.log.err("problem registering the plugin commands: {s}", .{@errorName(err)});
        };
        self.rebuildMenu() catch |err| {
            self.api.log.err("problem building the plugin menu: {s}", .{@errorName(err)});
        };
    }

    // -- unload ------------------------------------------------------------

    /// Runs the unload hooks, drops the user commands and the plugin menu, then
    /// frees the plugins. Mirrors `_unload_commands`; the libraries stay
    /// mapped (see [`openPrivate`]).
    fn unloadAll(self: *Host) void {
        // Hooks first: `on_unload` may still call into the host.
        for (self.plugins.items) |plugin| {
            if (plugin.unload) |unload| unload(&self.abi_host);
        }
        // The registry points into the plugins' arenas: empty it before they
        // are freed.
        self.api.cmd.unregisterOrigin(.user);
        self.clearMenu();
        for (self.plugins.items) |plugin| plugin.freeData(self.gpa);
        self.plugins.clearRetainingCapacity();
    }

    // -- loading -----------------------------------------------------------

    /// `<config root>/scripts`, or the override; owned by the caller.
    fn scriptsPath(self: *Host) Allocator.Error!?[]u8 {
        if (self.scripts_dir) |dir| return try self.gpa.dupe(u8, dir);
        if (self.api.cfg.root_dir.len == 0) return null;
        return try std.fs.path.join(self.gpa, &.{ self.api.cfg.root_dir, scripts_dir_name });
    }

    /// File names of the plugins in `dir_path`, sorted. A missing directory
    /// means "no plugins" (the Python loader behaved the same way: an empty
    /// search path); any other failure is logged and treated as empty too.
    fn listPluginFiles(self: *Host, dir_path: []const u8) Allocator.Error![][]u8 {
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return self.gpa.alloc([]u8, 0),
            else => {
                self.api.log.err("cannot open the plugin directory {s}: {s}", .{ dir_path, @errorName(err) });
                return self.gpa.alloc([]u8, 0);
            },
        };
        defer dir.close(self.io);

        var names: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (names.items) |name| self.gpa.free(name);
            names.deinit(self.gpa);
        }

        var iterator = dir.iterate();
        while (nextEntry(&iterator, self.io, dir_path, self) catch null) |entry| {
            if (entry.kind == .directory) continue;
            if (!isPluginFile(entry.name)) continue;
            const name = try self.gpa.dupe(u8, entry.name);
            names.append(self.gpa, name) catch |err| {
                self.gpa.free(name);
                return err;
            };
        }

        std.mem.sort([]u8, names.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        return names.toOwnedSlice(self.gpa);
    }

    /// One directory entry; a read error is logged and ends the scan.
    fn nextEntry(
        iterator: *std.Io.Dir.Iterator,
        io: Io,
        dir_path: []const u8,
        self: *Host,
    ) !?std.Io.Dir.Entry {
        return iterator.next(io) catch |err| switch (err) {
            else => {
                self.api.log.err("cannot read the plugin directory {s}: {s}", .{ dir_path, @errorName(err) });
                return null;
            },
        };
    }

    /// Opens one library, checks the ABI and runs its `init`.
    ///
    /// The library is loaded from a *private copy* of the file with a unique
    /// name (see [`openPrivate`]). Two reasons:
    ///
    /// * `reload-cmds` must pick up a rebuilt library, but the dynamic loader
    ///   returns the already mapped handle for a path it has seen (the
    ///   previous copy is still mapped — see [`openPrivate`]), so a rebuilt
    ///   plugin would silently keep running the old code;
    /// * the mapping must never be reused by a different plugin, which is what
    ///   makes the stale unwind info of std.debug dangerous.
    ///
    /// A library that fails to load stays mapped as well, for the same reason.
    fn loadPlugin(self: *Host, dir_path: []const u8, file_name: []const u8) void {
        const name = moduleName(file_name);
        const full_path = std.fs.path.join(self.gpa, &.{ dir_path, file_name }) catch {
            self.logLoadFailure(name, "out of memory");
            return;
        };
        defer self.gpa.free(full_path);

        var lib = self.openPrivate(full_path) catch |err| {
            self.logLoadFailureFmt(name, "cannot open the shared library: {s}", .{@errorName(err)});
            return;
        };

        if (lib.lookup(abi.VersionFn, abi.version_symbol)) |version_fn| {
            const version = version_fn();
            if (version < abi.oldest_abi_version or version > abi.ABI_VERSION) {
                self.logLoadFailureFmt(
                    name,
                    "unsupported plugin ABI version {d} (this build supports {d} to {d})",
                    .{ version, abi.oldest_abi_version, abi.ABI_VERSION },
                );
                return;
            }
        }

        const init_fn = lib.lookup(abi.InitFn, abi.init_symbol) orelse {
            self.logLoadFailureFmt(name, "the library does not export {s}", .{abi.init_symbol});
            return;
        };
        const unload_fn = lib.lookup(abi.UnloadFn, abi.unload_symbol);

        const plugin = self.beginPlugin(file_name, unload_fn) catch |err| {
            self.logLoadFailure(name, if (err == error.OutOfMemory) "out of memory" else "cannot initialize the plugin");
            return;
        };

        self.current_plugin = plugin;
        self.clearRegistrationError();
        const rc = init_fn(&self.abi_host, &self.abi_registrar);
        self.current_plugin = null;

        if (rc != 0) {
            // A refused registration during `init` is the usual reason the
            // plugin gives up; report it instead of the bare exit code.
            if (self.registration_error) |message| {
                self.logLoadFailure(plugin.module_name, message);
            } else {
                self.logLoadFailureFmt(plugin.module_name, "bubblesub_plugin_init returned {d}", .{rc});
            }
            self.clearRegistrationError();
            // `init` failed: it never finished loading, so its unload hook is
            // not called (Python only ran `on_unload` for loaded modules).
            plugin.freeData(self.gpa);
            return;
        }
        self.clearRegistrationError();

        self.plugins.append(self.gpa, plugin) catch |err| {
            self.logLoadFailure(plugin.module_name, if (err == error.OutOfMemory) "out of memory" else "cannot register the plugin");
            plugin.freeData(self.gpa);
        };
    }

    /// Allocates the plugin record and duplicates its names into the plugin's
    /// arena. On failure nothing is leaked.
    fn beginPlugin(
        self: *Host,
        file_name: []const u8,
        unload: ?abi.UnloadFn,
    ) Allocator.Error!*Plugin {
        const plugin = try self.gpa.create(Plugin);
        plugin.* = .{
            .arena = std.heap.ArenaAllocator.init(self.gpa),
            .unload = unload,
            .module_name = "",
        };
        errdefer {
            plugin.arena.deinit();
            self.gpa.destroy(plugin);
        }
        const alloc = plugin.arena.allocator();
        plugin.module_name = try alloc.dupe(u8, moduleName(file_name));
        return plugin;
    }

    /// `dlopen`s a private copy of `path` so every load of a plugin maps fresh
    /// code; see [`loadPlugin`]. The copy is a uniquely named temporary file
    /// next to the plugin (removed again right after `dlopen`, when the mapping
    /// keeps its own reference), because the dynamic loader returns the cached
    /// handle for a path it has already mapped.
    ///
    /// The returned library is never closed, not even by [`Host.destroy`]:
    /// std.debug caches the address range of every loaded module together
    /// with a pointer to its in-memory unwind tables, and only rescans the
    /// modules for an address outside every known range. Once a closed
    /// plugin's range is reused by another mapping, capturing a stack trace
    /// (which the debug allocator does on every allocation) unwinds with the
    /// stale tables and crashes.
    fn openPrivate(self: *Host, path: []const u8) !std.DynLib {
        const data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_plugin_size));
        defer self.gpa.free(data);

        const counter = blk: {
            const next = self.load_counter +% 1;
            self.load_counter = next;
            break :blk next;
        };
        const copy_path = try self.gpa.print("{s}.bubblesub-load-{d}-{d}", .{
            path,
            std.c.getpid(),
            counter,
        });
        defer self.gpa.free(copy_path);

        const copy = try std.Io.Dir.createFileAbsolute(self.io, copy_path, .{ .truncate = true });
        {
            var buffer: [16 * 1024]u8 = undefined;
            var writer = copy.writer(self.io, &buffer);
            writer.interface.writeAll(data) catch |err| {
                copy.close(self.io);
                std.Io.Dir.deleteFileAbsolute(self.io, copy_path) catch {};
                return err;
            };
            writer.interface.flush() catch |err| {
                copy.close(self.io);
                std.Io.Dir.deleteFileAbsolute(self.io, copy_path) catch {};
                return err;
            };
        }
        copy.close(self.io);

        const path_z = try self.gpa.dupeSentinel(u8, copy_path, 0);
        defer self.gpa.free(path_z);
        const lib = std.DynLib.openZ(path_z) catch |err| {
            std.Io.Dir.deleteFileAbsolute(self.io, copy_path) catch {};
            return err;
        };
        std.Io.Dir.deleteFileAbsolute(self.io, copy_path) catch {};
        return lib;
    }

    /// `problem loading module <name>:` followed by the reason, like the two
    /// `api.log.error` calls of `CommandApi._load_commands`.
    fn logLoadFailure(self: *Host, name: []const u8, message: []const u8) void {
        self.api.log.err("problem loading module {s}:", .{name});
        self.api.log.err("{s}", .{message});
    }

    /// [`logLoadFailure`] with a formatted reason.
    fn logLoadFailureFmt(self: *Host, name: []const u8, comptime format: []const u8, args: anytype) void {
        var buffer: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, format, args) catch blk: {
            break :blk "the reason is too long to report";
        };
        self.logLoadFailure(name, message);
    }

    // -- registration ------------------------------------------------------

    /// Registers the commands of every loaded plugin as user commands.
    fn registerCommands(self: *Host) Allocator.Error!void {
        for (self.plugins.items) |plugin| {
            for (plugin.commands.items) |plugin_command| {
                try self.api.cmd.register(&plugin_command.spec, .user);
            }
        }
    }

    fn setRegistrationError(self: *Host, comptime format: []const u8, args: anytype) Allocator.Error!void {
        if (self.registration_error != null) return;
        self.registration_error = try std.fmt.allocPrint(self.gpa, format, args);
    }

    fn clearRegistrationError(self: *Host) void {
        if (self.registration_error) |message| self.gpa.free(message);
        self.registration_error = null;
    }

    /// Invalid command/menu description: remembers why (first error wins) and
    /// reports it to the plugin.
    fn invalid(self: *Host, comptime format: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
        self.setRegistrationError(format, args) catch return error.OutOfMemory;
        return error.Invalid;
    }

    /// Builds the `api.Command` of one ABI description, copying every string
    /// and array into the plugin's arena.
    fn buildCommand(self: *Host, plugin: *Plugin, desc: *const abi.Command) error{ Invalid, OutOfMemory }!*PluginCommand {
        const alloc = plugin.arena.allocator();

        if (desc.name_count == 0) return self.invalid("a command has no names", .{});
        if (desc.run == null) return self.invalid("a command has no run callback", .{});
        if (desc.group_count > @as(usize, std.math.maxInt(u8)) + 1) {
            return self.invalid("a command declares too many argument groups", .{});
        }

        const names = try alloc.alloc([]const u8, desc.name_count);
        for (names, 0..) |*name, i| {
            const text = std.mem.span(desc.names[i]);
            if (text.len == 0) return self.invalid("command name #{d} is empty", .{i});
            name.* = try alloc.dupe(u8, text);
        }
        const primary = names[0];

        if (desc.group_count != 0 and desc.groups == null) {
            return self.invalid("command \"{s}\" declares argument groups but no array", .{primary});
        }
        const groups = try alloc.alloc(api.ArgGroup, desc.group_count);
        if (desc.groups) |source_groups| {
            for (groups, 0..) |*group, i| {
                group.* = .{ .required = source_groups[i].required != 0 };
            }
        }

        if (desc.arg_count != 0 and desc.args == null) {
            return self.invalid("command \"{s}\" declares arguments but no array", .{primary});
        }
        const args = try alloc.alloc(api.ArgSpec, desc.arg_count);
        for (args, 0..) |*arg, i| {
            const source = desc.args.?[i];
            const dest = std.mem.span(source.dest);
            if (dest.len == 0) {
                return self.invalid("argument #{d} of command \"{s}\" has an empty dest", .{ i, primary });
            }
            const action = abi.ArgAction.fromInt(source.action) orelse
                return self.invalid("argument \"{s}\" of command \"{s}\" has an unknown action {d}", .{ dest, primary, source.action });

            if (source.flag_count != 0 and source.flags == null) {
                return self.invalid("argument \"{s}\" of command \"{s}\" declares flags but no array", .{ dest, primary });
            }
            var flags: []const []const u8 = &.{};
            if (source.flag_count != 0) {
                const copy = try alloc.alloc([]const u8, source.flag_count);
                for (copy, 0..) |*flag, j| {
                    const text = std.mem.span(source.flags.?[j]);
                    if (text.len == 0) {
                        return self.invalid("argument \"{s}\" of command \"{s}\" has an empty flag", .{ dest, primary });
                    }
                    flag.* = try alloc.dupe(u8, text);
                }
                flags = copy;
            }

            if (source.choice_count != 0 and source.choices == null) {
                return self.invalid("argument \"{s}\" of command \"{s}\" declares choices but no array", .{ dest, primary });
            }
            var choices: []const []const u8 = &.{};
            if (source.choice_count != 0) {
                const copy = try alloc.alloc([]const u8, source.choice_count);
                for (copy, 0..) |*choice, j| {
                    choice.* = try alloc.dupe(u8, std.mem.span(source.choices.?[j]));
                }
                choices = copy;
            }

            if (source.group >= 0 and @as(usize, @intCast(source.group)) >= groups.len) {
                return self.invalid("argument \"{s}\" of command \"{s}\" belongs to unknown group {d}", .{ dest, primary, source.group });
            }

            arg.* = .{
                .dest = try alloc.dupe(u8, dest),
                .flags = flags,
                .action = mapArgAction(action),
                .const_value = try alloc.dupe(u8, if (source.const_value) |text| std.mem.span(text) else ""),
                .default = if (source.default_value) |text| try alloc.dupe(u8, std.mem.span(text)) else null,
                .required = source.required != 0,
                .optional_positional = source.optional_positional != 0,
                .choices = choices,
                .metavar = if (source.metavar) |text| try alloc.dupe(u8, std.mem.span(text)) else null,
                .help = try alloc.dupe(u8, if (source.help) |text| std.mem.span(text) else ""),
                .group = if (source.group >= 0) @intCast(source.group) else null,
            };
        }

        const plugin_command = try alloc.create(PluginCommand);
        plugin_command.* = .{
            .host = self,
            .run_fn = desc.run.?,
            .is_enabled_fn = desc.is_enabled,
            .spec = .{
                .names = names,
                .help_text = try alloc.dupe(u8, if (desc.help_text) |text| std.mem.span(text) else ""),
                .help_text_extra = try alloc.dupe(u8, if (desc.help_text_extra) |text| std.mem.span(text) else ""),
                .silent = desc.silent != 0,
                .args = args,
                .groups = groups,
                .isEnabled = if (desc.is_enabled != null) isEnabledThunk else null,
                .run = runThunk,
            },
        };
        try plugin.commands.append(alloc, plugin_command);
        return plugin_command;
    }

    // -- menu --------------------------------------------------------------

    /// Frees the menu tree and starts a new empty one.
    fn clearMenu(self: *Host) void {
        for (self.root.children.items) |*child| freeMenuItem(self.gpa, child);
        self.root.children.deinit(self.gpa);
        self.root.children = .empty;
    }

    /// Appends the menu entries of every loaded plugin to the root, then sorts
    /// the top level by label (`get_plugin_menu_items` sorts the same way).
    fn rebuildMenu(self: *Host) Allocator.Error!void {
        self.clearMenu();
        for (self.plugins.items) |plugin| {
            for (plugin.menu_decls.items) |decl| {
                try attachMenuItem(self.gpa, &self.root, decl.path, decl.cmdline);
            }
        }
        std.mem.sort(cfg.MenuItem, self.root.children.items, {}, menuItemLessThan);
    }

    // -- host call arenas --------------------------------------------------

    /// Starts a host call: the returned arena is reset for this call, while
    /// the one used by the previous call stays intact, so a plugin may pass a
    /// string it just received to the next host call.
    fn beginCall(self: *Host) Allocator {
        self.call_index = (self.call_index + 1) % 2;
        const arena = &self.call_arenas[self.call_index];
        _ = arena.reset(.retain_capacity);
        return arena.allocator();
    }

    /// A NUL-terminated copy of `text` for a plugin, valid until the next host
    /// calls.
    fn callDupeZ(self: *Host, text: []const u8) Allocator.Error![*:0]const u8 {
        const copy = try self.call_arenas[self.call_index].allocator().dupeSentinel(u8, text, 0);
        return copy.ptr;
    }
};

// ---------------------------------------------------------------------------
// Process-wide host (for the menu builder)
// ---------------------------------------------------------------------------

var current: ?*Host = null;

/// Registers `host` as the process-wide one ([`create`] does it).
pub fn setCurrent(host: ?*Host) void {
    current = host;
}

/// The plugin menu entries of the running program; empty when no host exists.
pub fn currentMenuItems() []const cfg.MenuItem {
    const host = current orelse return &.{};
    return host.menuItems();
}

/// The process-wide host, for tests and diagnostics.
pub fn currentHost() ?*Host {
    return current;
}

// ---------------------------------------------------------------------------
// Command callbacks
// ---------------------------------------------------------------------------

/// `Command.run` of a plugin command: hands the run over to the plugin and
/// maps its result to the error the command runner understands.
///
/// The host tracks the nesting depth so a `reload-cmds` from inside the plugin
/// (directly, or through `hostRunCmdline`) never unloads the library whose code
/// is executing; see [`Host.reload`].
fn runThunk(ctx: *api.Context) anyerror!void {
    const plugin_command: *const PluginCommand = @fieldParentPtr("spec", ctx.command);
    const host = plugin_command.host;
    host.plugin_call_depth += 1;
    defer host.plugin_call_depth -= 1;
    const result = plugin_command.run_fn(&plugin_command.host.abi_host, ctx);
    return switch (abi.RunResult.fromInt(result)) {
        .ok => {},
        .err => error.CommandError,
        .canceled => error.CommandCanceled,
        .unavailable => error.CommandUnavailable,
    };
}

/// `Command.is_enabled` of a plugin command.
fn isEnabledThunk(ctx: *api.Context) bool {
    const plugin_command: *const PluginCommand = @fieldParentPtr("spec", ctx.command);
    const is_enabled = plugin_command.is_enabled_fn orelse return true;
    const host = plugin_command.host;
    // An `is_enabled` hook is plugin code too: it must not outlive a reload
    // triggered from within it either.
    host.plugin_call_depth += 1;
    defer host.plugin_call_depth -= 1;
    return is_enabled(&plugin_command.host.abi_host, ctx) != 0;
}

// ---------------------------------------------------------------------------
// Host callbacks
// ---------------------------------------------------------------------------

fn castHost(ctx: ?*anyopaque) *Host {
    return @ptrCast(@alignCast(ctx.?));
}

/// The host owning the command context (`cmd_ctx` always comes from a plugin
/// command's callback, so the context is a `PluginCommand`).
fn hostOfCommand(cmd_ctx: ?*anyopaque) *Host {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    const plugin_command: *const PluginCommand = @fieldParentPtr("spec", ctx.command);
    return plugin_command.host;
}

fn mapLogLevel(level: abi.LogLevel) api.LogLevel {
    return switch (level) {
        .err => .err,
        .warning => .warning,
        .info => .info,
        .debug => .debug,
        .cmd_echo => .cmd_echo,
    };
}

fn mapArgAction(action: abi.ArgAction) api.ArgAction {
    return switch (action) {
        .store => .store,
        .store_true => .store_true,
        .store_false => .store_false,
        .store_const => .store_const,
    };
}

fn hostLog(ctx: ?*anyopaque, level: c_int, text: [*:0]const u8) callconv(.c) void {
    const self = castHost(ctx);
    _ = self.beginCall();
    const mapped = abi.LogLevel.fromInt(level) orelse blk: {
        self.api.log.err("a plugin logged a message with an unknown level {d}", .{level});
        break :blk abi.LogLevel.err;
    };
    self.api.log.log(mapLogLevel(mapped), std.mem.span(text));
}

fn hostRunCmdline(ctx: ?*anyopaque, text: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const command_api = &self.api.cmd;
    const ok = command_api.runCmdlineSync(std.mem.span(text)) catch {
        if (command_api.lastMessage().len > 0) self.api.log.err("{s}", .{command_api.lastMessage()});
        return -1;
    };
    return if (ok) 0 else -1;
}

fn hostEventCount(ctx: ?*anyopaque) callconv(.c) usize {
    const self = castHost(ctx);
    return self.api.subs.events().len();
}

fn hostEventGet(ctx: ?*anyopaque, index: usize, out: *abi.Event) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const events = self.api.subs.events();
    if (index >= events.len()) return -1;
    const event = events.get(index);
    out.* = .{
        .start = event.start,
        .end = event.end,
        .style_name = self.callDupeZ(event.style_name) catch return -1,
        .actor = self.callDupeZ(event.actor) catch return -1,
        .text = self.callDupeZ(event.text) catch return -1,
        .note = self.callDupeZ(event.note) catch return -1,
        .effect = self.callDupeZ(event.effect) catch return -1,
        .layer = event.layer,
        .margin_left = event.margin_left,
        .margin_right = event.margin_right,
        .margin_vertical = event.margin_vertical,
        .is_comment = @intFromBool(event.is_comment),
    };
    return 0;
}

const TextField = enum { text, note, actor, style, effect };

fn setPluginEventText(self: *Host, index: usize, text: []const u8, field: TextField) c_int {
    const events = self.api.subs.events();
    if (index >= events.len()) return -1;
    const event = events.get(index);
    (switch (field) {
        .text => event.setText(text),
        .note => event.setNote(text),
        .actor => event.setActor(text),
        .style => event.setStyleName(text),
        .effect => event.setEffect(text),
    }) catch return -1;
    return 0;
}

fn hostEventSetText(ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    return setPluginEventText(self, index, std.mem.span(text), .text);
}

fn hostEventSetNote(ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    return setPluginEventText(self, index, std.mem.span(text), .note);
}

fn hostEventSetActor(ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    return setPluginEventText(self, index, std.mem.span(text), .actor);
}

fn hostEventSetStyle(ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    return setPluginEventText(self, index, std.mem.span(text), .style);
}

fn hostEventSetEffect(ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    return setPluginEventText(self, index, std.mem.span(text), .effect);
}

fn hostEventSetTimes(ctx: ?*anyopaque, index: usize, start: i64, end: i64) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const events = self.api.subs.events();
    if (index >= events.len()) return -1;
    const event = events.get(index);
    event.setStart(start);
    event.setEnd(end);
    return 0;
}

fn hostEventSetLayer(ctx: ?*anyopaque, index: usize, layer: i32) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const events = self.api.subs.events();
    if (index >= events.len()) return -1;
    events.get(index).setLayer(layer);
    return 0;
}

fn hostEventSetMargins(ctx: ?*anyopaque, index: usize, left: i32, right: i32, vertical: i32) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const events = self.api.subs.events();
    if (index >= events.len()) return -1;
    const event = events.get(index);
    event.setMarginLeft(left);
    event.setMarginRight(right);
    event.setMarginVertical(vertical);
    return 0;
}

fn hostEventSetComment(ctx: ?*anyopaque, index: usize, is_comment: c_int) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const events = self.api.subs.events();
    if (index >= events.len()) return -1;
    events.get(index).setComment(is_comment != 0);
    return 0;
}

fn hostEventInsert(ctx: ?*anyopaque, index: usize, source: *const abi.Event) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const event = ass.Event.create(self.api.gpa, .{
        .start = source.start,
        .end = source.end,
        .style_name = std.mem.span(source.style_name),
        .actor = std.mem.span(source.actor),
        .text = std.mem.span(source.text),
        .note = std.mem.span(source.note),
        .effect = std.mem.span(source.effect),
        .layer = source.layer,
        .margin_left = source.margin_left,
        .margin_right = source.margin_right,
        .margin_vertical = source.margin_vertical,
        .is_comment = source.is_comment != 0,
    }) catch return -1;
    const events = self.api.subs.events();
    events.insertDetached(@min(index, events.len()), &.{event}) catch {
        event.destroy();
        return -1;
    };
    return 0;
}

fn hostEventRemove(ctx: ?*anyopaque, index: usize, count: usize) callconv(.c) void {
    const self = castHost(ctx);
    _ = self.beginCall();
    self.api.subs.events().remove(index, count);
}

fn hostSelectionCount(ctx: ?*anyopaque) callconv(.c) usize {
    const self = castHost(ctx);
    return self.api.subs.selectedIndexes().len;
}

fn hostSelectionGet(ctx: ?*anyopaque, buf: ?[*]usize, cap: usize) callconv(.c) usize {
    const self = castHost(ctx);
    const selection = self.api.subs.selectedIndexes();
    const count = @min(selection.len, cap);
    if (buf) |out| {
        if (count > 0) @memcpy(out[0..count], selection[0..count]);
    }
    return selection.len;
}

fn hostSelectionSet(ctx: ?*anyopaque, indexes: ?[*]const usize, count: usize) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    if (count != 0 and indexes == null) return -1;
    const values: []const usize = if (count == 0) &.{} else indexes.?[0..count];
    self.api.subs.setSelectedIndexes(values) catch return -1;
    return 0;
}

fn hostUndoPush(ctx: ?*anyopaque) callconv(.c) c_int {
    const self = castHost(ctx);
    return if (self.api.undo.push()) 1 else 0;
}

fn hostCurrentPts(ctx: ?*anyopaque) callconv(.c) i64 {
    const self = castHost(ctx);
    return self.api.playback.currentPts();
}

fn hostAudioSelection(ctx: ?*anyopaque, start: ?*i64, end: ?*i64) callconv(.c) c_int {
    const self = castHost(ctx);
    const view = &self.api.audio_view;
    if (start) |out| out.* = view.selection_start;
    if (end) |out| out.* = view.selection_end;
    return if (view.selectionSize() > 0) 0 else -1;
}

fn hostDefaultStyleName(ctx: ?*anyopaque) callconv(.c) [*:0]const u8 {
    const self = castHost(ctx);
    _ = self.beginCall();
    return self.callDupeZ(self.api.subs.defaultStyleName()) catch fallback_style_name.ptr;
}

/// Answer of `default_style_name` when the copy cannot be made.
const fallback_style_name: [:0]const u8 = "Default";

fn hostEvalSubtitles(cmd_ctx: ?*anyopaque, expr: [*:0]const u8, buf: ?[*]usize, cap: usize) callconv(.c) isize {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    var selection = SubtitlesSelection.init(ctx.api, std.mem.span(expr));
    const indexes = selection.getIndexes(ctx.arena) catch return -1;
    const count = @min(indexes.len, cap);
    if (buf) |out| {
        if (count > 0) @memcpy(out[0..count], indexes[0..count]);
    }
    return @intCast(indexes.len);
}

fn hostEvalPts(cmd_ctx: ?*anyopaque, expr: [*:0]const u8, has_origin: c_int, origin: i64, out: ?*i64) callconv(.c) c_int {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    var pts = Pts.init(ctx.api, std.mem.span(expr));
    const value = pts.get(ctx.arena, if (has_origin != 0) origin else null, false) catch return -1;
    if (out) |slot| slot.* = value;
    return 0;
}

fn hostArgStr(cmd_ctx: ?*anyopaque, dest: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    const value = ctx.str(std.mem.span(dest)) orelse return null;
    const host = hostOfCommand(cmd_ctx);
    _ = host.beginCall();
    return host.callDupeZ(value) catch null;
}

fn hostArgFlag(cmd_ctx: ?*anyopaque, dest: [*:0]const u8) callconv(.c) c_int {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    return if (ctx.flag(std.mem.span(dest))) 1 else 0;
}

fn hostFail(cmd_ctx: ?*anyopaque, message: [*:0]const u8) callconv(.c) void {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    // Same as `Context.fail`, without its error return: the plugin reports
    // the message separately from the result it returns.
    ctx.message = std.fmt.allocPrint(ctx.arena, "{s}", .{std.mem.span(message)}) catch
        @as([]const u8, "out of memory");
}

/// `set_result`: the fields of a JSON object become the command's result.
fn hostSetResult(cmd_ctx: ?*anyopaque, json: [*:0]const u8) callconv(.c) c_int {
    const ctx: *api.Context = @ptrCast(@alignCast(cmd_ctx.?));
    const value = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, std.mem.span(json), .{}) catch |err| switch (err) {
        error.OutOfMemory => return -2,
        else => return -1,
    };
    if (value != .object) return -1;
    const js = ctx.out() catch return -2;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        js.objectField(entry.key_ptr.*) catch return -2;
        js.write(entry.value_ptr.*) catch return -2;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Registrar callbacks
// ---------------------------------------------------------------------------

fn hostAddCommand(ctx: ?*anyopaque, desc: *const abi.Command) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const plugin = self.current_plugin orelse {
        self.setRegistrationError("a command was added outside plugin initialization", .{}) catch return -2;
        return -1;
    };
    _ = self.buildCommand(plugin, desc) catch |err| switch (err) {
        error.Invalid => return -1,
        error.OutOfMemory => return -2,
    };
    return 0;
}

fn hostAddMenuItem(ctx: ?*anyopaque, path: [*:0]const u8, cmdline: [*:0]const u8) callconv(.c) c_int {
    const self = castHost(ctx);
    _ = self.beginCall();
    const plugin = self.current_plugin orelse {
        self.setRegistrationError("a menu item was added outside plugin initialization", .{}) catch return -2;
        return -1;
    };
    const path_text = std.mem.span(path);
    if (!isValidMenuPath(path_text)) {
        self.setRegistrationError("invalid menu path \"{s}\"", .{path_text}) catch return -2;
        return -1;
    }
    const alloc = plugin.arena.allocator();
    const decl: MenuDecl = .{
        .path = alloc.dupe(u8, path_text) catch return -2,
        .cmdline = alloc.dupe(u8, std.mem.span(cmdline)) catch return -2,
    };
    plugin.menu_decls.append(alloc, decl) catch return -2;
    return 0;
}

// ---------------------------------------------------------------------------
// Files and menu paths
// ---------------------------------------------------------------------------

/// Whether `file_name` looks like a plugin (`<something>` + `abi.file_suffix`).
fn isPluginFile(file_name: []const u8) bool {
    if (file_name.len <= abi.file_suffix.len) return false;
    return std.mem.endsWith(u8, file_name, abi.file_suffix);
}

/// `swap.so` (`swap.dylib` on macOS) → `swap` (the name used in log messages,
/// like the Python module name).
fn moduleName(file_name: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, file_name, abi.file_suffix)) return file_name;
    return file_name[0 .. file_name.len - abi.file_suffix.len];
}

/// A menu path is one or more `/`-separated segments; the last one names the
/// item (or is `-` for a separator), the others are submenus.
fn isValidMenuPath(path: []const u8) bool {
    if (path.len == 0) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    var count: usize = 0;
    while (it.next()) |segment| {
        count += 1;
        if (segment.len == 0) return false;
        const is_last = it.peek() == null;
        if (std.mem.eql(u8, segment, "-") and !is_last) return false;
    }
    return count > 0;
}

/// Inserts `path` into the menu tree, reusing existing submenus with the same
/// label (so two plugins can extend the same submenu).
fn attachMenuItem(gpa: Allocator, root: *cfg.MenuItem, path: []const u8, cmdline: []const u8) Allocator.Error!void {
    var segments: std.ArrayListUnmanaged([]const u8) = .empty;
    defer segments.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| try segments.append(gpa, segment);
    std.debug.assert(segments.items.len > 0);

    var node = root;
    for (segments.items[0 .. segments.items.len - 1]) |label| {
        var found: ?*cfg.MenuItem = null;
        for (node.children.items) |*child| {
            if (child.type != .submenu) continue;
            const child_label = child.label orelse continue;
            if (std.mem.eql(u8, child_label, label)) {
                found = child;
                break;
            }
        }
        if (found == null) {
            try node.children.append(gpa, .{
                .type = .submenu,
                .label = try gpa.dupe(u8, label),
            });
            found = &node.children.items[node.children.items.len - 1];
        }
        node = found.?;
    }

    const last = segments.items[segments.items.len - 1];
    if (std.mem.eql(u8, last, "-")) {
        try node.children.append(gpa, .separator());
    } else {
        try node.children.append(gpa, .{
            .type = .command,
            .label = try gpa.dupe(u8, last),
            .cmdline = try gpa.dupe(u8, cmdline),
        });
    }
}

/// Frees a menu item and its children (labels and command lines included).
fn freeMenuItem(gpa: Allocator, item: *cfg.MenuItem) void {
    for (item.children.items) |*child| freeMenuItem(gpa, child);
    item.children.deinit(gpa);
    item.children = .empty;
    if (item.label) |label| gpa.free(label);
    item.label = null;
    if (item.cmdline) |text| gpa.free(text);
    item.cmdline = null;
}

/// Ordering of the top-level plugin menu entries: by label with the `&`
/// mnemonics removed, like the `key=lambda item: item.name.replace("&", "")`
/// of `get_plugin_menu_items`.
fn menuItemLessThan(_: void, a: cfg.MenuItem, b: cfg.MenuItem) bool {
    return compareStripped(a.label orelse "", b.label orelse "") == .lt;
}

fn compareStripped(a: []const u8, b: []const u8) std.math.Order {
    var ai: usize = 0;
    var bi: usize = 0;
    while (true) {
        while (ai < a.len and a[ai] == '&') ai += 1;
        while (bi < b.len and b[bi] == '&') bi += 1;
        if (ai == a.len or bi == b.len) {
            if (ai == a.len and bi == b.len) return .eq;
            return if (ai == a.len) .lt else .gt;
        }
        if (a[ai] != b[bi]) return std.math.order(a[ai], b[bi]);
        ai += 1;
        bi += 1;
    }
}

const testing = std.testing;

test "plugin files are recognised by their suffix" {
    const sfx = abi.file_suffix;
    try testing.expect(isPluginFile("swap" ++ sfx));
    try testing.expect(isPluginFile("a-b" ++ sfx));
    try testing.expect(!isPluginFile(sfx));
    try testing.expect(!isPluginFile("swap.py"));
    try testing.expect(!isPluginFile("swap" ++ sfx ++ ".bak"));
}

test "module names drop the shared library suffix" {
    try testing.expectEqualStrings("swap", moduleName("swap" ++ abi.file_suffix));
    try testing.expectEqualStrings("my-plugin", moduleName("my-plugin" ++ abi.file_suffix));
    try testing.expectEqualStrings("notes.txt", moduleName("notes.txt"));
}

test "menu paths: segments, separators and the last item" {
    try testing.expect(isValidMenuPath("&Tools"));
    try testing.expect(isValidMenuPath("&Tools/&Swap"));
    try testing.expect(isValidMenuPath("&Tools/-"));
    try testing.expect(isValidMenuPath("&Tools/&Swap/Swap all"));
    try testing.expect(!isValidMenuPath(""));
    try testing.expect(!isValidMenuPath("/&Tools"));
    try testing.expect(!isValidMenuPath("&Tools/"));
    try testing.expect(!isValidMenuPath("&Tools//&Swap"));
    try testing.expect(!isValidMenuPath("-/&Swap"));
}

test "labels are compared without mnemonics" {
    try testing.expectEqual(std.math.Order.eq, compareStripped("&Swap", "Swap"));
    try testing.expectEqual(std.math.Order.lt, compareStripped("&Apple", "&Banana"));
    try testing.expectEqual(std.math.Order.gt, compareStripped("Banana", "&Apple"));
    try testing.expectEqual(std.math.Order.lt, compareStripped("", "&Apple"));
    try testing.expectEqual(std.math.Order.lt, compareStripped("App", "Apple"));
}

test "menu items attach into shared submenus" {
    var root: cfg.MenuItem = .{ .type = .submenu };
    defer freeMenuItem(testing.allocator, &root);

    try attachMenuItem(testing.allocator, &root, "&Tools/&Swap", "swap one");
    try attachMenuItem(testing.allocator, &root, "&Tools/-", "");
    try attachMenuItem(testing.allocator, &root, "&Tools/&Restore", "swap two");
    try attachMenuItem(testing.allocator, &root, "&Other", "other");

    try testing.expectEqual(@as(usize, 2), root.children.items.len);
    const tools = root.children.items[0];
    try testing.expectEqualStrings("&Tools", tools.label.?);
    try testing.expectEqual(@as(usize, 3), tools.children.items.len);
    try testing.expectEqualStrings("&Swap", tools.children.items[0].label.?);
    try testing.expectEqualStrings("swap one", tools.children.items[0].cmdline.?);
    try testing.expectEqual(cfg.MenuItemType.separator, tools.children.items[1].type);
    try testing.expectEqualStrings("&Restore", tools.children.items[2].label.?);
}

test "menu items sort by label without mnemonics" {
    var root: cfg.MenuItem = .{ .type = .submenu };
    defer freeMenuItem(testing.allocator, &root);

    try attachMenuItem(testing.allocator, &root, "&Zebra", "z");
    try attachMenuItem(testing.allocator, &root, "&Apple", "a");
    try attachMenuItem(testing.allocator, &root, "-", "");
    std.mem.sort(cfg.MenuItem, root.children.items, {}, menuItemLessThan);

    try testing.expectEqualStrings("", root.children.items[0].label orelse "");
    try testing.expectEqualStrings("&Apple", root.children.items[1].label.?);
    try testing.expectEqualStrings("&Zebra", root.children.items[2].label.?);
}
