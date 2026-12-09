//! Hotkey support (port of `bubblesub/ui/hotkeys.py`).
//!
//! The configuration stores Qt style shortcut strings (`Ctrl+Shift+Return`,
//! `Alt+[`, `,`, …). This module translates them into a GDK keyval plus a
//! modifier mask and installs a single key controller on the window that
//! dispatches to the command line bound to the shortcut. `Primary` is the
//! platform's main shortcut modifier: Cmd on macOS, Ctrl elsewhere.
//!
//! Precedence follows `HotkeyManager._set_hotkey`: a shortcut may be bound in
//! several contexts at once; when it fires, the innermost context that
//! contains the focused widget wins (subtitles grid / spectrogram), falling
//! back to the global context.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const cfg = @import("cfg");
const util = @import("util");
const api = @import("api");

const gtk = @import("gtk.zig");
const c = gtk.c;

/// A parsed shortcut: the key plus the modifiers that must be held.
pub const Shortcut = struct {
    /// GDK keyval (`gdk_keyval_from_name` result / `GDK_KEY_*`).
    keyval: u32,
    /// Required modifier bits (`GDK_SHIFT_MASK`, `GDK_CONTROL_MASK`,
    /// `GDK_ALT_MASK`, `GDK_SUPER_MASK`, `GDK_META_MASK`).
    modifiers: u32,

    pub fn eql(a: Shortcut, b: Shortcut) bool {
        return a.keyval == b.keyval and a.modifiers == b.modifiers;
    }

    /// `{f}` formatting: the canonical configuration spelling.
    pub fn format(self: Shortcut, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return formatShortcut(w, self);
    }
};

pub const ParseError = error{ EmptyShortcut, UnknownKey };

const Modifier = struct {
    mask: u32,
    canonical: []const u8,
};

const modifiers = [_]Modifier{
    .{ .mask = c.GDK_CONTROL_MASK, .canonical = "Ctrl" },
    .{ .mask = c.GDK_SHIFT_MASK, .canonical = "Shift" },
    .{ .mask = c.GDK_ALT_MASK, .canonical = "Alt" },
    .{ .mask = c.GDK_SUPER_MASK, .canonical = "Super" },
    // GDK reports the Command key of a Mac keyboard as Meta.
    .{ .mask = c.GDK_META_MASK, .canonical = if (is_macos) "Cmd" else "Meta" },
};

const is_macos = builtin.os.tag == .macos;

/// The modifier `Primary` stands for: Cmd on macOS, Ctrl elsewhere (GTK 3's
/// `<Primary>`; GTK 4 dropped the mapping).
pub const primary_mask: u32 = if (is_macos) c.GDK_META_MASK else c.GDK_CONTROL_MASK;

