//! Text edit backed by neovim (port of `bubblesub/ui/vim_text_edit.py`).
//!
//! The Qt original embeds a neovim process (`nvim --embed --headless`) and
//! talks msgpack-RPC to it through `pynvim`. The widget mirrors the editor's
//! text into the neovim buffer whenever the user types: keystrokes are
//! forwarded to neovim, and after every key neovim's buffer, mode and cursor
//! are read back and applied to the `GtkTextView`.
//!
//! The port keeps the same architecture:
//!
//! * [`VimSession`] is the msgpack-RPC client: requests are packed and
//!   responses decoded with msgpack-c,
//! * [`VimTextEdit`] is the widget: a `GtkTextView` plus the synchronisation
//!   logic of `VimTextEdit._sync_ui`,
//! * the pure position helpers (`byte_pos_to_string_pos`,
//!   `rel_pos_to_abs_pos`) and the visual-mode range computation are plain
//!   functions so they can be unit tested without a display.
//!
//! Differences that cannot be reproduced in GTK: `setCursorWidth` (GTK has no
//! cursor width) and Qt's `ExtraSelection`s, which are replaced by a text tag
//! painted with the theme highlight colours.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");

const gtk = @import("gtk.zig");
const c = gtk.c;
const mp = @import("c_msgpack");

/// `KEYMAP` of the original: key presses that neovim spells with a symbolic
/// name instead of the character they produce.
pub const KeyBinding = struct {
    keyval: c.guint,
    keys: []const u8,
};

pub const keymap = [_]KeyBinding{
    .{ .keyval = c.GDK_KEY_Return, .keys = "<CR>" },
    .{ .keyval = c.GDK_KEY_KP_Enter, .keys = "<CR>" },
    .{ .keyval = c.GDK_KEY_Escape, .keys = "\x1b" },
    .{ .keyval = c.GDK_KEY_BackSpace, .keys = "<BS>" },
    .{ .keyval = c.GDK_KEY_Delete, .keys = "<Del>" },
    .{ .keyval = c.GDK_KEY_Right, .keys = "<Right>" },
    .{ .keyval = c.GDK_KEY_Left, .keys = "<Left>" },
    .{ .keyval = c.GDK_KEY_Up, .keys = "<Up>" },
    .{ .keyval = c.GDK_KEY_Down, .keys = "<Down>" },
    .{ .keyval = c.GDK_KEY_Home, .keys = "<Home>" },
    .{ .keyval = c.GDK_KEY_End, .keys = "<End>" },
};

/// The neovim spelling of `keyval`, or null for keys that are typed as text.
pub fn nvimKeysFor(keyval: c.guint) ?[]const u8 {
    for (keymap) |binding| {
        if (binding.keyval == keyval) return binding.keys;
    }
    return null;
}

/// The text a key press inserts (`QKeyEvent.text()` in the original).
///
/// Printable keys yield their UTF-8 encoding; Ctrl+letter yields the matching
/// control character (Qt does the same in `text()`); everything else yields
/// null, which makes the widgets pass the event on to the text view.
pub fn keyText(keyval: c.guint, state: c.GdkModifierType, buffer: *[8]u8) ?[]const u8 {
    const unicode = c.gdk_keyval_to_unicode(keyval);
    if (unicode == 0) return null;
    if (state & c.GDK_CONTROL_MASK != 0 and unicode < 0x80) {
        const lowered = std.ascii.toLower(@intCast(unicode));
        if (lowered >= 'a' and lowered <= 'z') {
            buffer[0] = lowered - 'a' + 1;
            return buffer[0..1];
        }
        if (unicode == ' ') {
            buffer[0] = 0;
            return buffer[0..1];
        }
    }
    if (unicode < 0x20 or unicode == 0x7f) return null;
    const len = std.unicode.utf8Encode(@intCast(unicode), buffer) catch return null;
    return buffer[0..len];
}

/// Number of Unicode code points in `text`.
pub fn charCount(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        // Every byte that is not a continuation byte starts a code point.
        if (byte & 0xc0 != 0x80) count += 1;
    }
    return count;
}

/// `byte_pos_to_string_pos`: the code point index of byte offset `col_b` of
/// line `row`.
///
/// Python decodes the byte prefix; this port counts the code points that lie
/// completely inside the prefix, so a `col_b` that falls into the middle of a
/// sequence yields the index of the character it belongs to.
pub fn bytePosToStringPos(lines: []const []const u8, col_b: usize, row: usize) usize {
    if (row >= lines.len) return 0;
    const line = lines[row];
    const end = @min(col_b, line.len);
    var index: usize = 0;
    var i: usize = 0;
    while (i < end) {
        const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        if (i + seq_len > end) break;
        index += 1;
        i += seq_len;
    }
    return index;
}

/// `rel_pos_to_abs_pos`: the absolute code point position of (`row`, `col`).
pub fn relPosToAbsPos(lines: []const []const u8, row: usize, col: usize) usize {
    var position: usize = 0;
    var y: usize = 0;
    while (y < lines.len and y < row) : (y += 1) {
        position += charCount(lines[y]) + 1;
    }
    if (row >= lines.len) return position;
    return position + @min(charCount(lines[row]), col);
}

/// A buffer position: 0-based line and code point column.
pub const Position = struct {
    row: usize = 0,
    col: usize = 0,
};

/// A highlighted range of the document, as code point offsets into the
/// joined buffer text (`end` is exclusive).
pub const Range = struct {
    start: usize,
    end: usize,
};

/// The extra selections `_sync_ui` builds for the visual modes.
///
/// `mode` is neovim's mode string: `"v"` (character-wise), `"V"` (line-wise)
/// or `"\x16"` (block-wise). Other modes highlight nothing.
pub fn selectionRanges(
    gpa: Allocator,
    lines: []const []const u8,
    mode: []const u8,
    start: Position,
    end: Position,
) Allocator.Error![]Range {
    if (std.mem.eql(u8, mode, "v")) {
        // `cursor1.setPosition(start); cursor1.setPosition(end, KeepAnchor)`
        // plus one-character selections on both ends.
        const start_pos = relPosToAbsPos(lines, start.row, start.col);
        const end_pos = relPosToAbsPos(lines, end.row, end.col);
        const ranges = try gpa.alloc(Range, 3);
        ranges[0] = .{ .start = @min(start_pos, end_pos), .end = @max(start_pos, end_pos) + 1 };
        ranges[1] = .{ .start = start_pos, .end = start_pos + 1 };
        ranges[2] = .{ .start = end_pos, .end = end_pos + 1 };
        return ranges;
    }

    if (std.mem.eql(u8, mode, "V")) {
        // Line-wise: from the beginning of the first line to the end of the
        // last one.
        const first = @min(start.row, end.row);
        const last = @max(start.row, end.row);
        const ranges = try gpa.alloc(Range, 1);
        ranges[0] = .{
            .start = relPosToAbsPos(lines, first, 0),
            .end = relPosToAbsPos(lines, last, charCount(lines[@min(last, lines.len -| 1)])) +
                @intFromBool(last + 1 < lines.len),
        };
        return ranges;
    }

    if (std.mem.eql(u8, mode, "\x16")) {
        // Block-wise: one range per row, between the two columns.
        const first = @min(start.row, end.row);
        const last = @max(start.row, end.row);
        var ranges: std.ArrayList(Range) = .empty;
        errdefer ranges.deinit(gpa);
        var row = first;
        while (row <= last and row < lines.len) : (row += 1) {
            // A `QTextCursor` keeps anchor and position separately; the
            // painted selection always runs from the lower to the higher
            // offset, so both branches normalize their ends.
            const from = relPosToAbsPos(lines, row, start.col);
            const to = relPosToAbsPos(lines, row, end.col);
            const range: Range = if (end.col >= start.col)
                .{ .start = from, .end = to + 1 }
            else
                .{ .start = from + 1, .end = to };
            try ranges.append(gpa, .{ .start = @min(range.start, range.end), .end = @max(range.start, range.end) });
        }
        return ranges.toOwnedSlice(gpa);
    }

    return &.{};
}

