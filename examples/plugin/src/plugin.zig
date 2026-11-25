//! Example bubblesub plugin: `sub-swap-text-note`.
//!
//! Swaps the text and the note of the subtitles chosen by a
//! `SubtitlesSelection` expression (`-t/--target`, default `selected`), as a
//! single undo step, and selects the lines it changed. A second, smaller
//! command (`plugin-line-count`) demonstrates read-only access to the events
//! and the playhead. Both return a structured result (`set_result`, ABI 2),
//! which `bubblesub-cli` prints.
//!
//! The plugin speaks the C ABI described by `bubblesub_plugin.h`; in Zig the
//! same declarations come from `abi.zig` (`@import("bubblesub_plugin")`, see
//! build.zig). Build and installation steps are in README.md.

const std = @import("std");
const abi = @import("bubblesub_plugin");

// ---------------------------------------------------------------------------
// Command: sub-swap-text-note
// ---------------------------------------------------------------------------

/// Argument of the target selection (`-t`/`--target`), like the `target`
/// argument of every built-in editing command.
const target_arg: abi.Arg = .{
    .dest = "target",
    .flags = &.{ "-t", "--target" },
    .flag_count = 2,
    .action = @backingInt(abi.ArgAction.store),
    .const_value = null,
    .default_value = "selected",
    .required = 0,
    .optional_positional = 0,
    .choices = null,
    .choice_count = 0,
    .metavar = null,
    .help = "subtitles to process",
    .group = -1,
};

const swap_command: abi.Command = .{
    .names = &.{ "sub-swap-text-note", "swap-text-note" },
    .name_count = 2,
    .help_text = "Swaps the text and the notes of given subtitles.",
    .help_text_extra = "Notes keep line breaks as \\N, exactly like the text, so the swap is lossless.",
    .silent = 0,
    .args = @ptrCast(&target_arg),
    .arg_count = 1,
    .groups = null,
    .group_count = 0,
    .is_enabled = null,
    .run = runSwap,
};

/// The command body: resolve the target, swap the fields of every line, then
/// record one undo step and select the changed lines.
fn runSwap(host: *const abi.Host, cmd_ctx: ?*anyopaque) callconv(.c) c_int {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `arg_str` points into memory that the next host call may reuse: copy it.
    const target_ptr = host.arg_str(cmd_ctx, "target");
    const target = if (target_ptr) |text|
        arena.dupeSentinel(u8, std.mem.span(text), 0) catch return fail(host, cmd_ctx, "out of memory")
    else
        arena.dupeSentinel(u8, "selected", 0) catch return fail(host, cmd_ctx, "out of memory");

    const capacity = host.event_count(host.ctx);
    const indexes = arena.alloc(usize, capacity) catch return fail(host, cmd_ctx, "out of memory");
    const resolved = host.eval_subtitles(cmd_ctx, target.ptr, indexes.ptr, indexes.len);
    if (resolved < 0) return fail(host, cmd_ctx, "invalid subtitle selection");
    const count: usize = @intCast(resolved);
    if (count == 0) return fail(host, cmd_ctx, "nothing to update");

    var changed: usize = 0;
    var skipped: usize = 0;
    for (indexes[0..count]) |index| {
        var event: abi.Event = undefined;
        if (host.event_get(host.ctx, index, &event) != 0) {
            skipped += 1;
            continue;
        }
        // Both fields are host-owned: duplicate them before calling a setter.
        const text = arena.dupeSentinel(u8, std.mem.span(event.text), 0) catch
            return fail(host, cmd_ctx, "out of memory");
        const note = arena.dupeSentinel(u8, std.mem.span(event.note), 0) catch
            return fail(host, cmd_ctx, "out of memory");
        if (std.mem.eql(u8, text, note)) continue;

        if (host.event_set_text(host.ctx, index, note.ptr) != 0 or
            host.event_set_note(host.ctx, index, text.ptr) != 0)
        {
            skipped += 1;
            continue;
        }
        indexes[changed] = index;
        changed += 1;
    }

    if (changed == 0) {
        if (skipped != 0) return fail(host, cmd_ctx, "nothing could be updated");
        host.fail(cmd_ctx, "the text and the note are identical in every line");
        return @backingInt(abi.RunResult.err);
    }

    // One undo step for the whole batch, like `with api.undo.capture():`.
    _ = host.undo_push(host.ctx);
    // Show the user which lines changed, like `sub-set`.
    _ = host.selection_set(host.ctx, indexes.ptr, changed);

    logf(host, .info, "swapped text and notes in {d} subtitle(s)", .{changed});
    if (skipped != 0) logf(host, .warning, "{d} subtitle(s) could not be read or updated", .{skipped});

    // The structured result `bubblesub-cli` prints: the changed lines,
    // numbered from 1 like the subtitle grid.
    const lines = arena.alloc(usize, changed) catch return fail(host, cmd_ctx, "out of memory");
    for (lines, indexes[0..changed]) |*line, index| line.* = index + 1;
    setResult(host, cmd_ctx, arena, .{ .swapped = lines, .skipped = skipped });
    return @backingInt(abi.RunResult.ok);
}

