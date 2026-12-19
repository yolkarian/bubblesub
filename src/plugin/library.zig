//! The Lua side of the plugin API: the sandboxed standard library, the
//! `bubblesub` table and the `ctx` object handed to `run` and `enabled`.
//!
//! Every function here runs inside a protected call of the host
//! ([`host.Script`]), so it may raise; see `lua.zig` for the rule that keeps
//! Zig resources safe from Lua's `longjmp`.
//!
//! Indexes are 1-based on the Lua side (like Lua's own tables) and 0-based in
//! the Zig API; times are integer milliseconds; strings are UTF-8.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cmd_mod = @import("cmd");
const fmt = @import("fmt");
const util = @import("util");

const host = @import("host.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const Script = host.Script;
const Run = host.Run;
const Command = host.Command;

const ass = fmt.ass;
const regex = util.regex;
const SubtitlesSelection = cmd_mod.common.SubtitlesSelection;
const Pts = cmd_mod.common.Pts;

// Registry keys: the addresses are what matters.
var script_key: u8 = 0;
var ctx_meta_key: u8 = 0;
var failure_meta_key: u8 = 0;
var pattern_meta_key: u8 = 0;
/// Key of the hidden `Run` pointer inside a `ctx` table.
var run_key: u8 = 0;

/// The script owning the state `L`.
pub fn scriptOf(L: *State) *Script {
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &script_key);
    const script: *Script = @ptrCast(@alignCast(c.lua_touserdata(L, -1).?));
    lua.pop(L, 1);
    return script;
}

// ---------------------------------------------------------------------------
// State setup
// ---------------------------------------------------------------------------

/// Prepares a fresh state (protected call; argument 1 is the `*Script`): the
/// standard libraries without file, process, module or debug access, the
/// `bubblesub` table and the timeout hook.
pub fn open(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    c.lua_pushvalue(L, 1);
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &script_key);

    // `io`, `os`, `package` (and `require`) and `debug` are not even linked
    // in (see build.zig).
    const libraries = .{
        .{ "_G", c.luaopen_base },
        .{ "coroutine", c.luaopen_coroutine },
        .{ "table", c.luaopen_table },
        .{ "string", c.luaopen_string },
        .{ "math", c.luaopen_math },
        .{ "utf8", c.luaopen_utf8 },
    };
    inline for (libraries) |library| {
        c.luaL_requiref(L, library[0], library[1], 1);
        lua.pop(L, 1);
    }
    // The base library still reads files and accepts precompiled chunks,
    // which can crash the VM: like Aegisub, drop `dofile`/`loadfile`, and
    // make `load` text-only.
    c.lua_pushnil(L);
    c.lua_setglobal(L, "dofile");
    c.lua_pushnil(L);
    c.lua_setglobal(L, "loadfile");
    _ = c.lua_getglobal(L, "load");
    c.lua_pushcclosure(L, textLoad, 1);
    c.lua_setglobal(L, "load");
    // `print` writes to the log instead of the terminal.
    c.lua_pushcclosure(L, print, 0);
    c.lua_setglobal(L, "print");

    newLibrary(L, &ctx_methods);
    c.lua_createtable(L, 0, 1);
    c.lua_rotate(L, -2, 1);
    c.lua_setfield(L, -2, "__index");
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &ctx_meta_key);

    c.lua_createtable(L, 0, 1);
    c.lua_pushcclosure(L, failureToString, 0);
    c.lua_setfield(L, -2, "__tostring");
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &failure_meta_key);

    c.lua_createtable(L, 0, 1);
    c.lua_pushcclosure(L, patternGc, 0);
    c.lua_setfield(L, -2, "__gc");
    c.lua_rawsetp(L, c.LUA_REGISTRYINDEX, &pattern_meta_key);

    newLibrary(L, &bubblesub_functions);
    newLibrary(L, &event_functions);
    c.lua_setfield(L, -2, "events");
    newLibrary(L, &selection_functions);
    c.lua_setfield(L, -2, "selection");
    newLibrary(L, &re_functions);
    c.lua_setfield(L, -2, "re");
    c.lua_setglobal(L, "bubblesub");

    c.lua_sethook(L, host.hook, c.LUA_MASKCOUNT, host.hook_interval);
    return 0;
}

fn newLibrary(L: *State, comptime functions: []const c.luaL_Reg) void {
    c.lua_createtable(L, 0, functions.len - 1);
    c.luaL_setfuncs(L, functions.ptr, 0);
}

/// `load` with the mode forced to text.
fn textLoad(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    // Keep an explicit `env` (argument 4) only when it was given: `nil` would
    // make it the chunk's environment.
    const count = @max(c.lua_gettop(L), 3);
    c.lua_settop(L, count);
    _ = c.lua_pushstring(L, "t");
    c.lua_copy(L, -1, 3);
    lua.pop(L, 1);
    c.lua_pushvalue(L, c.lua_upvalueindex(1));
    c.lua_rotate(L, 1, 1);
    c.lua_callk(L, count, c.LUA_MULTRET, 0, null);
    return c.lua_gettop(L);
}

/// `print(...)`: the arguments, tab-separated, as one info log line.
fn print(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const count = c.lua_gettop(L);
    if (count == 0) {
        lua.pushString(L, "");
    } else {
        c.luaL_checkstack(L, 2 * count, "too many arguments to print");
        var i: c_int = 1;
        while (i <= count) : (i += 1) {
            if (i > 1) lua.pushString(L, "\t");
            _ = c.luaL_tolstring(L, i, null);
        }
        c.lua_concat(L, 2 * count - 1);
    }
    scriptOf(L).host.api.log.info("{s}", .{lua.stringAt(L, -1).?});
    return 0;
}

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

/// How a command ended when it did not succeed.
pub const FailureKind = enum(u8) {
    /// A Lua error (bug, timeout, …): the message carries a traceback.
    err,
    /// `ctx:fail(message)`: a user-facing error.
    fail,
    /// `ctx:unavailable(message)`: the command cannot run right now.
    unavailable,
    /// `ctx:cancel()`: the user backed out.
    cancel,
};

pub const Failure = struct {
    kind: FailureKind,
    message: []const u8,
};

