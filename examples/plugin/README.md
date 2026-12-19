# Example bubblesub plugin

[`sub_swap.lua`](sub_swap.lua) adds two commands and a "Subtitle tools"
submenu to the "Plugins" menu:

- `sub-swap-text-note` swaps the text and the notes of the subtitles chosen by
  `-t/--target` (a subtitle selection expression, default `selected`) in one
  undo step and selects the lines it changed;
- `plugin-line-count` logs the state of the file through the read-only half of
  the API.

Install it by copying the file into the plugin directory, then run
`reload-cmds` (menu: *Plugins → Reload plugins*) or restart bubblesub:

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/bubblesub/scripts"
cp sub_swap.lua "${XDG_CONFIG_HOME:-$HOME/.config}/bubblesub/scripts/"
```

The plugin API is described in the documentation
(<https://yolkarian.github.io/bubblesub/plugins/>, `docs/content/plugins.smd`). The
`test-plugin` build step loads this file and runs its commands.
