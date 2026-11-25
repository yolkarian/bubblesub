//! Undo API (port of `bubblesub/api/undo.py`).
//!
//! A snapshot is the whole ASS file serialized with `AssFile.write` plus the
//! grid selection. The text is stored raw-deflate compressed together with its
//! length and a 64-bit hash, so comparing two snapshots is free unless the
//! hashes collide (then the bytes are compared too, like Python's `AssFile`
//! equality).
//!
//! `push` discards the redo branch and appends the current state unless it
//! equals the state on top of the stack; `capture()` groups an operation so
//! that it becomes a single undo step.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

const cfg = @import("cfg");
const util = @import("util");

const SubtitlesApi = @import("subs.zig").SubtitlesApi;

/// Errors of `undo`/`redo` (`RuntimeError("no more undo")` in Python).
pub const Error = error{ NoMoreUndo, NoMoreRedo, OutOfMemory, CorruptAss };

/// Errors of snapshot (de)serialization.
pub const SnapshotError = error{ OutOfMemory, Corrupt };

/// Message of `error.NoMoreUndo` / `error.NoMoreRedo`.
pub const no_more_undo_message = "no more undo";
pub const no_more_redo_message = "no more redo";

/// Largest snapshot accepted when decompressing.
const max_snapshot_size: usize = 256 * 1024 * 1024;

/// Initial room of the compression output buffer (std's deflate writer needs
/// a non-empty buffer before `finish`).
const compress_initial_capacity: usize = 4096;

/// Simplified application state: the serialized ASS file plus the selection.
pub const UndoState = struct {
    gpa: Allocator,
    /// Raw deflate stream of the ASS text.
    compressed: []u8,
    /// Length of the uncompressed text.
    length: usize,
    /// Hash of the uncompressed text.
    hash: u64,
    selected_indexes: []usize,

    /// Captures `text` and `selection` (both copied).
    pub fn init(gpa: Allocator, source: []const u8, selection: []const usize) Allocator.Error!UndoState {
        var buffer: [flate.max_window_len]u8 = undefined;
        // `flate.Compress` needs room in the output buffer before it starts.
        var aw: Io.Writer.Allocating = try .initCapacity(gpa, compress_initial_capacity);
        errdefer aw.deinit();
        var compressor = flate.Compress.init(&aw.writer, &buffer, .raw, .default) catch return error.OutOfMemory;
        compressor.writer.writeAll(source) catch return error.OutOfMemory;
        compressor.finish() catch return error.OutOfMemory;

        return .{
            .gpa = gpa,
            .compressed = try aw.toOwnedSlice(),
            .length = source.len,
            .hash = std.hash.Wyhash.hash(0, source),
            .selected_indexes = try gpa.dupe(usize, selection),
        };
    }

    pub fn deinit(self: *UndoState) void {
        self.gpa.free(self.compressed);
        self.gpa.free(self.selected_indexes);
        self.* = undefined;
    }

    /// The uncompressed ASS text, owned by the caller. Snapshots are always
    /// written by `init`, so a failure here means the stack is corrupt.
    pub fn text(self: *const UndoState, gpa: Allocator) SnapshotError![]u8 {
        var input = Io.Reader.fixed(self.compressed);
        var window: [flate.max_window_len]u8 = undefined;
        var decompressor = flate.Decompress.init(&input, .raw, &window);
        const plain = decompressor.reader.allocRemaining(gpa, .limited(max_snapshot_size)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Corrupt,
        };
        if (plain.len != self.length or std.hash.Wyhash.hash(0, plain) != self.hash) {
            gpa.free(plain);
            return error.Corrupt;
        }
        return plain;
    }

    /// Python's `UndoState.__eq__`: compares the ASS files only (the selection
    /// is not part of the identity).
    pub fn eql(a: *const UndoState, b: *const UndoState, gpa: Allocator) bool {
        if (a.hash != b.hash or a.length != b.length) return false;
        const text_a = a.text(gpa) catch return false;
        defer gpa.free(text_a);
        const text_b = b.text(gpa) catch return false;
        defer gpa.free(text_b);
        return std.mem.eql(u8, text_a, text_b);
    }
};

/// Context manager replacing Python's `with undo.capture():`.
pub const Capture = struct {
    api: *UndoApi,

    /// Records the state after the operation (`push`).
    pub fn end(self: *Capture) bool {
        return self.api.push();
    }
};