/// Payload of the userdata `ctx:fail` and friends raise; the message is its
/// user value.
const FailureData = extern struct { kind: u8 };

/// Raises a failure object: a `ctx:fail`/`unavailable`/`cancel` that a
/// script's own `pcall` can catch (`tostring` gives the message), and that
/// the host tells apart from Lua errors.
fn raiseFailure(L: *State, kind: FailureKind, message: []const u8) noreturn {
    const data: *FailureData = @ptrCast(@alignCast(c.lua_newuserdatauv(L, @sizeOf(FailureData), 1).?));
    data.* = .{ .kind = @backingInt(kind) };
    lua.pushString(L, message);
    _ = c.lua_setiuservalue(L, -2, 1);
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &failure_meta_key);
    _ = c.lua_setmetatable(L, -2);
    _ = c.lua_error(L);
    unreachable;
}

/// The kind of the failure object at `index`, `null` for other values.
/// Allocates nothing, so it is safe outside protected calls.
fn failureKind(L: *State, index: c_int) ?FailureKind {
    if (c.lua_type(L, index) != c.LUA_TUSERDATA) return null;
    if (c.lua_getmetatable(L, index) == 0) return null;
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &failure_meta_key);
    const same = c.lua_rawequal(L, -1, -2) != 0;
    lua.pop(L, 2);
    if (!same) return null;
    const data: *const FailureData = @ptrCast(@alignCast(c.lua_touserdata(L, index).?));
    return std.enums.fromInt(FailureKind, data.kind) orelse .err;
}

fn failureToString(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    _ = c.lua_getiuservalue(L, 1, 1);
    return 1;
}

/// Message handler of every protected call: a traceback for Lua errors,
/// failure objects unchanged.
pub fn messageHandler(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    if (failureKind(L, 1) != null) return 1;
    const message = c.lua_tolstring(L, 1, null) orelse blk: {
        if (c.luaL_callmeta(L, 1, "__tostring") != 0 and c.lua_type(L, -1) == c.LUA_TSTRING) return 1;
        var buffer: [64]u8 = undefined;
        const type_name = std.mem.span(c.lua_typename(L, c.lua_type(L, 1)));
        lua.pushString(L, std.fmt.bufPrint(&buffer, "(error object is a {s} value)", .{type_name}) catch "(error)");
        break :blk c.lua_tolstring(L, -1, null);
    };
    c.luaL_traceback(L, L, message, 1);
    return 1;
}

/// Reads the error object a failed protected call left at the top of the
/// stack; the message is copied into `arena`. Allocates nothing in Lua.
pub fn readFailure(L: *State, arena: Allocator) Failure {
    if (failureKind(L, -1)) |kind| {
        _ = c.lua_getiuservalue(L, -1, 1);
        defer lua.pop(L, 1);
        return .{ .kind = kind, .message = dupeOrOom(arena, lua.stringAt(L, -1) orelse "") };
    }
    return .{ .kind = .err, .message = dupeOrOom(arena, lua.stringAt(L, -1) orelse "(error object is not a string)") };
}

fn dupeOrOom(arena: Allocator, text: []const u8) []const u8 {
    return arena.dupe(u8, text) catch "out of memory";
}

fn outOfMemory(L: *State) noreturn {
    lua.raise(L, "out of memory", .{});
}

// ---------------------------------------------------------------------------
// Running commands
// ---------------------------------------------------------------------------

/// Protected entry of a command run or `enabled` check: argument 1 is the
/// `*Run`, argument 2 the registry reference of the function. Builds `ctx`,
/// calls the function and returns its first result.
pub fn callCommand(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const run: *Run = @ptrCast(@alignCast(c.lua_touserdata(L, 1).?));
    const ref = c.lua_tointegerx(L, 2, null);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, ref);
    pushContext(L, run);
    c.lua_callk(L, 1, 1, 0, null);
    return 1;
}

/// `ctx`: `{ name = <primary name>, args = { <dest> = value } }` with the
/// methods of [`ctx_methods`]. Flags are booleans, `int`/`float` arguments
/// numbers, the rest strings; arguments that were not given are absent.
fn pushContext(L: *State, run: *Run) void {
    const spec = &run.command.spec;
    c.lua_createtable(L, 0, 3);
    lua.pushString(L, spec.names[0]);
    c.lua_setfield(L, -2, "name");

    const entries = if (run.ctx.args) |args| args.entries.items else &.{};
    c.lua_createtable(L, 0, @intCast(entries.len));
    for (entries) |entry| {
        switch (entry.value) {
            .none => continue,
            .boolean => |flag| c.lua_pushboolean(L, @intFromBool(flag)),
            .string => |text| {
                lua.pushString(L, text);
                // `lua_stringtonumber` (which needs the terminated copy just
                // pushed) pushes the number when the text is one; it then
                // replaces the string.
                if (isNumeric(spec, entry.dest) and c.lua_stringtonumber(L, c.lua_tolstring(L, -1, null)) != 0) {
                    c.lua_rotate(L, -2, 1);
                    lua.pop(L, 1);
                }
            },
        }
        lua.pushString(L, entry.dest);
        c.lua_rotate(L, -2, 1);
        c.lua_rawset(L, -3);
    }
    c.lua_setfield(L, -2, "args");

    c.lua_pushlightuserdata(L, run);
    c.lua_rawsetp(L, -2, &run_key);
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &ctx_meta_key);
    _ = c.lua_setmetatable(L, -2);
}

fn isNumeric(spec: *const api.Command, dest: []const u8) bool {
    for (spec.args) |arg| {
        if (std.mem.eql(u8, arg.dest, dest)) return arg.value_type == .int or arg.value_type == .float;
    }
    return false;
}

/// Maximum nesting of a command result.
const max_result_depth = 32;

/// Writes the table returned by `run` (at `index`) as the fields of the
/// command's JSON result; `nil` adds nothing. Uses raw accesses only (no
/// metamethods, no allocation in Lua), so it is safe outside protected
/// calls. Returns an error message for values JSON cannot hold.
pub fn writeResult(L: *State, index: c_int, ctx: *api.Context) ?[]const u8 {
    const type_ = c.lua_type(L, index);
    if (type_ == c.LUA_TNIL) return null;
    if (type_ != c.LUA_TTABLE) return "run must return nil or a table";
    if (c.lua_checkstack(L, 3 * max_result_depth) == 0) return "out of Lua stack";
    const js = ctx.out() catch return "out of memory";
    const absolute = c.lua_absindex(L, index);
    if (isArray(L, absolute)) return "the result must be a table with string keys, not an array";
    return writeFields(L, absolute, js, ctx.arena, 0);
}

