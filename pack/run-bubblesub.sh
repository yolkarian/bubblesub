#!/bin/sh
# Portable launcher: point the dynamic loader, the GLib/GTK/GdkPixbuf module
# lookup, GSettings and fontconfig at the bundled copies, then exec the editor.
#
# Everything except the C runtime (glibc, libm, ld-linux), the OpenGL/DRM
# driver stack and the display server comes from this directory. The bundle
# may be installed read-only: nothing here writes inside it.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
lib="$root/lib"

export LD_LIBRARY_PATH="$lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# Modules the libraries load by name rather than through DT_NEEDED.
export GIO_EXTRA_MODULES="$lib/gio/modules"
export GDK_PIXBUF_MODULEDIR="$lib/gdk-pixbuf-2.0/2.10.0/loaders"
export ENCHANT_MODULE_PATH="$lib/enchant-2"
export DICPATH="$root/share/hunspell"

# GSettings: the bundled schemas first, then the host's (a desktop may add
# schemas this build knows nothing about).
export GSETTINGS_SCHEMA_DIR="$root/share/glib-2.0/schemas"
if [ -d /usr/share/glib-2.0/schemas ]; then
    export GSETTINGS_SCHEMA_DIR="$GSETTINGS_SCHEMA_DIR:/usr/share/glib-2.0/schemas"
fi

# Icon themes (Adwaita is bundled), the MIME database and the rest of the XDG
# data. The bundle goes first but the host's directories stay: a desktop's own
# icon theme, and on NixOS or with Flatpak the only place the system data
# lives, are found through XDG_DATA_DIRS.
export XDG_DATA_DIRS="$root/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"

# Fonts: fontconfig reads one config file, so wrap the host's to add the
# bundled DejaVu on top of the system font directories. The gdk-pixbuf loader
# cache is generated from a template for the same reason: it needs absolute
# paths and the bundle can be unpacked anywhere.
host_conf=/etc/fonts/fonts.conf
runtime="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/bubblesub-$(id -u)"
mkdir -p "$runtime"
sed "s#@ROOT@#$root#g" "$root/share/gdk-pixbuf/loaders.cache.in" \
    > "$runtime/loaders.cache"
export GDK_PIXBUF_MODULE_FILE="$runtime/loaders.cache"
if [ -f "$host_conf" ]; then
    {
        printf '%s\n' '<?xml version="1.0"?>'
        printf '%s\n' '<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">'
        printf '%s\n' '<fontconfig>'
        printf '  <include ignore_missing="yes">%s</include>\n' "$host_conf"
        printf '  <dir>%s</dir>\n' "$root/share/fonts"
        printf '%s\n' '</fontconfig>'
    } > "$runtime/fonts.conf"
    export FONTCONFIG_FILE="$runtime/fonts.conf"
fi

export GTK_A11Y="${GTK_A11Y:-none}"

# GDK_BACKEND is left alone: GTK opens a Wayland connection when the session
# has one (WAYLAND_DISPLAY) and falls back to X11 otherwise, so the editor is
# a native Wayland client on a Wayland desktop. Setting GDK_BACKEND=x11 forces
# XWayland, which is the way out of a driver or compositor that cannot do
# GTK 4 on Wayland.

exec "$root/bin/bubblesub" "$@"
