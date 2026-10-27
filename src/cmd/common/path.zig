//! Path argument that can prompt the user with load/save dialogs (port of
//! `bubblesub/cmd/common/path.py`).
//!
//! Python's `FancyPath` wraps the raw argument text and resolves it lazily,
//! when the command asks for it: an explicit path is expanded (`~`) and must
//! exist for loads, while an empty one opens the Qt file dialog. The Zig port
//! keeps the same split and routes the dialogs through [`api.GuiApi`]; the
//! resolved path is owned by the allocator handed to [`FancyPath.getLoadPath`]
//! / [`FancyPath.getSavePath`] (commands pass their per-run arena), and so is
//! the error message.
//!
//! ```zig
//! var path: FancyPath = .{ .api = ctx.api, .value = ctx.str("path") orelse "" };
//! const resolved = path.getLoadPath(ctx.arena, .SUBS_FILE_FILTER) catch |err| switch (err) {
//!     error.CommandUnavailable => return ctx.unavailable("{s}", .{path.message}),
//!     else => return err,
//! };
//! ```

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

const Api = api.Api;
const FileFilter = api.FileFilter;

pub const FancyPath = struct {
    api: *Api,
    /// The raw argument text (`self.value`); empty means "ask the user".
    value: []const u8,
    /// Message of the last failure (`""` when none), allocated from the
    /// `gpa` handed to `getLoadPath`/`getSavePath`.
    message: []const u8 = "",

    /// The command-visible errors plus everything `GuiApi.getDialogDir` can
    /// return (allocation, `$PWD` lookup) and the dialog helpers.
    pub const Error = error{
        CommandUnavailable,
        CommandCanceled,
        GuiUnavailable,
    } || Io.Cancelable || Io.UnexpectedError || std.process.CurrentPathAllocError || Allocator.Error;

    /// `get_load_path`: the explicit path when one was given (it must exist),
    /// otherwise the path the user picks in the open dialog.
    ///
    /// A missing file is `error.CommandUnavailable` with the message
    /// `file "<path>" does not exist` in [`message`](FancyPath.message); a
    /// dismissed dialog is `error.CommandCanceled`. The result is owned by
    /// `gpa`.
    pub fn getLoadPath(
        self: *FancyPath,
        gpa: Allocator,
        file_filter: ?FileFilter,
    ) Error![]u8 {
        if (self.value.len > 0) {
            const path = try expandUser(gpa, self.api.io, self.value);
            errdefer gpa.free(path);
            if (!exists(self.api.io, path)) {
                self.message = gpa.print("file \"{s}\" does not exist", .{path}) catch "";
                return error.CommandUnavailable;
            }
            return path;
        }

        const dialog_dir = try self.api.gui.getDialogDir(gpa);
        defer gpa.free(dialog_dir);

        const picked = self.api.gui.openFile(gpa, "Open File", file_filter, dialog_dir) orelse
            return error.CommandCanceled;
        errdefer gpa.free(picked);

        if (std.fs.path.dirname(picked)) |parent| {
            try self.api.gui.setLastDirectory(parent);
        }
        return picked;
    }

    /// `get_save_path`: the explicit path when one was given (used verbatim,
    /// whether or not it exists), otherwise the path the user picks in the
    /// save dialog. `default_file_name` is sanitized with
    /// [`util.sanitizeFileName`] and offered as the initial file name.
    ///
    /// A dismissed dialog is `error.CommandCanceled`; the result is owned by
    /// `gpa`.
    pub fn getSavePath(
        self: *FancyPath,
        gpa: Allocator,
        file_filter: ?FileFilter,
        directory: ?[]const u8,
        default_file_name: ?[]const u8,
    ) Error![]u8 {
        if (self.value.len > 0) return expandUser(gpa, self.api.io, self.value);

        // The dialog default directory is the explicit one, the last used
        // directory, or the subtitles directory (`get_dialog_dir`).
        var owned_dir: ?[]u8 = null;
        defer if (owned_dir) |dir| gpa.free(dir);
        const dialog_dir: []const u8 = if (directory) |dir| dir else blk: {
            owned_dir = try self.api.gui.getDialogDir(gpa);
            break :blk owned_dir.?;
        };

        var owned_name: ?[]u8 = null;
        defer if (owned_name) |name| gpa.free(name);
        const file_name: ?[]const u8 = if (default_file_name) |name| blk: {
            owned_name = try util.sanitizeFileName(gpa, name);
            break :blk owned_name.?;
        } else null;

        return self.api.gui.saveFile(gpa, "Save File", file_filter, dialog_dir, file_name) orelse
            error.CommandCanceled;
    }
};

/// `Path(value).expanduser()`: a leading `~` becomes the home directory of
/// the current user. The result is owned by `gpa`.
pub fn expandUser(gpa: Allocator, io: Io, path: []const u8) Allocator.Error![]u8 {
    if (path.len == 0 or path[0] != '~') return gpa.dupe(u8, path);
    const home = homeDirectory(io) orelse return gpa.dupe(u8, path);
    const rest = if (std.mem.findScalar(u8, path, '/')) |slash| path[slash + 1 ..] else "";
    if (rest.len == 0) return gpa.dupe(u8, home);
    return std.fs.path.join(gpa, &.{ home, rest });
}

/// `$HOME` of the user running the program (`null` when unset), borrowed from
/// the environment the Io implementation scanned.
pub fn homeDirectory(io: Io) ?[]const u8 {
    const userdata = io.userdata orelse return null;
    const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata));
    const home = threaded.environString("HOME") orelse return null;
    if (home.len == 0) return null;
    return home;
}

/// `Path.exists()`.
pub fn exists(io: Io, path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        Io.Dir.accessAbsolute(io, path, .{}) catch return false;
        return true;
    }
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

const testing = std.testing;

test "expand_user keeps plain paths and resolves the home directory" {
    const plain = try expandUser(testing.allocator, testing.io, "relative/file.ass");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("relative/file.ass", plain);

    const empty = try expandUser(testing.allocator, testing.io, "");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);

    if (homeDirectory(testing.io)) |home| {
        const bare = try expandUser(testing.allocator, testing.io, "~");
        defer testing.allocator.free(bare);
        try testing.expectEqualStrings(home, bare);

        const nested = try expandUser(testing.allocator, testing.io, "~/subs/x.ass");
        defer testing.allocator.free(nested);
        const expected = try std.fs.path.join(testing.allocator, &.{ home, "subs/x.ass" });
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, nested);
    } else {
        // No HOME: `Path.expanduser()` leaves the path alone.
        const bare = try expandUser(testing.allocator, testing.io, "~");
        defer testing.allocator.free(bare);
        try testing.expectEqualStrings("~", bare);
    }
}

test "exists reports present and missing paths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.ass", .data = "x" });

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(testing.io, &buffer);
    const rel = try std.fmt.bufPrint(buffer[base_len..], "/a.ass", .{});
    const absolute = buffer[0 .. base_len + rel.len];

    try testing.expect(exists(testing.io, absolute));
    try testing.expect(!exists(testing.io, "definitely-not-here.ass"));
}