/// Python's `str.splitlines()` for the line separators a text view can hold.
///
/// The caller owns the result (and every line in it); free it with
/// [`freeLines`].
pub fn splitLines(gpa: Allocator, text: []const u8) Allocator.Error![][]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |line| gpa.free(line);
        lines.deinit(gpa);
    }

    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        const separators: ?usize = switch (ch) {
            '\r' => if (i + 1 < text.len and text[i + 1] == '\n') 2 else 1,
            '\n', 0x0b, 0x0c, 0x1c, 0x1d, 0x1e => 1,
            else => null,
        };
        if (separators) |len| {
            try lines.append(gpa, try gpa.dupe(u8, text[start..i]));
            i += len - 1;
            start = i + 1;
        }
    }
    if (start < text.len) {
        try lines.append(gpa, try gpa.dupe(u8, text[start..]));
    }
    return lines.toOwnedSlice(gpa);
}

/// Frees a slice returned by [`splitLines`].
pub fn freeLines(gpa: Allocator, lines: [][]u8) void {
    for (lines) |line| gpa.free(line);
    gpa.free(lines);
}

/// Joins `lines` with `\n` (`"\n".join(lines)`); the caller owns the result.
pub fn joinLines(gpa: Allocator, lines: []const []const u8) Allocator.Error![]u8 {
    var size: usize = 0;
    for (lines, 0..) |line, i| {
        size += line.len;
        if (i + 1 < lines.len) size += 1;
    }
    const out = try gpa.alloc(u8, size);
    var offset: usize = 0;
    for (lines, 0..) |line, i| {
        @memcpy(out[offset .. offset + line.len], line);
        offset += line.len;
        if (i + 1 < lines.len) {
            out[offset] = '\n';
            offset += 1;
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// msgpack-c glue
// ---------------------------------------------------------------------------
//
// Requests are built as `msgpack_object` trees and serialised by the
// library's own `msgpack_pack_object`. The header-only `msgpack_pack_str`
// family cannot be used: translate-c mistranslates its byte-access macros
// (`&((uint8_t*)&d)[0]` becomes indexing a single-item pointer).

/// One request parameter, in the shapes the neovim API calls below use.
pub const Param = union(enum) {
    boolean: bool,
    int: i64,
    string: []const u8,
    array_string: []const []const u8,
};

/// msgpack object lengths are 32-bit.
fn objectLen(len: usize) error{WriteFailed}!u32 {
    return std.math.cast(u32, len) orelse error.WriteFailed;
}

fn boolObject(value: bool) mp.msgpack_object {
    return .{ .type = mp.MSGPACK_OBJECT_BOOLEAN, .via = .{ .boolean = value } };
}

fn intObject(value: i64) mp.msgpack_object {
    return if (value >= 0)
        .{ .type = mp.MSGPACK_OBJECT_POSITIVE_INTEGER, .via = .{ .u64 = @intCast(value) } }
    else
        .{ .type = mp.MSGPACK_OBJECT_NEGATIVE_INTEGER, .via = .{ .i64 = value } };
}

/// A string object borrowing `text`.
fn strObject(text: []const u8) error{WriteFailed}!mp.msgpack_object {
    return .{ .type = mp.MSGPACK_OBJECT_STR, .via = .{ .str = .{ .size = try objectLen(text.len), .ptr = text.ptr } } };
}

/// An array object borrowing `items`.
fn arrayObject(items: []mp.msgpack_object) error{WriteFailed}!mp.msgpack_object {
    return .{ .type = mp.MSGPACK_OBJECT_ARRAY, .via = .{ .array = .{ .size = try objectLen(items.len), .ptr = items.ptr } } };
}

/// Integer value of a decoded object (neovim sends integral floats and
/// booleans in places where numbers are expected, so those convert too).
fn objectInt(object: mp.msgpack_object) ?i64 {
    return switch (object.type) {
        mp.MSGPACK_OBJECT_POSITIVE_INTEGER => std.math.cast(i64, object.via.u64) orelse std.math.maxInt(i64),
        mp.MSGPACK_OBJECT_NEGATIVE_INTEGER => object.via.i64,
        mp.MSGPACK_OBJECT_FLOAT32, mp.MSGPACK_OBJECT_FLOAT64 => if (object.via.f64 == @trunc(object.via.f64))
            std.math.lossyCast(i64, object.via.f64)
        else
            null,
        mp.MSGPACK_OBJECT_BOOLEAN => @intFromBool(object.via.boolean),
        else => null,
    };
}

fn objectBool(object: mp.msgpack_object) ?bool {
    return switch (object.type) {
        mp.MSGPACK_OBJECT_BOOLEAN => object.via.boolean,
        mp.MSGPACK_OBJECT_POSITIVE_INTEGER, mp.MSGPACK_OBJECT_NEGATIVE_INTEGER => object.via.i64 != 0,
        else => null,
    };
}

/// Text of a string (or binary) object; points into the decoded message.
fn objectString(object: mp.msgpack_object) ?[]const u8 {
    const ptr, const size = switch (object.type) {
        mp.MSGPACK_OBJECT_STR => .{ object.via.str.ptr, object.via.str.size },
        mp.MSGPACK_OBJECT_BIN => .{ object.via.bin.ptr, object.via.bin.size },
        else => return null,
    };
    return if (size == 0) "" else ptr[0..size];
}

fn objectArray(object: mp.msgpack_object) ?[]const mp.msgpack_object {
    if (object.type != mp.MSGPACK_OBJECT_ARRAY) return null;
    const array = object.via.array;
    return if (array.size == 0) &.{} else array.ptr[0..array.size];
}

/// Value of a map key (`nvim_get_mode` returns `{mode, blocking}`).
fn objectField(object: mp.msgpack_object, name: []const u8) ?mp.msgpack_object {
    if (object.type != mp.MSGPACK_OBJECT_MAP) return null;
    const map = object.via.map;
    if (map.size == 0) return null;
    for (map.ptr[0..map.size]) |entry| {
        const key = objectString(entry.key) orelse continue;
        if (std.mem.eql(u8, key, name)) return entry.val;
    }
    return null;
}

// ---------------------------------------------------------------------------
// neovim session
// ---------------------------------------------------------------------------

/// `nvim_get_mode` answer: `{"mode": "n", "blocking": false}`.
pub const Mode = struct {
    buffer: [16]u8 = @splat(0),
    len: usize = 0,
    blocking: bool = false,

    pub fn name(self: *const Mode) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn is(self: *const Mode, value: []const u8) bool {
        return std.mem.eql(u8, self.name(), value);
    }
};

/// The state of a neovim process's msgpack-RPC channel.
///
/// Errors mirror `OSError`/`pynvim` failures: any of them means the session is
/// unusable and the widget has to restart it.
pub const SessionError = error{ EndOfStream, ReadFailed, WriteFailed, ProtocolError, OutOfMemory } || Io.Cancelable;

/// Free space requested from the unpacker before every read of neovim's
/// output.
const read_chunk = 16 * 1024;

/// The `result` of one RPC response as decoded by msgpack-c. `object` points
/// into the message's zone, which `deinit` releases.
pub const Response = struct {
    unpacked: mp.msgpack_unpacked,
    object: mp.msgpack_object,

    pub fn deinit(self: *Response) void {
        mp.msgpack_unpacked_destroy(&self.unpacked);
    }
};

pub const VimSession = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    /// msgpack-c's streaming decoder over neovim's stdout. It owns the receive
    /// buffer, so bytes of a following message survive between calls.
    unpacker: mp.msgpack_unpacker,
    next_msg_id: i64 = 1,
    /// Extra `nvim` arguments (`vim_arguments` of the widget).
    arguments: []const []const u8,

    /// Starts `nvim --embed --headless [arguments]` and connects RPC to it.
    pub fn create(gpa: Allocator, io: Io, arguments: []const []const u8) SessionError!*VimSession {
        const self = try gpa.create(VimSession);
        errdefer gpa.destroy(self);

        const argv = try gpa.alloc([]const u8, 3 + arguments.len);
        defer gpa.free(argv);
        argv[0] = "nvim";
        argv[1] = "--embed";
        argv[2] = "--headless";
        for (arguments, 0..) |argument, i| argv[3 + i] = argument;

        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return error.WriteFailed;
        errdefer child.kill(io);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .child = child,
            .unpacker = undefined,
            .arguments = arguments,
        };
        if (!mp.msgpack_unpacker_init(&self.unpacker, mp.MSGPACK_UNPACKER_INIT_BUFFER_SIZE)) return error.OutOfMemory;
        errdefer mp.msgpack_unpacker_destroy(&self.unpacker);

        // `_restart_session`: pynvim sends these right after connecting.
        try self.command("set clipboard+=unnamed");
        try self.command("set clipboard+=unnamedplus");
        return self;
    }

    pub fn destroy(self: *VimSession) void {
        const gpa = self.gpa;
        if (self.child.id != null) self.child.kill(self.io);
        mp.msgpack_unpacker_destroy(&self.unpacker);
        gpa.destroy(self);
    }

    /// Sends one RPC request and returns its result (release it with
    /// `Response.deinit`); notifications that arrive in between are dropped.
    pub fn call(self: *VimSession, method: []const u8, params: []const Param) SessionError!Response {
        const msg_id = self.next_msg_id;
        self.next_msg_id += 1;
        try self.send(msg_id, method, params);

        while (true) {
            var response: Response = .{ .unpacked = undefined, .object = undefined };
            mp.msgpack_unpacked_init(&response.unpacked);
            const result = self.receiveResult(msg_id, &response.unpacked) catch |err| {
                response.deinit();
                return err;
            };
            if (result) |object| {
                response.object = object;
                return response;
            }
            response.deinit();
        }
    }

    /// Most parameters any of the calls below passes.
    const max_params = 5;

    /// Serialises the msgpack-RPC request `[0, msg_id, method, params]` with
    /// msgpack-c and writes it to neovim's stdin.
    fn send(self: *VimSession, msg_id: i64, method: []const u8, params: []const Param) SessionError!void {
        std.debug.assert(params.len <= max_params);
        var args: [max_params]mp.msgpack_object = undefined;
        // Element objects of the (single) string-list parameter.
        var items: []mp.msgpack_object = &.{};
        defer self.gpa.free(items);
        for (params, 0..) |param, i| {
            args[i] = switch (param) {
                .boolean => |v| boolObject(v),
                .int => |v| intObject(v),
                .string => |v| try strObject(v),
                .array_string => |values| blk: {
                    std.debug.assert(items.len == 0);
                    items = try self.gpa.alloc(mp.msgpack_object, values.len);
                    for (values, items) |value, *item| item.* = try strObject(value);
                    break :blk try arrayObject(items);
                },
            };
        }
        var request = [_]mp.msgpack_object{
            intObject(0),
            intObject(msg_id),
            try strObject(method),
            try arrayObject(args[0..params.len]),
        };

        var buffer: mp.msgpack_sbuffer = undefined;
        mp.msgpack_sbuffer_init(&buffer);
        defer mp.msgpack_sbuffer_destroy(&buffer);
        var packer: mp.msgpack_packer = undefined;
        mp.msgpack_packer_init(&packer, &buffer, mp.msgpack_sbuffer_write);
        // Non-zero only when the buffer cannot grow.
        if (mp.msgpack_pack_object(&packer, try arrayObject(&request)) != 0) return error.OutOfMemory;

        const stdin = self.child.stdin orelse return error.WriteFailed;
        stdin.writeStreamingAll(self.io, buffer.data[0..buffer.size]) catch return error.WriteFailed;
    }

    /// Decodes the next message into `unpacked`. Returns the result when it
    /// is the response to `msg_id`, null for notifications and stale
    /// responses.
    fn receiveResult(self: *VimSession, msg_id: i64, unpacked: *mp.msgpack_unpacked) SessionError!?mp.msgpack_object {
        try self.receive(unpacked);
        const fields = objectArray(unpacked.data) orelse return error.ProtocolError;
        if (fields.len < 1) return error.ProtocolError;
        const kind = objectInt(fields[0]) orelse return error.ProtocolError;

        if (kind == 2) return null; // notification
        if (kind != 1 or fields.len < 4) return error.ProtocolError;

        const response_id = objectInt(fields[1]) orelse return error.ProtocolError;
        if (response_id != msg_id) return null;
        if (fields[2].type != mp.MSGPACK_OBJECT_NIL) return error.ProtocolError;
        return fields[3];
    }

    /// Feeds neovim's output to the unpacker until one whole message is
    /// decoded.
    fn receive(self: *VimSession, unpacked: *mp.msgpack_unpacked) SessionError!void {
        while (true) {
            switch (mp.msgpack_unpacker_next(&self.unpacker, unpacked)) {
                mp.MSGPACK_UNPACK_SUCCESS => return,
                mp.MSGPACK_UNPACK_CONTINUE => try self.fill(),
                mp.MSGPACK_UNPACK_NOMEM_ERROR => return error.OutOfMemory,
                else => return error.ProtocolError,
            }
        }
    }

    /// Reads what neovim has written so far straight into the unpacker's
    /// buffer.
    fn fill(self: *VimSession) SessionError!void {
        if (!mp.msgpack_unpacker_reserve_buffer(&self.unpacker, read_chunk)) return error.OutOfMemory;
        const space = mp.msgpack_unpacker_buffer(&self.unpacker)[0..mp.msgpack_unpacker_buffer_capacity(&self.unpacker)];
        const stdout = self.child.stdout orelse return error.EndOfStream;
        const count = stdout.readStreaming(self.io, &.{space}) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.Canceled => return error.Canceled,
            else => return error.ReadFailed,
        };
        mp.msgpack_unpacker_buffer_consumed(&self.unpacker, count);
    }

    // -- convenience wrappers over the RPC calls the widget makes ----------

    /// `nvim.command`.
    pub fn command(self: *VimSession, text: []const u8) SessionError!void {
        var response = try self.call("nvim_command", &.{.{ .string = text }});
        response.deinit();
    }

    /// `nvim.input`.
    pub fn input(self: *VimSession, keys: []const u8) SessionError!void {
        var response = try self.call("nvim_input", &.{.{ .string = keys }});
        response.deinit();
    }

    /// `nvim.eval`; the returned number is the evaluated integer expression.
    pub fn evalInt(self: *VimSession, expression: []const u8) SessionError!i64 {
        var response = try self.call("nvim_eval", &.{.{ .string = expression }});
        defer response.deinit();
        return objectInt(response.object) orelse error.ProtocolError;
    }

    /// `nvim_get_mode`.
    pub fn getMode(self: *VimSession) SessionError!Mode {
        var response = try self.call("nvim_get_mode", &.{});
        defer response.deinit();

        var mode: Mode = .{};
        const name = objectString(objectField(response.object, "mode") orelse return error.ProtocolError) orelse
            return error.ProtocolError;
        const len = @min(name.len, mode.buffer.len);
        @memcpy(mode.buffer[0..len], name[0..len]);
        mode.len = len;
        mode.blocking = objectBool(objectField(response.object, "blocking") orelse return error.ProtocolError) orelse
            return error.ProtocolError;
        return mode;
    }

    /// The current buffer's lines (`list(nvim.current.buffer)`); the caller
    /// owns them (free with [`freeLines`]).
    pub fn getBufferLines(self: *VimSession, gpa: Allocator) SessionError![][]u8 {
        var response = try self.call("nvim_buf_get_lines", &.{
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = -1 },
            .{ .boolean = true },
        });
        defer response.deinit();

        const values = objectArray(response.object) orelse return error.ProtocolError;
        const lines = try gpa.alloc([]u8, values.len);
        errdefer gpa.free(lines);
        var filled: usize = 0;
        errdefer for (lines[0..filled]) |line| gpa.free(line);
        for (values, 0..) |value, i| {
            const text = objectString(value) orelse return error.ProtocolError;
            lines[i] = try gpa.dupe(u8, text);
            filled = i + 1;
        }
        return lines;
    }

    /// `nvim.current.buffer[:] = lines`.
    pub fn setBufferLines(self: *VimSession, lines: []const []const u8) SessionError!void {
        var response = try self.call("nvim_buf_set_lines", &.{
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = -1 },
            .{ .boolean = true },
            .{ .array_string = lines },
        });
        response.deinit();
    }

    /// `len(nvim.current.buffer)`: the number of lines.
    pub fn lineCount(self: *VimSession) SessionError!usize {
        var response = try self.call("nvim_buf_line_count", &.{.{ .int = 0 }});
        defer response.deinit();
        const value = objectInt(response.object) orelse return error.ProtocolError;
        return if (value > 0) @intCast(value) else 0;
    }

    /// `nvim.current.window.cursor`: 0-based line and *byte* column.
    pub fn getCursor(self: *VimSession) SessionError!PositionBytes {
        var response = try self.call("nvim_win_get_cursor", &.{.{ .int = 0 }});
        defer response.deinit();
        const values = objectArray(response.object) orelse return error.ProtocolError;
        if (values.len < 2) return error.ProtocolError;
        const row = objectInt(values[0]) orelse return error.ProtocolError;
        const col = objectInt(values[1]) orelse return error.ProtocolError;
        return .{
            .row = if (row > 0) @intCast(row - 1) else 0,
            .col = if (col > 0) @intCast(col) else 0,
        };
    }

    pub const PositionBytes = struct { row: usize, col: usize };

    /// `nvim.eval('getpos("<mark>")')` reduced to a 0-based line and byte
    /// column (the mark's 1-based values minus one, like the original).
    pub fn getPos(self: *VimSession, mark: []const u8, expression_buffer: []u8) SessionError!PositionBytes {
        const expression = std.fmt.bufPrint(expression_buffer, "getpos(\"{s}\")", .{mark}) catch
            return error.ProtocolError;
        var response = try self.call("nvim_eval", &.{.{ .string = expression }});
        defer response.deinit();

        const values = objectArray(response.object) orelse return error.ProtocolError;
        if (values.len < 4) return error.ProtocolError;
        const lnum = objectInt(values[1]) orelse return error.ProtocolError;
        const col = objectInt(values[2]) orelse return error.ProtocolError;
        return .{
            .row = if (lnum > 0) @intCast(lnum - 1) else 0,
            .col = if (col > 0) @intCast(col - 1) else 0,
        };
    }
};

