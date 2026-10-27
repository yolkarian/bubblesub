//! Colour themes (port of `bubblesub/ui/themes/*.py`).
//!
//! The Qt version applied a generated `.qss` stylesheet and exposed named
//! palette colours to the custom-painted widgets (spectrogram, subtitles
//! grid). Here a theme is a palette plus a GTK CSS snippet; panels read the
//! palette through `Theme.color` to draw themselves.
//!
//! Two of the four themes follow the desktop's dark/light preference, like
//! `SystemLightTheme`/`SystemDarkTheme` did with the Qt style; they reuse the
//! palettes of the fixed themes.

const std = @import("std");
const Allocator = std.mem.Allocator;

const gtk = @import("gtk.zig");
const c = gtk.c;

/// An 8-bit-per-channel colour with the alpha channel the Python palettes
/// carry (`#RRGGBBAA`).
pub const Color = struct {
    red: u8,
    green: u8,
    blue: u8,
    alpha: u8 = 0xff,

    /// Parses `#RGB`, `#RRGGBB` or `#RRGGBBAA` (the form the palettes use).
    /// Returns null for anything else, mirroring `QColor` invalidity.
    pub fn parse(text: []const u8) ?Color {
        const hex = if (text.len > 0 and text[0] == '#') text[1..] else text;
        if (hex.len != 6 and hex.len != 8) return null;
        var value: u32 = 0;
        for (hex) |ch| {
            const digit = std.fmt.charToDigit(ch, 16) catch return null;
            value = value * 16 + digit;
        }
        if (hex.len == 6) {
            return .{
                .red = @intCast((value >> 16) & 0xff),
                .green = @intCast((value >> 8) & 0xff),
                .blue = @intCast(value & 0xff),
            };
        }
        return .{
            .red = @intCast((value >> 24) & 0xff),
            .green = @intCast((value >> 16) & 0xff),
            .blue = @intCast((value >> 8) & 0xff),
            .alpha = @intCast(value & 0xff),
        };
    }

    /// `#RRGGBB` for GTK CSS (alpha is dropped like `QColor.name()`).
    pub fn format(self: Color, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ self.red, self.green, self.blue });
    }
};

/// One palette entry (`"spectrogram/mouse-marker"` → colour).
pub const PaletteEntry = struct { name: []const u8, value: []const u8 };

pub const ThemeKind = enum {
    dark,
    light,
    system_light,
    system_dark,

    /// `BaseTheme.name`.
    pub fn name(self: ThemeKind) []const u8 {
        return switch (self) {
            .dark => "dark",
            .light => "light",
            .system_light => "system-light",
            .system_dark => "system-dark",
        };
    }

    /// `BaseTheme.title`, the text of the theme menu entry.
    pub fn title(self: ThemeKind) []const u8 {
        return switch (self) {
            .dark => "dark",
            .light => "light",
            .system_light => "system (with light icons)",
            .system_dark => "system (with dark icons)",
        };
    }

    pub fn fromName(text: []const u8) ?ThemeKind {
        if (std.mem.eql(u8, text, "dark")) return .dark;
        if (std.mem.eql(u8, text, "light")) return .light;
        if (std.mem.eql(u8, text, "system-light")) return .system_light;
        if (std.mem.eql(u8, text, "system-dark")) return .system_dark;
        return null;
    }

    /// The palette this theme paints with (`SystemLightTheme` reuses the
    /// light palette and `SystemDarkTheme` the dark one).
    pub fn palette(self: ThemeKind) []const PaletteEntry {
        return switch (self) {
            .dark, .system_dark => &dark_palette,
            .light, .system_light => &light_palette,
        };
    }

    /// Whether the system themes leave the GTK theme in charge.
    pub fn isSystem(self: ThemeKind) bool {
        return self == .system_light or self == .system_dark;
    }

    /// The GTK colour-scheme preference a system theme asks for.
    pub fn prefersDark(self: ThemeKind) bool {
        return self == .system_dark;
    }
};

