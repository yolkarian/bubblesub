//! The bubblesub plugin ABI (version 2): the C-facing types shared by the
//! host and its plugins.
//!
//! A plugin is a shared library exporting `bubblesub_plugin_init` (and
//! optionally `bubblesub_plugin_unload` / `bubblesub_plugin_abi_version`); the
//! host hands it a [`Host`] and a [`Registrar`], through which the plugin
//! registers [`Command`]s and menu items and manipulates the program state.
//!
//! This file has no dependencies besides `std` so that a plugin can import it
//! directly (`examples/plugin/build.zig` does):
//!
//! ```zig
//! const abi = @import("bubblesub_plugin");
//!
//! export fn bubblesub_plugin_init(host: *const abi.Host, reg: *const abi.Registrar) callconv(.c) c_int { … }
//! ```
//!
//! `src/plugin/bubblesub_plugin.h` is the same ABI in C and must be kept in
//! sync field by field; the C test plugin (`src/plugin/testdata/c_plugin.c`)
//! compiled by the `test-plugin` build step exists to catch drift: it fills in
//! every struct and calls every function pointer, so a layout difference
//! breaks its tests. The tests at the bottom of this file pin the sizes and
//! offsets of the Zig side.
//!
//! Ownership rules (also documented in the header):
//!
//! * everything passed to [`Registrar`] is copied by the host during the call;
//! * strings returned by the host, and the strings inside [`Event`] filled in
//!   by `event_get`, are valid only until the next host call — copy them;
//! * a `cmd_ctx` pointer is valid only inside the `run` / `is_enabled` call
//!   it was passed to;
//! * `*const Host` outlives every call until the unload hook returns.

const std = @import("std");
const builtin = @import("builtin");

/// Version of the ABI below. Bumped whenever a struct layout or a function
/// signature changes; the host refuses versions outside
/// `oldest_abi_version..ABI_VERSION`.
pub const ABI_VERSION: u32 = 2;
/// The oldest version the host still loads. Version 2 only appended
/// `Host.set_result`, so a version 1 plugin's view of `Host` is a prefix of
/// the real one.
pub const oldest_abi_version: u32 = 1;

/// Symbol a plugin must export: `int bubblesub_plugin_init(const bs_host *,
/// const bs_registrar *)`.
pub const init_symbol = "bubblesub_plugin_init";
/// Optional symbol: `void bubblesub_plugin_unload(const bs_host *)`.
pub const unload_symbol = "bubblesub_plugin_unload";
/// Optional symbol: `uint32_t bubblesub_plugin_abi_version(void)`.
pub const version_symbol = "bubblesub_plugin_abi_version";
/// Suffix of the plugin files the host scans for: the platform's shared
/// library suffix (what `zig build` names a dynamic library).
pub const file_suffix = if (builtin.os.tag.isDarwin()) ".dylib" else ".so";

/// Log levels, matching `api.LogLevel` by value.
pub const LogLevel = enum(c_int) {
    err = 0,
    warning = 1,
    info = 2,
    debug = 3,
    cmd_echo = 4,

    /// The level an integer denotes; `null` for a wild value (the host logs
    /// such a call as an error instead of trusting it).
    pub fn fromInt(value: c_int) ?LogLevel {
        return std.enums.fromInt(LogLevel, value);
    }
};

/// Return value of [`Command.run`].
pub const RunResult = enum(c_int) {
    /// The command did its job.
    ok = 0,
    /// `CommandError`; the message came from `host.fail` (or is generic).
    err = 1,
    /// `CommandCanceled`; logged as "canceled" unless the command is silent.
    canceled = 2,
    /// `CommandUnavailable`; the message came from `host.fail`.
    unavailable = 3,

    /// The result an integer denotes (`err` for a wild value).
    pub fn fromInt(value: c_int) RunResult {
        return std.enums.fromInt(RunResult, value) orelse .err;
    }
};

/// What an argument does with its value; mirrors `api.ArgAction`.
pub const ArgAction = enum(c_int) {
    store = 0,
    store_true = 1,
    store_false = 2,
    store_const = 3,

    /// The action an integer denotes; `null` for a wild value.
    pub fn fromInt(value: c_int) ?ArgAction {
        return std.enums.fromInt(ArgAction, value);
    }
};