const WriteError = error{ WriteFailed, OutOfMemory };

/// The fields of the object at `index`, sorted by key (Lua tables have no
/// order; the output should be stable).
fn writeFields(L: *State, index: c_int, js: *std.json.Stringify, arena: Allocator, depth: usize) ?[]const u8 {
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    c.lua_pushnil(L);
    while (c.lua_next(L, index) != 0) {
        lua.pop(L, 1);
        const key = lua.stringAt(L, -1) orelse {
            lua.pop(L, 1);
            return "result tables need string keys (or must be arrays)";
        };
        keys.append(arena, key) catch {
            lua.pop(L, 1);
            return "out of memory";
        };
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    // The key strings stay alive: the table still references them.
    for (keys.items) |key| {
        js.objectField(key) catch return "out of memory";
        lua.pushString(L, key);
        _ = c.lua_rawget(L, index);
        defer lua.pop(L, 1);
        if (writeValue(L, js, arena, depth + 1)) |message| return message;
    }
    return null;
}

/// The value at the top of the stack as JSON.
fn writeValue(L: *State, js: *std.json.Stringify, arena: Allocator, depth: usize) ?[]const u8 {
    if (depth > max_result_depth) return "the result nests too deeply (or contains a cycle)";
    const failed = "out of memory";
    switch (c.lua_type(L, -1)) {
        c.LUA_TNIL => js.write(null) catch return failed,
        c.LUA_TBOOLEAN => js.write(c.lua_toboolean(L, -1) != 0) catch return failed,
        c.LUA_TNUMBER => if (c.lua_isinteger(L, -1) != 0) {
            js.write(c.lua_tointegerx(L, -1, null)) catch return failed;
        } else {
            const value = c.lua_tonumberx(L, -1, null);
            if (!std.math.isFinite(value)) return "the result contains a NaN or infinite number";
            js.write(value) catch return failed;
        },
        c.LUA_TSTRING => js.write(lua.stringAt(L, -1).?) catch return failed,
        c.LUA_TTABLE => {
            const index = c.lua_gettop(L);
            if (isArray(L, index)) {
                js.beginArray() catch return failed;
                const len = c.lua_rawlen(L, index);
                var i: c.lua_Integer = 1;
                while (i <= len) : (i += 1) {
                    _ = c.lua_rawgeti(L, index, i);
                    defer lua.pop(L, 1);
                    if (writeValue(L, js, arena, depth + 1)) |message| return message;
                }
                js.endArray() catch return failed;
            } else {
                js.beginObject() catch return failed;
                if (writeFields(L, index, js, arena, depth)) |message| return message;
                js.endObject() catch return failed;
            }
        },
        else => return "the result can only hold nil, booleans, numbers, strings and tables",
    }
    return null;
}

/// A table is written as an array when its keys are exactly `1..#t`; the
/// empty table is an empty array.
fn isArray(L: *State, index: c_int) bool {
    const len = c.lua_rawlen(L, index);
    var count: u64 = 0;
    c.lua_pushnil(L);
    while (c.lua_next(L, index) != 0) {
        lua.pop(L, 1);
        count += 1;
        if (c.lua_isinteger(L, -1) == 0) {
            lua.pop(L, 1);
            return false;
        }
    }
    return count == len;
}

// ---------------------------------------------------------------------------
// ctx
// ---------------------------------------------------------------------------

const ctx_methods = [_]c.luaL_Reg{
    .{ .name = "indexes", .func = ctxIndexes },
    .{ .name = "time", .func = ctxTime },
    .{ .name = "fail", .func = ctxFail },
    .{ .name = "unavailable", .func = ctxUnavailable },
    .{ .name = "cancel", .func = ctxCancel },
    .{ .name = null, .func = null },
};

/// The run of the `ctx` passed as argument 1; it must still be running.
fn contextRun(L: *State) *Run {
    c.luaL_checktype(L, 1, c.LUA_TTABLE);
    _ = c.lua_rawgetp(L, 1, &run_key);
    const ptr = c.lua_touserdata(L, -1);
    lua.pop(L, 1);
    var run = scriptOf(L).run;
    while (run) |active| : (run = active.outer) {
        if (@as(*anyopaque, active) == ptr) return active;
    }
    lua.raise(L, "this ctx belongs to a command that has finished", .{});
}

/// `ctx:indexes(expr)`: the 1-based indexes a subtitle selection expression
/// (`selected`, `all`, `1,3..5`, …) stands for. An invalid expression is the
/// user's mistake, so it fails the command like `ctx:fail` (no traceback).
fn ctxIndexes(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const run = contextRun(L);
    const expr = lua.checkString(L, 2);
    const owner = run.command.script.host;
    var selection = SubtitlesSelection.init(run.ctx.api, expr);
    // The expression may ask the user (a dialog): that time does not count
    // against the timeout.
    const paused = owner.pauseClock();
    const result = selection.getIndexes(run.ctx.arena);
    owner.resumeClock(paused);
    var buffer: [256]u8 = undefined;
    const indexes = result catch |err| switch (err) {
        error.CommandCanceled => raiseFailure(L, .cancel, ""),
        error.OutOfMemory => outOfMemory(L),
        error.UnknownSelectionTarget, error.MalformedIndexList => raiseFailure(L, .fail, if (selection.message.len > 0)
            selection.message
        else
            std.fmt.bufPrint(&buffer, "invalid subtitle selection \"{s}\"", .{expr}) catch "invalid subtitle selection"),
    };
    pushIndexes(L, indexes);
    return 1;
}

/// `ctx:time(expr[, origin])`: a time expression (`500`, `+1f`, `c.s`, …) in
/// milliseconds; `origin` is the base of relative expressions. Errors are
/// reported like those of `ctx:indexes`.
fn ctxTime(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const run = contextRun(L);
    const expr = lua.checkString(L, 2);
    const origin: ?i64 = if (c.lua_type(L, 3) <= c.LUA_TNIL) null else c.luaL_checkinteger(L, 3);
    const owner = run.command.script.host;
    var expression = Pts.init(run.ctx.api, expr);
    const paused = owner.pauseClock();
    const result = expression.get(run.ctx.arena, origin, false);
    owner.resumeClock(paused);
    var buffer: [256]u8 = undefined;
    const value = result catch |err| switch (err) {
        error.CommandCanceled => raiseFailure(L, .cancel, ""),
        error.OutOfMemory => outOfMemory(L),
        error.ResourceUnavailable => raiseFailure(L, .unavailable, if (expression.message.len > 0)
            expression.message
        else
            "no video is loaded"),
        error.CommandError => raiseFailure(L, .fail, if (expression.message.len > 0)
            expression.message
        else
            std.fmt.bufPrint(&buffer, "invalid time \"{s}\"", .{expr}) catch "invalid time"),
    };
    c.lua_pushinteger(L, value);
    return 1;
}

fn ctxFail(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    _ = contextRun(L);
    raiseFailure(L, .fail, lua.checkString(L, 2));
}

fn ctxUnavailable(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    _ = contextRun(L);
    raiseFailure(L, .unavailable, lua.optString(L, 2) orelse "");
}

fn ctxCancel(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    _ = contextRun(L);
    raiseFailure(L, .cancel, "");
}

// ---------------------------------------------------------------------------
// bubblesub
// ---------------------------------------------------------------------------

const bubblesub_functions = [_]c.luaL_Reg{
    .{ .name = "command", .func = command },
    .{ .name = "menu", .func = menu },
    .{ .name = "log", .func = log },
    .{ .name = "run", .func = runCmdline },
    .{ .name = "pts", .func = pts },
    .{ .name = "audio_selection", .func = audioSelection },
    .{ .name = "default_style", .func = defaultStyle },
    .{ .name = null, .func = null },
};

/// The run that may change the subtitles; mutations outside `run` (at load
/// time, in `enabled`) would bypass undo.
fn mutableRun(L: *State, comptime what: []const u8) *Run {
    const run = scriptOf(L).run orelse lua.raise(L, what ++ " is only available while a command runs", .{});
    if (!run.mutable) lua.raise(L, what ++ " is not available in enabled()", .{});
    return run;
}

/// `bubblesub.command{ names, help, help_extra, kind, silent, args, groups,
/// enabled, run }`; see `docs/content/plugins.smd` for the fields.
fn command(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const script = scriptOf(L);
    if (!script.loading) lua.raise(L, "bubblesub.command can only be called while the script loads", .{});
    c.luaL_checktype(L, 1, c.LUA_TTABLE);
    const arena = script.arena.allocator();

    const names = readNames(L, arena);
    var spec: Spec = .{ .L = L, .index = 1, .arena = arena, .owner = names[0] };
    const help = spec.string("help") orelse "";
    const help_extra = spec.string("help_extra") orelse "";
    const silent = spec.boolean("silent") orelse false;
    const kind = if (spec.string("kind")) |name|
        std.meta.stringToEnum(api.Kind, name) orelse spec.fail("unknown kind \"{s}\"", .{name})
    else
        api.Kind.edit;
    const groups = readGroups(&spec);
    const args = readArgs(&spec, groups.len);

    if (c.lua_getfield(L, 1, "run") != c.LUA_TFUNCTION) spec.fail("'run' must be a function", .{});
    const run_ref = c.luaL_ref(L, c.LUA_REGISTRYINDEX);
    const enabled_ref: ?c_int = switch (c.lua_getfield(L, 1, "enabled")) {
        c.LUA_TNIL => blk: {
            lua.pop(L, 1);
            break :blk null;
        },
        c.LUA_TFUNCTION => c.luaL_ref(L, c.LUA_REGISTRYINDEX),
        else => spec.fail("'enabled' must be a function", .{}),
    };

    const entry = arena.create(Command) catch outOfMemory(L);
    entry.* = .{
        .script = script,
        .run_ref = run_ref,
        .enabled_ref = enabled_ref,
        .spec = .{
            .names = names,
            .help_text = help,
            .help_text_extra = help_extra,
            .silent = silent,
            .args = args,
            .groups = groups,
            .kind = kind,
            .isEnabled = if (enabled_ref != null) host.isEnabledThunk else null,
            .run = host.runThunk,
        },
    };
    script.commands.append(arena, entry) catch outOfMemory(L);
    return 0;
}

/// Reads the fields of one declaration table at `index` into copies owned by
/// the script's arena; errors name the command being declared.
const Spec = struct {
    L: *State,
    index: c_int,
    arena: Allocator,
    /// Primary name of the command, for messages.
    owner: []const u8,
    /// Argument being read, for messages.
    arg: ?[]const u8 = null,

    fn fail(self: *const Spec, comptime format: []const u8, args: anytype) noreturn {
        if (self.arg) |dest| {
            lua.raise(self.L, "command \"{s}\", argument \"{s}\": " ++ format, .{ self.owner, dest } ++ args);
        }
        lua.raise(self.L, "command \"{s}\": " ++ format, .{self.owner} ++ args);
    }

    fn dupe(self: *const Spec, text: []const u8) []const u8 {
        return self.arena.dupe(u8, text) catch outOfMemory(self.L);
    }

    fn string(self: *const Spec, comptime name: [:0]const u8) ?[]const u8 {
        defer lua.pop(self.L, 1);
        return switch (c.lua_getfield(self.L, self.index, name)) {
            c.LUA_TNIL => null,
            c.LUA_TSTRING => self.dupe(lua.stringAt(self.L, -1).?),
            else => self.fail("'" ++ name ++ "' must be a string", .{}),
        };
    }

    fn boolean(self: *const Spec, comptime name: [:0]const u8) ?bool {
        defer lua.pop(self.L, 1);
        return switch (c.lua_getfield(self.L, self.index, name)) {
            c.LUA_TNIL => null,
            c.LUA_TBOOLEAN => c.lua_toboolean(self.L, -1) != 0,
            else => self.fail("'" ++ name ++ "' must be a boolean", .{}),
        };
    }

    /// An array of strings (or a single string) under `name`.
    fn strings(self: *const Spec, comptime name: [:0]const u8) []const []const u8 {
        defer lua.pop(self.L, 1);
        switch (c.lua_getfield(self.L, self.index, name)) {
            c.LUA_TNIL => return &.{},
            c.LUA_TSTRING => {
                const list = self.arena.alloc([]const u8, 1) catch outOfMemory(self.L);
                list[0] = self.dupe(lua.stringAt(self.L, -1).?);
                return list;
            },
            c.LUA_TTABLE => {
                const len = c.lua_rawlen(self.L, -1);
                const list = self.arena.alloc([]const u8, @intCast(len)) catch outOfMemory(self.L);
                for (list, 1..) |*item, i| {
                    if (c.lua_rawgeti(self.L, -1, @intCast(i)) != c.LUA_TSTRING) {
                        self.fail("'" ++ name ++ "' must only hold strings", .{});
                    }
                    item.* = self.dupe(lua.stringAt(self.L, -1).?);
                    lua.pop(self.L, 1);
                }
                return list;
            },
            else => self.fail("'" ++ name ++ "' must be a string or an array of strings", .{}),
        }
    }
};

fn readNames(L: *State, arena: Allocator) []const []const u8 {
    const spec: Spec = .{ .L = L, .index = 1, .arena = arena, .owner = "?" };
    const names = spec.strings("names");
    if (names.len == 0) lua.raise(L, "a command needs at least one name", .{});
    for (names) |name| {
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t\r\n;") != null) {
            lua.raise(L, "invalid command name \"{s}\"", .{name});
        }
    }
    return names;
}