// ---------------------------------------------------------------------------
// the widget
// ---------------------------------------------------------------------------

/// Called when the text changed for a reason other than a programmatic write
/// (`textChanged` of the original, which the data mapper listens to).
pub const ChangedCallback = fn (ctx: *anyopaque, text: []const u8) void;

/// Intercepts a key press before it reaches neovim; returning true consumes
/// the key. Used by the editor's `TextEdit` for its `z` prefix and for
/// jumping to the neighbouring subtitles.
pub const KeyInterceptor = fn (
    ctx: *anyopaque,
    keyval: c.guint,
    unicode: u32,
    state: c.GdkModifierType,
) anyerror!bool;

/// A `GtkTextView` whose contents can be driven by neovim.
pub const VimTextEdit = struct {
    gpa: Allocator,
    io: Io,
    /// The `GtkTextView` (the focusable widget).
    view: gtk.Widget,
    buffer: *c.GtkTextBuffer,
    /// Scroll container around the view.
    scroller: gtk.Widget,
    /// Overlay parent of the view (`gtk_overlay_add_overlay` hosts the
    /// placeholders the editor puts over an empty view).
    overlay: gtk.Widget,

    nvim: ?*VimSession = null,
    vim_mode_enabled: bool = false,
    /// `vim_arguments` (e.g. `-u <nvimrc>`).
    vim_arguments: std.ArrayList([]u8) = .empty,
    /// `_signals_connected` of the original: while it is zero, the widget
    /// ignores its own text changes.
    signals_connected: usize = 1,

    on_changed: ?*const ChangedCallback = null,
    on_changed_ctx: ?*anyopaque = null,
    interceptor: ?*const KeyInterceptor = null,
    interceptor_ctx: ?*anyopaque = null,

    /// Tag used for the visual selections.
    selection_tag: ?*c.GtkTextTag = null,
    /// Per-widget CSS provider carrying the configured font.
    font_provider: ?*c.GtkCssProvider = null,

    pub fn create(gpa: Allocator, io: Io) !*VimTextEdit {
        const self = try gpa.create(VimTextEdit);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .view = c.gtk_text_view_new(),
            .buffer = undefined,
            .scroller = undefined,
            .overlay = undefined,
        };

        self.buffer = c.gtk_text_view_get_buffer(@ptrCast(self.view));
        // `setLineWrapMode(QPlainTextEdit.NoWrap)`.
        c.gtk_text_view_set_wrap_mode(@ptrCast(self.view), c.GTK_WRAP_NONE);
        // `setTabChangesFocus(True)`.
        c.gtk_text_view_set_accepts_tab(@ptrCast(self.view), gtk.FALSE);
        c.gtk_text_view_set_left_margin(@ptrCast(self.view), 4);
        c.gtk_text_view_set_top_margin(@ptrCast(self.view), 2);

        self.overlay = c.gtk_overlay_new();
        c.gtk_overlay_set_child(@ptrCast(self.overlay), self.view);
        self.scroller = c.gtk_scrolled_window_new();
        c.gtk_scrolled_window_set_policy(@ptrCast(self.scroller), c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(@ptrCast(self.scroller), self.overlay);
        c.gtk_widget_set_hexpand(self.scroller, gtk.TRUE);
        c.gtk_widget_set_vexpand(self.scroller, gtk.TRUE);
        c.gtk_widget_set_hexpand(self.view, gtk.TRUE);
        c.gtk_widget_set_vexpand(self.view, gtk.TRUE);

        _ = gtk.connect(self.buffer, "changed", onBufferChanged, self);
        _ = gtk.connect(self.view, "notify::has-focus", onFocusChanged, self);

        const keys = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
        _ = gtk.connect(keys, "key-pressed", onKeyPressed, self);
        c.gtk_widget_add_controller(self.view, keys);

        return self;
    }

    pub fn destroy(self: *VimTextEdit) void {
        const gpa = self.gpa;
        self.stopSession();
        if (self.font_provider) |provider| c.g_object_unref(@ptrCast(provider));
        for (self.vim_arguments.items) |argument| gpa.free(argument);
        self.vim_arguments.deinit(gpa);
        if (c.gtk_widget_get_parent(self.scroller) != null) c.gtk_widget_unparent(self.scroller);
        gpa.destroy(self);
    }

    pub fn root(self: *VimTextEdit) gtk.Widget {
        return self.scroller;
    }

    /// Adds a passive widget drawn over the text view (the placeholders of the
    /// editor's note field).
    pub fn addOverlay(self: *VimTextEdit, widget: gtk.Widget) void {
        c.gtk_overlay_add_overlay(@ptrCast(self.overlay), widget);
    }

    /// Registers the `textChanged` listener (a single one, like the mapper's
    /// connection in the original).
    pub fn connectChanged(self: *VimTextEdit, ctx: *anyopaque, func: *const ChangedCallback) void {
        self.on_changed_ctx = ctx;
        self.on_changed = func;
    }

    /// Sets the key interceptor (`TextEdit.keyPressEvent`).
    pub fn setInterceptor(self: *VimTextEdit, ctx: *anyopaque, func: *const KeyInterceptor) void {
        self.interceptor_ctx = ctx;
        self.interceptor = func;
    }

    /// Replaces `vim_arguments` (copied).
    pub fn setVimArguments(self: *VimTextEdit, arguments: []const []const u8) !void {
        const gpa = self.gpa;
        for (self.vim_arguments.items) |argument| gpa.free(argument);
        self.vim_arguments.clearRetainingCapacity();
        for (arguments) |argument| try self.vim_arguments.append(gpa, try gpa.dupe(u8, argument));
        if (self.nvim != null) self.restartSession();
    }

    /// `vim_mode_enabled` setter: restarts the session and re-syncs.
    pub fn setVimModeEnabled(self: *VimTextEdit, enabled: bool) void {
        if (self.vim_mode_enabled == enabled) return;
        self.vim_mode_enabled = enabled;
        self.restartSession();
        if (self.vim_mode_enabled and self.nvim != null) {
            self.signals_connected += 1;
            defer self.signals_connected -= 1;
            self.syncUi() catch self.restartSession();
        }
    }

    /// Whether a neovim session is currently connected (tests, diagnostics).
    pub fn hasSession(self: *const VimTextEdit) bool {
        return self.nvim != null;
    }

    /// The buffer contents with `\N` preserved as `\n` line breaks.
    pub fn bufferText(self: *VimTextEdit, gpa: Allocator) Allocator.Error![]u8 {
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(self.buffer, &start, &end);
        const raw = c.gtk_text_buffer_get_text(self.buffer, &start, &end, gtk.FALSE);
        if (raw == null) return gpa.dupe(u8, "");
        defer c.g_free(@ptrCast(raw));
        return gpa.dupe(u8, std.mem.span(raw));
    }

    /// Replaces the text without notifying the `textChanged` listener.
    pub fn setText(self: *VimTextEdit, text: []const u8) void {
        self.signals_connected += 1;
        defer self.signals_connected -= 1;
        self.writeText(text);
    }

    fn writeText(self: *VimTextEdit, text: []const u8) void {
        const z = self.gpa.dupeSentinel(u8, text, 0) catch return;
        defer self.gpa.free(z);
        c.gtk_text_buffer_set_text(self.buffer, z.ptr, @intCast(text.len));
    }

    /// Sets the text and puts the cursor at `position` (code points).
    pub fn setTextAndCursor(self: *VimTextEdit, text: []const u8, position: usize) void {
        self.setText(text);
        var iter: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(self.buffer, &iter, @intCast(position));
        c.gtk_text_buffer_place_cursor(self.buffer, &iter);
    }

    /// `reset()`: leave insert mode and re-sync.
    pub fn reset(self: *VimTextEdit) void {
        if (!self.vim_mode_enabled or self.nvim == null) return;
        self.signals_connected += 1;
        defer self.signals_connected -= 1;
        self.withReconnectGuard(struct {
            fn run(edit: *VimTextEdit) SessionError!void {
                const session = edit.nvim orelse return;
                try session.input("\x1b");
                try session.input("\x1b");
                try edit.syncUi();
            }
        }.run, self);
    }

    /// Sets the font of the view (`QFont` of the original) through a
    /// per-widget CSS provider.
    pub fn setFont(self: *VimTextEdit, family: ?[]const u8, point_size: ?i32) void {
        const gpa = self.gpa;
        if (self.font_provider) |provider| {
            c.gtk_style_context_remove_provider(
                c.gtk_widget_get_style_context(self.view),
                @ptrCast(provider),
            );
            c.g_object_unref(@ptrCast(provider));
            self.font_provider = null;
        }
        const css = std.fmt.allocPrint(gpa, "textview {{ font-family: \"{s}\"; font-size: {d}pt; }}", .{
            family orelse "sans",
            point_size orelse 10,
        }) catch return;
        defer gpa.free(css);

        const provider = c.gtk_css_provider_new();
        const z = gpa.dupeSentinel(u8, css, 0) catch {
            c.g_object_unref(@ptrCast(provider));
            return;
        };
        defer gpa.free(z);
        c.gtk_css_provider_load_from_string(provider, z.ptr);
        c.gtk_style_context_add_provider(
            c.gtk_widget_get_style_context(self.view),
            @ptrCast(provider),
            c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
        // `add_provider` takes a reference; drop ours so only the context holds
        // the provider, then keep the pointer for removal.
        self.font_provider = provider;
    }

    // -- session management ------------------------------------------------

    fn stopSession(self: *VimTextEdit) void {
        if (self.nvim) |session| {
            session.destroy();
            self.nvim = null;
        }
    }

    /// `_restart_session`.
    fn restartSession(self: *VimTextEdit) void {
        self.stopSession();
        if (!self.vim_mode_enabled) return;

        const arguments = self.vim_arguments.items;
        const session = VimSession.create(self.gpa, self.io, arguments) catch |err| {
            self.logSessionFailure(err);
            self.nvim = null;
            return;
        };
        self.nvim = session;

        // `_restart_session` syncs the editor into the fresh buffer.
        self.signals_connected += 1;
        defer self.signals_connected -= 1;
        self.syncUi() catch {
            self.stopSession();
        };
    }

    fn logSessionFailure(self: *VimTextEdit, err: anyerror) void {
        _ = self;
        std.log.warn("bubblesub: cannot start neovim: {s}", .{@errorName(err)});
    }

    fn withReconnectGuard(
        self: *VimTextEdit,
        comptime func: fn (*VimTextEdit) SessionError!void,
        edit: *VimTextEdit,
    ) void {
        if (self.vim_mode_enabled and self.nvim != null) {
            func(edit) catch {
                self.restartSession();
            };
        } else {
            func(edit) catch {};
        }
    }

    // -- synchronisation ---------------------------------------------------

    /// `_sync_ui`: pulls the buffer, mode and cursor out of neovim.
    fn syncUi(self: *VimTextEdit) SessionError!void {
        const session = self.nvim orelse return;

        var mode = try session.getMode();
        if (mode.blocking) return;

        const lines = try session.getBufferLines(self.gpa);
        defer freeLines(self.gpa, lines);
        const joined = try joinLines(self.gpa, lines);
        defer self.gpa.free(joined);

        const current = try self.bufferText(self.gpa);
        defer self.gpa.free(current);
        var start_buf: [64]u8 = undefined;
        var end_buf: [64]u8 = undefined;
        const start_mark = try session.getPos("v", &start_buf);
        const end_mark = try session.getPos(".", &end_buf);

        const start = Position{
            .row = @min(start_mark.row, lines.len -| 1),
            .col = bytePosToStringPos(lines, start_mark.col, @min(start_mark.row, lines.len -| 1)),
        };
        const end = Position{
            .row = @min(end_mark.row, lines.len -| 1),
            .col = bytePosToStringPos(lines, end_mark.col, @min(end_mark.row, lines.len -| 1)),
        };

        // Qt's `setPlainText` also moves the cursor; place it afterwards.
        const cursor = relPosToAbsPos(lines, end.row, end.col);
        if (!std.mem.eql(u8, current, joined)) {
            self.writeText(joined);
        } else {
            var iter: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_iter_at_offset(self.buffer, &iter, @intCast(cursor));
            c.gtk_text_buffer_place_cursor(self.buffer, &iter);
        }
        var iter: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(self.buffer, &iter, @intCast(cursor));
        c.gtk_text_buffer_place_cursor(self.buffer, &iter);

        const ranges = try selectionRanges(self.gpa, lines, mode.name(), start, end);
        defer self.gpa.free(ranges);
        self.applySelectionRanges(ranges);
    }

    /// Paints the visual selection ranges with the selection tag.
    fn applySelectionRanges(self: *VimTextEdit, ranges: []const Range) void {
        const tag = self.selectionTag() orelse return;

        var bounds_start: c.GtkTextIter = undefined;
        var bounds_end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(self.buffer, &bounds_start, &bounds_end);
        c.gtk_text_buffer_remove_tag(self.buffer, tag, &bounds_start, &bounds_end);

        for (ranges) |range| {
            var start: c.GtkTextIter = undefined;
            var end: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_iter_at_offset(self.buffer, &start, @intCast(range.start));
            c.gtk_text_buffer_get_iter_at_offset(self.buffer, &end, @intCast(range.end));
            c.gtk_text_buffer_apply_tag(self.buffer, tag, &start, &end);
        }
    }

    /// The tag of the visual selection, created on first use (`ExtraSelection`
    /// format: palette highlight background and highlighted text foreground).
    fn selectionTag(self: *VimTextEdit) ?*c.GtkTextTag {
        if (self.selection_tag) |tag| return tag;
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(self.buffer, &start, &end);
        const tag = c.gtk_text_buffer_create_tag(self.buffer, "vim-selection", @as(?[*:0]const u8, null));
        if (tag == null) return null;
        self.selection_tag = tag;
        return tag;
    }

    /// `_text_changed`: the text view is authoritative; push its content into
    /// neovim.
    fn pushTextToSession(self: *VimTextEdit) void {
        const session = self.nvim orelse return;
        const text = self.bufferText(self.gpa) catch return;
        defer self.gpa.free(text);
        const lines = splitLines(self.gpa, text) catch return;
        defer freeLines(self.gpa, lines);

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const borrowed = arena.alloc([]const u8, lines.len) catch return;
        for (lines, 0..) |line, i| borrowed[i] = line;

        session.input("\x1b") catch return;
        session.input("\x1b") catch return;
        session.command("%bufdo! bd!") catch return;
        session.setBufferLines(borrowed) catch return;
        session.input("\x1b") catch return;
    }
};

fn onBufferChanged(buffer: ?*c.GtkTextBuffer, data: ?*anyopaque) callconv(.c) void {
    _ = buffer;
    const self: *VimTextEdit = @ptrCast(@alignCast(data));
    if (self.signals_connected == 0) return;

    if (self.vim_mode_enabled and self.nvim != null) {
        self.signals_connected += 1;
        defer self.signals_connected -= 1;
        self.pushTextToSession();
    }

    if (self.on_changed) |func| {
        if (self.on_changed_ctx) |ctx| {
            const text = self.bufferText(self.gpa) catch return;
            defer self.gpa.free(text);
            func(ctx, text);
        }
    }
}

fn onFocusChanged(view: ?*c.GObject, pspec: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    _ = pspec;
    const self: *VimTextEdit = @ptrCast(@alignCast(data));
    const focused = c.gtk_widget_has_focus(@ptrCast(view)) != 0;
    if (!focused) return;
    if (!self.vim_mode_enabled or self.nvim == null) return;
    self.signals_connected += 1;
    defer self.signals_connected -= 1;
    self.syncUi() catch self.restartSession();
}

fn onKeyPressed(
    controller: ?*c.GtkEventControllerKey,
    keyval: c.guint,
    keycode: c.guint,
    state: c.GdkModifierType,
    data: ?*anyopaque,
) callconv(.c) c.gboolean {
    _ = controller;
    _ = keycode;
    const self: *VimTextEdit = @ptrCast(@alignCast(data));
    if (!self.vim_mode_enabled or self.nvim == null) return gtk.FALSE;
    return if (handleKey(self, keyval, state)) gtk.TRUE else gtk.FALSE;
}

/// `keyPressEvent`: forwards the key to neovim and re-syncs.
pub fn handleKey(self: *VimTextEdit, keyval: c.guint, state: c.GdkModifierType) bool {
    const session = self.nvim orelse return false;

    self.signals_connected += 1;
    defer self.signals_connected -= 1;

    const result = forwardKey(self, session, keyval, state);
    result catch {
        self.restartSession();
    };
    return true;
}

fn forwardKey(self: *VimTextEdit, session: *VimSession, keyval: c.guint, state: c.GdkModifierType) SessionError!void {
    const unicode = c.gdk_keyval_to_unicode(keyval);

    if (self.interceptor) |func| {
        if (self.interceptor_ctx) |ctx| {
            // The interceptor's own errors (a dead neovim session) mean the
            // key was not handled: let the text view have it.
            const consumed = func(ctx, keyval, unicode, state) catch return;
            if (consumed) return;
        }
    }

    if (nvimKeysFor(keyval)) |keys| {
        try session.input(keys);
    } else {
        var buffer: [8]u8 = undefined;
        if (keyText(keyval, state, &buffer)) |text| {
            try session.input(text);
        } else {
            return; // the original falls through to the text view
        }
    }
    try self.syncUi();
}

const testing = std.testing;

test "byte and code point positions" {
    const lines = [_][]const u8{ "abc", "h\u{e9}llo", "" };
    try testing.expectEqual(@as(usize, 3), charCount("abc"));
    try testing.expectEqual(@as(usize, 5), charCount("h\u{e9}llo"));
    try testing.expectEqual(@as(usize, 0), charCount(""));

    // "héllo": `é` is two bytes, so byte offset 2 is code point 1.
    try testing.expectEqual(@as(usize, 1), bytePosToStringPos(&lines, 2, 1));
    try testing.expectEqual(@as(usize, 2), bytePosToStringPos(&lines, 3, 1));
    // A byte offset inside a sequence counts the character it belongs to.
    try testing.expectEqual(@as(usize, 1), bytePosToStringPos(&lines, 1, 1));
    // Out of range rows and columns are clamped.
    try testing.expectEqual(@as(usize, 0), bytePosToStringPos(&lines, 9, 17));
    try testing.expectEqual(@as(usize, 3), bytePosToStringPos(&lines, 99, 0));

    try testing.expectEqual(@as(usize, 0), relPosToAbsPos(&lines, 0, 0));
    try testing.expectEqual(@as(usize, 2), relPosToAbsPos(&lines, 0, 2));
    try testing.expectEqual(@as(usize, 3), relPosToAbsPos(&lines, 0, 99));
    // Row 1 starts after "abc\n" (4 code points); "héllo" has 5.
    try testing.expectEqual(@as(usize, 4), relPosToAbsPos(&lines, 1, 0));
    try testing.expectEqual(@as(usize, 6), relPosToAbsPos(&lines, 1, 2));
    try testing.expectEqual(@as(usize, 10), relPosToAbsPos(&lines, 2, 0));
}

test "selection ranges follow the visual modes" {
    const gpa = testing.allocator;
    const lines = [_][]const u8{ "foo", "bar", "baz" };

    {
        const ranges = try selectionRanges(gpa, &lines, "v", .{ .row = 0, .col = 1 }, .{ .row = 1, .col = 1 });
        defer gpa.free(ranges);
        try testing.expectEqual(@as(usize, 3), ranges.len);
        try testing.expectEqual(Range{ .start = 1, .end = 6 }, ranges[0]);
        try testing.expectEqual(Range{ .start = 1, .end = 2 }, ranges[1]);
        try testing.expectEqual(Range{ .start = 5, .end = 6 }, ranges[2]);
    }

    {
        // A selection drawn backwards still covers both ends.
        const ranges = try selectionRanges(gpa, &lines, "v", .{ .row = 1, .col = 2 }, .{ .row = 0, .col = 0 });
        defer gpa.free(ranges);
        try testing.expectEqual(Range{ .start = 0, .end = 7 }, ranges[0]);
    }

    {
        const ranges = try selectionRanges(gpa, &lines, "V", .{ .row = 2, .col = 0 }, .{ .row = 0, .col = 2 });
        defer gpa.free(ranges);
        try testing.expectEqual(@as(usize, 1), ranges.len);
        try testing.expectEqual(Range{ .start = 0, .end = 11 }, ranges[0]);
    }

    {
        const ranges = try selectionRanges(gpa, &lines, "\x16", .{ .row = 0, .col = 0 }, .{ .row = 1, .col = 1 });
        defer gpa.free(ranges);
        try testing.expectEqual(@as(usize, 2), ranges.len);
        try testing.expectEqual(Range{ .start = 0, .end = 2 }, ranges[0]);
        try testing.expectEqual(Range{ .start = 4, .end = 6 }, ranges[1]);
    }

    {
        // A backwards block selection starts one character after the cursor.
        const ranges = try selectionRanges(gpa, &lines, "\x16", .{ .row = 0, .col = 2 }, .{ .row = 0, .col = 0 });
        defer gpa.free(ranges);
        try testing.expectEqual(@as(usize, 1), ranges.len);
        try testing.expectEqual(Range{ .start = 0, .end = 3 }, ranges[0]);
    }

    {
        const ranges = try selectionRanges(gpa, &lines, "n", .{ .row = 0, .col = 0 }, .{ .row = 0, .col = 1 });
        defer gpa.free(ranges);
        try testing.expectEqual(@as(usize, 0), ranges.len);
    }
}

test "splitLines matches python splitlines" {
    const gpa = testing.allocator;
    {
        const lines = try splitLines(gpa, "foo\nbar");
        defer freeLines(gpa, lines);
        try testing.expectEqual(@as(usize, 2), lines.len);
        try testing.expectEqualStrings("foo", lines[0]);
        try testing.expectEqualStrings("bar", lines[1]);
    }
    {
        // A trailing separator does not produce an empty last line.
        const lines = try splitLines(gpa, "foo\n");
        defer freeLines(gpa, lines);
        try testing.expectEqual(@as(usize, 1), lines.len);
        try testing.expectEqualStrings("foo", lines[0]);
    }
    {
        const lines = try splitLines(gpa, "");
        defer freeLines(gpa, lines);
        try testing.expectEqual(@as(usize, 0), lines.len);
    }
    {
        const lines = try splitLines(gpa, "a\r\nb\rc\nd");
        defer freeLines(gpa, lines);
        try testing.expectEqual(@as(usize, 4), lines.len);
        try testing.expectEqualStrings("a", lines[0]);
        try testing.expectEqualStrings("b", lines[1]);
        try testing.expectEqualStrings("c", lines[2]);
        try testing.expectEqualStrings("d", lines[3]);
    }
    {
        const lines = try splitLines(gpa, "a\n\nb");
        defer freeLines(gpa, lines);
        try testing.expectEqual(@as(usize, 3), lines.len);
        try testing.expectEqualStrings("", lines[1]);
    }
}

test "joinLines round trips" {
    const gpa = testing.allocator;
    const lines = [_][]const u8{ "foo", "", "bar" };
    const joined = try joinLines(gpa, &lines);
    defer gpa.free(joined);
    try testing.expectEqualStrings("foo\n\nbar", joined);
}

test "key text mirrors QKeyEvent.text" {
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("a", keyText(c.GDK_KEY_a, 0, &buffer).?);
    // Ctrl+R becomes the control character.
    try testing.expectEqualStrings("\x12", keyText(c.GDK_KEY_r, c.GDK_CONTROL_MASK, &buffer).?);
    // Non-printing keys carry no text.
    try testing.expectEqual(@as(?[]const u8, null), keyText(c.GDK_KEY_Return, 0, &buffer));
    try testing.expectEqualStrings("<CR>", nvimKeysFor(c.GDK_KEY_Return).?);
    try testing.expectEqual(@as(?[]const u8, null), nvimKeysFor(c.GDK_KEY_a));
}

/// Ported from `tests/ui/test_vim_text_edit.py`: the same key sequence must
/// produce the same buffer text and cursor position.
const vim_cases = [_]struct {
    keys: []const u8,
    text: []const u8,
    position: usize,
}{
    .{ .keys = "", .text = "", .position = 0 },
    .{ .keys = "ifoo", .text = "foo", .position = 3 },
    .{ .keys = "ifoo<Esc>", .text = "foo", .position = 2 },
    .{ .keys = "ifoo<CR>bar<Esc>", .text = "foo\nbar", .position = 6 },
    .{ .keys = "ifoo<Esc>^", .text = "foo", .position = 0 },
    .{ .keys = "ifoo<CR>bar<Esc>^", .text = "foo\nbar", .position = 4 },
    .{ .keys = "ifoo<CR>bar<Esc>2^", .text = "foo\nbar", .position = 4 },
    .{ .keys = "ifoo<Esc>0", .text = "foo", .position = 0 },
    .{ .keys = "ifoo<CR>bar<Esc>0", .text = "foo\nbar", .position = 4 },
    .{ .keys = "ifoo<CR>bar<Esc>20", .text = "foo\nbar", .position = 6 },
    .{ .keys = "ifoo<Esc>^$", .text = "foo", .position = 2 },
    .{ .keys = "ifoo<CR>bar<Esc>^$", .text = "foo\nbar", .position = 6 },
    .{ .keys = "ifoo<CR>bar<CR>baz<Esc>gg2$", .text = "foo\nbar\nbaz", .position = 6 },
    .{ .keys = "ifoo<Esc>2h", .text = "foo", .position = 0 },
    .{ .keys = "ifoo bar<Esc>gg2w", .text = "foo bar", .position = 7 },
    .{ .keys = "ifoo bar<CR>baz<Esc>gg2w", .text = "foo bar\nbaz", .position = 8 },
    .{ .keys = "i foo <Esc>0w", .text = " foo ", .position = 1 },
    .{ .keys = "i foo <Esc>02w", .text = " foo ", .position = 5 },
    .{ .keys = "i  foo <Esc>0w", .text = "  foo ", .position = 2 },
    .{ .keys = "i  foo <Esc>02w", .text = "  foo ", .position = 6 },
    .{ .keys = "ifoo<CR><CR>bar<Esc>ggw", .text = "foo\n\nbar", .position = 4 },
    .{ .keys = "ifoo<CR><CR>bar<Esc>gg2w", .text = "foo\n\nbar", .position = 5 },
    .{ .keys = "ifoo<CR><CR>bar<Esc>gg3w", .text = "foo\n\nbar", .position = 8 },
};

/// `<Name>` tokens of the test table, mapped to what the widget sends.
const test_keymap = [_]struct { name: []const u8, keys: []const u8 }{
    .{ .name = "CR", .keys = "<CR>" },
    .{ .name = "Esc", .keys = "\x1b" },
    .{ .name = "BS", .keys = "<BS>" },
    .{ .name = "Del", .keys = "<Del>" },
    .{ .name = "Right", .keys = "<Right>" },
    .{ .name = "Left", .keys = "<Left>" },
    .{ .name = "Up", .keys = "<Up>" },
    .{ .name = "Down", .keys = "<Down>" },
    .{ .name = "Home", .keys = "<Home>" },
    .{ .name = "End", .keys = "<End>" },
};

/// Splits a test key sequence into the strings the widget would send to
/// neovim, one `<Name>` token or one character at a time.
const KeyTokens = struct {
    keys: []const u8,
    index: usize = 0,

    /// The next key as the widget sends it, or null at the end.
    pub fn next(self: *KeyTokens) ?[]const u8 {
        if (self.index >= self.keys.len) return null;
        if (self.keys[self.index] == '<') {
            if (std.mem.findScalarPos(u8, self.keys, self.index + 1, '>')) |close| {
                const name = self.keys[self.index + 1 .. close];
                for (test_keymap) |binding| {
                    if (std.mem.eql(u8, binding.name, name)) {
                        self.index = close + 1;
                        return binding.keys;
                    }
                }
            }
        }
        const len = std.unicode.utf8ByteSequenceLength(self.keys[self.index]) catch 1;
        const start = self.index;
        self.index += len;
        return self.keys[start..@min(self.keys.len, self.index)];
    }
};

test "neovim drives the buffer like VimTextEdit" {
    const gpa = testing.allocator;
    const io = testing.io;

    // The suite needs an interactive neovim (`--embed`); skip when absent.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(tmp.dir);
    defer gpa.free(dir);
    const nvimrc = try std.fs.path.join(gpa, &.{ dir, "nvimrc" });
    defer gpa.free(nvimrc);
    try tmp.dir.writeFile(io, .{ .sub_path = "nvimrc", .data = "set virtualedit=onemore\n" });

    const session = VimSession.create(gpa, io, &.{ "-u", nvimrc }) catch |err| switch (err) {
        error.WriteFailed => return error.SkipZigTest,
        else => return err,
    };
    defer session.destroy();

    // A hung neovim would block the whole test suite (and, through the shared
    // build slot, every other agent), so a watchdog kills the child when the
    // case table takes longer than the deadline: the blocked read then sees
    // end-of-stream and the test fails instead of hanging.
    if (session.child.id) |pid| spawnDeadline(pid, deadline_ms);
    // Disarms the watchdog on success and on failure alike.
    defer if (deadline_guard) |flag| flag.store(true, .monotonic);

    // The widget only pulls the buffer out of neovim while it is not waiting
    // for the rest of a command (a pending count or prompt makes nvim report
    // `blocking`, and buffer reads then never return). The test mirrors that:
    // it records the state of the last successful sync, exactly what the Qt
    // widget's text and caret show.
    var synced_text: []u8 = try gpa.dupe(u8, "");
    defer gpa.free(synced_text);
    var synced_position: usize = 0;

    // `text_edit.setPlainText(""); text_edit.reset()`.
    for (vim_cases) |case| {
        // `reset()` + the text change the widget performs: the escapes cancel
        // a pending count (a blocked neovim never answers buffer reads).
        try session.input("\x1b");
        try session.input("\x1b");
        try session.setBufferLines(&.{""});
        try session.input("\x1b");
        // One widget key press at a time, each followed by the widget's sync.
        var tokens: KeyTokens = .{ .keys = case.keys };
        while (tokens.next()) |keys| {
            try session.input(keys);
            _ = try syncState(session, gpa, &synced_text, &synced_position);
        }

        testing.expectEqualStrings(case.text, synced_text) catch |err| {
            std.debug.print("keys {s}: text mismatch\n", .{case.keys});
            return err;
        };
        testing.expectEqual(case.position, synced_position) catch |err| {
            std.debug.print("keys {s}: position mismatch\n", .{case.keys});
            return err;
        };
    }
}

/// Kills `pid` after `ms` milliseconds unless the test finished first; the
/// detached thread only touches an atomic flag and the pid, both static, so it
/// may outlive the session.
fn spawnDeadline(nvim_pid: std.posix.pid_t, ms: u64) void {
    const Watchdog = struct {
        var done: std.atomic.Value(bool) = .init(false);
        var child_pid: std.posix.pid_t = 0;
        var deadline: u64 = 0;

        fn run() void {
            const io = testing.io;
            var waited: u64 = 0;
            while (waited < deadline) : (waited += 50) {
                if (done.load(.monotonic)) return;
                Io.sleep(io, Io.Duration.fromMilliseconds(50), .awake) catch return;
            }
            if (done.load(.monotonic)) return;
            std.debug.print("neovim test deadline of {d} ms expired; killing nvim\n", .{deadline});
            std.posix.kill(child_pid, std.posix.SIG.KILL) catch {};
        }
    };
    Watchdog.child_pid = nvim_pid;
    Watchdog.deadline = ms;
    const deadline_thread = std.Thread.spawn(.{}, Watchdog.run, .{}) catch return;
    deadline_thread.detach();
    deadline_guard = &Watchdog.done;
}

/// Set by [`spawnDeadline`]: the flag the test flips when it is done.
var deadline_guard: ?*std.atomic.Value(bool) = null;

/// Test deadline for the neovim-backed cases (ms).
const deadline_ms: u64 = 120_000;

/// Mirrors [`VimTextEdit.syncUi`] without a widget: when neovim is not
/// blocking, reads the buffer and the cursor into the recorded state and
/// returns true; while it is blocking the state is left untouched and false is
/// returned.
fn syncState(
    session: *VimSession,
    gpa: Allocator,
    text: *[]u8,
    position: *usize,
) !bool {
    const mode = try session.getMode();
    if (mode.blocking) return false;

    const lines = try session.getBufferLines(gpa);
    defer freeLines(gpa, lines);
    const joined = try joinLines(gpa, lines);
    gpa.free(text.*);
    text.* = joined;

    var start_buf: [64]u8 = undefined;
    var end_buf: [64]u8 = undefined;
    _ = try session.getPos("v", &start_buf);
    const end_mark = try session.getPos(".", &end_buf);
    const row = @min(end_mark.row, lines.len -| 1);
    position.* = relPosToAbsPos(lines, row, bytePosToStringPos(lines, end_mark.col, row));
    return true;
}

/// Absolute path of a `std.testing.tmpDir`, owned by the caller.
fn tmpDirPath(dir: Io.Dir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(testing.io, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}
