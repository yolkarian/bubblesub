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

`./bubblesub-cli` drives the editor from the shell (the GUI you have open, or
a headless session it starts with this directory's launcher):

```sh
./bubblesub-cli start subtitles.ass
./bubblesub-cli sub-list --limit 10
./bubblesub-cli help
```

It is a static executable and may be copied anywhere on `PATH`; it then finds
the editor through `PATH` or `BUBBLESUB_BIN=/path/to/bubblesub`. The guide for
it, also an agent skill, is `share/bubblesub/skill/bubblesub-cli/SKILL.md`.

## Requirements on the host

Bundled: GTK 4.14, libmpv, ffms2, libass, FFmpeg, enchant-2, libplacebo and
every other library the editor links, plus the GSettings schemas, the Adwaita
icon theme and the DejaVu fonts.

Not bundled:

- **glibc 2.39 or newer** — Ubuntu 24.04, Debian 13, Fedora 40, Arch and
  anything newer. The C library is deliberately left to the host: its loader,
  NSS and gconv modules are tied to the kernel and to the exact glibc build.
- **An X11 or Wayland session and the GPU's OpenGL driver.** On a Wayland
  desktop the editor is a native Wayland client: GTK uses Wayland whenever the
  session provides it, and the launcher leaves that choice alone.
  `GDK_BACKEND=x11 ./bubblesub` runs it on XWayland instead, the way out of a
  driver or compositor that cannot do GTK 4 on Wayland. The video preview
  renders through OpenGL. With no driver, software rendering works:
  `LIBGL_ALWAYS_SOFTWARE=1 ./bubblesub`. On a software renderer (Mesa's
  llvmpipe, softpipe) the preview scales with bilinear filtering instead of
  mpv's default filters, which llvmpipe sometimes renders black.
- **A PulseAudio or PipeWire sound server** for playback. Without one the
  editor still starts and edits; only audio output is silent.
- **Fonts for non-Latin scripts.** DejaVu is bundled; CJK, Arabic and similar
  subtitles need the matching system fonts (the bundle's fontconfig file
  includes `/etc/fonts/fonts.conf`, so installed system fonts are found).

## Layout

```
bubblesub                launcher (sets the search paths)
bubblesub-cli            command-line client (static)
bin/bubblesub            the editor
lib/                     shared libraries and loadable modules
share/glib-2.0/schemas/  compiled GSettings schemas
share/icons/             Adwaita (SVG) + hicolor's index.theme
share/mime/              shared-mime-info database (mime.cache)
share/fonts/             DejaVu
share/gdk-pixbuf/        loader cache template (@ROOT@ paths)
share/hunspell/          en_US dictionary
share/bubblesub/skill/   bubblesub-cli guide (SKILL.md)
LICENSE.md               bubblesub's license
THIRD-PARTY-NOTICES.md   licenses of the code compiled into bin/bubblesub
```

## Notes for packagers

- The icons are SVG and the bundle ships gdk-pixbuf's SVG loader. GTK
  recolours a symbolic SVG icon to the widget's foreground colour, which keeps
  the toolbar readable on a dark theme and sharp on a HiDPI display, and a
  desktop's own icon theme (Yaru, Papirus, Breeze: all SVG) is drawn by the
  same loader. Plain PNGs would keep their one colour and the host's SVG
  themes would not load at all -- every icon silently becomes an "image
  missing" placeholder.
- `share/mime/mime.cache` is what makes the SVG loader work on a bare host.
  The loader only claims a file whose first bytes are ` <svg`, and Adwaita's
  icons start with an XML prologue, so GdkPixbuf asks GIO for the content type
  and GIO answers from the shared-mime-info database. Without it every SVG
  fails with "Couldn't recognize the image file format" although the loader is
  registered. A desktop has the database; the bundle carries its own so it
  does not depend on that.
- `share/gdk-pixbuf/loaders.cache.in` holds `@ROOT@` placeholders: the loader
  cache needs absolute paths, and the bundle can be unpacked anywhere. The
  launcher substitutes them into a per-user file under
  `$XDG_RUNTIME_DIR/bubblesub-<uid>/` on every start; the bundle itself stays
  read-only.
- glibc, the GPU drivers (Mesa's DRI, EGL and GLX libraries, NVIDIA's) and the
  display server are intentionally not bundled. libglvnd's dispatch libraries
  (libEGL, libGL, libGLX, libGLESv2) are, and reach the host's drivers through
  its vendor files (`/usr/share/glvnd`).

## Plugins

User plugins are Lua 5.5 scripts (`*.lua`) loaded from
`$XDG_CONFIG_HOME/bubblesub/scripts`; Lua is built into the program, nothing
else needs to be installed. The plugin API is described in the documentation:
<https://yolkarian.github.io/bubblesub/plugins/>.