/// `DarkTheme.palette`.
pub const dark_palette = [_]PaletteEntry{
    .{ .name = "spectrogram/mouse-marker", .value = "#40C04080" },
    .{ .name = "spectrogram/video-marker", .value = "#00A000" },
    .{ .name = "spectrogram/keyframe", .value = "#C8640078" },
    .{ .name = "spectrogram/selected-sub-text", .value = "#64646464" },
    .{ .name = "spectrogram/selected-sub-line", .value = "#2A82DADC" },
    .{ .name = "spectrogram/selected-sub-fill", .value = "#2A82DA32" },
    .{ .name = "spectrogram/unselected-sub-text", .value = "#64646432" },
    .{ .name = "spectrogram/unselected-sub-line", .value = "#2A82DA78" },
    .{ .name = "spectrogram/unselected-sub-fill", .value = "#2A82DA1E" },
    .{ .name = "spectrogram/selected-label-text", .value = "#FFFFFF" },
    .{ .name = "spectrogram/selected-label-line", .value = "#2A82DADC" },
    .{ .name = "spectrogram/selected-label-fill", .value = "#2A82DADC" },
    .{ .name = "spectrogram/unselected-label-text", .value = "#646464" },
    .{ .name = "spectrogram/unselected-label-line", .value = "#2A82DA78" },
    .{ .name = "spectrogram/unselected-label-fill", .value = "#323232" },
    .{ .name = "spectrogram/focused-sel-line", .value = "#90A000DC" },
    .{ .name = "spectrogram/focused-sel-fill", .value = "#A0FF003C" },
    .{ .name = "spectrogram/unfocused-sel-line", .value = "#90A0006E" },
    .{ .name = "spectrogram/unfocused-sel-fill", .value = "#A0FF001E" },
    .{ .name = "grid/ass-mark", .value = "#FF6464" },
    .{ .name = "grid/comment", .value = "#353535" },
    .{ .name = "console/error", .value = "#FF0000" },
    .{ .name = "console/warning", .value = "#C86400" },
    .{ .name = "console/info", .value = "#FFFFFF" },
    .{ .name = "console/debug", .value = "#0064C8" },
    .{ .name = "console/timestamp", .value = "#828282" },
    .{ .name = "console/command", .value = "#64C864" },
};

/// `LightTheme.palette`.
pub const light_palette = [_]PaletteEntry{
    .{ .name = "spectrogram/mouse-marker", .value = "#40C04080" },
    .{ .name = "spectrogram/video-marker", .value = "#00A000" },
    .{ .name = "spectrogram/keyframe", .value = "#FF800078" },
    .{ .name = "spectrogram/selected-sub-text", .value = "#00000064" },
    .{ .name = "spectrogram/selected-sub-line", .value = "#2A82DADC" },
    .{ .name = "spectrogram/selected-sub-fill", .value = "#2A82DA32" },
    .{ .name = "spectrogram/unselected-sub-text", .value = "#00000032" },
    .{ .name = "spectrogram/unselected-sub-line", .value = "#2A82DA78" },
    .{ .name = "spectrogram/unselected-sub-fill", .value = "#2A82DA1E" },
    .{ .name = "spectrogram/selected-label-text", .value = "#FFFFFF" },
    .{ .name = "spectrogram/selected-label-line", .value = "#2A82DADC" },
    .{ .name = "spectrogram/selected-label-fill", .value = "#2A82DADC" },
    .{ .name = "spectrogram/unselected-label-text", .value = "#000000" },
    .{ .name = "spectrogram/unselected-label-line", .value = "#2A82DA78" },
    .{ .name = "spectrogram/unselected-label-fill", .value = "#E1EAE5" },
    .{ .name = "spectrogram/focused-sel-line", .value = "#90A000DC" },
    .{ .name = "spectrogram/focused-sel-fill", .value = "#A0FF003C" },
    .{ .name = "spectrogram/unfocused-sel-line", .value = "#90A0006E" },
    .{ .name = "spectrogram/unfocused-sel-fill", .value = "#A0FF001E" },
    .{ .name = "grid/ass-mark", .value = "#E60000" },
    .{ .name = "grid/comment", .value = "#EFEBE7" },
    .{ .name = "console/error", .value = "#FF0000" },
    .{ .name = "console/warning", .value = "#C86400" },
    .{ .name = "console/info", .value = "#000000" },
    .{ .name = "console/debug", .value = "#0064C8" },
    .{ .name = "console/timestamp", .value = "#787878" },
    .{ .name = "console/command", .value = "#008000" },
};