/// `groups = { { required = true }, … }`: mutually exclusive argument groups,
/// referred to by their 1-based position in `args[i].group`.
fn readGroups(spec: *Spec) []const api.ArgGroup {
    const L = spec.L;
    defer lua.pop(L, 1);
    switch (c.lua_getfield(L, spec.index, "groups")) {
        c.LUA_TNIL => return &.{},
        c.LUA_TTABLE => {},
        else => spec.fail("'groups' must be an array", .{}),
    }
    const len = c.lua_rawlen(L, -1);
    if (len > std.math.maxInt(u8) + 1) spec.fail("too many argument groups", .{});
    const groups = spec.arena.alloc(api.ArgGroup, @intCast(len)) catch outOfMemory(L);
    for (groups, 1..) |*group, i| {
        if (c.lua_rawgeti(L, -1, @intCast(i)) != c.LUA_TTABLE) spec.fail("group {d} must be a table", .{i});
        var fields: Spec = spec.*;
        fields.index = c.lua_gettop(L);
        group.* = .{ .required = fields.boolean("required") orelse false };
        lua.pop(L, 1);
    }
    return groups;
}

/// `args = { { "dest", "-f", "--flag", type = …, … }, … }`.
fn readArgs(spec: *Spec, group_count: usize) []const api.ArgSpec {
    const L = spec.L;
    defer lua.pop(L, 1);
    switch (c.lua_getfield(L, spec.index, "args")) {
        c.LUA_TNIL => return &.{},
        c.LUA_TTABLE => {},
        else => spec.fail("'args' must be an array", .{}),
    }
    const len = c.lua_rawlen(L, -1);
    const args = spec.arena.alloc(api.ArgSpec, @intCast(len)) catch outOfMemory(L);
    for (args, 1..) |*arg, i| {
        if (c.lua_rawgeti(L, -1, @intCast(i)) != c.LUA_TTABLE) spec.fail("argument {d} must be a table", .{i});
        var fields: Spec = spec.*;
        fields.index = c.lua_gettop(L);
        arg.* = readArg(&fields, i, group_count);
        lua.pop(L, 1);
    }
    return args;
}

