//! GTK front-end (the `bubblesub.ui` package).
//!
//! The panels are separate files so the whole window can be assembled from
//! the pieces the original program split into modules:
//!
//! * `gtk.zig`         — helpers over the translated GTK API,
//! * `themes.zig`      — palettes and stylesheets,
//! * `hotkeys.zig`     — Qt shortcut strings → GDK keyval + modifiers,
//! * `menu.zig`        — menu models built from `cfg.MenuConfig`,
//! * `views.zig`       — `ViewManager`,
//! * `app.zig`         — the UI context shared by the panels,
//! * `main_window.zig` — splitter layout and window lifecycle,
//! * `console.zig`, `statusbar.zig` — the Shell panels,
//! * `gui_impl.zig`    — `api.gui.Impl` implementation,
//! * `dialogs/common.zig` — message box, time and number prompts.

const std = @import("std");

pub const gtk = @import("gtk.zig");
pub const themes = @import("themes.zig");
pub const hotkeys = @import("hotkeys.zig");
pub const menu = @import("menu.zig");
pub const views = @import("views.zig");
pub const app = @import("app.zig");
pub const App = app.App;
pub const main_window = @import("main_window.zig");
pub const console = @import("console.zig");
pub const statusbar = @import("statusbar.zig");
pub const gui_impl = @import("gui_impl.zig");
pub const model = @import("model/root.zig");
pub const subs_grid = @import("subs_grid.zig");
pub const editor = @import("editor.zig");
pub const audio = @import("audio/main.zig");
pub const video = @import("video.zig");
pub const color_picker = @import("color_picker.zig");
pub const font_combo_box = @import("font_combo_box.zig");
pub const macos = @import("macos.zig");
pub const dialogs = struct {
    pub const common = @import("dialogs/common.zig");
    pub const file_properties = @import("dialogs/file_properties.zig");
    pub const styles_manager = @import("dialogs/styles_manager.zig");
    pub const spellcheck = @import("dialogs/spellcheck.zig");
    pub const search = @import("dialogs/search.zig");
    pub const sub_shift = @import("dialogs/sub_shift.zig");
    pub const sub_move = @import("dialogs/sub_move.zig");
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("gtk.zig");
    _ = @import("themes.zig");
    _ = @import("hotkeys.zig");
    _ = @import("menu.zig");
    _ = @import("views.zig");
    _ = @import("app.zig");
    _ = @import("main_window.zig");
    _ = @import("console.zig");
    _ = @import("statusbar.zig");
    _ = @import("gui_impl.zig");
    _ = @import("subs_grid.zig");
    _ = @import("editor.zig");
    _ = @import("time_edit.zig");
    _ = @import("vim_text_edit.zig");
    _ = @import("audio/main.zig");
    _ = @import("video.zig");
    _ = @import("model/root.zig");
    _ = @import("dialogs/common.zig");
    _ = @import("color_picker.zig");
    _ = @import("font_combo_box.zig");
    _ = @import("dialogs/file_properties.zig");
    _ = @import("dialogs/styles_manager.zig");
    _ = @import("dialogs/spellcheck.zig");
    _ = @import("dialogs/search.zig");
    _ = @import("dialogs/sub_shift.zig");
    _ = @import("dialogs/sub_move.zig");
}
