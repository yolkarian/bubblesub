//! Plugin loader and registry: the replacement of `pluginbase` + the plugin
//! halves of `api/cmd.py` (`_load_commands`, `_load_module`,
//! `_unload_commands`, `get_plugin_menu_items`).
//!
//! Python plugins were `.py` modules in `$XDG_CONFIG_HOME/bubblesub/scripts`.
//! The plugins of this port are Lua 5.5 scripts (`*.lua`) in the same
//! directory. Each script runs in a Lua state of its own and declares its
//! commands and menu entries while it loads, through the `bubblesub` table
//! (see `library.zig` and `docs/content/plugins.smd`).
//!
//! Sandbox: the scripts get the language and its pure libraries (`string`,
//! `table`, `math`, `utf8`, `coroutine`) and the editor API, nothing else —
//! no `io`, `os`, `package`/`require` or `debug`; `dofile`/`loadfile` are
//! gone and `load` only accepts source text. Each state has a memory budget,
//! and Lua code that runs longer than the timeout (default 5 s; time spent in
//! dialogs and in the commands a script runs does not count) is stopped with
//! an error, so a runaway script cannot freeze the editor.
//!
//! [`Host.reload`] rescans the directory, sorted by file name, and replaces
//! the previously loaded scripts: their commands leave the registry, their
//! states are closed and the "Plugins" menu is rebuilt. A script that fails
//! to load (unreadable, syntax error, error while running its body, invalid
//! declaration) is reported with the two log lines the Python loader used:
//!
//! ```text
//! problem loading module <module name>:
//! <reason>
//! ```
//!
//! and never aborts the scan: the remaining scripts still load, and nothing
//! the failed script declared is registered.
//!
//! Every command runs as one undo step, including the commands it runs
//! through `bubblesub.run`.
//!
//! The current host is also reachable process-wide ([`currentMenuItems`]) for
//! the menu builder: there is exactly one plugin host per program run, the way
//! there was exactly one `CommandApi`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cfg = @import("cfg");
const api = @import("api");

const lua = @import("lua.zig");
const library = @import("library.zig");
const c = lua.c;
const State = lua.State;

/// Directory inside the configuration root the plugins are loaded from
/// (`Config.root_dir / "scripts"` in the Python code).
pub const scripts_dir_name = "scripts";

/// Suffix of the plugin files.
pub const script_suffix = ".lua";

/// Largest script accepted.
const max_script_size: usize = 16 * 1024 * 1024;

/// Options of [`Host.create`].
pub const Options = struct {
    /// Directory scanned for `*.lua` files instead of
    /// `<configuration root>/scripts`. Tests point this at a temporary
    /// directory.
    scripts_dir: ?[]const u8 = null,
    /// Longest a script may run Lua code in one go: its body at load time, a
    /// command, or an `enabled` check.
    timeout_ms: u32 = 5000,
    /// Memory budget of each script's Lua state.
    memory_limit: usize = 256 * 1024 * 1024,
};

/// Instructions between two looks at the clock.
pub const hook_interval = 10_000;

/// One command a script declared: the `api.Command` the registry holds plus
/// the Lua functions it runs (registry references of the script's state).
///
/// [`runThunk`] recovers it from `ctx.command` with `@fieldParentPtr`, so it
/// must not be copied after registration (it lives in the script's arena).
pub const Command = struct {
    script: *Script,
    run_ref: c_int,
    enabled_ref: ?c_int,
    spec: api.Command,
};

/// One menu entry a script asked for: a `/`-separated path plus the command
/// line it runs (empty for separators).
pub const MenuDecl = struct {
    path: []const u8,
    cmdline: []const u8,
};

/// One running `run` or `enabled` call of a script command.
pub const Run = struct {
    ctx: *api.Context,
    command: *const Command,
    /// `run` may change the subtitles; `enabled` may only look.
    mutable: bool,
    /// The run of the same script this one is nested in (a command started
    /// through `bubblesub.run`).
    outer: ?*Run,
};

