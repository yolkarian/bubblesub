## Cheat sheet

- To build and run the editor natively:
    ```
    zig build -Doptimize=ReleaseSafe
    ./zig-out/bin/bubblesub
    ```
    You need Zig 0.17 and the development packages listed in
    [README.md](README.md).

- To run via Docker:
    ```
    just build
    just run
    ```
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
| `ui` | GTK 4 front-end, neovim RPC (msgpack-c) | `ui/` |
| `plugin` | plugin host and C ABI | `pluginbase` + `api/cmd.py` |

Rules of thumb, the same ones the Python program followed:

- `util` depends on no other module, `ui` depends on `api` and `cmd`, and
  `cmd` and the plugin API go through `api` instead of touching the UI. No
  module imports a module that is above it in `build.zig`'s `mods` list.
- One file per Python module, keeping the file names; the mapping is listed in
  each module's `root.zig` doc comment.
- What a C library provides is called directly, not reimplemented: the Zig
  code only adds the glue the Python semantics need (where the original used
  `pyyaml`, `re`, `pyfftw`, `Pillow` or `pynvim`, the port calls libyaml,
  PCRE2 or msgpack-c, or uses the `num`, `zigimg` and `z2d` packages).
- C libraries are translated into their own Zig modules by `build.zig`
  (`c_gtk`, `c_glib`, `c_pcre2`, `c_yaml`, `c_ffms`, `c_ass`, ...); the headers
  live in `src/c/`. Function-like C macros are not translated — call the
  underlying function. When translate-c cannot process a header, the
  header in `src/c/` declares the needed subset instead (`fftw.h`), and
  mistranslated inline helpers are avoided in favour of exported functions
  (msgpack-c's `msgpack_pack_object`).
- Doc comments (`///`, `//!`) replace docstrings. Errors carry no message:
  where the Python code raised a user-facing exception, return an error and
  record the text through the module's diagnostics (see `cfg/base.zig`).
- Tests are `test` blocks in the module they cover, and they must stay
  headless (`zig build test-ui` runs without a display).

## Plugin development

The ABI is a plain C interface ([`src/plugin/bubblesub_plugin.h`](src/plugin/bubblesub_plugin.h));
[`examples/plugin`](examples/plugin) is a complete Zig plugin and
`src/plugin/testdata/c_plugin.c` a C one. `zig build test-plugin` builds both
and runs them against the host, so it doubles as the ABI's regression test.