fn readArg(spec: *Spec, position: usize, group_count: usize) api.ArgSpec {
    const L = spec.L;
    // The array part: the dest, then the flags (none for a positional).
    const len = c.lua_rawlen(L, spec.index);
    if (len == 0 or c.lua_rawgeti(L, spec.index, 1) != c.LUA_TSTRING) {
        spec.fail("argument {d} must start with its name", .{position});
    }
    const dest = spec.dupe(lua.stringAt(L, -1).?);
    lua.pop(L, 1);
    if (dest.len == 0) spec.fail("argument {d} has an empty name", .{position});
    spec.arg = dest;

    const flags = spec.arena.alloc([]const u8, @intCast(len - 1)) catch outOfMemory(L);
    for (flags, 2..) |*flag, i| {
        if (c.lua_rawgeti(L, spec.index, @intCast(i)) != c.LUA_TSTRING) spec.fail("flags must be strings", .{});
        flag.* = spec.dupe(lua.stringAt(L, -1).?);
        lua.pop(L, 1);
        if (flag.len < 2 or flag.*[0] != '-') spec.fail("invalid flag \"{s}\"", .{flag.*});
    }

    const action = if (spec.string("action")) |name|
        std.meta.stringToEnum(api.ArgAction, name) orelse spec.fail("unknown action \"{s}\"", .{name})
    else
        api.ArgAction.store;
    const value_type = if (spec.string("type")) |name|
        std.meta.stringToEnum(api.ValueType, name) orelse spec.fail("unknown type \"{s}\"", .{name})
    else
        api.ValueType.auto;
    const group: ?u8 = switch (c.lua_getfield(L, spec.index, "group")) {
        c.LUA_TNIL => null,
        c.LUA_TNUMBER => blk: {
            const number = c.lua_tointegerx(L, -1, null);
            if (number < 1 or number > group_count) spec.fail("unknown group {d}", .{number});
            break :blk @intCast(number - 1);
        },
        else => spec.fail("'group' must be a number", .{}),
    };
    lua.pop(L, 1);

    return .{
        .dest = dest,
        .flags = flags,
        .action = action,
        .const_value = spec.string("const") orelse "",
        .default = scalarField(spec, "default"),
        .required = spec.boolean("required") orelse false,
        .optional_positional = spec.boolean("optional") orelse false,
        .choices = spec.strings("choices"),
        .metavar = spec.string("metavar"),
        .help = spec.string("help") orelse "",
        .group = group,
        .value_type = value_type,
    };
}