/// One loaded script: its Lua state and everything it declared.
pub const Script = struct {
    host: *Host,
    state: *State,
    /// The state's allocator user data: must keep its address.
    memory: lua.Memory,
    /// Owns the declarations (commands, menu entries, names).
    arena: std.heap.ArenaAllocator,
    /// File name without `.lua`; used in log messages (Python module name).
    name: []const u8,
    commands: std.ArrayListUnmanaged(*Command) = .empty,
    menu: std.ArrayListUnmanaged(MenuDecl) = .empty,
    /// Whether the script body is running: commands and menu entries can only
    /// be declared then.
    loading: bool = false,
    /// The innermost running call of this script's commands.
    run: ?*Run = null,

    fn create(host: *Host, file_name: []const u8) Allocator.Error!*Script {
        const gpa = host.gpa;
        const self = try gpa.create(Script);
        errdefer gpa.destroy(self);
        self.* = .{
            .host = host,
            .state = undefined,
            .memory = .{ .gpa = gpa, .limit = host.memory_limit },
            .arena = .init(gpa),
            .name = "",
        };
        errdefer self.arena.deinit();
        self.name = try self.arena.allocator().dupe(u8, moduleName(file_name));
        self.state = lua.newState(&self.memory) orelse return error.OutOfMemory;
        return self;
    }

    fn destroy(self: *Script) void {
        const host = self.host;
        {
            // Closing runs the script's `__gc` finalizers: bound them too.
            const armed = host.enter();
            defer host.leave(armed);
            c.lua_close(self.state);
        }
        self.arena.deinit();
        host.gpa.destroy(self);
    }

    /// Prepares the state and runs the script body, which declares the
    /// commands. Logs the reason and returns `false` when anything fails.
    fn load(self: *Script, file_name: []const u8, source: []const u8) bool {
        const L = self.state;
        const host = self.host;
        const armed = host.enter();
        defer host.leave(armed);
        self.loading = true;
        defer self.loading = false;

        c.lua_pushcclosure(L, library.messageHandler, 0);
        c.lua_pushcclosure(L, library.open, 0);
        c.lua_pushlightuserdata(L, self);
        var rc = c.lua_pcallk(L, 1, 0, 1, 0, null);
        if (rc == c.LUA_OK) {
            // `@name` makes messages read `name.lua:3: …`.
            const chunk_name = std.fmt.allocPrintSentinel(self.arena.allocator(), "@{s}", .{file_name}, 0) catch {
                host.logLoadFailure(self.name, "out of memory");
                c.lua_settop(L, 0);
                return false;
            };
            // Text only: precompiled chunks can crash the VM.
            rc = c.luaL_loadbufferx(L, source.ptr, source.len, chunk_name.ptr, "t");
            if (rc == c.LUA_OK) rc = c.lua_pcallk(L, 0, 0, 1, 0, null);
        }
        defer c.lua_settop(L, 0);
        if (rc != c.LUA_OK) {
            host.logLoadFailure(self.name, lua.stringAt(L, -1) orelse "(error object is not a string)");
            return false;
        }
        return true;
    }

    /// Calls the function `ref` with a `ctx` for `run` (protected, with a
    /// traceback and the timeout). On success the function's first result is
    /// at the top of the stack and `base` is the stack size to restore.
    fn call(self: *Script, run: *Run, ref: c_int) union(enum) { ok: c_int, failed: library.Failure } {
        const L = self.state;
        const host = self.host;
        if (c.lua_checkstack(L, 4) == 0) {
            return .{ .failed = .{ .kind = .err, .message = "Lua stack overflow" } };
        }
        const armed = host.enter();
        defer host.leave(armed);
        self.run = run;
        defer self.run = run.outer;

        const base = c.lua_gettop(L);
        c.lua_pushcclosure(L, library.messageHandler, 0);
        c.lua_pushcclosure(L, library.callCommand, 0);
        c.lua_pushlightuserdata(L, run);
        c.lua_pushinteger(L, ref);
        if (c.lua_pcallk(L, 2, 1, base + 1, 0, null) == c.LUA_OK) return .{ .ok = base };
        const failure = library.readFailure(L, run.ctx.arena);
        c.lua_settop(L, base);
        return .{ .failed = failure };
    }
};

