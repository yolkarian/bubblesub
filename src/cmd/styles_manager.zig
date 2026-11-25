//! `manage-styles` command (port of `bubblesub/cmd/styles_manager.py`).
//!
//! The Python file is mostly a Qt dialog. The style-list operations are not
//! widget code, so they live here as pure functions the dialog in
//! `src/ui/dialogs/` must call:
//!
//! * [`uniqueNameExists`] and [`nameTakenMessage`] — the prompt loop of
//!   `_prompt_for_unique_style_name`;
//! * [`addStyle`], [`removeStyle`], [`duplicateStyle`], [`moveStyleUp`],
//!   [`moveStyleDown`], [`renameStyle`] — the button handlers, each recording
//!   an undo step like the Python `with self._api.undo.capture():` blocks.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");

/// `any(style.name == name for style in api.subs.styles)`.
pub fn uniqueNameExists(a: *api.Api, name: []const u8) bool {
    for (a.subs.styles().slice()) |style| {
        if (std.mem.eql(u8, style.name, name)) return true;
    }
    return false;
}

/// The second prompt text of `_prompt_for_unique_style_name`.
pub fn nameTakenMessage(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    return gpa.print("\"{s}\" already exists. Choose different name:", .{name});
}

/// `AssStyle(name=style_name)` appended to the style list.
pub fn addStyle(a: *api.Api, name: []const u8) !void {
    var capture = a.undo.capture();
    defer _ = capture.end();
    try a.subs.styles().append(try fmt.ass.Style.create(a.gpa, .{ .name = name }));
}

/// `del api.subs.styles[idx]` under an undo capture; the Python code asks for
/// confirmation through `show_prompt` first (that is the dialog's job).
pub fn removeStyle(a: *api.Api, index: usize) void {
    var capture = a.undo.capture();
    defer _ = capture.end();
    a.subs.styles().remove(index, 1);
}

/// `copy(style)` with `" (copy)"` appended, inserted right after the source.
/// Returns the index of the new style (`idx + 1`).
pub fn duplicateStyle(a: *api.Api, index: usize) !usize {
    const style = a.subs.styles().get(index);
    const copy = try style.clone(a.gpa);
    errdefer copy.destroy();

    const name = try a.gpa.print("{s} (copy)", .{style.name});
    defer a.gpa.free(name);
    try copy.setName(name);

    var capture = a.undo.capture();
    defer _ = capture.end();
    try a.subs.styles().insertDetached(index + 1, &.{copy});
    return index + 1;
}

/// `styles[idx:idx+1] = []; styles[idx-1:idx-1] = [style]`.
pub fn moveStyleUp(a: *api.Api, index: usize) !bool {
    if (index == 0) return false;
    var capture = a.undo.capture();
    defer _ = capture.end();
    var taken: [1]*fmt.ass.Style = undefined;
    a.subs.styles().take(index, 1, &taken);
    try a.subs.styles().insertDetached(index - 1, &taken);
    return true;
}

/// `styles[idx:idx+1] = []; styles[idx+1:idx+1] = [style]`.
pub fn moveStyleDown(a: *api.Api, index: usize) !bool {
    const styles = a.subs.styles();
    if (index + 1 >= styles.len()) return false;
    var capture = a.undo.capture();
    defer _ = capture.end();
    var taken: [1]*fmt.ass.Style = undefined;
    styles.take(index, 1, &taken);
    try styles.insertDetached(index + 1, &taken);
    return true;
}

/// Renames a style and every event that used it.
pub fn renameStyle(a: *api.Api, index: usize, new_name: []const u8) !void {
    const styles = a.subs.styles();
    const style = styles.get(index);
    const old_name = try a.gpa.dupe(u8, style.name);
    defer a.gpa.free(old_name);

    var capture = a.undo.capture();
    defer _ = capture.end();

    try style.setName(new_name);
    for (a.subs.events().slice()) |event| {
        if (std.mem.eql(u8, event.style_name, old_name)) {
            try event.setStyleName(new_name);
        }
    }
}

// ---------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------

fn isEnabled(ctx: *api.Context) bool {
    _ = ctx;
    return true;
}

fn run(ctx: *api.Context) anyerror!void {
    var capture = ctx.api.undo.capture();
    defer _ = capture.end();
    try ctx.api.gui.showStylesManager();
}

pub const manage_styles: api.Command = .{
    .names = &.{ "manage-styles", "styles-manager", "style-manager" },
    .category = .style,
    .kind = .interactive,
    .help_text = "Opens up the style manager.",
    .isEnabled = isEnabled,
    .run = run,
};

pub const commands = [_]*const api.Command{&manage_styles};

const testing = std.testing;
const cmd_test_util = @import("common/test_util.zig");

fn defaultStyle(name: []const u8) !*fmt.ass.Style {
    return fmt.ass.Style.create(testing.allocator, .{ .name = name });
}

test "style list operations mirror the dialog buttons" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    const styles = f.api.subs.styles();
    try styles.append(try defaultStyle("Default"));
    try styles.append(try defaultStyle("Other"));

    try testing.expect(uniqueNameExists(&f.api, "Default"));
    try testing.expect(!uniqueNameExists(&f.api, "Missing"));
    const message = try nameTakenMessage(testing.allocator, "Default");
    defer testing.allocator.free(message);
    try testing.expectEqualStrings(
        "\"Default\" already exists. Choose different name:",
        message,
    );

    try addStyle(&f.api, "Third");
    try testing.expectEqual(@as(usize, 3), styles.len());
    try testing.expectEqualStrings("Third", styles.get(2).name);

    const duplicated = try duplicateStyle(&f.api, 0);
    try testing.expectEqual(@as(usize, 1), duplicated);
    try testing.expectEqualStrings("Default (copy)", styles.get(1).name);
    try testing.expectEqual(@as(usize, 4), styles.len());

    // Swap the duplicate with its predecessor.
    try testing.expect(try moveStyleUp(&f.api, 1));
    try testing.expectEqualStrings("Default (copy)", styles.get(0).name);
    try testing.expect(!try moveStyleUp(&f.api, 0));

    try testing.expect(try moveStyleDown(&f.api, 0));
    try testing.expectEqualStrings("Default", styles.get(0).name);
    try testing.expect(!try moveStyleDown(&f.api, styles.len() - 1));

    removeStyle(&f.api, 3);
    try testing.expectEqual(@as(usize, 3), styles.len());
    try testing.expect(f.api.undo.hasUndo());

    // Renaming updates the events that used the style.
    try f.fillEvents(&.{.{ 0, 100 }});
    try f.api.subs.events().get(0).setStyleName("Default");
    try renameStyle(&f.api, 0, "Renamed");
    try testing.expectEqualStrings("Renamed", styles.get(0).name);
    try testing.expectEqualStrings("Renamed", f.api.subs.events().get(0).style_name);
}