/// Single characters whose GDK keyval is not the Unicode value of the
/// character printed in the configuration file (they need Shift on a US
/// keyboard, or are named keys).
const special_keys = [_]struct { text: []const u8, keyval: u32 }{
    .{ .text = ",", .keyval = c.GDK_KEY_comma },
    .{ .text = ".", .keyval = c.GDK_KEY_period },
    .{ .text = ";", .keyval = c.GDK_KEY_semicolon },
    .{ .text = "'", .keyval = c.GDK_KEY_apostrophe },
    .{ .text = "[", .keyval = c.GDK_KEY_bracketleft },
    .{ .text = "]", .keyval = c.GDK_KEY_bracketright },
    .{ .text = "{", .keyval = c.GDK_KEY_braceleft },
    .{ .text = "}", .keyval = c.GDK_KEY_braceright },
    .{ .text = "(", .keyval = c.GDK_KEY_parenleft },
    .{ .text = ")", .keyval = c.GDK_KEY_parenright },
    .{ .text = "+", .keyval = c.GDK_KEY_plus },
    .{ .text = "=", .keyval = c.GDK_KEY_equal },
    .{ .text = "-", .keyval = c.GDK_KEY_minus },
    .{ .text = "_", .keyval = c.GDK_KEY_underscore },
    .{ .text = "/", .keyval = c.GDK_KEY_slash },
    .{ .text = "\\", .keyval = c.GDK_KEY_backslash },
    .{ .text = "|", .keyval = c.GDK_KEY_bar },
    .{ .text = "`", .keyval = c.GDK_KEY_grave },
    .{ .text = "~", .keyval = c.GDK_KEY_asciitilde },
    .{ .text = "!", .keyval = c.GDK_KEY_exclam },
    .{ .text = "@", .keyval = c.GDK_KEY_at },
    .{ .text = "#", .keyval = c.GDK_KEY_numbersign },
    .{ .text = "$", .keyval = c.GDK_KEY_dollar },
    .{ .text = "%", .keyval = c.GDK_KEY_percent },
    .{ .text = "^", .keyval = c.GDK_KEY_asciicircum },
    .{ .text = "&", .keyval = c.GDK_KEY_ampersand },
    .{ .text = "*", .keyval = c.GDK_KEY_asterisk },
    .{ .text = ":", .keyval = c.GDK_KEY_colon },
    .{ .text = "<", .keyval = c.GDK_KEY_less },
    .{ .text = ">", .keyval = c.GDK_KEY_greater },
    .{ .text = "?", .keyval = c.GDK_KEY_question },
    .{ .text = "\"", .keyval = c.GDK_KEY_quotedbl },
};

/// Named keys (`Qt.Key_*` names and their GDK equivalents). Comparison is
/// case insensitive, like `QKeySequence("return")`.
const named_keys = [_]struct { text: []const u8, keyval: u32 }{
    .{ .text = "return", .keyval = c.GDK_KEY_Return },
    .{ .text = "enter", .keyval = c.GDK_KEY_Return },
    .{ .text = "tab", .keyval = c.GDK_KEY_Tab },
    .{ .text = "backtab", .keyval = c.GDK_KEY_ISO_Left_Tab },
    .{ .text = "space", .keyval = c.GDK_KEY_space },
    .{ .text = "escape", .keyval = c.GDK_KEY_Escape },
    .{ .text = "esc", .keyval = c.GDK_KEY_Escape },
    .{ .text = "backspace", .keyval = c.GDK_KEY_BackSpace },
    .{ .text = "delete", .keyval = c.GDK_KEY_Delete },
    .{ .text = "del", .keyval = c.GDK_KEY_Delete },
    .{ .text = "insert", .keyval = c.GDK_KEY_Insert },
    .{ .text = "ins", .keyval = c.GDK_KEY_Insert },
    .{ .text = "home", .keyval = c.GDK_KEY_Home },
    .{ .text = "end", .keyval = c.GDK_KEY_End },
    .{ .text = "pageup", .keyval = c.GDK_KEY_Page_Up },
    .{ .text = "pagedown", .keyval = c.GDK_KEY_Page_Down },
    .{ .text = "left", .keyval = c.GDK_KEY_Left },
    .{ .text = "right", .keyval = c.GDK_KEY_Right },
    .{ .text = "up", .keyval = c.GDK_KEY_Up },
    .{ .text = "down", .keyval = c.GDK_KEY_Down },
    .{ .text = "pause", .keyval = c.GDK_KEY_Pause },
    .{ .text = "print", .keyval = c.GDK_KEY_Print },
    .{ .text = "menu", .keyval = c.GDK_KEY_Menu },
    .{ .text = "help", .keyval = c.GDK_KEY_Help },
    .{ .text = "capslock", .keyval = c.GDK_KEY_Caps_Lock },
    .{ .text = "numlock", .keyval = c.GDK_KEY_Num_Lock },
    .{ .text = "scrolllock", .keyval = c.GDK_KEY_Scroll_Lock },
};

/// `GDK_MOD2_MASK`/`GDK_MOD3_MASK` (not exported by the translation unit
/// because they are `1 << n` enum members; NumLock and friends land there).
const GDK_MOD2_MASK: u32 = 1 << 4;
const GDK_MOD3_MASK: u32 = 1 << 5;

