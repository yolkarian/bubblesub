## Cheat sheet

- To build and run the editor natively:
    ```
    zig build -Doptimize=ReleaseSafe
    ./zig-out/bin/bubblesub
    ```
    You need Zig 0.17.1 and the development packages listed in the
    [install guide](https://yolkarian.github.io/bubblesub/install/)
    (Debian/Ubuntu packages or Homebrew on macOS).

- To run via Docker:
    ```
    just build
    just run
    ```
    `just portable` builds and verifies the portable Linux tarball and
    `just deb` builds and verifies the Ubuntu 24.04 `.deb` package.
    The container will run at your current UID:GID, with your home directory
    mounted in `/home/user/data`, and config directory (`~/.config/bubblesub`)
    mounted in `/home/user/.config/bubblesub/`.

## Dev stuff

- To run the tests:
    ```
    just build
    just test
    ```
    That builds the `tests` image, which runs `zig build test` (every module's
    unit tests) and then a headless smoke run of the real binary: it starts
    under Xvfb, has to survive four seconds and has to exit with status 0 on
    SIGTERM.

    Locally the same is `zig build test`, or one module at a time:
    `zig build test-fmt`, `zig build test-cmd`, ...; `zig build test
    -Dtest-filter="event list"` narrows it down to matching test names.

- To format the code:
    ```
    zig fmt build.zig src examples
    ```

- To generate documentation:
    ```
    just docs
    ```
    (`zig build docs`) rewrites `docs/doc.md` from the built-in hotkeys and the
    command catalogue; `zig build test-cmd` fails when the committed file and
    the generator disagree, so run it after adding a command or a hotkey.

- The documentation site (<https://yolkarian.github.io/bubblesub/>) is built
  with [Zine](https://zine-ssg.io) from `docs/`: `docs/content/*.smd` are the
  pages, `docs/layouts/` and `docs/assets/` the templates and files. Run
  `zine` in `docs/` to preview it; keep the pages in sync with the code.

## Module layout

The Zig sources mirror the packages of the Python original. Every module is a
separate compilation root (`src/<module>/root.zig`) with its own dependencies
and its own `test-<module>` step, declared in `build.zig` (`mods`):

| Module | Contents | Was |
|:--|:--|:--|
| `util` | signals, dispatchers, time codes, expressions, regex (PCRE2) and Unicode (GLib) helpers | `util.py`, `errors.py` |
| `fmt` | ASS model/reader/writer, WAV writer (libsndfile) | `ass_parser`, `fmt/wav.py` |
| `ass_tags` | override-tag parser and composer | `ass_tag_parser` |
| `cfg` | options, hotkeys, menus, YAML (libyaml) | `cfg/` |
| `media` | ffms2, FFT (`num`), libass rendering (`z2d`, libswscale), PNG (`zigimg`) | `ffms2`/`numpy`/`ass_renderer` usage |
| `spell` | enchant-2 | `spell_check/` |
| `api` | subtitles, undo, playback, GUI hooks, caches | `api/` |
| `cmd` | built-in commands | `cmd/` |
| `ui` | GTK 4 front-end, neovim RPC (`zig-msgpack`) | `ui/` |
| `plugin` | Lua 5.5 plugin host: sandbox, `bubblesub` API | `pluginbase` + `api/cmd.py` |
| `protocol` | the CLI's wire contract (pure Zig, shared with the client) | — |
| `control` | control server, CLI runner, headless frontend | — |

`src/cli/` is not a module of the editor: it is `bubblesub-cli`, an executable
built from `protocol` and a manifest of the commands that `src/cli/gen.zig`
writes at build time (with `docs/skill/bubblesub-cli/SKILL.md` from
`skill_intro.md` and the commands, and `ass-effects.md` from
`skill_ass_effects.md`, whose tag examples have to parse). On Linux it is
static and talks to the kernel directly; on macOS the same calls go through
libSystem (`std.posix.system`).
A new command needs a `category` and a `kind` (see `api.Command`) and `value_type`
on arguments that are times, selections or paths; `zig build docs skill`
refreshes the generated documentation.

Rules of thumb, the same ones the Python program followed:

- `util` depends on no other module, `ui` depends on `api` and `cmd`, and
  `cmd` and the plugin API go through `api` instead of touching the UI. No
  module imports a module that is above it in `build.zig`'s `mods` list.
- One file per Python module, keeping the file names; the mapping is listed in
  each module's `root.zig` doc comment.
- Dependencies, in order of preference: the Zig standard library or an
  existing Zig package, then a C library called directly, and only then code
  of our own, limited to what neither provides (mostly the Python semantics
  on top: argparse's abbreviations and messages, PyYAML's resolver, Python's
  `int()`/`float()`, the ASS parsers).
- Zig packages are pinned in `build.zig.zon` and registered in `build.zig`
  (`zig_packages`): `zigimg` (PNG), `z2d` (compositing), `num` (FFT),
  `zig-msgpack` (neovim RPC) and `zig-clap` (command line), plus Lua 5.5
  compiled from its release tarball. `zig build` downloads them on first use;
  `zig build --fetch` does it ahead of an offline build. Everything compiled
  into the executable has its license text in `THIRD-PARTY-NOTICES.md`,
  which both bundles ship: update it with the pins.
- C libraries remain where no Zig package does the job on Zig 0.17: libyaml
  (PyYAML), PCRE2 (`re`), GLib (Unicode), libsndfile, libswscale (Lanczos
  resize), and GTK, mpv, ffms2, libass and enchant. `build.zig` translates
  each into its own module (`c_gtk`, `c_glib`, `c_pcre2`, `c_yaml`, `c_ffms`,
  `c_ass`, ...) from a header in `src/c/`. Function-like C macros are not
  translated — call the underlying function.
- Doc comments (`///`, `//!`) replace docstrings. Errors carry no message:
  where the Python code raised a user-facing exception, return an error and
  record the text through the module's diagnostics (see `cfg/base.zig`).
- Tests are `test` blocks in the module they cover, and they must run
  headless (`zig build test-ui` runs without a display): a test that needs
  GTK skips itself when `gtk_init_check` fails, and the Docker test image
  runs it under Xvfb.
- Linux and macOS (arm64) build from the same sources. A platform difference
  is a `builtin.os.tag` check at the place that needs it (the GL entry points
  of the mpv renderer, the Lua build flags, the Option key, the default UI
  font, the menu bar, which is the system one on macOS, the dark mode, which
  GTK does not learn from macOS); what GTK does not cover on macOS goes
  through `src/ui/macos.zig` (CoreFoundation and the Objective-C runtime:
  notifications, defaults, `NSApp.appearance`, and the environment that
  points GLib, GTK and aspell at the app bundle's data). The macOS CI job
  runs the same `zig build test` and smoke run, then builds and verifies the
  app bundle (`pack/macos/build-app.sh`).
- Work happens on `dev`; `master` takes what is ready. CI runs on pushes to
  `master` only, or by hand from the Actions tab, so run `zig build test` and
  `zig fmt --check` locally before pushing to `dev`.
  `.github/workflows/release.yml` checks, tests and packages every push
  (Linux tarball and `.deb`, macOS disk image) and publishes the release
  `v<version>` when `.version` in `build.zig.zon` has no tag yet;
  `.github/workflows/docs.yml` deploys the documentation site when `docs/`
  changes.

## Plugin development

Plugins are Lua 5.5 scripts; the API is described in
[`docs/content/plugins.smd`](docs/content/plugins.smd)
([online](https://yolkarian.github.io/bubblesub/plugins/)) and
[`examples/plugin/sub_swap.lua`](examples/plugin/sub_swap.lua)
is a complete one. Lua is compiled in from the pinned release
(`build.zig.zon`), with its symbols hidden: libmpv links its own Lua on
Linux, and the two must never bind to each other. The `io`, `os`, `package`
and `debug` libraries are not even compiled. `src/plugin/library.zig` is
everything a script can reach; a function there runs inside a protected call
and may raise, so it does its Zig work (with its cleanup) before anything that
can raise (`src/plugin/lua.zig` explains why). `zig build test-plugin` loads
the example and test scripts against a real `Api`.
