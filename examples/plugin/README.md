// Example bubblesub plugin
//
// `sub-swap-text-note` swaps the text and the notes of the subtitles chosen
// by `-t/--target` (a `SubtitlesSelection` expression) in one undo step and
// selects the lines it changed; `plugin-line-count` logs the state of the file
// through the read-only half of the host API. The "Plugins" menu gets a
// "Subtitle tools" submenu with an entry for each.
//
// Build (from this directory):
//
//     zig build                    # -> zig-out/lib/libsub_swap.so (.dylib on macOS)
//
// Install: copy the library into the plugin directory and reload:
//
//     mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/bubblesub/scripts"
//     cp zig-out/lib/libsub_swap.so \
//        "${XDG_CONFIG_HOME:-$HOME/.config}/bubblesub/scripts/"
//
// (on macOS copy `zig-out/lib/libsub_swap.dylib` instead), then run
// `reload-cmds` (menu: Plugins → Reload plugins) or restart bubblesub. Use
// `reload-cmds` after every rebuild.
//
// A C or C++ plugin is written against `src/plugin/bubblesub_plugin.h` in the
// bubblesub source tree and built the same way: any shared library exporting
// `bubblesub_plugin_init` works.
//
// `-Dabi-root=<path>` overrides where the ABI source file is looked up; the
// default (`../..`) points at the bubblesub checkout this example lives in.
//
// The plugin is also built by the bubblesub `test-plugin` step, which loads it
// and runs its commands in a test.
