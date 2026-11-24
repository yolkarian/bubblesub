#!/bin/sh
# Verifies a portable bundle inside an image that has none of the editor's
# libraries (see Dockerfile.test). Mount points:
#   /bundle   the unpacked tree (read-only)
#   /data     demo.ass, sample.mkv and room for the screenshots
# Environment:
#   VERSION    must equal the bundle's VERSION file
#   HOST_KIND  bare | desktop: which of the two test images this runs in
#
# The launcher is the supported entry point: it sets LD_LIBRARY_PATH and the
# module search paths, so `bin/bubblesub` is never run directly here.
set -u

HOST_KIND=${HOST_KIND:-bare}
fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

echo "== bundle ($HOST_KIND host) =="
if [ -n "${VERSION:-}" ]; then
    check "VERSION file says $VERSION" "[ \"$(cat /bundle/VERSION)\" = \"$VERSION\" ]"
fi
check "launcher is executable" "[ -x /bundle/bubblesub ]"
check "editor binary is executable" "[ -x /bundle/bin/bubblesub ]"
check "the icon theme is SVG, so GTK can recolour it" \
    "[ -n \"$(find /bundle/share/icons/Adwaita/symbolic -name '*-symbolic.svg' -print -quit 2>/dev/null)\" ]"
check "the SVG loader is shipped and registered" \
    "[ -f /bundle/lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so ] && \
     grep -q 'libpixbufloader-svg' /bundle/share/gdk-pixbuf/loaders.cache.in"
check "the MIME database is shipped" "[ -s /bundle/share/mime/mime.cache ]"

echo
echo "== the host =="
leaked=""
for lib in libgtk-4.so.1 libmpv.so.2 libffms2.so.5 libass.so.9 libplacebo.so.338 libavcodec.so.60; do
    ldconfig -p | grep -q "$lib" && leaked="$leaked $lib"
done
check "no GTK/mpv/ffms2/libass/FFmpeg on the host" "[ -z '$leaked' ]"
[ -n "$leaked" ] && echo "      host has:$leaked"
case $HOST_KIND in
    bare)
        check "no MIME database on the host (the bundle's own is what works)" \
            "[ ! -e /usr/share/mime/mime.cache ]"
        check "no icon theme on the host" "[ ! -d /usr/share/icons/Adwaita ] && [ ! -d /usr/share/icons/Yaru ]" ;;
    desktop)
        check "MIME database on the host" "[ -s /usr/share/mime/mime.cache ]"
        check "Yaru icon theme on the host" "[ -d /usr/share/icons/Yaru ]" ;;
esac

echo
echo "== command line =="
/bundle/bubblesub --help > /tmp/help.txt 2>&1
help_status=$?
check "--help exits 0" "[ $help_status -eq 0 ]"
check "--help prints the usage line" "grep -q '^usage: bubblesub' /tmp/help.txt"
check "--help lists --no-config" "grep -q -- --no-config /tmp/help.txt"

# A missing display must produce a GTK warning, not a loader error: proof that
# the launcher resolved every bundled library.
env -u DISPLAY /bundle/bubblesub --no-config > /tmp/nodisplay.txt 2>&1
check "reaches GTK without a display (all libraries resolved)" \
    "grep -qi 'failed to open display' /tmp/nodisplay.txt && \
     ! grep -qiE 'cannot open shared object|error while loading shared|undefined symbol' /tmp/nodisplay.txt"

Xvfb :99 -screen 0 1600x1000x24 -ac +extension GLX > /tmp/xvfb.log 2>&1 &
xvfb=$!
sleep 2
export DISPLAY=:99

# The darkest or brightest pixel over the glyphs of toolbar buttons 2-4, the
# column of icons left of the video preview (the separator above them stays
# outside the crop). A symbolic icon takes the button's foreground colour, so
# it has to be light on the dark theme and dark on the light one; an icon that
# stays one colour, or does not load at all, fails one of the two.
toolbar_luma() { # screenshot, minima|maxima
    convert "$1" -crop 34x100+8+80 +repage -colorspace Gray -format "%[fx:$2]" info:
}

# A checksum of each of the eight toolbar buttons' glyphs, top to bottom. An icon
# GTK cannot load is drawn as the same "image missing" placeholder on every
# button, which neither a log line nor the brightness check above notices, so
# the eight glyphs have to be pairwise different. The rows are the buttons'
# centres in the 1600x1000 screen with the bundled fonts, where the light and
# the dark theme space the column differently; if the layout moves the crops
# land on the background, come out identical and fail loudly.
glyph_sums() { # screenshot, light|dark
    case $2 in
        dark)  rows="58 95 129 163 197 231 265 299" ;;
        light) rows="49 88 124 160 196 231 267 303" ;;
    esac
    for y in $rows; do
        convert "$1" -crop 20x20+15+$((y - 10)) +repage -depth 8 rgb:- | md5sum | cut -d' ' -f1
    done
}