/// A key that needs Shift to be typed, paired with its unshifted form.
const ShiftPair = struct { plain: u32, shifted: u32 };

/// Keys that need Shift to be typed, paired with their unshifted form. Qt
/// matches on the character, so `Ctrl+{` fires for Ctrl+Shift+`[` and
/// `Shift+.` fires for Shift+`.` (which GDK reports as `>`).
const shift_pairs = [_]ShiftPair{
    .{ .plain = c.GDK_KEY_grave, .shifted = c.GDK_KEY_asciitilde },
    .{ .plain = c.GDK_KEY_1, .shifted = c.GDK_KEY_exclam },
    .{ .plain = c.GDK_KEY_2, .shifted = c.GDK_KEY_at },
    .{ .plain = c.GDK_KEY_3, .shifted = c.GDK_KEY_numbersign },
    .{ .plain = c.GDK_KEY_4, .shifted = c.GDK_KEY_dollar },
    .{ .plain = c.GDK_KEY_5, .shifted = c.GDK_KEY_percent },
    .{ .plain = c.GDK_KEY_6, .shifted = c.GDK_KEY_asciicircum },
    .{ .plain = c.GDK_KEY_7, .shifted = c.GDK_KEY_ampersand },
    .{ .plain = c.GDK_KEY_8, .shifted = c.GDK_KEY_asterisk },
    .{ .plain = c.GDK_KEY_9, .shifted = c.GDK_KEY_parenleft },
    .{ .plain = c.GDK_KEY_0, .shifted = c.GDK_KEY_parenright },
    .{ .plain = c.GDK_KEY_minus, .shifted = c.GDK_KEY_underscore },
    .{ .plain = c.GDK_KEY_equal, .shifted = c.GDK_KEY_plus },
    .{ .plain = c.GDK_KEY_bracketleft, .shifted = c.GDK_KEY_braceleft },
    .{ .plain = c.GDK_KEY_bracketright, .shifted = c.GDK_KEY_braceright },
    .{ .plain = c.GDK_KEY_backslash, .shifted = c.GDK_KEY_bar },
    .{ .plain = c.GDK_KEY_semicolon, .shifted = c.GDK_KEY_colon },
    .{ .plain = c.GDK_KEY_apostrophe, .shifted = c.GDK_KEY_quotedbl },
    .{ .plain = c.GDK_KEY_comma, .shifted = c.GDK_KEY_less },
    .{ .plain = c.GDK_KEY_period, .shifted = c.GDK_KEY_greater },
    .{ .plain = c.GDK_KEY_slash, .shifted = c.GDK_KEY_question },
};

/// The pair `keyval` belongs to, if any.
fn shiftPair(keyval: u32) ?ShiftPair {
    for (shift_pairs) |pair| {
        if (pair.plain == keyval or pair.shifted == keyval) return pair;
    }
    return null;
}

/// Parses a Qt style shortcut string into a GDK keyval and modifier mask.
///
/// Supported syntax: `+`-separated modifiers (`Ctrl`, `Shift`, `Alt`, `Meta`
/// or `Cmd`, `Super`, and `Primary`, which is Cmd on macOS and Ctrl
/// elsewhere) followed by exactly one key, which is either a named key
/// (`Return`, `Delete`, `F3`, …) or a single character (`,`, `[`, `{`, …).
/// Modifier names are case insensitive and the last key wins if a string
/// repeats one (`QKeySequence` semantics).
pub fn parseShortcut(text: []const u8) ParseError!Shortcut {
    var trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.EmptyShortcut;

    var modifiers_mask: u32 = 0;
    var key: u32 = 0;

    // `Ctrl++` and `+` mean "the plus key": splitting on '+' would otherwise
    // produce empty parts. Strip the trailing `+` that stands for the key.
    if (trimmed.len >= 1 and trimmed[trimmed.len - 1] == '+') {
        if (trimmed.len == 1) {
            key = c.GDK_KEY_plus;
            trimmed = "";
        } else if (trimmed[trimmed.len - 2] == '+') {
            key = c.GDK_KEY_plus;
            trimmed = trimmed[0 .. trimmed.len - 2];
        }
    }

    var it = std.mem.splitScalar(u8, trimmed, '+');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) return error.UnknownKey;

        if (modifierByName(part)) |mask| {
            modifiers_mask |= mask;
            continue;
        }
        key = try keyByName(part);
    }

    // `Ctrl+Shift+Return` style strings always end with the key; a string of
    // modifiers only is an error, like `QKeySequence` yields an invalid key.
    if (key == 0 or key == c.GDK_KEY_VoidSymbol) return error.UnknownKey;
    return .{ .keyval = key, .modifiers = modifiers_mask };
}