/// A field that may be a string or a number (an argument default); kept as
/// text, like everything the argument parser sees.
fn scalarField(spec: *const Spec, comptime name: [:0]const u8) ?[]const u8 {
    const L = spec.L;
    defer lua.pop(L, 1);
    return switch (c.lua_getfield(L, spec.index, name)) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING, c.LUA_TNUMBER => blk: {
            var len: usize = 0;
            // Converts a number in place: fine, the slot is ours.
            const ptr = c.lua_tolstring(L, -1, &len).?;
            break :blk spec.dupe(ptr[0..len]);
        },
        else => spec.fail("'" ++ name ++ "' must be a string or a number", .{}),
    };
}

/// `bubblesub.menu(path, cmdline)`: a "Plugins" menu entry; `path` is
/// `/`-separated (`"&Tools/&Swap"`), a last segment of `-` is a separator.
fn menu(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const script = scriptOf(L);
    if (!script.loading) lua.raise(L, "bubblesub.menu can only be called while the script loads", .{});
    const path = lua.checkString(L, 1);
    if (!host.isValidMenuPath(path)) lua.raise(L, "invalid menu path \"{s}\"", .{path});
    const is_separator = std.mem.endsWith(u8, path, "-") and (path.len == 1 or path[path.len - 2] == '/');
    const cmdline = if (is_separator) lua.optString(L, 2) orelse "" else lua.checkString(L, 2);
    const arena = script.arena.allocator();
    const decl: host.MenuDecl = .{
        .path = arena.dupe(u8, path) catch outOfMemory(L),
        .cmdline = arena.dupe(u8, cmdline) catch outOfMemory(L),
    };
    script.menu.append(arena, decl) catch outOfMemory(L);
    return 0;
}

/// `bubblesub.log(text[, level])`, level `debug`/`info`/`warning`/`error`.
fn log(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const text = lua.checkString(L, 1);
    const name = lua.optString(L, 2) orelse "info";
    const level: api.LogLevel = if (std.mem.eql(u8, name, "error"))
        .err
    else if (std.mem.eql(u8, name, "warning"))
        .warning
    else if (std.mem.eql(u8, name, "info"))
        .info
    else if (std.mem.eql(u8, name, "debug"))
        .debug
    else
        lua.argError(L, 2, "unknown log level \"{s}\"", .{name});
    scriptOf(L).host.api.log.log(level, text);
    return 0;
}

/// `bubblesub.run(cmdline)` → `true`, or `false` and a message: runs a
/// command line like the console does. Its changes join the undo step of the
/// calling command.
fn runCmdline(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const cmdline = lua.checkString(L, 1);
    _ = mutableRun(L, "bubblesub.run");
    const owner = scriptOf(L).host;
    const commands = &owner.api.cmd;
    // Dialogs a command opens do not count against the timeout.
    const paused = owner.pauseClock();
    const result = commands.runCmdlineSync(cmdline);
    owner.resumeClock(paused);
    if (result catch false) {
        c.lua_pushboolean(L, 1);
        return 1;
    }
    c.lua_pushboolean(L, 0);
    lua.pushString(L, if (commands.lastMessage().len > 0) commands.lastMessage() else "the command failed");
    return 2;
}

/// `bubblesub.pts()`: the playback position in milliseconds.
fn pts(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    c.lua_pushinteger(L, scriptOf(L).host.api.playback.currentPts());
    return 1;
}

/// `bubblesub.audio_selection()` → start, end in milliseconds, or `nil`.
fn audioSelection(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const view = &scriptOf(L).host.api.audio_view;
    if (view.selectionSize() <= 0) {
        c.lua_pushnil(L);
        return 1;
    }
    c.lua_pushinteger(L, view.selection_start);
    c.lua_pushinteger(L, view.selection_end);
    return 2;
}

/// `bubblesub.default_style()`: the style new subtitles get.
fn defaultStyle(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    lua.pushString(L, scriptOf(L).host.api.subs.defaultStyleName());
    return 1;
}

// ---------------------------------------------------------------------------
// bubblesub.events
// ---------------------------------------------------------------------------

const event_functions = [_]c.luaL_Reg{
    .{ .name = "count", .func = eventsCount },
    .{ .name = "get", .func = eventsGet },
    .{ .name = "set", .func = eventsSet },
    .{ .name = "insert", .func = eventsInsert },
    .{ .name = "remove", .func = eventsRemove },
    .{ .name = null, .func = null },
};

fn events(L: *State) *ass.EventList {
    return scriptOf(L).host.api.subs.events();
}

/// The 0-based index of the 1-based argument `arg`, which must be below
/// `limit` + 1.
fn checkIndex(L: *State, arg: c_int, limit: usize) usize {
    const index = c.luaL_checkinteger(L, arg);
    if (index < 1 or index > limit) lua.argError(L, arg, "no subtitle #{d} (there are {d})", .{ index, limit });
    return @intCast(index - 1);
}

fn eventsCount(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    c.lua_pushinteger(L, @intCast(events(L).len()));
    return 1;
}

/// `bubblesub.events.get(i)` → `{ start, end, style, actor, text, note,
/// effect, layer, margin_left, margin_right, margin_vertical, comment }`.
fn eventsGet(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const list = events(L);
    const event = list.get(checkIndex(L, 1, list.len()));
    c.lua_createtable(L, 0, 12);
    inline for (.{ .{ "start", event.start }, .{ "end", event.end } }) |field| {
        c.lua_pushinteger(L, field[1]);
        c.lua_setfield(L, -2, field[0]);
    }
    inline for (.{
        .{ "style", event.style_name },
        .{ "actor", event.actor },
        .{ "text", event.text },
        .{ "note", event.note },
        .{ "effect", event.effect },
    }) |field| {
        lua.pushString(L, field[1]);
        c.lua_setfield(L, -2, field[0]);
    }
    inline for (.{
        .{ "layer", event.layer },
        .{ "margin_left", event.margin_left },
        .{ "margin_right", event.margin_right },
        .{ "margin_vertical", event.margin_vertical },
    }) |field| {
        c.lua_pushinteger(L, field[1]);
        c.lua_setfield(L, -2, field[0]);
    }
    c.lua_pushboolean(L, @intFromBool(event.is_comment));
    c.lua_setfield(L, -2, "comment");
    return 1;
}

