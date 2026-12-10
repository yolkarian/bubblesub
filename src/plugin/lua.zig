//! Lua 5.5 glue of the plugin host: the allocator hook, stack helpers and
//! errors raised from Zig.
//!
//! Lua reports errors with `longjmp`. A C function called from Lua that
//! raises (`raise`, `luaL_check*`, or any allocating Lua API call running out
//! of memory) skips the `defer`s of every Zig frame between it and the
//! protected call. The functions of the `bubblesub` library therefore do
//! their Zig work (with its cleanup) first and touch the Lua stack only
//! afterwards.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const c = @import("c_lua");
pub const State = c.lua_State;

/// Memory budget of one Lua state, enforced by [`alloc`].
pub const Memory = struct {
    gpa: Allocator,
    /// Bytes currently allocated by the state.
    used: usize = 0,
    /// Allocations beyond this fail (Lua raises "not enough memory").
    limit: usize,
};

/// Lua's allocations are aligned for any C type, like `malloc`.
const alignment = 16;

/// `lua_Alloc` on the program's allocator, so Lua's memory shows up in the
/// leak checks like everything else; `ud` is the state's [`Memory`].
fn alloc(ud: ?*anyopaque, ptr: ?*anyopaque, old_size: usize, new_size: usize) callconv(.c) ?*align(alignment) anyopaque {
    const memory: *Memory = @ptrCast(@alignCast(ud.?));
    // Without a block, `old_size` is the type of the new object, not a size.
    const old_ptr: ?[*]align(alignment) u8 = @ptrCast(@alignCast(ptr));
    const current = if (old_ptr != null) old_size else 0;
    if (new_size == 0) {
        if (old_ptr) |block| memory.gpa.free(block[0..old_size]);
        memory.used -= current;
        return null;
    }
    if (new_size > current and new_size - current > memory.limit - memory.used) return null;
    const block = if (old_ptr) |block|
        memory.gpa.realloc(block[0..old_size], new_size) catch return null
    else
        memory.gpa.alignedAlloc(u8, .fromByteUnits(alignment), new_size) catch return null;
    memory.used = memory.used - current + new_size;
    return block.ptr;
}

/// A new state allocating through `memory`, which must outlive it.
pub fn newState(memory: *Memory) ?*State {
    return c.lua_newstate(alloc, memory, c.luaL_makeseed(null));
}

/// The string at `index`, without converting numbers (which would change the
/// stack slot under a running `lua_next`).
pub fn stringAt(L: *State, index: c_int) ?[]const u8 {
    if (c.lua_type(L, index) != c.LUA_TSTRING) return null;
    var len: usize = 0;
    const ptr = c.lua_tolstring(L, index, &len) orelse return null;
    return ptr[0..len];
}

/// `luaL_checklstring` as a slice; valid while the value stays on the stack.
pub fn checkString(L: *State, arg: c_int) []const u8 {
    var len: usize = 0;
    const ptr = c.luaL_checklstring(L, arg, &len);
    return ptr[0..len];
}

/// [`checkString`] for an optional argument (`nil` or absent → `null`).
pub fn optString(L: *State, arg: c_int) ?[]const u8 {
    if (c.lua_type(L, arg) <= c.LUA_TNIL) return null;
    return checkString(L, arg);
}

pub fn pushString(L: *State, text: []const u8) void {
    _ = c.lua_pushlstring(L, text.ptr, text.len);
}

pub fn pop(L: *State, count: c_int) void {
    c.lua_settop(L, -count - 1);
}

/// Raises a Lua error with a formatted message prefixed by the position of
/// the calling Lua code (`luaL_error` without C varargs).
pub fn raise(L: *State, comptime format: []const u8, args: anytype) noreturn {
    raiseAt(L, 1, format, args);
}

/// [`raise`] with the position of the function at stack `level` (0 inside a
/// hook: the hooked Lua function itself).
pub fn raiseAt(L: *State, level: c_int, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [1024]u8 = undefined;
    c.luaL_where(L, level);
    pushString(L, formatTruncated(&buffer, format, args));
    c.lua_concat(L, 2);
    _ = c.lua_error(L);
    unreachable;
}

/// `luaL_argerror` with a formatted message: "bad argument #arg to 'name'
/// (message)".
pub fn argError(L: *State, arg: c_int, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [1024]u8 = undefined;
    const message = formatTruncated(buffer[0 .. buffer.len - 1], format, args);
    buffer[message.len] = 0;
    _ = c.luaL_argerror(L, arg, @ptrCast(&buffer));
    unreachable;
}

/// The formatted text, cut to fit `buffer`.
fn formatTruncated(buffer: []u8, comptime format: []const u8, args: anytype) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print(format, args) catch {};
    return writer.buffered();
}

/// The C function of a Lua closure always gets a state.
pub fn state(L: ?*State) *State {
    return L.?;
}

const testing = std.testing;

test "the allocator enforces the memory budget" {
    var memory: Memory = .{ .gpa = testing.allocator, .limit = 1 << 20 };
    const L = newState(&memory) orelse return error.OutOfMemory;
    defer c.lua_close(L);
    try testing.expect(memory.used > 0);
    c.luaL_requiref(L, "string", c.luaopen_string, 1);
    pop(L, 1);

    // 4 MiB do not fit into 1 MiB: the allocation fails and Lua raises (a
    // runtime error from the string buffer, `LUA_ERRMEM` elsewhere).
    try testing.expectEqual(c.LUA_OK, c.luaL_loadstring(L, "return ('x'):rep(4 * 1024 * 1024)"));
    try testing.expect(c.lua_pcallk(L, 0, 1, 0, 0, null) != c.LUA_OK);
    try testing.expectEqualStrings("not enough memory", stringAt(L, -1).?);
    pop(L, 1);
    try testing.expect(memory.used < memory.limit);

    try testing.expectEqual(c.LUA_OK, c.luaL_loadstring(L, "return ('x'):rep(1000)"));
    try testing.expectEqual(c.LUA_OK, c.lua_pcallk(L, 0, 1, 0, 0, null));
    try testing.expectEqual(@as(usize, 1000), stringAt(L, -1).?.len);
}
