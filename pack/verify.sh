#!/bin/sh
# Verifies a portable bundle inside an image that has none of the editor's
# libraries installed. Mount points:
#   /bundle   the unpacked tree (read-only)
#   /data     demo.ass, sample.mkv and space for the screenshot
# VERSION in the environment must match the bundle's VERSION file.
#
# The launcher is the supported entry point: it sets LD_LIBRARY_PATH and the
# module search paths, so `bin/bubblesub` is not run directly here.
set -u

log=/tmp/bundle.log
log_media=/tmp/media.log
fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }

if [ -n "${VERSION:-}" ]; then
    echo "== bundle identity =="
    check "VERSION file says $VERSION" "[ \"$(cat /bundle/VERSION)\" = \"$VERSION\" ]"
    check "launcher is executable" "[ -x /bundle/bubblesub ]"
    check "editor binary is executable" "[ -x /bundle/bin/bubblesub ]"
fi

echo
echo "== the host must not provide the bundled libraries =="
leaked=""
for lib in libgtk-4.so.1 libmpv.so.2 libffms2.so.5 libass.so.9 libplacebo.so.338 libavcodec.so.60; do
    ldconfig -p | grep -q "$lib" && leaked="$leaked $lib"
done
check "no GTK/mpv/ffms2/libass/FFmpeg on the host" "[ -z '$leaked' ]"
[ -n "$leaked" ] && echo "      host has:$leaked"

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

# The bundle carries no SVG loader and no librsvg: every icon must be a PNG,
# which gdk-pixbuf decodes natively.
check "icon themes ship no SVG" \
    "[ -z \"$(find /bundle/share/icons -name '*.svg' -print -quit)\" ]"
check "the symbolic icons are PNGs" \
    "[ -n \"$(find /bundle/share/icons/Adwaita/symbolic -name '*-symbolic.png' -print -quit 2>/dev/null)\" ]"
check "no SVG loader module is shipped" \
    "[ ! -e /bundle/lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so ]"
check "gdk-pixbuf loader cache has no svg entry" \
    "! grep -q 'libpixbufloader-svg' /bundle/share/gdk-pixbuf/loaders.cache.in"

echo
echo "== interactive run =="
Xvfb :99 -screen 0 1600x1000x24 -ac +extension GLX > /tmp/xvfb.log 2>&1 &
xvfb=$!
sleep 2
export DISPLAY=:99
export XDG_CONFIG_HOME=/tmp/cfg XDG_CACHE_HOME=/tmp/cache

/bundle/bubblesub /data/demo.ass > "$log" 2>&1 &
pid=$!
sleep 8
check "alive after 8 s" "kill -0 $pid 2>/dev/null"
check "no loader/GLib criticals" \
    "! grep -qiE 'cannot open shared object|undefined symbol|CRITICAL \*\*|GLib-GIO-ERROR' '$log'"
check "no icon failed to load" "! grep -q 'Failed to load icon' '$log'"
check "opened /data/demo.ass" "grep -q 'opened /data/demo.ass' '$log'"

if kill -0 $pid 2>/dev/null; then
    import -window root /data/shot.png 2>/dev/null
    check "screenshot rendered" "[ -s /data/shot.png ]"

    kill -TERM $pid
    i=0
    while kill -0 $pid 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    if kill -0 $pid 2>/dev/null; then
        echo "FAIL  clean shutdown (still alive 5 s after SIGTERM)"
        fail=1
        kill -KILL $pid
        wait $pid 2>/dev/null
    else
        status=0
        wait $pid || status=$?
        check "clean shutdown (exit $status)" "[ $status -eq 0 ]"
    fi
fi

echo
echo "== media stack (mpv, ffms2, FFmpeg) =="
if [ -f /data/sample.mkv ]; then
    /bundle/bubblesub /data/demo.ass > "$log_media" 2>&1 &
    pid=$!
    sleep 6
    check "alive with the media stack loaded" "kill -0 $pid 2>/dev/null"
    check "no mpv/FFmpeg load errors" \
        "! grep -qiE 'cannot open shared object|undefined symbol|mpv_create failed' '$log_media'"
    kill -TERM $pid 2>/dev/null
    sleep 2
    kill -KILL $pid 2>/dev/null
    wait $pid 2>/dev/null
else
    echo "SKIP  no /data/sample.mkv"
fi

kill $xvfb 2>/dev/null

echo
echo "== editor log =="
cat "$log"
echo
if [ $fail -eq 0 ]; then echo "RESULT: all checks passed"; else echo "RESULT: FAILURES"; fi
exit $fail