/// Undo/redo for the ASS styles, events and metadata.
pub const UndoApi = struct {
    gpa: Allocator,
    cfg: *cfg.Config,
    subs: *SubtitlesApi,
    stack: std.ArrayList(UndoState) = .empty,
    /// Index of the current state in `stack`; -1 when empty.
    stack_pos: isize = -1,
    saved_state: ?UndoState = null,
    /// While set, `push` is a no-op (used by `undo`/`redo` themselves).
    ignore: bool = false,
    /// While positive, `push` is a no-op too: a CLI batch records one undo
    /// step for all its commands, a dry run none at all.
    suppress_depth: u32 = 0,
    /// Message of the last error, for the command runner.
    message: []const u8 = "",

    pub fn init(self: *UndoApi, gpa: Allocator, config: *cfg.Config, subs: *SubtitlesApi) Allocator.Error!void {
        self.* = .{ .gpa = gpa, .cfg = config, .subs = subs };
        errdefer self.deinit();
        try subs.loaded.connect(gpa, self, UndoApi.onSubtitlesLoad);
        try subs.saved.connect(gpa, self, UndoApi.onSubtitlesSave);
    }

    pub fn deinit(self: *UndoApi) void {
        self.subs.loaded.disconnect(self, UndoApi.onSubtitlesLoad);
        self.subs.saved.disconnect(self, UndoApi.onSubtitlesSave);
        self.clearStack();
        self.stack.deinit(self.gpa);
        if (self.saved_state) |*state| state.deinit();
        self.saved_state = null;
        self.* = undefined;
    }

    fn clearStack(self: *UndoApi) void {
        for (self.stack.items) |*state| state.deinit();
        self.stack.clearRetainingCapacity();
        self.stack_pos = -1;
    }

    /// Whether there are unsaved changes (`needs_save`).
    pub fn needsSave(self: *UndoApi) bool {
        var current = self.makeState() catch return true;
        defer current.deinit();
        const saved = if (self.saved_state) |*state| state else return true;
        return !UndoState.eql(&current, saved, self.gpa);
    }

    /// Whether there is anything to undo.
    pub fn hasUndo(self: *const UndoApi) bool {
        return self.stack_pos - 1 >= 0;
    }

    /// Whether there is anything to redo.
    pub fn hasRedo(self: *const UndoApi) bool {
        return self.stack_pos + 1 < @as(isize, @intCast(self.stack.items.len));
    }

    /// Starts an undo capture; call `end()` (usually through `defer`) when the
    /// operation is complete.
    pub fn capture(self: *UndoApi) Capture {
        return .{ .api = self };
    }

    /// Restores the previous state.
    pub fn undo(self: *UndoApi) Error!void {
        if (!self.hasUndo()) {
            self.message = no_more_undo_message;
            return error.NoMoreUndo;
        }
        self.ignore = true;
        defer self.ignore = false;
        self.stack_pos -= 1;
        const state = &self.stack.items[@intCast(self.stack_pos)];
        try self.applyState(state);
    }

    /// Reapplies the state that was undone last.
    pub fn redo(self: *UndoApi) Error!void {
        if (!self.hasRedo()) {
            self.message = no_more_redo_message;
            return error.NoMoreRedo;
        }
        self.ignore = true;
        defer self.ignore = false;
        self.stack_pos += 1;
        const state = &self.stack.items[@intCast(self.stack_pos)];
        try self.applyState(state);
    }

    /// Drops the redo branch (`_discard_redo`).
    fn discardRedo(self: *UndoApi) void {
        const keep: usize = @intCast(self.stack_pos + 1);
        if (keep >= self.stack.items.len) return;
        for (self.stack.items[keep..]) |*state| state.deinit();
        self.stack.shrinkRetainingCapacity(keep);
    }

    /// Drops the oldest states above `basic.max_undo` (`_discard_old_undo`).
    ///
    /// Python slices the stack to `stack[-max_undo + 1:]`, so the kept length
    /// is `max_undo - 1` (and `max_undo == 1` keeps everything, since
    /// `stack[0:]` is the whole stack).
    fn discardOldUndo(self: *UndoApi) void {
        const max_undo = self.cfg.opt.getInt("basic.max_undo");
        if (max_undo <= 0) return;
        if (self.stack.items.len < @as(usize, @intCast(max_undo))) return;
        std.debug.assert(self.stack_pos == @as(isize, @intCast(self.stack.items.len)) - 1);

        const keep: usize = @intCast(max_undo - 1);
        if (keep == 0) return;

        const excess = self.stack.items.len - keep;
        for (self.stack.items[0..excess]) |*state| state.deinit();
        std.mem.copyForwards(UndoState, self.stack.items[0 .. self.stack.items.len - excess], self.stack.items[excess..]);
        self.stack.shrinkRetainingCapacity(self.stack.items.len - excess);
        self.stack_pos = @as(isize, @intCast(self.stack.items.len)) - 1;
    }

    /// Discards any redo information and pushes the current state onto the
    /// stack; returns whether anything changed (`push`).
    pub fn push(self: *UndoApi) bool {
        if (self.ignore or self.suppress_depth > 0) return false;

        var current = self.makeState() catch return false;
        errdefer current.deinit();

        if (self.stack_pos >= 0) {
            const old_state = &self.stack.items[@intCast(self.stack_pos)];
            if (UndoState.eql(old_state, &current, self.gpa)) {
                current.deinit();
                return false;
            }
        }

        self.discardRedo();
        self.stack.append(self.gpa, current) catch {
            current.deinit();
            return false;
        };
        self.stack_pos = @as(isize, @intCast(self.stack.items.len)) - 1;
        self.discardOldUndo();
        return true;
    }

    fn onSubtitlesLoad(self: *UndoApi) void {
        self.clearStack();
        var state = self.makeState() catch return;
        self.stack.append(self.gpa, state) catch {
            state.deinit();
            return;
        };
        self.stack_pos = 0;

        if (self.saved_state) |*saved| saved.deinit();
        self.saved_state = self.makeState() catch null;
    }

    fn onSubtitlesSave(self: *UndoApi) void {
        if (self.saved_state) |*saved| saved.deinit();
        self.saved_state = self.makeState() catch null;
    }

    fn makeState(self: *UndoApi) Allocator.Error!UndoState {
        const text = try self.subs.assToOwnedString(self.gpa);
        defer self.gpa.free(text);
        return UndoState.init(self.gpa, text, self.subs.selectedIndexes());
    }

    /// Replaces the file contents and the selection with the snapshot.
    fn applyState(self: *UndoApi, state: *const UndoState) Error!void {
        const text = state.text(self.gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt => return error.CorruptAss,
        };
        defer self.gpa.free(text);
        self.subs.restoreFromString(text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CorruptAss => return error.CorruptAss,
        };
        try self.subs.setSelectedIndexes(state.selected_indexes);
    }

    /// Number of states on the stack (tests, diagnostics).
    pub fn depth(self: *const UndoApi) usize {
        return self.stack.items.len;
    }

    /// Makes `push` a no-op until the matching [`resumePushes`].
    pub fn suppressPushes(self: *UndoApi) void {
        self.suppress_depth += 1;
    }

    pub fn resumePushes(self: *UndoApi) void {
        std.debug.assert(self.suppress_depth > 0);
        self.suppress_depth -= 1;
    }
};