/// The plugin host: scans the directory, owns the loaded scripts, their
/// commands and the "Plugins" menu.
pub const Host = struct {
    gpa: Allocator,
    io: Io,
    api: *api.Api,
    /// Directory override given to [`create`]; `null` = derive from the
    /// configuration root on every reload (owned when set).
    scripts_dir: ?[]const u8 = null,
    timeout: Io.Duration,
    memory_limit: usize,
    scripts: std.ArrayListUnmanaged(*Script) = .empty,
    /// Whether a reload requested from inside a plugin call still has to run
    /// (see [`reload`]).
    reload_pending: bool = false,
    /// Whether a deferred reload is already queued with the dispatcher.
    reload_scheduled: bool = false,
    /// Set by [`destroy`]: a deferred reload that fires afterwards does
    /// nothing.
    destroyed: bool = false,
    /// Nesting depth of Lua execution; see [`reload`].
    call_depth: u32 = 0,
    /// When the outermost Lua call running now must have finished; `null`
    /// while no Lua code runs.
    deadline: ?Io.Timestamp = null,
    /// Root of the plugin menu; `children` are the entries the `!plugins!`
    /// placeholder expands to.
    root: cfg.MenuItem = .{ .type = .submenu },

    /// Creates the host and makes it the process-wide one. Loads nothing;
    /// call [`reload`] once the configuration is available.
    pub fn create(gpa: Allocator, io: Io, api_: *api.Api, options: Options) Allocator.Error!*Host {
        const self = try gpa.create(Host);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .api = api_,
            .timeout = .fromMilliseconds(options.timeout_ms),
            .memory_limit = options.memory_limit,
        };
        if (options.scripts_dir) |dir| self.scripts_dir = try gpa.dupe(u8, dir);
        setCurrent(self);
        return self;
    }

    /// Unloads every script and frees the host.
    pub fn destroy(self: *Host) void {
        self.destroyed = true;
        self.unloadAll();
        self.scripts.deinit(self.gpa);
        self.clearMenu();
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

    /// Number of successfully loaded scripts.
    pub fn pluginCount(self: *const Host) usize {
        return self.scripts.items.len;
    }

    /// Rescans the plugin directory: unloads the current scripts, loads the
    /// ones found (sorted by file name) and registers their commands and menu
    /// items. Errors are logged and never abort the scan.
    ///
    /// Calling this while Lua code is on the stack (`reload-cmds` through
    /// `bubblesub.run`) would close the state that is executing and free the
    /// `api.Command` the command runner is using. The rescan is therefore
    /// deferred to the dispatcher: it runs after the command line finished,
    /// when no Lua frame is live. The commands of the rest of a
    /// `runCmdlineSync` batch stay valid in the meantime.
    pub fn reload(self: *Host) void {
        if (self.call_depth > 0) {
            // Nothing was unloaded yet: the commands and menu entries of the
            // current scripts are still valid, so the registry (which
            // `reload-cmds` just emptied) is refilled from them right away and
            // the rest of the command line keeps working. The rescan itself —
            // the only part that closes Lua states — waits for the dispatcher.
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
        // Another plugin call may have started between the request and this
        // dispatch; defer again rather than closing a state on the stack.
        if (self.call_depth > 0) {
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
            const files = self.listScripts(path) catch {
                self.api.log.err("cannot list the plugins in {s}: out of memory", .{path});
                return;
            };
            defer {
                for (files) |name| self.gpa.free(name);
                self.gpa.free(files);
            }
            for (files) |name| self.loadScript(path, name);
        }

        self.registerCommands() catch |err| {
            self.api.log.err("problem registering the plugin commands: {s}", .{@errorName(err)});
        };
        self.rebuildMenu() catch |err| {
            self.api.log.err("problem building the plugin menu: {s}", .{@errorName(err)});
        };
    }

    /// Drops the user commands and the plugin menu, then closes the scripts.
    fn unloadAll(self: *Host) void {
        // The registry points into the scripts' arenas: empty it first.
        self.api.cmd.unregisterOrigin(.user);
        self.clearMenu();
        for (self.scripts.items) |script| script.destroy();
        self.scripts.clearRetainingCapacity();
    }

    // -- loading -----------------------------------------------------------

    /// `<config root>/scripts`, or the override; owned by the caller.
    fn scriptsPath(self: *Host) Allocator.Error!?[]u8 {
        if (self.scripts_dir) |dir| return try self.gpa.dupe(u8, dir);
        if (self.api.cfg.root_dir.len == 0) return null;
        return try std.fs.path.join(self.gpa, &.{ self.api.cfg.root_dir, scripts_dir_name });
    }

    /// File names of the scripts in `dir_path`, sorted. A missing directory
    /// means "no plugins" (the Python loader behaved the same way: an empty
    /// search path); any other failure is logged and treated as empty too.
    fn listScripts(self: *Host, dir_path: []const u8) Allocator.Error![][]u8 {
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
        while (iterator.next(self.io) catch |err| blk: {
            self.api.log.err("cannot read the plugin directory {s}: {s}", .{ dir_path, @errorName(err) });
            break :blk null;
        }) |entry| {
            if (entry.kind == .directory) continue;
            if (!isScriptFile(entry.name)) continue;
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

    /// Reads one script, runs it in a fresh state and keeps it when it loaded.
    fn loadScript(self: *Host, dir_path: []const u8, file_name: []const u8) void {
        const name = moduleName(file_name);
        const path = std.fs.path.join(self.gpa, &.{ dir_path, file_name }) catch {
            self.logLoadFailure(name, "out of memory");
            return;
        };
        defer self.gpa.free(path);
        const source = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_script_size)) catch |err| {
            self.logLoadFailureFmt(name, "cannot read {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        defer self.gpa.free(source);

        const script = Script.create(self, file_name) catch {
            self.logLoadFailure(name, "out of memory");
            return;
        };
        if (!script.load(file_name, source)) {
            script.destroy();
            return;
        }
        self.scripts.append(self.gpa, script) catch {
            self.logLoadFailure(name, "out of memory");
            script.destroy();
        };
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
        const message = std.fmt.bufPrint(&buffer, format, args) catch "the reason is too long to report";
        self.logLoadFailure(name, message);
    }

    // -- registration and menu ---------------------------------------------

    /// Registers the commands of every loaded script as user commands.
    fn registerCommands(self: *Host) Allocator.Error!void {
        for (self.scripts.items) |script| {
            for (script.commands.items) |command| {
                try self.api.cmd.register(&command.spec, .user);
            }
        }
    }

    /// Frees the menu tree and starts a new empty one.
    fn clearMenu(self: *Host) void {
        for (self.root.children.items) |*child| freeMenuItem(self.gpa, child);
        self.root.children.deinit(self.gpa);
        self.root.children = .empty;
    }

    /// Appends the menu entries of every loaded script to the root, then
    /// sorts the top level by label (`get_plugin_menu_items` sorts the same
    /// way).
    fn rebuildMenu(self: *Host) Allocator.Error!void {
        self.clearMenu();
        for (self.scripts.items) |script| {
            for (script.menu.items) |decl| {
                try attachMenuItem(self.gpa, &self.root, decl.path, decl.cmdline);
            }
        }
        std.mem.sort(cfg.MenuItem, self.root.children.items, {}, menuItemLessThan);
    }

    // -- timeout -------------------------------------------------------------

    /// Starts Lua execution; the outermost call arms the deadline. Returns
    /// whether this call armed it (pass it to [`leave`]).
    fn enter(self: *Host) bool {
        self.call_depth += 1;
        if (self.deadline != null) return false;
        self.deadline = Io.Timestamp.now(self.io, .awake).addDuration(self.timeout);
        return true;
    }

    fn leave(self: *Host, armed: bool) void {
        self.call_depth -= 1;
        if (armed) self.deadline = null;
    }

    /// Stops the timeout clock while the host does something that may take
    /// arbitrarily long without running Lua (a dialog, a command started
    /// through `bubblesub.run`). Pass the result to [`resumeClock`].
    pub fn pauseClock(self: *Host) ?Io.Timestamp {
        if (self.deadline == null) return null;
        return Io.Timestamp.now(self.io, .awake);
    }

    pub fn resumeClock(self: *Host, paused: ?Io.Timestamp) void {
        const start = paused orelse return;
        const deadline = &(self.deadline orelse return);
        deadline.* = deadline.addDuration(start.durationTo(Io.Timestamp.now(self.io, .awake)));
    }
};

/// Count hook of every state: stops Lua code that runs past the deadline.
pub fn hook(L_: ?*State, _: ?*c.lua_Debug) callconv(.c) void {
    const L = lua.state(L_);
    const host = library.scriptOf(L).host;
    const deadline = host.deadline orelse return;
    if (Io.Timestamp.now(host.io, .awake).nanoseconds < deadline.nanoseconds) {
        if (c.lua_gethookcount(L) != hook_interval) c.lua_sethook(L, hook, c.LUA_MASKCOUNT, hook_interval);
        return;
    }
    // From now on every instruction fails, so a `pcall` in the script cannot
    // swallow the error and keep looping.
    c.lua_sethook(L, hook, c.LUA_MASKCOUNT, 1);
    const seconds = @as(f64, @floatFromInt(host.timeout.nanoseconds)) / std.time.ns_per_s;
    lua.raiseAt(L, 0, "the plugin ran for longer than {d} s", .{seconds});
}

// ---------------------------------------------------------------------------
// Process-wide host (for the menu builder)
// ---------------------------------------------------------------------------

var current: ?*Host = null;

/// Registers `host` as the process-wide one ([`Host.create`] does it).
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

/// `Command.run` of a script command: calls its `run` function and maps the
/// way it ended to the error the command runner understands.
pub fn runThunk(ctx: *api.Context) anyerror!void {
    const command: *const Command = @fieldParentPtr("spec", ctx.command);
    const script = command.script;
    const undo = &ctx.api.undo;
    // One undo step for the whole command, including the commands it runs
    // through `bubblesub.run` (like a batch, see `control/runner.zig`); a
    // failing command keeps what it changed before failing, undoable.
    undo.suppressPushes();
    defer {
        undo.resumePushes();
        _ = undo.push();
    }

    var run: Run = .{ .ctx = ctx, .command = command, .mutable = true, .outer = script.run };
    switch (script.call(&run, command.run_ref)) {
        .ok => |base| {
            defer c.lua_settop(script.state, base);
            if (library.writeResult(script.state, -1, ctx)) |message| {
                ctx.message = message;
                return error.CommandError;
            }
        },
        .failed => |failure| {
            ctx.message = failure.message;
            return switch (failure.kind) {
                .err, .fail => error.CommandError,
                .unavailable => error.CommandUnavailable,
                .cancel => error.CommandCanceled,
            };
        },
    }
}

/// `Command.is_enabled` of a script command with an `enabled` function. An
/// error counts as "disabled" and is logged.
pub fn isEnabledThunk(ctx: *api.Context) bool {
    const command: *const Command = @fieldParentPtr("spec", ctx.command);
    const ref = command.enabled_ref orelse return true;
    const script = command.script;
    var run: Run = .{ .ctx = ctx, .command = command, .mutable = false, .outer = script.run };
    switch (script.call(&run, ref)) {
        .ok => |base| {
            defer c.lua_settop(script.state, base);
            return c.lua_toboolean(script.state, -1) != 0;
        },
        .failed => |failure| {
            if (failure.kind == .err) {
                ctx.api.log.err("problem checking whether {s} is enabled:", .{command.spec.names[0]});
                ctx.api.log.err("{s}", .{failure.message});
            }
            return false;
        },
    }
}

// ---------------------------------------------------------------------------
// Files and menu paths
// ---------------------------------------------------------------------------

/// Whether `file_name` looks like a plugin (`<something>.lua`).
fn isScriptFile(file_name: []const u8) bool {
    return file_name.len > script_suffix.len and std.mem.endsWith(u8, file_name, script_suffix);
}

/// `swap.lua` → `swap` (the name used in log messages, like the Python
/// module name).
fn moduleName(file_name: []const u8) []const u8 {
    if (!isScriptFile(file_name)) return file_name;
    return file_name[0 .. file_name.len - script_suffix.len];
}

/// A menu path is one or more `/`-separated segments; the last one names the
/// item (or is `-` for a separator), the others are submenus.
pub fn isValidMenuPath(path: []const u8) bool {
    if (path.len == 0) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0) return false;
        const is_last = it.peek() == null;
        if (std.mem.eql(u8, segment, "-") and !is_last) return false;
    }
    return true;
}

/// Inserts `path` into the menu tree, reusing existing submenus with the same
/// label (so two scripts can extend the same submenu).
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
    try testing.expect(isScriptFile("swap.lua"));
    try testing.expect(isScriptFile("a-b.lua"));
    try testing.expect(!isScriptFile(".lua"));
    try testing.expect(!isScriptFile("swap.py"));
    try testing.expect(!isScriptFile("swap.lua.bak"));
}

test "module names drop the suffix" {
    try testing.expectEqualStrings("swap", moduleName("swap.lua"));
    try testing.expectEqualStrings("my-plugin", moduleName("my-plugin.lua"));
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