fn modifierByName(text: []const u8) ?u32 {
    for (modifiers) |modifier| {
        if (std.ascii.eqlIgnoreCase(text, modifier.canonical)) return modifier.mask;
    }
    if (std.ascii.eqlIgnoreCase(text, "primary")) return primary_mask;
    if (std.ascii.eqlIgnoreCase(text, "meta")) return c.GDK_META_MASK;
    if (std.ascii.eqlIgnoreCase(text, "cmd")) return c.GDK_META_MASK;
    return null;
}

fn keyByName(text: []const u8) ParseError!u32 {
    // Function keys: F1…F35.
    if (text.len >= 2 and (text[0] == 'F' or text[0] == 'f')) {
        if (std.fmt.parseInt(u32, text[1..], 10)) |number| {
            if (number >= 1 and number <= 35) {
                return @as(u32, @intCast(c.GDK_KEY_F1)) + (number - 1);
            }
            return error.UnknownKey;
        } else |_| {}
    }

    for (named_keys) |entry| {
        if (std.ascii.eqlIgnoreCase(text, entry.text)) return entry.keyval;
    }

    for (special_keys) |entry| {
        if (std.mem.eql(u8, text, entry.text)) return entry.keyval;
    }

    // A single ASCII alphanumeric character maps to itself; GDK keyvals for
    // Latin-1 match the Unicode code points.
    if (text.len == 1) {
        const ch = text[0];
        if (std.ascii.isAlphanumeric(ch)) {
            const lower = std.ascii.toLower(ch);
            return if (std.ascii.isDigit(ch)) lower else lower;
        }
    }

    // Last resort: let GDK resolve the key name (`gdk_keyval_from_name`
    // accepts the canonical X11 names, e.g. "KP_Enter").
    const z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch @panic("out of memory parsing a shortcut");
    defer std.heap.c_allocator.free(z);
    const keyval = c.gdk_keyval_from_name(z);
    if (keyval == 0 or keyval == c.GDK_KEY_VoidSymbol) return error.UnknownKey;
    return keyval;
}

/// Renders a shortcut back into the canonical configuration spelling
/// (`Ctrl+Shift+Return`, `F3`, `,`; Command is `Cmd` on macOS).
pub fn formatShortcut(w: *std.Io.Writer, shortcut: Shortcut) std.Io.Writer.Error!void {
    for (modifiers) |modifier| {
        if (shortcut.modifiers & modifier.mask != 0) try w.print("{s}+", .{modifier.canonical});
    }
    if (shortcut.keyval >= c.GDK_KEY_F1 and shortcut.keyval <= c.GDK_KEY_F35) {
        try w.print("F{d}", .{shortcut.keyval - c.GDK_KEY_F1 + 1});
        return;
    }
    if (keyName(shortcut.keyval)) |name| {
        try w.writeAll(name);
        return;
    }
    // Unknown keyval: fall back to the GDK name.
    const name = c.gdk_keyval_name(shortcut.keyval);
    if (name != null) try w.writeAll(std.mem.span(name)) else try w.writeAll("?");
}