/// Fields of a `set`/`insert` table; `null` = not given.
const Patch = struct {
    start: ?i64 = null,
    end: ?i64 = null,
    style: ?[]const u8 = null,
    actor: ?[]const u8 = null,
    text: ?[]const u8 = null,
    note: ?[]const u8 = null,
    effect: ?[]const u8 = null,
    layer: ?i32 = null,
    margin_left: ?i32 = null,
    margin_right: ?i32 = null,
    margin_vertical: ?i32 = null,
    comment: ?bool = null,
};

/// Reads and checks the whole table at `index` before anything changes, so a
/// typo cannot leave a half-applied edit. The strings stay valid while the
/// table is on the stack.
fn readPatch(L: *State, index: c_int) Patch {
    var patch: Patch = .{};
    c.lua_pushnil(L);
    while (c.lua_next(L, index) != 0) : (lua.pop(L, 1)) {
        const key = lua.stringAt(L, -2) orelse lua.argError(L, index, "event fields are named by strings", .{});
        if (!setPatchField(L, &patch, key)) lua.argError(L, index, "unknown event field \"{s}\"", .{key});
    }
    return patch;
}

fn setPatchField(L: *State, patch: *Patch, key: []const u8) bool {
    const info = @typeInfo(Patch).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (std.mem.eql(u8, key, name)) {
            @field(patch, name) = switch (Field) {
                ?[]const u8 => lua.stringAt(L, -1) orelse
                    lua.raise(L, "event field \"" ++ name ++ "\" must be a string", .{}),
                ?bool => if (c.lua_type(L, -1) == c.LUA_TBOOLEAN)
                    c.lua_toboolean(L, -1) != 0
                else
                    lua.raise(L, "event field \"" ++ name ++ "\" must be a boolean", .{}),
                ?i64, ?i32 => blk: {
                    var is_integer: c_int = 0;
                    const value = c.lua_tointegerx(L, -1, &is_integer);
                    const Int = @typeInfo(Field).optional.child;
                    if (is_integer == 0 or c.lua_type(L, -1) != c.LUA_TNUMBER or
                        value < std.math.minInt(Int) or value > std.math.maxInt(Int))
                    {
                        lua.raise(L, "event field \"" ++ name ++ "\" must be an integer", .{});
                    }
                    break :blk @intCast(value);
                },
                else => comptime unreachable,
            };
            return true;
        }
    }
    return false;
}

fn applyPatch(event: *ass.Event, patch: Patch) Allocator.Error!void {
    if (patch.start) |value| event.setStart(value);
    if (patch.end) |value| event.setEnd(value);
    if (patch.style) |value| try event.setStyleName(value);
    if (patch.actor) |value| try event.setActor(value);
    if (patch.text) |value| try event.setText(value);
    if (patch.note) |value| try event.setNote(value);
    if (patch.effect) |value| try event.setEffect(value);
    if (patch.layer) |value| event.setLayer(value);
    if (patch.margin_left) |value| event.setMarginLeft(value);
    if (patch.margin_right) |value| event.setMarginRight(value);
    if (patch.margin_vertical) |value| event.setMarginVertical(value);
    if (patch.comment) |value| event.setComment(value);
}

/// `bubblesub.events.set(i, fields)`: changes the given fields only.
fn eventsSet(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    _ = mutableRun(L, "bubblesub.events.set");
    const list = events(L);
    const index = checkIndex(L, 1, list.len());
    c.luaL_checktype(L, 2, c.LUA_TTABLE);
    const patch = readPatch(L, 2);
    applyPatch(list.get(index), patch) catch outOfMemory(L);
    return 0;
}

/// `bubblesub.events.insert(i, fields)`: a new subtitle at position `i`
/// (`count() + 1` appends); missing fields are empty/zero, the style is the
/// default one.
fn eventsInsert(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const run = mutableRun(L, "bubblesub.events.insert");
    const list = events(L);
    const index = checkIndex(L, 1, list.len() + 1);
    const patch: Patch = if (c.lua_type(L, 2) <= c.LUA_TNIL) .{} else blk: {
        c.luaL_checktype(L, 2, c.LUA_TTABLE);
        break :blk readPatch(L, 2);
    };
    const event = ass.Event.create(run.ctx.api.gpa, .{
        .start = patch.start orelse 0,
        .end = patch.end orelse 0,
        .style_name = patch.style orelse run.ctx.api.subs.defaultStyleName(),
        .actor = patch.actor orelse "",
        .text = patch.text orelse "",
        .note = patch.note orelse "",
        .effect = patch.effect orelse "",
        .layer = patch.layer orelse 0,
        .margin_left = patch.margin_left orelse 0,
        .margin_right = patch.margin_right orelse 0,
        .margin_vertical = patch.margin_vertical orelse 0,
        .is_comment = patch.comment orelse false,
    }) catch outOfMemory(L);
    list.insertDetached(index, &.{event}) catch {
        event.destroy();
        outOfMemory(L);
    };
    return 0;
}

/// `bubblesub.events.remove(i[, count])`.
fn eventsRemove(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    _ = mutableRun(L, "bubblesub.events.remove");
    const list = events(L);
    const index = checkIndex(L, 1, list.len());
    const count = c.luaL_optinteger(L, 2, 1);
    if (count < 0 or count > list.len() - index) {
        lua.argError(L, 2, "cannot remove {d} subtitles from #{d} (there are {d})", .{ count, index + 1, list.len() });
    }
    list.remove(index, @intCast(count));
    return 0;
}

// ---------------------------------------------------------------------------
// bubblesub.selection
// ---------------------------------------------------------------------------

const selection_functions = [_]c.luaL_Reg{
    .{ .name = "get", .func = selectionGet },
    .{ .name = "set", .func = selectionSet },
    .{ .name = null, .func = null },
};

fn pushIndexes(L: *State, indexes: []const usize) void {
    c.lua_createtable(L, @intCast(indexes.len), 0);
    for (indexes, 1..) |index, position| {
        c.lua_pushinteger(L, @intCast(index + 1));
        c.lua_rawseti(L, -2, @intCast(position));
    }
}