/// The fixed theme list in the order of `BaseTheme.__subclasses__()`: dark,
/// light, then the two system themes.
pub const all_kinds = [_]ThemeKind{ .dark, .light, .system_light, .system_dark };

/// A Qt font description as stored in `gui.fonts.<name>`
/// (`QFont::toString()`: `family,pointSize,pixelSize,styleHint,styleStrategy,…`).
pub const Font = struct {
    family: []const u8,
    point_size: i32,

    /// Parses the leading `family,pointSize` fields; anything else in the
    /// string is ignored like `QFont::fromString` ignores unknown fields.
    pub fn parse(text: []const u8) ?Font {
        var it = std.mem.splitScalar(u8, text, ',');
        const family = it.next() orelse return null;
        if (family.len == 0) return null;
        const size_text = it.next() orelse return null;
        const size = std.fmt.parseInt(i32, std.mem.trim(u8, size_text, " "), 10) catch return null;
        // -1 means "pixel size given instead", which this port does not use.
        if (size <= 0) return null;
        return .{ .family = std.mem.trim(u8, family, " "), .point_size = size };
    }

    /// `QFont::toString()` with the fixed trailing fields of the default font
    /// configuration (`styleHint=5` = AnyStyle, `styleStrategy=0`, …).
    pub fn toOwnedString(self: Font, gpa: Allocator) Allocator.Error![]u8 {
        return gpa.print("{s},{d},-1,5,50,0,0,0,0,0", .{ self.family, self.point_size });
    }
};

