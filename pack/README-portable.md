# bubblesub — portable Linux build

A self-contained x86_64 build of the editor. Unpack and run:

```sh
tar -xJf bubblesub-<version>-linux-x86_64.tar.xz
cd bubblesub-<version>-linux-x86_64
./bubblesub [subtitles.ass]
```

`./bubblesub` is a launcher: it points the dynamic loader, the
GLib/GTK/GdkPixbuf module lookup, GSettings and fontconfig at this directory
and then execs `bin/bubblesub`. Run the launcher, not the binary — the binary
alone has no library search path.

## Requirements on the host

Bundled: GTK 4.14, libmpv, ffms2, libass, FFmpeg, enchant-2, libplacebo and
every other library the editor links, plus the GSettings schemas, the Adwaita
icon theme and the DejaVu fonts.

Not bundled:

- **glibc 2.39 or newer** — Ubuntu 24.04, Debian 13, Fedora 40, Arch and
  anything newer. The C library is deliberately left to the host: its loader,
  NSS and gconv modules are tied to the kernel and to the exact glibc build.
- **An X11 or Wayland session and the GPU's OpenGL driver.** The video preview
  renders through OpenGL. With no driver, software rendering works:
  `LIBGL_ALWAYS_SOFTWARE=1 ./bubblesub`.
- **A PulseAudio or PipeWire sound server** for playback. Without one the
  editor still starts and edits; only audio output is silent.
- **Fonts for non-Latin scripts.** DejaVu is bundled; CJK, Arabic and similar
  subtitles need the matching system fonts (the bundle's fontconfig file
  includes `/etc/fonts/fonts.conf`, so installed system fonts are found).

## Layout

```
bubblesub                launcher (sets the search paths)
bin/bubblesub            the editor
lib/                     shared libraries and loadable modules
share/glib-2.0/schemas/  compiled GSettings schemas
share/icons/             Adwaita (PNG only) + hicolor
share/fonts/             DejaVu
share/gdk-pixbuf/        loader cache template (@ROOT@ paths)
share/hunspell/          en_US dictionary
```

## Notes for packagers

- The icon theme is PNG only. Adwaita ships its symbolic icons as SVG, which
  GdkPixbuf decodes through its SVG loader module, and that module is built
  against one exact librsvg. A bundle that carries a different librsvg fails
  to load every icon without any error. The packager therefore pre-renders
  the icons and ships no SVG loader and no librsvg.
- `share/gdk-pixbuf/loaders.cache.in` holds `@ROOT@` placeholders: the loader
  cache needs absolute paths, and the bundle can be unpacked anywhere. The
  launcher substitutes them into a per-user file under
  `$XDG_RUNTIME_DIR/bubblesub-<uid>/` on every start; the bundle itself stays
  read-only.
- glibc, libGL/libEGL/libGLESv2, the DRM/EGL vendor drivers and the display
  server are intentionally not bundled.

## Plugins

User plugins are shared libraries exporting `bubblesub_plugin_init`, loaded
from `$XDG_CONFIG_HOME/bubblesub/scripts`. Build them against the same plugin
ABI version as this build (`src/plugin/bubblesub_plugin.h` in the sources).
