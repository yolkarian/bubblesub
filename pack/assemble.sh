#!/bin/bash
# Assembles the portable tree. Runs INSIDE the build image:
#   /bubblesub  the checkout with a ReleaseSafe build in zig-out/bin
#   /out        the output directory
#   $1          version string used in the directory name
set -euo pipefail

version=${1:-0.1.0}
BIN=/bubblesub/zig-out/bin/bubblesub
NAME="bubblesub-$version-linux-x86_64"
OUT="/out/$NAME"
LIBS="$OUT/lib"
ROOTLIB=/usr/lib/x86_64-linux-gnu

[[ -x $BIN ]] || { echo "assemble: $BIN is missing" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/bin" "$LIBS"

# ---------------------------------------------------------------- libraries
# Walk DT_NEEDED transitively and copy everything the editor pulls in, except
# the C runtime itself: glibc must come from the host (its loader, NSS and
# gconv modules are tied to the kernel and to the exact glibc build).
glibc_skip='^(ld-linux[^/]*|libc\.so\.6|libm\.so\.6|libmvec\.so\.1|libpthread\.so\.0|libdl\.so\.2|librt\.so\.1|libresolv\.so\.2|libnsl\.so\.1|libutil\.so\.1|libanl\.so\.1|libcrypt\.so\.1)$'

closure=$(mktemp)

# `ldconfig -p` is the loader's own cache, but it only lists libraries on the
# default search path: the sub-directories (pulseaudio, gdk-pixbuf loaders,
# GIO modules) are missing from it, so fall back to scanning the library
# directories the loader also searches.
resolve() {
    local name=$1 path
    path=$(ldconfig -p | awk -v n="$name" '$1 == n { print $NF; exit }')
    if [[ -z $path ]]; then
        for dir in "$ROOTLIB" "$ROOTLIB"/pulseaudio /lib/x86_64-linux-gnu; do
            if [[ -e $dir/$name ]]; then path=$dir/$name; break; fi
        done
    fi
    [[ -n $path ]] || return 1
    printf '%s\n' "$path"
}

walk() {
    local -a queue=("$@")
    local seen=" "
    while ((${#queue[@]})); do
        local cur=${queue[0]}
        queue=("${queue[@]:1}")
        [[ -e $cur ]] || continue
        local real
        real=$(readlink -f "$cur")
        case $seen in *" $real "*) continue ;; esac
        seen+="$real "
        printf '%s\n' "$real" >> "$closure"
        local dep path
        while read -r dep; do
            [[ -n $dep ]] || continue
            if path=$(resolve "$dep"); then
                queue+=("$path")
            else
                echo "assemble: cannot resolve $dep (needed by $real)" >&2
            fi
        done < <(readelf -d "$real" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
    done
}

walk "$BIN"

# Modules the editor loads by name at runtime, not through DT_NEEDED. Only the
# ones this build can actually use are shipped: the print backends (the editor
# has no printing), the CUPS module among the GIO modules and the gvfs
# backends are dead weight.
modules=(
    "$ROOTLIB"/gdk-pixbuf-2.0/2.10.0/loaders/*.so
    "$ROOTLIB"/enchant-2/enchant_hunspell.so
    "$ROOTLIB"/gio/modules/libdconfsettings.so
)

# libglvnd's EGL and GLX dispatch libraries `dlopen` their siblings
# (libGLESv2 for EGL, libOpenGL for GLX) instead of linking them, so the
# DT_NEEDED walk never sees them. Without libGLESv2 the GSK GL renderer aborts
# the process on start-up.
glvnd=(
    "$ROOTLIB"/libGLESv2.so.2
    "$ROOTLIB"/libOpenGL.so.0
)
for f in "${modules[@]}" "${glvnd[@]}"; do [[ -e $f ]] && walk "$f"; done
sort -u "$closure" -o "$closure"

# The loader looks a library up by its SONAME, which for a versioned file is
# the name of the symlink (`libsndfile.so.1`), not of the target
# (`libsndfile.so.1.0.37`). The bundle has no ldconfig cache, so each copy has
# to carry exactly the SONAME. Libraries without one and those the loader
# expects in a subdirectory (libpulsecommon) keep their path relative to
# /usr/lib/x86_64-linux-gnu.
# Modules that the editor, the loader cache or the module directories load by
# path must not also be copied as a library: a second copy in lib/ would win
# the lookup and, for the gdk-pixbuf loaders, break format registration.
is_module() {
    case $1 in
        "$ROOTLIB"/gdk-pixbuf-2.0/*|"$ROOTLIB"/enchant-2/*|"$ROOTLIB"/gio/modules/*) return 0 ;;
    esac
    return 1
}

copied=0
while read -r f; do
    [[ $f == "$(readlink -f "$BIN")" ]] && continue
    is_module "$f" && continue
    name=$(readelf -d "$f" 2>/dev/null | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p' | head -1)
    if [[ -z $name ]]; then
        name=$(basename "$f")
        rel=${f#"$ROOTLIB"/}
        case $rel in */*) name=$rel ;; esac
    fi
    base=$(basename "$name")
    [[ $base =~ $glibc_skip ]] && continue
    mkdir -p "$LIBS/$(dirname "$name")"
    cp -L "$f" "$LIBS/$name"
    copied=$((copied + 1))
done < "$closure"
rm -f "$closure"
echo "libraries: $copied files, $(du -sh "$LIBS" | cut -f1)"

install -m755 "$BIN" "$OUT/bin/bubblesub"

# -------------------------------------------------------------- data files
mkdir -p "$OUT/share/glib-2.0/schemas" \
         "$OUT/share/icons" \
         "$OUT/share/fonts" \
         "$OUT/share/hunspell" \
         "$OUT/share/gdk-pixbuf" \
         "$OUT/lib/gdk-pixbuf-2.0/2.10.0/loaders" \
         "$OUT/lib/enchant-2" \
         "$OUT/lib/gio/modules"

# GSettings schemas: GTK refuses to start without the compiled schema of the
# settings it reads. Compile the bundle's own copy so a host without the GTK
# schemas installed still works.
cp /usr/share/glib-2.0/schemas/*.gschema.xml "$OUT/share/glib-2.0/schemas/"
cp /usr/share/glib-2.0/schemas/gschema.dtd "$OUT/share/glib-2.0/schemas/" 2>/dev/null || true
glib-compile-schemas "$OUT/share/glib-2.0/schemas"

# Icon themes. Adwaita ships its symbolic icons as SVG, which GdkPixbuf can
# only decode through its SVG loader module -- and that module is built
# against one specific librsvg, so a bundle carrying a different librsvg
# silently fails to load every icon. The packager therefore pre-renders the
# symbolic icons to PNG and ships a PNG-only theme: gdk-pixbuf decodes PNG
# natively, with no module and no librsvg at run time.
cp -r /usr/share/icons/Adwaita "$OUT/share/icons/"
cp -r /usr/share/icons/hicolor "$OUT/share/icons/"
mkdir -p "$OUT/share/icons/default"
cp /usr/share/icons/default/index.theme "$OUT/share/icons/default/" 2>/dev/null || true

svg2png=$(mktemp)
trap 'rm -f "$svg2png"' EXIT
zig cc -O2 -o "$svg2png" /bubblesub/pack/svg2png.c \
    $(pkg-config --cflags --libs librsvg-2.0) ||
    { echo "assemble: cannot build the SVG renderer" >&2; exit 1; }

# Every SVG of the symbolic and scalable directories becomes a PNG next to it
# at the theme's nominal size. GTK then finds a PNG for each icon name, and
# gdk-pixbuf decodes it without the SVG loader.
adwaita="$OUT/share/icons/Adwaita"
rendered=0
failed=0
# The list is materialised first: the renderer writes next to the sources and
# the sources are deleted afterwards, and a streaming find would see that.
mapfile -t svgs < <(find "$adwaita" -name '*.svg')
for svg in "${svgs[@]}"; do
    case $svg in
        "$adwaita"/symbolic/*|"$adwaita"/symbolic-up-to-32/*)
            size=16 ;;
        *)
            size=48 ;;
    esac
    png=${svg%.svg}.png
    if "$svg2png" "$svg" "$png" "$size"; then
        rendered=$((rendered + 1))
    else
        failed=$((failed + 1))
    fi
done
[[ $rendered -gt 0 ]] || { echo "assemble: no icon was rendered" >&2; exit 1; }
echo "icons: pre-rendered $rendered PNGs ($failed failed)"

# Drop the sources and the stale cache: a PNG-only theme cannot go back to
# the SVG loader, and a theme cache naming removed files confuses GTK.
find "$adwaita" -name '*.svg' -delete
rm -f "$adwaita/icon-theme.cache"


# Fonts: DejaVu is the UI and ASS renderer default.
cp -r /usr/share/fonts/truetype/dejavu "$OUT/share/fonts/"

# gdk-pixbuf loaders. The cache has to hold absolute paths, but the bundle is
# unpacked wherever the user likes, so the shipped file carries a @ROOT@
# placeholder that the launcher fills in at run time.
cp -L "$ROOTLIB"/gdk-pixbuf-2.0/2.10.0/loaders/*.so "$OUT/lib/gdk-pixbuf-2.0/2.10.0/loaders/"
# The query tool ships in the runtime package, outside $PATH.
query_loaders=$(command -v gdk-pixbuf-query-loaders ||
    echo "$ROOTLIB/gdk-pixbuf-2.0/gdk-pixbuf-query-loaders")
[[ -x $query_loaders ]] || { echo "assemble: gdk-pixbuf-query-loaders is missing" >&2; exit 1; }
GDK_PIXBUF_MODULEDIR="$OUT/lib/gdk-pixbuf-2.0/2.10.0/loaders" \
    "$query_loaders" > "$OUT/share/gdk-pixbuf/loaders.cache.in"

# The SVG loader goes: the icons are PNG now, and keeping the module would
# only add a librsvg dependency the bundle cannot honour.
rm -f "$OUT/lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so"
sed -i '/libpixbufloader-svg\.so/,/^$/d' "$OUT/share/gdk-pixbuf/loaders.cache.in"
grep -q 'libpixbufloader-svg' "$OUT/share/gdk-pixbuf/loaders.cache.in" && {
    echo "assemble: the svg loader is still in the cache" >&2
    exit 1
}
sed -i "s#$OUT/lib#@ROOT@/lib#g" "$OUT/share/gdk-pixbuf/loaders.cache.in"
grep -q '@ROOT@/lib/gdk-pixbuf' "$OUT/share/gdk-pixbuf/loaders.cache.in" || {
    echo "assemble: the gdk-pixbuf loader cache has no @ROOT@ paths" >&2
    exit 1
}

cp -L "$ROOTLIB"/enchant-2/enchant_hunspell.so "$OUT/lib/enchant-2/"
cp -L "$ROOTLIB"/gio/modules/libdconfsettings.so "$OUT/lib/gio/modules/"

# Hunspell dictionaries for the bundled en_US spell checker.
cp /usr/share/hunspell/en_US.aff /usr/share/hunspell/en_US.dic "$OUT/share/hunspell/"

# ------------------------------------------------------------------ wrapper
install -m755 /bubblesub/pack/run-bubblesub.sh "$OUT/bubblesub"
install -m644 /bubblesub/pack/README-portable.md "$OUT/README.md"

# ---------------------------------------------------------------- metadata
printf '%s\n' "$version" > "$OUT/VERSION"
git -C /bubblesub rev-parse --short HEAD > "$OUT/GIT-REV" 2>/dev/null || true
(cd /out && tar --owner=0 --group=0 -cJf "$NAME.tar.xz" "$NAME")
echo "tarball: $(du -h "/out/$NAME.tar.xz" | cut -f1)  $NAME.tar.xz"