/// One ASS event handed to a plugin. All string fields point into host-owned
/// memory that is only valid until the next host call.
pub const Event = extern struct {
    start: i64,
    end: i64,
    style_name: [*:0]const u8,
    actor: [*:0]const u8,
    text: [*:0]const u8,
    note: [*:0]const u8,
    effect: [*:0]const u8,
    layer: i32,
    margin_left: i32,
    margin_right: i32,
    margin_vertical: i32,
    /// 0 or 1 (a C `bool` would depend on the compiler).
    is_comment: i32,
};

/// Declarative counterpart of one `parser.add_argument(...)` call in the
/// Python plugin system (mirrors `api.ArgSpec`). Strings may be `null`:
/// `help`, `metavar` and `const_value` mean "", `default_value` means Python
/// `None`.
pub const Arg = extern struct {
    dest: [*:0]const u8,
    /// `null` for positionals, else the option strings (`-t`, `--target`, …).
    flags: ?[*]const [*:0]const u8,
    flag_count: usize,
    /// One of [`ArgAction`].
    action: c_int,
    const_value: ?[*:0]const u8,
    default_value: ?[*:0]const u8,
    /// Optional arguments only (`required=True`).
    required: c_int,
    /// `nargs="?"` for a positional.
    optional_positional: c_int,
    choices: ?[*]const [*:0]const u8,
    choice_count: usize,
    metavar: ?[*:0]const u8,
    help: ?[*:0]const u8,
    /// Index into [`Command.groups`]; -1 for none.
    group: c_int,
};

/// A mutually exclusive argument group (`parser.add_mutually_exclusive_group`).
pub const Group = extern struct {
    required: c_int,
};

/// One command registered by a plugin. The host copies every array and string
/// during `add_command`.
pub const Command = extern struct {
    /// At least one name; `names[0]` is the primary one, the rest are aliases.
    names: [*]const [*:0]const u8,
    name_count: usize,
    help_text: ?[*:0]const u8,
    help_text_extra: ?[*:0]const u8,
    /// 0 or 1: whether to suppress the invocation echo and the timing line.
    silent: c_int,
    args: ?[*]const Arg,
    arg_count: usize,
    groups: ?[*]const Group,
    group_count: usize,
    /// `null` = always enabled; non-zero = enabled.
    is_enabled: ?*const fn (host: *const Host, cmd_ctx: ?*anyopaque) callconv(.c) c_int,
    /// Required; return value: see [`RunResult`].
    run: ?*const fn (host: *const Host, cmd_ctx: ?*anyopaque) callconv(.c) c_int,
};