/// `bubblesub.selection.get()` → the selected indexes, in order.
fn selectionGet(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    pushIndexes(L, scriptOf(L).host.api.subs.selectedIndexes());
    return 1;
}

/// `bubblesub.selection.set(indexes)`.
fn selectionSet(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const run = mutableRun(L, "bubblesub.selection.set");
    c.luaL_checktype(L, 1, c.LUA_TTABLE);
    const count = c.lua_rawlen(L, 1);
    const limit = events(L).len();
    const indexes = run.ctx.arena.alloc(usize, @intCast(count)) catch outOfMemory(L);
    for (indexes, 1..) |*slot, position| {
        _ = c.lua_rawgeti(L, 1, @intCast(position));
        var is_integer: c_int = 0;
        const value = c.lua_tointegerx(L, -1, &is_integer);
        lua.pop(L, 1);
        if (is_integer == 0 or value < 1 or value > limit) {
            lua.argError(L, 1, "item {d} is not a subtitle index (there are {d})", .{ position, limit });
        }
        slot.* = @intCast(value - 1);
    }
    run.ctx.api.subs.setSelectedIndexes(indexes) catch outOfMemory(L);
    return 0;
}

// ---------------------------------------------------------------------------
// bubblesub.re
// ---------------------------------------------------------------------------

const re_functions = [_]c.luaL_Reg{
    .{ .name = "find", .func = reFind },
    .{ .name = "find_all", .func = reFindAll },
    .{ .name = "replace", .func = reReplace },
    .{ .name = null, .func = null },
};

/// A compiled pattern (and a replacement buffer) owned by a Lua userdata, so
/// an error raised while the results are pushed cannot leak them: `__gc`
/// frees whatever is left.
const PatternBox = struct {
    pattern: ?regex.Pattern = null,
    buffer: ?[]u8 = null,
    gpa: Allocator,

    fn release(self: *PatternBox) void {
        if (self.pattern) |*pattern| pattern.deinit();
        self.pattern = null;
        if (self.buffer) |buffer| self.gpa.free(buffer);
        self.buffer = null;
    }
};

fn patternGc(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const box: *PatternBox = @ptrCast(@alignCast(c.lua_touserdata(L, 1).?));
    box.release();
    return 0;
}

/// Compiles argument 1 with the options table at `options_arg`
/// (`{ ignore_case = true, literal = true }`); the box is left on the stack.
fn compile(L: *State, options_arg: c_int) *PatternBox {
    const source = lua.checkString(L, 1);
    var options: regex.Options = .{};
    if (c.lua_type(L, options_arg) > c.LUA_TNIL) {
        c.luaL_checktype(L, options_arg, c.LUA_TTABLE);
        _ = c.lua_getfield(L, options_arg, "ignore_case");
        options.caseless = c.lua_toboolean(L, -1) != 0;
        _ = c.lua_getfield(L, options_arg, "literal");
        options.literal = c.lua_toboolean(L, -1) != 0;
        lua.pop(L, 2);
    }
    const box: *PatternBox = @ptrCast(@alignCast(c.lua_newuserdatauv(L, @sizeOf(PatternBox), 0).?));
    box.* = .{ .gpa = scriptOf(L).host.gpa };
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, &pattern_meta_key);
    _ = c.lua_setmetatable(L, -2);
    var diagnostic: regex.Diagnostic = .{};
    box.pattern = regex.Pattern.init(source, options, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(L),
        error.CompileFailed => lua.argError(L, 1, "{s} at offset {d}", .{ diagnostic.text, diagnostic.offset }),
    };
    return box;
}

/// The match just found: `{ start = s, stop = e, text = …, [1..n] = groups }`
/// with 1-based inclusive byte positions (`string.sub(text, s, e)`); a group
/// that did not take part is `false`.
fn pushMatch(L: *State, pattern: *const regex.Pattern, subject: []const u8, span: regex.Span) void {
    c.lua_createtable(L, @intCast(pattern.capture_count), 3);
    c.lua_pushinteger(L, @intCast(span.start + 1));
    c.lua_setfield(L, -2, "start");
    c.lua_pushinteger(L, @intCast(span.end));
    c.lua_setfield(L, -2, "stop");
    lua.pushString(L, subject[span.start..span.end]);
    c.lua_setfield(L, -2, "text");
    for (1..pattern.capture_count + 1) |group| {
        if (pattern.groupSpan(group)) |capture| {
            lua.pushString(L, subject[capture.start..capture.end]);
        } else {
            c.lua_pushboolean(L, 0);
        }
        c.lua_rawseti(L, -2, @intCast(group));
    }
}

/// `bubblesub.re.find(pattern, text[, options])` → the first match or `nil`.
fn reFind(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const subject = lua.checkString(L, 2);
    const box = compile(L, 3);
    const pattern = &box.pattern.?;
    var cursor = pattern.cursor(subject);
    if (cursor.next()) |span| pushMatch(L, pattern, subject, span) else c.lua_pushnil(L);
    box.release();
    return 1;
}

/// `bubblesub.re.find_all(pattern, text[, options])` → every match, in order.
fn reFindAll(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const subject = lua.checkString(L, 2);
    const box = compile(L, 3);
    const pattern = &box.pattern.?;
    c.lua_createtable(L, 0, 0);
    var cursor = pattern.cursor(subject);
    var position: c.lua_Integer = 1;
    while (cursor.next()) |span| : (position += 1) {
        pushMatch(L, pattern, subject, span);
        c.lua_rawseti(L, -2, position);
    }
    box.release();
    return 1;
}

/// `bubblesub.re.replace(pattern, text, replacement[, options])` → the new
/// text and the number of replacements. The replacement is literal.
fn reReplace(L_: ?*State) callconv(.c) c_int {
    const L = lua.state(L_);
    const subject = lua.checkString(L, 2);
    const replacement = lua.checkString(L, 3);
    const box = compile(L, 4);
    const pattern = &box.pattern.?;
    const count = pattern.count(subject);
    box.buffer = pattern.replaceAll(box.gpa, subject, replacement) catch outOfMemory(L);
    lua.pushString(L, box.buffer.?);
    c.lua_pushinteger(L, @intCast(count));
    box.release();
    return 2;
}