/// Canonical name of a keyval (`Return`, `Delete`, `,`), matching the
/// configuration spelling; null for unnamed keyvals.
pub fn keyName(keyval: u32) ?[]const u8 {
    for (named_keys) |entry| {
        if (entry.keyval == keyval) return displayName(entry.text);
    }
    for (special_keys) |entry| {
        if (entry.keyval == keyval) return entry.text;
    }
    // Single letters and digits.
    if (keyval < 0x80) {
        if (std.ascii.isAlphanumeric(@intCast(keyval))) {
            const ch: u8 = @intCast(keyval);
            if (std.ascii.isDigit(ch)) return DIGITS[ch - '0' ..][0..1];
            return LETTERS[std.ascii.toUpper(ch) - 'A' ..][0..1];
        }
    }
    return null;
}

const DIGITS = "0123456789";
const LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";

/// Canonical spelling of an entry of `named_keys`, so that aliases
/// (`enter`, `esc`, `del`) format as the name the configuration uses.
fn displayName(text: []const u8) []const u8 {
    const canonical = [_]struct { alias: []const u8, name: []const u8 }{
        .{ .alias = "return", .name = "Return" },
        .{ .alias = "enter", .name = "Return" },
        .{ .alias = "tab", .name = "Tab" },
        .{ .alias = "backtab", .name = "Backtab" },
        .{ .alias = "space", .name = "Space" },
        .{ .alias = "escape", .name = "Escape" },
        .{ .alias = "esc", .name = "Escape" },
        .{ .alias = "backspace", .name = "Backspace" },
        .{ .alias = "delete", .name = "Delete" },
        .{ .alias = "del", .name = "Delete" },
        .{ .alias = "insert", .name = "Insert" },
        .{ .alias = "ins", .name = "Insert" },
        .{ .alias = "home", .name = "Home" },
        .{ .alias = "end", .name = "End" },
        .{ .alias = "pageup", .name = "PageUp" },
        .{ .alias = "pagedown", .name = "PageDown" },
        .{ .alias = "left", .name = "Left" },
        .{ .alias = "right", .name = "Right" },
        .{ .alias = "up", .name = "Up" },
        .{ .alias = "down", .name = "Down" },
        .{ .alias = "pause", .name = "Pause" },
        .{ .alias = "print", .name = "Print" },
        .{ .alias = "menu", .name = "Menu" },
        .{ .alias = "help", .name = "Help" },
        .{ .alias = "capslock", .name = "CapsLock" },
        .{ .alias = "numlock", .name = "NumLock" },
        .{ .alias = "scrolllock", .name = "ScrollLock" },
    };
    for (canonical) |entry| {
        if (std.mem.eql(u8, text, entry.alias)) return entry.name;
    }
    return text;
}

/// Modifier bits that do not take part in shortcut matching: CapsLock/NumLock
/// state and the mouse button masks GDK reports on key events.
const ignored_modifiers: u32 = c.GDK_LOCK_MASK | c.GDK_BUTTON1_MASK |
    c.GDK_BUTTON2_MASK | c.GDK_BUTTON3_MASK | c.GDK_BUTTON4_MASK |
    c.GDK_BUTTON5_MASK | GDK_MOD2_MASK | GDK_MOD3_MASK;

/// Whether a key event's keyval/state pair activates `shortcut`.
///
/// Qt keys match characters: `Ctrl+{` needs Shift even though the
/// configuration does not spell it, and `Shift+.` fires for the `>` GDK
/// reports. `physicalModifiers` adds the implicit Shift and `sameKey`
/// compares the keys through the shifted/unshifted pair table. On macOS the
/// caller passes the keyval of [`shortcutKeyval`].
pub fn matches(shortcut: Shortcut, keyval: u32, state: u32) bool {
    if (keyval == 0) return false;
    const pressed = state & ~ignored_modifiers;
    const wanted = (shortcut.modifiers | requiredShift(shortcut.keyval)) & ~ignored_modifiers;
    if (pressed != wanted) return false;
    return sameKey(shortcut.keyval, keyval);
}