/// CSS shared by both fixed themes. `$bg`, `$fg`, `$field`, `$border`,
/// `$accent`, `$accent2`, `$button` and `$muted` are replaced with the
/// palette colours of the theme (the Qt sheets hard-coded the same roles).
/// This is plain text, not a format string: braces are written once.
///
/// The named `theme_*` colours are the counterpart of the `QPalette` the Qt
/// sheets set up (`QWidget`'s colours and selection colours, the item views'
/// base colour); custom-drawn widgets such as the subtitles grid and the
/// spectrogram read them.
const css_template =
    \\@define-color theme_bg_color $bg;
    \\@define-color theme_fg_color $fg;
    \\@define-color theme_base_color $field;
    \\@define-color theme_text_color $fg;
    \\@define-color theme_selected_bg_color $accent;
    \\@define-color theme_selected_fg_color $fg;
    \\window, .background { background-color: $bg; color: $fg; }
    \\label { background-color: transparent; color: $fg; padding: 2px; }
    \\label:disabled { color: $muted; }
    \\button { background-color: $button; background-image: none; border: 1px solid $bg; color: $fg; border-radius: 4px; padding: 3px; outline: none; box-shadow: none; }
    \\button:hover { border-color: $accent2; }
    \\button:active, button:checked { background-color: $field; border-color: $field; }
    \\button:disabled { background-color: $bg; color: $muted; }
    \\checkbutton { background-color: transparent; color: $fg; }
    \\checkbutton:disabled { color: $muted; }
    \\entry { background-color: $field; color: $fg; border: 1px solid $border; border-radius: 4px; padding: 2px 4px; }
    \\entry:hover { border-color: $accent2; }
    \\entry:focus { border-color: $accent; }
    \\entry selection { background-color: $accent; color: $fg; }
    \\textview { background-color: $field; color: $fg; }
    \\textview text { background-color: $field; color: $fg; }
    \\textview selection { background-color: $accent; color: $fg; }
    \\spinbutton { background-color: $field; color: $fg; border: 1px solid $border; border-radius: 4px; }
    \\spinbutton:focus-within { border-color: $accent; }
    \\spinbutton > text { background-color: transparent; color: $fg; }
    \\scrolledwindow { background-color: $field; border: 1px solid $bg; border-radius: 4px; }
    \\menubar { background-color: $bg; color: $fg; padding: 2px; border-bottom: 1px solid $border; }
    \\menubar > item { padding: 4px; background-color: transparent; }
    \\menubar > item:hover, menubar > item:selected { background-color: $accent2; color: $bg; }
    \\popover.menu { background-color: $bg; color: $fg; border: 1px solid $border; border-radius: 4px; padding: 2px; }
    \\popover.menu contents { background-color: $bg; }
    \\popover.menu modelbutton { background-color: $bg; color: $fg; padding: 4px 12px; }
    \\popover.menu modelbutton:hover { background-color: $accent2; color: $bg; }
    \\popover.menu modelbutton:disabled { color: $muted; }
    \\popover.menu accelerator { color: $muted; }
    \\popover.menu separator { background-color: $border; min-height: 1px; margin: 2px 0; }
    \\tooltip { background-color: $accent2; color: $bg; border: 1px solid $border; }
    \\paned > separator { background-color: $bg; min-width: 3px; min-height: 3px; }
    \\paned > separator:hover { background-color: $button; }
    \\#status { background-color: $bg; border-top: 1px solid $border; padding: 1px; }
    \\#status label { border: 1px solid $border; border-radius: 2px; padding: 0 3px; }
    \\#console-window { border: 1px solid $border; border-radius: 4px; }
    \\#console-window:hover { border-color: $accent2; }
    \\#console-window:focus { border-color: $accent; }
    \\#console-input { border: 1px solid $border; border-radius: 4px; background-color: $field; color: $fg; padding: 2px 4px; }
    \\#console-input:focus { border-color: $accent; }
    \\#console-container { background-color: $bg; }
    \\frame > border { border: 1px solid $border; }
    \\columnview, columnview > listview, columnview > listview > row { background-color: $field; color: $fg; }
    \\columnview > listview > row:selected { background-color: $accent; color: $fg; }
    \\columnview > header > button { background-color: $bg; color: $fg; border-radius: 0; border: 1px solid $border; }
;

/// Role colours per fixed theme, taken from the generated Qt sheets.
const Roles = struct {
    bg: []const u8,
    fg: []const u8,
    field: []const u8,
    border: []const u8,
    accent: []const u8,
    accent2: []const u8,
    button: []const u8,
    muted: []const u8,
};

const dark_roles: Roles = .{
    .bg = "#323232",
    .fg = "#F0F0F0",
    .field = "#191919",
    .border = "#505050",
    .accent = "#1464A0",
    .accent2 = "#148CD2",
    .button = "#505050",
    .muted = "#787878",
};

const light_roles: Roles = .{
    .bg = "#EAE5E1",
    .fg = "#0F0F0F",
    .field = "#F5F5F5",
    .border = "#D3CEC9",
    .accent = "#EB9B5F",
    .accent2 = "#EB732D",
    .button = "#D3CEC9",
    .muted = "#878787",
};

fn rolesFor(kind: ThemeKind) Roles {
    return switch (kind) {
        .dark, .system_dark => dark_roles,
        .light, .system_light => light_roles,
    };
}

