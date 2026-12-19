<p align='center'>
    <img src='docs/logo.png' alt='logo' width='50%'/>
</p>

<p align='center'>
    Simple extensible ASS subtitle editor for Linux and macOS
    <br />
    <br />
    <a href="https://github.com/bubblesub/bubblesub/actions">
        <img src="https://github.com/bubblesub/bubblesub/workflows/bubblesub/badge.svg">
    </a>
</p>


## Features

- **Zig - native, Lua 5.5 plugins**
- Video preview
- Audio preview (spectrogram)
- Video band for quick assessment of scene boundaries
- Audio and video are synced at all times
- Spectrogram shows where subs start and end
- Slow playback support (with audio pitch correction)
- **I can sub an entire episode without ever having to touch the mouse**
- Mouse users are not excluded and can click their way to all the commands
- **Robust plugin API** (everything GUI is capable of can be done through the API)
- **Scriptable from the shell**: `bubblesub-cli` drives the GUI you are using
  or a headless session, for scripts and AI agents
- **Simple architecture** (Commands ↔ API ↔ GUI)
- Separate control for persistent inline comments (useful for translating)
- Newlines support in the editor
- Everything is aligned to video frames
- Style editor with realistic preview
- Vim mode in the text editor (off by default, requires neovim 0.4+)
- Light and dark themes; the default `system` theme follows the desktop's
  dark mode as it switches (macOS, and desktops GTK 4.20+ reads it from); the
  spectrogram keeps its black background in every theme
- No bloat

## Screenshot

![](docs/screen.png)

## Installation