const testing = std.testing;

/// Config, subtitles and undo API wired together in place (they hold pointers
/// to each other, so they must not be copied).
const Fixture = struct {
    config: cfg.Config,
    subs: SubtitlesApi,
    undo: UndoApi,

    fn init(self: *Fixture) !void {
        self.config = try cfg.Config.init(testing.allocator, testing.io);
        errdefer self.config.deinit();
        try self.subs.init(testing.allocator, testing.io, &self.config);
        errdefer self.subs.deinit();
        try self.undo.init(testing.allocator, &self.config, &self.subs);
    }

    fn deinit(self: *Fixture) void {
        self.undo.deinit();
        self.subs.deinit();
        self.config.deinit();
    }
};

test "snapshot compression round trips and compares" {
    const text = "[Script Info]\nTitle: x\n";
    var a = try UndoState.init(testing.allocator, text, &.{ 1, 2 });
    defer a.deinit();
    var b = try UndoState.init(testing.allocator, text, &.{});
    defer b.deinit();
    var c = try UndoState.init(testing.allocator, "[Script Info]\nTitle: y\n", &.{ 1, 2 });
    defer c.deinit();

    const rest = try a.text(testing.allocator);
    defer testing.allocator.free(rest);
    try testing.expectEqualStrings(text, rest);

    // Equality ignores the selection, like Python's UndoState.
    try testing.expect(UndoState.eql(&a, &b, testing.allocator));
    try testing.expect(!UndoState.eql(&a, &c, testing.allocator));
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, a.selected_indexes);
}