/// Expands `css_template` with the role colours (and the optional font), so
/// the result can be handed to a `GtkCssProvider`.
pub fn buildCss(gpa: Allocator, kind: ThemeKind, font: ?Font) Allocator.Error![]u8 {
    const roles = rolesFor(kind);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest: []const u8 = css_template;
    const subs = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "$bg", .value = roles.bg },
        .{ .key = "$fg", .value = roles.fg },
        .{ .key = "$field", .value = roles.field },
        .{ .key = "$border", .value = roles.border },
        .{ .key = "$accent2", .value = roles.accent2 },
        .{ .key = "$accent", .value = roles.accent },
        .{ .key = "$button", .value = roles.button },
        .{ .key = "$muted", .value = roles.muted },
    };
    while (rest.len > 0) {
        var best_at: ?usize = null;
        var best: ?usize = null;
        for (subs, 0..) |sub, i| {
            const at = std.mem.find(u8, rest, sub.key) orelse continue;
            if (best_at == null or at < best_at.?) {
                best_at = at;
                best = i;
            }
        }
        if (best_at) |at| {
            const sub = subs[best.?];
            try out.appendSlice(gpa, rest[0..at]);
            try out.appendSlice(gpa, sub.value);
            rest = rest[at + sub.key.len ..];
        } else {
            try out.appendSlice(gpa, rest);
            rest = "";
        }
    }
    if (font) |f| {
        const extra = try gpa.print(
            "\nwindow {{ font-family: \"{s}\"; font-size: {d}pt; }}\n",
            .{ f.family, f.point_size },
        );
        defer gpa.free(extra);
        try out.appendSlice(gpa, extra);
    }
    return out.toOwnedSlice(gpa);
}

/// The currently applied theme (`ThemeManager` state).
pub const Theme = struct {
    kind: ThemeKind = .system_light,
    provider: ?*c.GtkCssProvider = null,
    /// The font applied to the whole window (`gui.fonts.main`).
    font: ?Font = null,

    /// Looks a palette colour up like `ThemeManager.get_color`; unknown names
    /// yield null (the Python code returns an invalid `QColor`).
    pub fn color(self: *const Theme, color_name: []const u8) ?Color {
        for (self.kind.palette()) |entry| {
            if (std.mem.eql(u8, entry.name, color_name)) return Color.parse(entry.value);
        }
        return null;
    }

    /// Installs the theme stylesheet; `kind.isSystem()` themes only set the
    /// dark/light preference and keep the GTK default styling.
    pub fn apply(self: *Theme, gpa: Allocator, kind: ThemeKind) Allocator.Error!void {
        self.kind = kind;
        if (self.provider) |provider| {
            gtk.removeCss(provider);
            self.provider = null;
        }
        if (c.gtk_settings_get_default()) |settings| {
            setDarkPreference(settings, kind.prefersDark());
        }
        if (kind.isSystem()) return;
        const css = try buildCss(gpa, kind, self.font);
        defer gpa.free(css);
        self.provider = gtk.applyCss(css);
    }

    /// Re-applies the stylesheet after the window font changed.
    pub fn setFont(self: *Theme, gpa: Allocator, font: ?Font) Allocator.Error!void {
        self.font = font;
        try self.apply(gpa, self.kind);
    }

    /// Removes the installed stylesheet.
    pub fn deinit(self: *Theme) void {
        if (self.provider) |provider| {
            gtk.removeCss(provider);
            self.provider = null;
        }
    }
};

/// Sets the `gtk-application-prefer-dark-theme` setting (the GTK counterpart
/// of Qt's dark palette for the system themes).
fn setDarkPreference(settings: *c.GtkSettings, dark: bool) void {
    const name = "gtk-application-prefer-dark-theme";
    c.g_object_set(@ptrCast(settings), name, if (dark) @as(c.gboolean, 1) else @as(c.gboolean, 0), @as(?*anyopaque, null));
}

const testing = std.testing;

test "colour parsing" {
    const dark = Color.parse("#40C04080").?;
    try testing.expectEqual(@as(u8, 0x40), dark.red);
    try testing.expectEqual(@as(u8, 0xC0), dark.green);
    try testing.expectEqual(@as(u8, 0x40), dark.blue);
    try testing.expectEqual(@as(u8, 0x80), dark.alpha);

    const solid = Color.parse("#FF6464").?;
    try testing.expectEqual(@as(u8, 0xff), solid.alpha);
    try testing.expectEqual(@as(u8, 0xFF), solid.red);

    try testing.expectEqual(@as(?Color, null), Color.parse("#xyz"));
    try testing.expectEqual(@as(?Color, null), Color.parse(""));

    var buf: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{dark});
    try testing.expectEqualStrings("#40c040", w.buffered());
}