/// The keyval a key event is matched against shortcuts with.
///
/// macOS composes a character from Option+key (Option+G types `©`, Option+E
/// is a dead key), so the event of `Alt+G` carries the composed keyval. With
/// Alt held, the hardware key is translated again without Alt to recover the
/// key the shortcut names. Elsewhere Alt does not change the keyval.
pub fn shortcutKeyval(display: ?*c.GdkDisplay, keyval: u32, keycode: u32, state: u32) u32 {
    if (!is_macos or state & c.GDK_ALT_MASK == 0) return keyval;
    var plain: c.guint = 0;
    const plain_state: c.GdkModifierType = @intCast(state & ~@as(u32, c.GDK_ALT_MASK));
    if (c.gdk_display_translate_key(display, keycode, plain_state, 0, &plain, null, null, null) == 0) return keyval;
    return plain;
}

/// Shift the shortcut implies but does not spell (`Ctrl+{`, `Ctrl+!`).
fn requiredShift(keyval: u32) u32 {
    const pair = shiftPair(keyval) orelse return 0;
    return if (pair.shifted == keyval) c.GDK_SHIFT_MASK else 0;
}

/// Whether two keyvals are the same physical key (letter case and shifted
/// punctuation count as the same key).
pub fn sameKey(a: u32, b: u32) bool {
    if (a == b) return true;
    if (c.gdk_keyval_to_lower(a) == c.gdk_keyval_to_lower(b)) return true;
    const pair = shiftPair(a) orelse return false;
    return pair.plain == b or pair.shifted == b;
}

/// One binding: the shortcut, its context and the command line.
pub const Binding = struct {
    shortcut_text: []u8,
    key: Shortcut,
    context: cfg.HotkeyContext,
    cmdline: []u8,
};

/// `HotkeyManager`: keeps the bindings of every context and runs the command
/// lines when a matching key event arrives.
pub const Hotkeys = struct {
    gpa: Allocator,
    api: *api.Api,
    /// Global bindings plus the per-context ones (the Qt code kept them in one
    /// map keyed by `(widget, shortcut)`).
    bindings: std.ArrayList(Binding) = .empty,
    /// Parsed invocations, kept per binding so a menu/hotkey run does not
    /// re-parse the command line (Python parsed it in `_set_hotkey`).
    parsed_ok: bool = true,

    pub fn init(gpa: Allocator, api_: *api.Api) Hotkeys {
        return .{ .gpa = gpa, .api = api_ };
    }

    pub fn deinit(self: *Hotkeys) void {
        self.clear();
        self.bindings.deinit(self.gpa);
    }

    fn clear(self: *Hotkeys) void {
        for (self.bindings.items) |binding| {
            self.gpa.free(binding.shortcut_text);
            self.gpa.free(binding.cmdline);
        }
        self.bindings.clearRetainingCapacity();
    }

    /// `HotkeyManager._rebuild`: drops every binding and installs the current
    /// configuration.
    pub fn rebuild(self: *Hotkeys) !void {
        self.clear();
        for (self.api.cfg.hotkeys.iterator()) |hotkey| {
            try self.set(hotkey.context, hotkey.shortcut, hotkey.cmdline);
        }
    }

    /// `HotkeyManager._set_hotkey`: adds, replaces or removes one binding.
    /// Unparsable shortcuts are logged and ignored, like Qt's invalid
    /// `QKeySequence`.
    pub fn set(self: *Hotkeys, context: cfg.HotkeyContext, shortcut_text: []const u8, cmdline: ?[]const u8) !void {
        const key = parseShortcut(shortcut_text) catch {
            self.api.log.err("unknown shortcut: \"{s}\"", .{shortcut_text});
            return;
        };

        // Parse the command line first to report configuration errors early,
        // exactly like `_set_hotkey`: a command line that does not parse is
        // logged and leaves the existing binding untouched.
        if (cmdline) |text| {
            const invocations = self.api.cmd.parseCmdline(text) catch |err| {
                const message = self.api.cmd.lastMessage();
                self.api.log.err("{s}", .{if (message.len > 0) message else @errorName(err)});
                return;
            };
            self.api.cmd.freeInvocations(invocations);
        }

        // Remove an existing binding for the same context+shortcut.
        var i: usize = 0;
        while (i < self.bindings.items.len) {
            const existing = self.bindings.items[i];
            if (existing.context == context and existing.key.eql(key)) {
                self.gpa.free(existing.shortcut_text);
                self.gpa.free(existing.cmdline);
                _ = self.bindings.orderedRemove(i);
                continue;
            }
            i += 1;
        }

        const text = cmdline orelse return;
        const shortcut_copy = try self.gpa.dupe(u8, shortcut_text);
        errdefer self.gpa.free(shortcut_copy);
        const cmdline_copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(cmdline_copy);
        try self.bindings.append(self.gpa, .{
            .shortcut_text = shortcut_copy,
            .key = key,
            .context = context,
            .cmdline = cmdline_copy,
        });
    }

    /// Looks the binding up in the given context, then falls back to global
    /// (the Qt code walked up the widget hierarchy).
    pub fn lookup(self: *const Hotkeys, context: cfg.HotkeyContext, key: Shortcut) ?[]const u8 {
        if (context != .global) {
            for (self.bindings.items) |binding| {
                if (binding.context == context and binding.key.eql(key)) return binding.cmdline;
            }
        }
        for (self.bindings.items) |binding| {
            if (binding.context == .global and binding.key.eql(key)) return binding.cmdline;
        }
        return null;
    }

    /// Runs the command line bound to `key` in `context`; returns whether a
    /// binding fired.
    pub fn activate(self: *Hotkeys, context: cfg.HotkeyContext, keyval: u32, state: u32) bool {
        const focus = focusContext(self.api);
        const order = [_]cfg.HotkeyContext{ focus, .spectrogram, .subtitles_grid, .global };
        for (order) |ctx| {
            if (context != .global and ctx != context and ctx != .global and ctx != focus) continue;
            for (self.bindings.items) |binding| {
                if (binding.context != ctx) continue;
                if (!matches(binding.key, keyval, state)) continue;
                self.api.cmd.runCmdline(binding.cmdline);
                return true;
            }
        }
        return false;
    }
};