# scenario NAME THEME [ICON_THEME]: starts the editor on demo.ass with a fresh
# configuration (the app theme, and the icon theme the way a desktop selects
# it, through GTK's settings), screenshots it, stops it with SIGTERM. Leaves
# the log in /tmp/NAME.log, the screenshot in /data/NAME.png and sets `alive`
# and `exit_status`.
scenario() {
    name=$1 theme=$2 icons=${3:-}
    cfg=/tmp/cfg-$name
    mkdir -p "$cfg/bubblesub" "$cfg/gtk-4.0"
    printf 'gui:\n    current_theme: "%s"\n' "$theme" > "$cfg/bubblesub/options.yaml"
    {
        echo "[Settings]"
        [ -n "$icons" ] && echo "gtk-icon-theme-name=$icons"
    } > "$cfg/gtk-4.0/settings.ini"

    XDG_CONFIG_HOME=$cfg XDG_CACHE_HOME=/tmp/cache-$name \
        /bundle/bubblesub /data/demo.ass > "/tmp/$name.log" 2>&1 &
    pid=$!
    sleep 7
    alive=0
    exit_status=
    if kill -0 $pid 2>/dev/null; then
        alive=1
        import -window root "/data/$name.png" 2>/dev/null
        kill -TERM $pid
        i=0
        while kill -0 $pid 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        if kill -0 $pid 2>/dev/null; then
            kill -KILL $pid
            wait $pid 2>/dev/null
            exit_status=hung
            return
        fi
    fi
    wait $pid
    exit_status=$?
}

# expect NAME light|dark
expect() {
    name=$1 tone=$2
    check "$name: alive after 7 s" "[ $alive -eq 1 ]"
    check "$name: clean shutdown (exit $exit_status)" "[ \"$exit_status\" = 0 ]"
    check "$name: no loader or GLib criticals" \
        "! grep -qiE 'cannot open shared object|undefined symbol|CRITICAL \*\*|GLib-GIO-ERROR' /tmp/$name.log"
    check "$name: no icon failed to load" "! grep -q 'Failed to load icon' /tmp/$name.log"
    check "$name: opened /data/demo.ass" "grep -q 'opened /data/demo.ass' /tmp/$name.log"
    check "$name: screenshot rendered" "[ -s /data/$name.png ]"
    [ -s "/data/$name.png" ] || return
    same=$(glyph_sums "/data/$name.png" "$tone" | sort | uniq -d | wc -l)
    check "$name: the eight toolbar icons are all different (none is a placeholder)" "[ $same -eq 0 ]"
    if [ "$tone" = dark ]; then
        v=$(toolbar_luma "/data/$name.png" maxima)
        check "$name: toolbar icons are light on the dark theme (brightest pixel $v)" "gt $v 0.7"
    else
        v=$(toolbar_luma "/data/$name.png" minima)
        check "$name: toolbar icons are dark on the light theme (darkest pixel $v)" "lt $v 0.3"
    fi
}

echo
echo "== interactive runs =="
case $HOST_KIND in
    bare)
        scenario light system-light
        expect light light
        scenario dark dark
        expect dark dark
        ;;
    desktop)
        scenario yaru-light system-light Yaru
        expect yaru-light light
        scenario yaru-dark dark Yaru
        expect yaru-dark dark
        ;;
esac

echo
echo "== media stack (mpv, ffms2, FFmpeg) =="
if [ -f /data/sample.mkv ]; then
    XDG_CONFIG_HOME=/tmp/cfg-light XDG_CACHE_HOME=/tmp/cache-media \
        /bundle/bubblesub /data/demo.ass > /tmp/media.log 2>&1 &
    pid=$!
    sleep 6
    check "alive with the media stack loaded" "kill -0 $pid 2>/dev/null"
    check "no mpv/FFmpeg load errors" \
        "! grep -qiE 'cannot open shared object|undefined symbol|mpv_create failed' /tmp/media.log"
    kill -TERM $pid 2>/dev/null
    sleep 2
    kill -KILL $pid 2>/dev/null
    wait $pid 2>/dev/null
else
    echo "SKIP  no /data/sample.mkv"
fi

kill $xvfb 2>/dev/null

echo
if [ $fail -eq 0 ]; then echo "RESULT: all checks passed"; else echo "RESULT: FAILURES"; fi
exit $fail