test "theme names and lookup" {
    try testing.expectEqualStrings("system-light", ThemeKind.system_light.name());
    try testing.expectEqualStrings("system (with dark icons)", ThemeKind.system_dark.title());
    try testing.expectEqual(ThemeKind.fromName("dark").?, .dark);
    try testing.expectEqual(@as(?ThemeKind, null), ThemeKind.fromName("mauve"));

    // Every fixed theme lists the console colours the console panel uses.
    for (all_kinds) |kind| {
        var theme: Theme = .{ .kind = kind };
        for ([_][]const u8{ "console/error", "console/warning", "console/info", "console/command", "console/timestamp", "grid/comment" }) |name| {
            try testing.expect(theme.color(name) != null);
        }
        try testing.expectEqual(@as(?Color, null), theme.color("nope"));
    }
}

test "system-dark reuses the dark palette" {
    try testing.expectEqualStrings(
        @as([]const PaletteEntry, &dark_palette)[0].value,
        ThemeKind.system_dark.palette()[0].value,
    );
    try testing.expect(ThemeKind.system_light.prefersDark() == false);
    try testing.expect(ThemeKind.system_dark.isSystem());
    try testing.expect(!ThemeKind.dark.isSystem());
}

test "css substitution" {
    const gpa = testing.allocator;
    const css = try buildCss(gpa, .dark, null);
    defer gpa.free(css);
    try testing.expect(std.mem.find(u8, css, "$bg") == null);
    try testing.expect(std.mem.find(u8, css, "#323232") != null);
    try testing.expect(std.mem.find(u8, css, "#1464A0") != null);

    const font_css = try buildCss(gpa, .light, .{ .family = "Noto Sans", .point_size = 11 });
    defer gpa.free(font_css);
    try testing.expect(std.mem.find(u8, font_css, "font-family: \"Noto Sans\"; font-size: 11pt;") != null);
}

test "theme stylesheets parse without errors" {
    const gpa = testing.allocator;
    const Counter = struct {
        fn onError(_: ?*c.GtkCssProvider, _: ?*c.GtkCssSection, _: ?*c.GError, data: ?*anyopaque) callconv(.c) void {
            const errors: *usize = @ptrCast(@alignCast(data.?));
            errors.* += 1;
        }
    };
    for ([_]ThemeKind{ .dark, .light }) |kind| {
        const css = try buildCss(gpa, kind, .{ .family = "Noto Sans", .point_size = 11 });
        defer gpa.free(css);
        const text = try gpa.dupeSentinel(u8, css, 0);
        defer gpa.free(text);

        const provider = c.gtk_css_provider_new();
        defer c.g_object_unref(@ptrCast(provider));
        var errors: usize = 0;
        _ = gtk.connect(provider, "parsing-error", Counter.onError, &errors);
        c.gtk_css_provider_load_from_string(provider, text);
        try testing.expectEqual(@as(usize, 0), errors);
    }
}

test "qt font strings" {
    const font = Font.parse("Noto Sans,10,-1,5,50,0,0,0,0,0").?;
    try testing.expectEqualStrings("Noto Sans", font.family);
    try testing.expectEqual(@as(i32, 10), font.point_size);
    try testing.expectEqual(@as(?Font, null), Font.parse("Noto Sans"));
    try testing.expectEqual(@as(?Font, null), Font.parse("Noto Sans,-1,0,5,50,0,0,0,0,0"));

    const gpa = testing.allocator;
    const text = try font.toOwnedString(gpa);
    defer gpa.free(text);
    try testing.expectEqualStrings("Noto Sans,10,-1,5,50,0,0,0,0,0", text);
    const round_trip = Font.parse(text).?;
    try testing.expectEqualStrings(font.family, round_trip.family);
    try testing.expectEqual(font.point_size, round_trip.point_size);
}