test "push, undo and redo restore the file and the selection" {
    var setup: Fixture = undefined;
    try setup.init();
    defer setup.deinit();
    const undo = &setup.undo;
    const subs = &setup.subs;

    try subs.unload();
    try testing.expectEqual(@as(isize, 0), undo.stack_pos);
    try testing.expect(!undo.needsSave());
    try testing.expect(!undo.hasUndo());
    try testing.expect(!undo.hasRedo());

    // No change: nothing is pushed.
    try testing.expect(!undo.push());
    try testing.expectEqual(@as(usize, 1), undo.depth());

    try subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{ .text = "one" }));
    try subs.setSelectedIndexes(&.{0});
    try testing.expect(undo.push());
    try testing.expectEqual(@as(usize, 2), undo.depth());
    try testing.expect(undo.hasUndo());
    try testing.expect(undo.needsSave());

    try subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{ .text = "two" }));
    try testing.expect(undo.push());
    try testing.expectEqual(@as(usize, 3), undo.depth());

    // The first undo restores the state left by the second push: one event,
    // selected.
    try undo.undo();
    try testing.expectEqual(@as(usize, 1), subs.events().len());
    try testing.expectEqualSlices(usize, &.{0}, subs.selectedIndexes());
    try testing.expect(undo.hasRedo());

    // The second undo goes back to the empty file with no selection.
    try undo.undo();
    try testing.expectEqual(@as(usize, 0), subs.events().len());
    try testing.expectEqual(@as(usize, 0), subs.selectedIndexes().len);

    // Redo restores the event and its selection.
    try undo.redo();
    try testing.expectEqual(@as(usize, 1), subs.events().len());
    try testing.expectEqualStrings("one", subs.events().get(0).text);
    try testing.expectEqualSlices(usize, &.{0}, subs.selectedIndexes());
    try undo.redo();
    try testing.expectEqual(@as(usize, 2), subs.events().len());

    try testing.expectError(error.NoMoreRedo, undo.redo());
    try testing.expectEqualStrings(no_more_redo_message, undo.message);

    // A new change after undoing drops the redo branch.
    try undo.undo();
    try subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{ .text = "three" }));
    try testing.expect(undo.push());
    try testing.expect(!undo.hasRedo());
    try testing.expectEqual(@as(usize, 3), undo.depth());
}

test "capture groups an operation into one undo step" {
    var setup: Fixture = undefined;
    try setup.init();
    defer setup.deinit();
    const undo = &setup.undo;
    const subs = &setup.subs;

    try subs.unload();
    try subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{ .text = "a" }));
    try testing.expect(undo.push());

    {
        var capture = undo.capture();
        defer _ = capture.end();
        subs.events().get(0).setText("b") catch unreachable;
        subs.events().get(0).setEnd(500);
    }
    try testing.expectEqual(@as(usize, 3), undo.depth());

    try undo.undo();
    try testing.expectEqualStrings("a", subs.events().get(0).text);
    try testing.expectEqual(@as(i64, 0), subs.events().get(0).end);
}

test "the undo stack is capped by basic.max_undo" {
    var setup: Fixture = undefined;
    try setup.init();
    defer setup.deinit();
    const undo = &setup.undo;
    const subs = &setup.subs;
    const config = &setup.config;

    try config.opt.put("basic.max_undo", .{ .integer = 3 });
    try subs.unload();
    for (0..10) |i| {
        const text = try std.fmt.allocPrint(testing.allocator, "event {d}", .{i});
        defer testing.allocator.free(text);
        try subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{ .text = text }));
        try testing.expect(undo.push());
    }

    // Python's `_discard_old_undo` truncates to `max_undo - 1` states as soon
    // as the stack reaches `max_undo`, so the steady state holds two states
    // with `max_undo = 3`.
    try testing.expectEqual(@as(usize, 2), undo.depth());
    try undo.undo();
    try testing.expectError(error.NoMoreUndo, undo.undo());
    try testing.expectEqualStrings(no_more_undo_message, undo.message);
}

test "loading resets the stack and marks the state as saved" {
    var setup: Fixture = undefined;
    try setup.init();
    defer setup.deinit();
    const undo = &setup.undo;
    const subs = &setup.subs;

    try subs.unload();
    try subs.events().append(try @import("fmt").ass.Event.create(testing.allocator, .{ .text = "one" }));
    try testing.expect(undo.push());
    try testing.expect(undo.needsSave());

    try subs.unload();
    try testing.expectEqual(@as(usize, 1), undo.depth());
    try testing.expect(!undo.hasUndo());
    try testing.expect(!undo.needsSave());
}