// ---------------------------------------------------------------------------
// Command: plugin-line-count
// ---------------------------------------------------------------------------

const count_command: abi.Command = .{
    .names = &.{"plugin-line-count"},
    .name_count = 1,
    .help_text = "Logs how many subtitle lines the file has.",
    .help_text_extra = "Shows the read-only half of the host API: events, selection and the playhead.",
    .silent = 0,
    .args = null,
    .arg_count = 0,
    .groups = null,
    .group_count = 0,
    .is_enabled = null,
    .run = runCount,
};

fn runCount(host: *const abi.Host, cmd_ctx: ?*anyopaque) callconv(.c) c_int {
    const events = host.event_count(host.ctx);
    const selected = host.selection_count(host.ctx);
    const pts = host.current_pts(host.ctx);
    const style = host.default_style_name(host.ctx);

    logf(host, .info, "{d} subtitle(s), {d} selected, playhead at {d} ms, default style \"{s}\"", .{
        events,
        selected,
        pts,
        std.mem.span(style),
    });

    var audio_start: i64 = 0;
    var audio_end: i64 = 0;
    if (host.audio_selection(host.ctx, &audio_start, &audio_end) == 0) {
        logf(host, .debug, "audio selection: {d}..{d} ms ({d} ms)", .{
            audio_start,
            audio_end,
            audio_end - audio_start,
        });
    } else {
        host.log(host.ctx, @backingInt(abi.LogLevel.debug), "audio selection: none");
    }

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    setResult(host, cmd_ctx, arena_state.allocator(), .{ .events = events, .selected = selected, .pts = pts });
    return @backingInt(abi.RunResult.ok);
}

// ---------------------------------------------------------------------------
// Plugin entry points
// ---------------------------------------------------------------------------

/// Registers the commands and the "Subtitle tools" submenu of the "Plugins"
/// menu (`MENU = [SubMenu("&Subtitle tools", …)]` in the Python plugin).
export fn bubblesub_plugin_init(host: *const abi.Host, reg: *const abi.Registrar) callconv(.c) c_int {
    if (host.abi_version != abi.ABI_VERSION) return 1;
    if (reg.add_command(reg.ctx, &swap_command) != 0) return 1;
    if (reg.add_command(reg.ctx, &count_command) != 0) return 1;

    const menu = [_]struct { path: [:0]const u8, cmdline: [:0]const u8 }{
        .{ .path = "&Subtitle tools/&Swap text and notes", .cmdline = "sub-swap-text-note" },
        .{ .path = "&Subtitle tools/Swap in &all subtitles", .cmdline = "sub-swap-text-note --target=all" },
        .{ .path = "&Subtitle tools/-", .cmdline = "" },
        .{ .path = "&Subtitle tools/&Count lines", .cmdline = "plugin-line-count" },
    };
    for (menu) |item| {
        if (reg.add_menu_item(reg.ctx, item.path.ptr, item.cmdline.ptr) != 0) return 1;
    }
    return 0;
}

/// `on_unload`: nothing to release (the host owns everything the plugin
/// registered), but the log line shows when a reload happened.
export fn bubblesub_plugin_unload(host: *const abi.Host) callconv(.c) void {
    host.log(host.ctx, @backingInt(abi.LogLevel.debug), "sub-swap plugin unloaded");
}

/// The ABI version this plugin was built against; the host refuses other
/// versions before calling `bubblesub_plugin_init`.
export fn bubblesub_plugin_abi_version() callconv(.c) u32 {
    return abi.ABI_VERSION;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Hands `value` to the host as the command's structured result (ABI 2).
fn setResult(host: *const abi.Host, cmd_ctx: ?*anyopaque, arena: std.mem.Allocator, value: anytype) void {
    const json = std.json.Stringify.valueAlloc(arena, value, .{}) catch return;
    const text = arena.dupeSentinel(u8, json, 0) catch return;
    _ = host.set_result(cmd_ctx, text.ptr);
}

/// Reports a `CommandError` with `message`.
fn fail(host: *const abi.Host, cmd_ctx: ?*anyopaque, message: [*:0]const u8) c_int {
    host.fail(cmd_ctx, message);
    return @backingInt(abi.RunResult.err);
}

/// Formats a log line with a small stack buffer; longer messages are
/// truncated to the buffer, which is plenty for diagnostics.
fn logf(host: *const abi.Host, level: abi.LogLevel, comptime format: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buffer, format, args, 0) catch return;
    host.log(host.ctx, @backingInt(level), text.ptr);
}