/// The host API. `ctx` is opaque to plugins: pass it back to every function
/// pointer below as their first argument, except the `cmd_ctx` ones, which
/// receive the per-run command context instead.
pub const Host = extern struct {
    abi_version: u32,
    ctx: ?*anyopaque,

    /// Logs `text` at `level` (one of [`LogLevel`]); lines are split like the
    /// Python logger does.
    log: *const fn (ctx: ?*anyopaque, level: c_int, text: [*:0]const u8) callconv(.c) void,
    /// Parses and runs a command line immediately. 0 = success, -1 = parse
    /// error or a failed command.
    run_cmdline: *const fn (ctx: ?*anyopaque, text: [*:0]const u8) callconv(.c) c_int,

    event_count: *const fn (ctx: ?*anyopaque) callconv(.c) usize,
    /// Fills `out` with a view of event `index`. 0 = ok, -1 = out of range.
    event_get: *const fn (ctx: ?*anyopaque, index: usize, out: *Event) callconv(.c) c_int,
    event_set_text: *const fn (ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int,
    event_set_note: *const fn (ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int,
    event_set_actor: *const fn (ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int,
    event_set_style: *const fn (ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int,
    event_set_effect: *const fn (ctx: ?*anyopaque, index: usize, text: [*:0]const u8) callconv(.c) c_int,
    event_set_times: *const fn (ctx: ?*anyopaque, index: usize, start: i64, end: i64) callconv(.c) c_int,
    event_set_layer: *const fn (ctx: ?*anyopaque, index: usize, layer: i32) callconv(.c) c_int,
    event_set_margins: *const fn (ctx: ?*anyopaque, index: usize, left: i32, right: i32, vertical: i32) callconv(.c) c_int,
    event_set_comment: *const fn (ctx: ?*anyopaque, index: usize, is_comment: c_int) callconv(.c) c_int,
    /// Inserts a copy of `event` at `index` (clamped to the event count).
    event_insert: *const fn (ctx: ?*anyopaque, index: usize, event: *const Event) callconv(.c) c_int,
    /// Removes `count` events starting at `index`.
    event_remove: *const fn (ctx: ?*anyopaque, index: usize, count: usize) callconv(.c) void,

    selection_count: *const fn (ctx: ?*anyopaque) callconv(.c) usize,
    /// Writes at most `cap` indexes into `buf` and returns the total number
    /// of selected indexes (greater than `cap` = truncated).
    selection_get: *const fn (ctx: ?*anyopaque, buf: ?[*]usize, cap: usize) callconv(.c) usize,
    selection_set: *const fn (ctx: ?*anyopaque, indexes: ?[*]const usize, count: usize) callconv(.c) c_int,

    /// Records an undo step. 1 = a new state was recorded, 0 = nothing
    /// changed (or an error).
    undo_push: *const fn (ctx: ?*anyopaque) callconv(.c) c_int,

    /// Current playhead position in milliseconds.
    current_pts: *const fn (ctx: ?*anyopaque) callconv(.c) i64,
    /// Audio view selection: 0 = `start`/`end` written, -1 = nothing
    /// selected.
    audio_selection: *const fn (ctx: ?*anyopaque, start: ?*i64, end: ?*i64) callconv(.c) c_int,
    /// Name of the file's default style; never `null`.
    default_style_name: *const fn (ctx: ?*anyopaque) callconv(.c) [*:0]const u8,

    /// Resolves a subtitle selection expression ("selected", "all", "1,2",
    /// "2..4", "first", …) like the Python `SubtitlesSelection`. Writes at
    /// most `cap` indexes and returns their number, or -1 when the expression
    /// is invalid (unknown target, malformed list) or the user dismissed a
    /// dialog.
    eval_subtitles: *const fn (cmd_ctx: ?*anyopaque, expr: [*:0]const u8, buf: ?[*]usize, cap: usize) callconv(.c) isize,
    /// Evaluates a PTS expression ("cf", "+500ms", "a.s", …) like the Python
    /// `Pts`. `has_origin` selects whether unary expressions are relative to
    /// `origin`. 0 = written to `out`, -1 = error or dismissed dialog.
    eval_pts: *const fn (cmd_ctx: ?*anyopaque, expr: [*:0]const u8, has_origin: c_int, origin: i64, out: ?*i64) callconv(.c) c_int,
    /// String argument value; `null` when the argument was not given or is
    /// not a string.
    arg_str: *const fn (cmd_ctx: ?*anyopaque, dest: [*:0]const u8) callconv(.c) ?[*:0]const u8,
    /// Flag argument value: non-zero when set.
    arg_flag: *const fn (cmd_ctx: ?*anyopaque, dest: [*:0]const u8) callconv(.c) c_int,
    /// Records the message a `BS_RUN_ERROR` / `BS_RUN_UNAVAILABLE` result
    /// reports.
    fail: *const fn (cmd_ctx: ?*anyopaque, message: [*:0]const u8) callconv(.c) void,
    /// Version 2. Sets the structured result of the command (what
    /// `bubblesub-cli` prints as `result`): `json` must be a JSON object;
    /// the fields of a second call are appended. 0 = ok, -1 = not a JSON
    /// object, -2 = out of memory.
    set_result: *const fn (cmd_ctx: ?*anyopaque, json: [*:0]const u8) callconv(.c) c_int,
};

/// Registration API passed to `bubblesub_plugin_init`.
pub const Registrar = extern struct {
    ctx: ?*anyopaque,
    /// 0 = ok, -1 = invalid description, -2 = out of memory.
    add_command: *const fn (ctx: ?*anyopaque, command: *const Command) callconv(.c) c_int,
    /// Adds an entry to the "Plugins" menu. `path` is "/"-separated: the last
    /// segment is the label, the preceding ones are submenus (created on
    /// demand; an existing submenu with the same label is reused). A segment
    /// consisting of `-` is a separator. For example
    /// `"&Tools/&Swap/-/Swap in all lines"`.
    ///
    /// 0 = ok, -1 = invalid path, -2 = out of memory.
    add_menu_item: *const fn (ctx: ?*anyopaque, path: [*:0]const u8, cmdline: [*:0]const u8) callconv(.c) c_int,
};

/// Type of the required `bubblesub_plugin_init` symbol.
pub const InitFn = *const fn (host: *const Host, reg: *const Registrar) callconv(.c) c_int;
/// Type of the optional `bubblesub_plugin_unload` symbol.
pub const UnloadFn = *const fn (host: *const Host) callconv(.c) void;
/// Type of the optional `bubblesub_plugin_abi_version` symbol.
pub const VersionFn = *const fn () callconv(.c) u32;

/// Sizes of the structs above. `bubblesub_plugin.h` repeats them as static
/// asserts, so the C and the Zig description cannot drift apart silently.
pub const layout = struct {
    pub const event_size = @sizeOf(Event);
    pub const arg_size = @sizeOf(Arg);
    pub const command_size = @sizeOf(Command);
    pub const host_size = @sizeOf(Host);
    pub const registrar_size = @sizeOf(Registrar);
    pub const group_size = @sizeOf(Group);
    pub const event_align = @alignOf(Event);
    pub const arg_align = @alignOf(Arg);
    pub const command_align = @alignOf(Command);
    pub const host_align = @alignOf(Host);
    pub const registrar_align = @alignOf(Registrar);
};

const testing = std.testing;

test "ABI version and symbol names" {
    try testing.expectEqual(@as(u32, 2), ABI_VERSION);
    try testing.expectEqual(@as(u32, 1), oldest_abi_version);
    try testing.expectEqualStrings("bubblesub_plugin_init", init_symbol);
    try testing.expectEqualStrings("bubblesub_plugin_unload", unload_symbol);
    try testing.expectEqualStrings("bubblesub_plugin_abi_version", version_symbol);
}

test "enum values match the C header" {
    try testing.expectEqual(@as(c_int, 0), @backingInt(LogLevel.err));
    try testing.expectEqual(@as(c_int, 4), @backingInt(LogLevel.cmd_echo));
    try testing.expectEqual(@as(c_int, 3), @backingInt(RunResult.unavailable));
    try testing.expectEqual(@as(c_int, 3), @backingInt(ArgAction.store_const));

    try testing.expectEqual(@as(?LogLevel, .warning), LogLevel.fromInt(1));
    try testing.expectEqual(@as(?LogLevel, null), LogLevel.fromInt(5));
    try testing.expectEqual(@as(?LogLevel, null), LogLevel.fromInt(-1));
    try testing.expectEqual(@as(?ArgAction, null), ArgAction.fromInt(4));
    try testing.expectEqual(RunResult.err, RunResult.fromInt(99));
}

test "struct layouts are the ones the C header describes" {
    // A C compiler on x86-64 SysV computes the same numbers for the header;
    // the C test plugin asserts them there at compile time as well.
    try testing.expectEqual(@as(usize, 80), layout.event_size);
    try testing.expectEqual(@as(usize, 96), layout.arg_size);
    try testing.expectEqual(@as(usize, 88), layout.command_size);
    try testing.expectEqual(@as(usize, 240), layout.host_size);
    // Version 2 appended `set_result`; everything before it kept its place.
    try testing.expectEqual(@as(usize, 224), @offsetOf(Host, "fail"));
    try testing.expectEqual(@as(usize, 232), @offsetOf(Host, "set_result"));
    try testing.expectEqual(@as(usize, 24), layout.registrar_size);
    try testing.expectEqual(@as(usize, 4), layout.group_size);

    try testing.expectEqual(@as(usize, 8), layout.event_align);
    try testing.expectEqual(@as(usize, 8), layout.arg_align);
    try testing.expectEqual(@as(usize, 8), layout.command_align);
    try testing.expectEqual(@as(usize, 8), layout.host_align);
    try testing.expectEqual(@as(usize, 8), layout.registrar_align);
}

test "event field offsets match the C struct order" {
    try testing.expectEqual(@as(usize, 0), @offsetOf(Event, "start"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Event, "end"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Event, "style_name"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(Event, "actor"));
    try testing.expectEqual(@as(usize, 32), @offsetOf(Event, "text"));
    try testing.expectEqual(@as(usize, 40), @offsetOf(Event, "note"));
    try testing.expectEqual(@as(usize, 48), @offsetOf(Event, "effect"));
    try testing.expectEqual(@as(usize, 56), @offsetOf(Event, "layer"));
    try testing.expectEqual(@as(usize, 60), @offsetOf(Event, "margin_left"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(Event, "margin_right"));
    try testing.expectEqual(@as(usize, 68), @offsetOf(Event, "margin_vertical"));
    try testing.expectEqual(@as(usize, 72), @offsetOf(Event, "is_comment"));
}