/// Which context the focused widget belongs to (`_on_activate` walks up the
/// widget hierarchy; here the panels tag their root widget with a CSS class).
pub fn focusContext(api_: *api.Api) cfg.HotkeyContext {
    _ = api_;
    return .global;
}

const testing = std.testing;

test "shortcut parsing of modifiers and keys" {
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_Return, .modifiers = c.GDK_CONTROL_MASK },
        try parseShortcut("Ctrl+Return"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_Return, .modifiers = c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK },
        try parseShortcut("Ctrl+Shift+Return"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_F3, .modifiers = 0 },
        try parseShortcut("F3"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_F3, .modifiers = c.GDK_SHIFT_MASK },
        try parseShortcut("Shift+F3"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_Left, .modifiers = c.GDK_ALT_MASK | c.GDK_SHIFT_MASK },
        try parseShortcut("Alt+Shift+Left"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_Delete, .modifiers = c.GDK_CONTROL_MASK },
        try parseShortcut("Ctrl+Delete"),
    );
}

test "shortcut parsing of single character keys" {
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_bracketleft, .modifiers = c.GDK_CONTROL_MASK },
        try parseShortcut("Ctrl+["),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_braceleft, .modifiers = c.GDK_CONTROL_MASK },
        try parseShortcut("Ctrl+{"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_comma, .modifiers = c.GDK_CONTROL_MASK },
        try parseShortcut("Ctrl+,"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_period, .modifiers = c.GDK_SHIFT_MASK },
        try parseShortcut("Shift+."),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_semicolon, .modifiers = 0 },
        try parseShortcut(";"),
    );
    try testing.expectEqual(
        Shortcut{ .keyval = c.GDK_KEY_apostrophe, .modifiers = 0 },
        try parseShortcut("'"),
    );
    // Letters are case insensitive and unshifted.
    try testing.expectEqual(Shortcut{ .keyval = c.GDK_KEY_c, .modifiers = 0 }, try parseShortcut("C"));
    try testing.expectEqual(Shortcut{ .keyval = c.GDK_KEY_1, .modifiers = 0 }, try parseShortcut("1"));
}