- Install system dependencies
    - [Zig](https://ziglang.org) 0.17
    - [`GTK`](https://gtk.org) 4.10 or newer
    - [`libmpv`](https://github.com/mpv-player/mpv.git)
    - [`ffms`](https://github.com/FFMS/ffms2)
    - [`libass`](https://github.com/libass/libass)
    - `enchant-2` (spell checking)
    - `libepoxy` (OpenGL dispatch for the video preview)
    - an SVG loader for GdkPixbuf (`librsvg`) for the symbolic icons, and the
      Adwaita icon theme where the desktop does not ship it (macOS)
    - [`libyaml`](https://pyyaml.org/wiki/LibYAML) (configuration files)
    - [`PCRE2`](https://www.pcre.org) (search and replace)
    - [`libsndfile`](https://libsndfile.github.io/libsndfile/) (audio samples)
    - `libswscale` from FFmpeg (resizing the subtitles burnt into screenshots
      and the style preview)

  The Zig packages the build uses (zigimg, z2d, num, zig-msgpack and
  zig-clap, pinned in `build.zig.zon`) are downloaded by `zig build`.

  On Debian/Ubuntu, install Zig from [ziglang.org](https://ziglang.org/download/)
  and the libraries with:

  ```
  sudo apt-get install libgtk-4-dev libmpv-dev libffms2-dev libass-dev \
      libenchant-2-dev libepoxy-dev librsvg2-common libyaml-dev libpcre2-dev \
      libsndfile1-dev libswscale-dev
  ```

  On macOS (Apple Silicon), install everything with [Homebrew](https://brew.sh):

  ```
  brew install zig pkgconf gtk4 adwaita-icon-theme mpv ffms2 libass enchant \
      libepoxy librsvg libyaml pcre2 libsndfile ffmpeg
  ```

  If the build stops at `Package 'libarchive', required by 'mpv', not found`
  (Homebrew keeps libarchive off pkg-config's path, and some of mpv's bottles
  name it without its path), add it:
  `export PKG_CONFIG_PATH=$(brew --prefix libarchive)/lib/pkgconfig`.

  Spell checking goes through enchant: aspell (a dependency of Homebrew's
  enchant) for English, the macOS spell checker (AppleSpell) for other
  languages. The interface uses the programming font JetBrains Maple Mono
  (JetBrains Mono with Chinese and Japanese) when it is installed, e.g. with
  `brew install --cask font-jetbrains-maple-mono`, and Menlo otherwise.
  `brew install neovim` for the Vim mode.

- Clone the repository: `git clone https://github.com/bubblesub/bubblesub`
- Enter its directory: `cd bubblesub`
- Build it: `zig build -Doptimize=ReleaseSafe`
- Run bubblesub: `./zig-out/bin/bubblesub`

If you want to simplify `bubblesub` installation, look at our
[Dockerfile](docker/Dockerfile). You will find what dependencies are needed,
how to install them and how to run our tests. The `justfile` wraps the usual
commands:

```
just build   # docker images: dev, tests and the release binary
just run     # run the editor from the release image
just test    # run the tests in the tests image
```

## Portable Linux build

`pack/build-bundle.sh` (or `just portable`) produces
`dist/bubblesub-<version>-linux-x86_64.tar.xz`: a self-contained x86_64 tree
with GTK, libmpv, ffms2, libass, FFmpeg, enchant-2, the GSettings schemas, the
Adwaita icons and DejaVu, plus a `bubblesub` launcher that points the loader
and the module search paths at the bundled copies. Unpack it anywhere and run
`./bubblesub`.

The bundle is built on Ubuntu 24.04, the oldest release with GTK 4.10+, so it
runs on any host with **glibc 2.39 or newer** (Ubuntu 24.04+, Debian 13+,
Fedora 40+, Arch). glibc itself, the X11/Wayland session, the GPU's OpenGL
driver and the sound server stay on the host; see `pack/README-portable.md`
for the whole list.

If the Docker daemon sees the checkout under another path (a remote or
guarded daemon), set `DOCKER_PATH_MAP=<path here>:<path for the daemon>`.

The script builds the pinned build image, compiles with
`-Doptimize=ReleaseSafe`, assembles the tree, then unpacks the tarball and runs
it on three Ubuntu 24.04 hosts that have none of the editor's libraries
installed (`pack/Dockerfile.test`): a bare one, one with what an Ubuntu desktop
adds (the shared-mime-info database and the Yaru icon theme), and one that runs
a headless Wayland compositor (sway) in place of an X server. On each
`bubblesub-cli` starts a headless session with a video, edits, measures and
saves through it, then edits the running GUI, whose grid must show the change
at once. The editor starts with a subtitle file on a dark theme (the X hosts
also on a light one) and has to exit 0 on `SIGTERM`; no icon may fail to load,
the eight toolbar icons next to the video preview must all differ (a missing
icon is drawn as the same placeholder everywhere) and take the theme's
foreground colour, a right click must open the subtitles menu in the grid
(empty or not) and the column menu on a header, and the video preview must show
a frame, on GLX and on EGL. On the Wayland host the editor also has to be a
native Wayland client, not an X11 one on XWayland. Only a tarball that passes
all of it is kept.

The icons stay SVG and the bundle carries gdk-pixbuf's SVG loader and the MIME
database: GTK recolours symbolic SVG icons to the widget's foreground colour
(readable on a dark theme, sharp on a HiDPI display) and loads the SVG icons of
a desktop's own theme (Yaru, Papirus, Breeze) with that loader.
`pack/README-portable.md` documents this and the rest of the layout.

## Ubuntu package (.deb)

`pack/build-deb.sh` (or `just deb`) builds and verifies
`dist/bubblesub_<version>-1_amd64.deb` on Ubuntu 24.04 (Noble, `amd64`). The
package is architecture-dependent and links against the distribution's
libraries (GTK 4, libmpv, ffms2, FFmpeg, enchant, libass, librsvg and GL), so
it is built for the Ubuntu 24.04 ABI rather than as a distribution-independent
Debian package. It installs the editor, the static `bubblesub-cli`, the
desktop entry, hicolor application icons and the generated CLI skill. It
registers as a handler for `text/x-ssa` files and declares the runtime
libraries and data packages it needs, including `fonts-dejavu-core` and
`hunspell-en-us`; `desktop-file-utils`, `fonts-noto-cjk` and a
PulseAudio/PipeWire server are recommended.

The build is pinned to Ubuntu 24.04's GTK 4.14/glibc 2.39 ABI, and the script
refuses a package version whose upstream part does not match
`build.zig.zon`. Verification runs in a clean Ubuntu 24.04 image
(`pack/Dockerfile.test`): it checks the package metadata and ownership, lets
`apt` install all dependencies, validates the desktop entry and icon
installation, runs a headless `bubblesub-cli` session with video, audio,
subtitles, spell checking and a screenshot, starts the GUI under Xvfb (checking
the window class and icon, the toolbar icons and the running CLI control
socket), tests the video preview, and finally purges the package and checks
that no installed files remain.

## macOS app

`pack/macos/build-app.sh` (or `just macos-app`) builds `dist/bubblesub.app`
and the disk image `dist/bubblesub-<version>-macos-arm64.dmg` from the
Homebrew installation above. The bundle carries every library the editor
loads outside the system (GTK, libmpv, ffms2, libass, FFmpeg, enchant…)
with the load commands rewritten to point inside it, the GSettings schemas,
the Adwaita icons, aspell's English dictionaries next to the AppleSpell
provider, the UI font JetBrains Maple Mono (Medium and Bold of the release
without ligatures, OFL-1.1; downloaded once into `~/.cache/bubblesub-pack`)
and `bubblesub-cli` (`Contents/MacOS/bubblesub-cli`; a symlink to it on the
`PATH` finds the bundled editor). The editor notices it runs from a bundle
and points GLib, GTK and aspell at the bundled data.

Before packing the image, `pack/macos/verify-app.sh` checks that no binary
loads a library from outside the bundle or the system and that the
signatures hold, then, with the Homebrew prefix, `/usr/local` and
`/opt/local` made unreadable by `sandbox-exec`, drives a headless session
on a generated video through the bundled `bubblesub-cli` (media, a
screenshot with subtitles, audio levels, English and German spell checking,
saving), starts the editor, edits it through `bubblesub-cli` and has it exit
0 on `SIGTERM` with a clean log.

The bundle runs on the build machine's macOS release and later (Zig targets
the host's version, Homebrew's bottles its major release; the script writes
it to `LSMinimumSystemVersion`), on the build machine's architecture. It is
signed ad hoc, not notarized: on another Mac, open it the first time with
right-click → Open, or run `xattr -dr com.apple.quarantine bubblesub.app`.

## Scripting: bubblesub-cli

`bubblesub-cli` runs bubblesub's commands from the shell, against the GUI a
person is using or against a headless session without a window:

```sh
bubblesub-cli start ep01.ass                  # a headless session
bubblesub-cli sub-list --limit 20             # the first lines, as JSON
bubblesub-cli sub-set -t 3 --text 'Hello'     # one undo step, like a menu click
bubblesub-cli save
bubblesub-cli stop
```

Every command of the editor is a verb (`bubblesub-cli help` lists them), plus
commands made for scripts: `sub-list`, `state`, `style-*`, `info-*`,
`sub-find`/`sub-replace`, `spell-list`, `sub-tag`, `video-frames`,
`audio-levels`, `render-spectrogram` and more. The answer is one JSON object
with what changed (`changes`, `rev`) or what was asked for (`result`), and
failures have stable error codes and exit statuses (`needs_input` when a
command would have asked a question, `unsaved_changes`, `conflict` with
`--if-rev`, …). `--dry-run`, `--if-rev`, `batch` (one undo step for many
commands), `watch` and `wait` make it safe to use next to a person: the GUI
shows every change at once and Ctrl+Z undoes it.

The GUI accepts the CLI unless started with `--no-control`; `bubblesub
--headless [--detach] [--name NAME] FILE` starts a session without a window
(`bubblesub-cli start` does that for you). A headless session reads the
configuration but never writes it. Sessions live in
`$XDG_RUNTIME_DIR/bubblesub/` (else `/tmp/bubblesub-<uid>/`) as a private
Unix socket and a JSON record each.

[`docs/skill/bubblesub-cli/SKILL.md`](docs/skill/bubblesub-cli/SKILL.md) is
the complete guide, written as an agent skill, with
[`ass-effects.md`](docs/skill/bubblesub-cli/ass-effects.md) next to it for
typesetting and effects with ASS tags; `bubblesub-cli skill` and
`bubblesub-cli skill ass-effects` print the ones matching the binary. On Linux
the client is a static executable without libc, so it runs on any
distribution; on macOS it links libSystem, like every macOS program.

## Documentation

#### Default hotkeys and commands

Please see [this file](docs/doc.md). It is generated from the built-in hotkeys
and the command catalogue with `zig build docs` (`just docs`). The CLI guide,
[`docs/skill/bubblesub-cli/`](docs/skill/bubblesub-cli/), is generated the
same way with `zig build skill`; the build refuses an example of
`ass-effects.md` that bubblesub's ASS tag parser rejects.

#### API

For the API documentation, please consult the doc comments in `src/api/`.
The plugin API is described below ([Plugins](#plugins)).

#### Configuration and plugins

- `$XDG_CONFIG_HOME/bubblesub/`: contains user configuration
  (`~/.config/bubblesub/` when the variable is unset, macOS included)
    - `options.yaml`: general options
    - `hotkeys.conf`: configurable user hotkeys (`Primary` is Ctrl on Linux
      and Cmd on macOS)
    - `menu.conf`: configurable additional user menus
- `$XDG_CONFIG_HOME/bubblesub/scripts`: contains user plugins (`*.lua`)
- `$XDG_CACHE_HOME/bubblesub/`: used to cache time codes and such
  (`~/.cache/bubblesub/` when unset)

#### Plugins

Plugins are Lua 5.5 scripts (`*.lua`) in the `scripts` directory. They are
loaded in sorted file name order when the editor starts and whenever
`reload-cmds` runs (menu: *Plugins → Reload plugins*), so an edited script is
picked up without restarting. A script that cannot be loaded (syntax error, an
error while its body runs, an invalid declaration) is reported as
`problem loading module <name>:` followed by the reason, nothing it declared
is registered, and the remaining scripts still load. `reload-cmds` requested
from inside a plugin command is deferred until the command returns.

The [example plugin](examples/plugin/sub_swap.lua) is a complete one:
`sub-swap-text-note` swaps the text and the notes of the selected subtitles
and has a "Subtitle tools" submenu. Install it by copying it:

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/bubblesub/scripts"
cp examples/plugin/sub_swap.lua "${XDG_CONFIG_HOME:-$HOME/.config}/bubblesub/scripts/"
```

**Sandbox.** Every script runs in a Lua state of its own with the language
and its pure libraries (`string`, `table`, `math`, `utf8`, `coroutine`) plus
the `bubblesub` table below, and nothing else: no `io`, `os`, `package`/
`require` or `debug`, `dofile`/`loadfile` are removed and `load` only accepts
source text. `print` writes to the log. A state may use 256 MiB of memory,
and Lua code that runs for longer than 5 s in one go (its body at load time,
a command, an `enabled` check) is stopped with an error, even through
`pcall`; time spent in dialogs and in commands started with `bubblesub.run`
does not count.

**Declaring commands** — only while the script loads:

```lua
bubblesub.command {
    names = { "my-command", "alias" },  -- or a single string
    help = "One line for the command list.",
    help_extra = "More text for `help my-command`.",   -- optional
    kind = "edit",       -- optional: query, edit, state, presentation, interactive, app
    silent = false,      -- optional: true = do not echo the invocation
    args = {             -- optional, like argparse
        { "target", "-t", "--target", type = "selection", default = "selected",
          help = "subtitles to process" },
        { "count", "-n", type = "int", default = 1 },
        { "loud", "--loud", action = "store_true" },
        { "name", optional = true },                 -- a positional
    },
    enabled = function(ctx) return bubblesub.events.count() > 0 end,  -- optional
    run = function(ctx) ... end,
}
bubblesub.menu("&Tools/&My command", "my-command -t all")
bubblesub.menu("&Tools/-")    -- separator
```

Argument fields: the name (`dest`) and the flags (none for a positional),
`type` (`string`, `int`, `float`, `bool`, `choice`, `selection`, `time`,
`path`, `expr`, `color`), `default`, `help`, `required`, `optional`,
`choices`, `metavar`, `action` (`store`, `store_true`, `store_false`,
`store_const` with `const`) and `group` (1-based index into the command's
`groups = { { required = true }, … }` of mutually exclusive arguments).

**Running.** `run(ctx)` gets `ctx.name` and `ctx.args` (flags are booleans,
`int`/`float` arguments numbers, the rest strings; arguments not given are
absent) and the methods `ctx:indexes(expr)` (a subtitle selection such as
`selected`, `all`, `1,3..5` → 1-based indexes), `ctx:time(expr[, origin])` (a
time expression → milliseconds), `ctx:fail(message)`,
`ctx:unavailable(message)` and `ctx:cancel()`. A command is one undo step,
including the commands it runs. A table returned by `run` becomes the
command's structured result, which `bubblesub-cli` prints. A Lua error fails
the command with its position and a traceback; `ctx:fail` gives a plain
message instead. `enabled(ctx)` may look at the subtitles but not change them.

**The `bubblesub` table** (indexes are 1-based, times milliseconds):

| Function | |
|:--|:--|
| `events.count()`, `events.get(i)` | subtitles; `get` returns `{ start, end, style, actor, text, note, effect, layer, margin_left, margin_right, margin_vertical, comment }` |
| `events.set(i, fields)` | changes the given fields |
| `events.insert(i, fields)` | a new subtitle at `i` (`count() + 1` appends); the style defaults to the file's default one |
| `events.remove(i[, n])` | removes `n` (default 1) subtitles |
| `selection.get()`, `selection.set(indexes)` | the selected subtitles |
| `run(cmdline)` | runs a command line → `true`, or `false` and a message |
| `pts()`, `audio_selection()`, `default_style()` | playhead, audio selection (start, end or `nil`), default style |
| `log(text[, level])` | `debug`, `info` (default), `warning` or `error` |
| `re.find(pattern, text[, options])`, `re.find_all(…)` | PCRE2 matches: `{ start, stop, text, [1..n] = groups }` (`string.sub` positions; `false` for a group that did not match) |
| `re.replace(pattern, text, replacement[, options])` | → new text, count; the replacement is literal |

`options` of `re` is `{ ignore_case = true, literal = true }`. Changing the
subtitles, the selection or running commands is only possible while a command
runs.

#### Architecture

The Zig sources mirror the packages of the Python original, one module per
package, each with its own compilation root (`src/<module>/root.zig`) and its
own `test-<module>` build step:

| Zig module | What it does | Python counterpart |
|:--|:--|:--|
| `util` | signals, dispatchers, time codes, expressions, small helpers | `util.py`, `errors.py` |
| `fmt` | ASS file model and reader/writer, WAV writer | `ass_parser`, `fmt/wav.py` |
| `ass_tags` | ASS override-tag parser/composer | `ass_tag_parser`, `ass_util.py` |
| `cfg` | `options.yaml`, `hotkeys.conf`, `menu.conf`, the YAML reader | `cfg/`, `data.py` |
| `media` | ffms2 decoding, FFT/spectrogram (`num`), video band, libass rendering (`z2d`), PNG (`zigimg`) | `ffms2`, `numpy`/`pyfftw`, `ass_renderer`, `PIL` usage |
| `spell` | enchant-2 spell checker | `spell_check/` |
| `api` | program state: subtitles, undo, playback, GUI hooks, caches | `api/` |
| `cmd` | every built-in command | `cmd/` |
| `ui` | GTK 4 front-end | `ui/` (Qt5) |
| `plugin` | Lua 5.5 plugin host (sandbox, `bubblesub` API) | `pluginbase` + `api/cmd.py` |
| `protocol` | the CLI's wire contract: session records, error codes | — |
| `control` | control server (Unix socket on the GLib loop), CLI runner, headless frontend | — |
| `src/cli/` | `bubblesub-cli`, a static client, and the generated help and skill | — |

The dependency direction is the Python one: `cmd` and the plugin API talk to
`api`, the `ui` drives both and never the other way round, and everything
below rests on `util`.

## Development

- Build: `zig build`
- Run the tests: `zig build test` (or a single module:
  `zig build test-cmd`)
- Regenerate the documentation: `zig build docs`; the CLI skill:
  `zig build skill` (`zig build test` fails while it is stale)
- Format: `zig fmt build.zig src examples`
- Run the editor under a virtual X server (Linux; on macOS it runs as is):

  ```
  Xvfb :99 -screen 0 1600x1000x24 &
  DISPLAY=:99 ./zig-out/bin/bubblesub path/to/your.ass
  ```

  The Docker `tests` target does this headlessly (`docker build --target tests
  -t bubblesub-tests -f docker/Dockerfile .` then `docker run --rm
  bubblesub-tests`): it runs the unit tests and a smoke run that checks the
  editor starts, survives four seconds and exits cleanly on SIGTERM.

See [CONTRIBUTING.md](CONTRIBUTING.md) for the module layout and conventions.

## Questions

1. I want to report a bug.

    Please use GitHub issues.

2. I want a feature.

    Chances are I'm too busy to work on features I don't personally need,
    so pull requests are strongly encouraged.

3. Why not aegisub?

    Because it doesn't cover my needs, it's too convoluted and its development
    is too slow.

4. Windows builds?

    You can find a Windows build for bubblesub [here](https://github.com/Luni-4/bubblesub/tree/windows).  
    I don't maintain it, so please contact the current developer if you find some issue.

5. Versioning? Package managers?

    I don't say no, maybe in the future, if the project gets more popular.
    For now, `git master` is the way to go.

## License

bubblesub is licensed under the terms of [LICENSE.md](LICENSE.md). The
third-party code compiled into the executable (Lua, z2d, zigimg, num.zig,
zig-msgpack, zig-clap) is listed with its license in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md); both files ship with the
macOS app, the portable Linux build and the Ubuntu package.

## Contact

**Issue tracker**: [GitHub issues](https://github.com/bubblesub/bubblesub)

## Acknowledgments

I'd like to thank all
[contributors](https://github.com/bubblesub/bubblesub/graphs/contributors) for the
help on this project.  
The lovely logo was donated by fri. Thanks :)