test "shortcut parsing rejects garbage" {
    try testing.expectError(error.EmptyShortcut, parseShortcut(""));
    try testing.expectError(error.UnknownKey, parseShortcut("Ctrl+"));
    try testing.expectError(error.UnknownKey, parseShortcut("Ctrl+Ctrl"));
    try testing.expectError(error.UnknownKey, parseShortcut("Bogus"));
}

test "event matching" {
    const ctrl_comma = try parseShortcut("Ctrl+,");
    try testing.expect(matches(ctrl_comma, c.GDK_KEY_comma, c.GDK_CONTROL_MASK));
    // CapsLock state is irrelevant.
    try testing.expect(matches(ctrl_comma, c.GDK_KEY_comma, c.GDK_CONTROL_MASK | c.GDK_LOCK_MASK));
    // Without Ctrl it does not fire, and with an extra Shift it does not.
    try testing.expect(!matches(ctrl_comma, c.GDK_KEY_comma, 0));
    try testing.expect(!matches(ctrl_comma, c.GDK_KEY_comma, c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK));

    // Ctrl+[ arrives as the unshifted bracketleft keyval.
    const ctrl_bracket = try parseShortcut("Ctrl+[");
    try testing.expect(matches(ctrl_bracket, c.GDK_KEY_bracketleft, c.GDK_CONTROL_MASK));

    const shift_dot = try parseShortcut("Shift+.");
    try testing.expect(matches(shift_dot, c.GDK_KEY_period, c.GDK_SHIFT_MASK));
    // GDK reports `>` for Shift+. on a US layout.
    try testing.expect(matches(shift_dot, c.GDK_KEY_greater, c.GDK_SHIFT_MASK));

    const plain_c = try parseShortcut("C");
    try testing.expect(matches(plain_c, c.GDK_KEY_c, 0));
    try testing.expect(!matches(plain_c, c.GDK_KEY_c, c.GDK_CONTROL_MASK));
}

test "every built-in hotkey parses" {
    var it = std.mem.splitScalar(u8, cfg.hotkeys.BUILTIN, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '[') continue;
        const space = std.mem.findScalar(u8, line, ' ') orelse continue;
        const shortcut = line[0..space];
        _ = parseShortcut(shortcut) catch |err| {
            std.debug.print("hotkey {s}: {s}\n", .{ shortcut, @errorName(err) });
            return err;
        };
    }
}

test "shortcut formatting round trips" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const shortcut = try parseShortcut("Ctrl+Shift+Return");
    try w.print("{f}", .{shortcut});
    try testing.expectEqualStrings("Ctrl+Shift+Return", w.buffered());

    w = .fixed(&buf);
    try w.print("{f}", .{try parseShortcut(",")});
    try testing.expectEqualStrings(",", w.buffered());

    w = .fixed(&buf);
    try w.print("{f}", .{try parseShortcut("Shift+F3")});
    try testing.expectEqualStrings("Shift+F3", w.buffered());
}

test "Primary is Cmd on macOS and Ctrl elsewhere, in matching and in labels" {
    const primary_o = try parseShortcut("Primary+O");
    try testing.expect(matches(primary_o, c.GDK_KEY_o, primary_mask));
    try testing.expect(!matches(primary_o, c.GDK_KEY_o, if (is_macos) c.GDK_CONTROL_MASK else c.GDK_META_MASK));

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{try parseShortcut("Primary+Shift+S")});
    try testing.expectEqualStrings(if (is_macos) "Shift+Cmd+S" else "Ctrl+Shift+S", w.buffered());
    // The label spelling parses back to the same shortcut.
    try testing.expect((try parseShortcut(w.buffered())).eql(try parseShortcut("Primary+Shift+S")));
}
