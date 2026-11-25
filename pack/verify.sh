#!/bin/sh
# Verifies a portable bundle on an X11 host: an image that has none of the
# editor's libraries (see Dockerfile.test). The mount points are those of
# verify-lib.sh.
# Environment:
#   VERSION    must equal the bundle's VERSION file
#   HOST_KIND  bare | desktop: which of the two test images this runs in
set -u

HOST_KIND=${HOST_KIND:-bare}
. /pack/verify-lib.sh

bundle_checks
host_checks
command_line_checks
cli_headless_checks

Xvfb :99 -screen 0 1600x1000x24 -ac +extension GLX > /tmp/xvfb.log 2>&1 &
xvfb=$!
sleep 2
export DISPLAY=:99

screenshot() { import -window root "$1" 2>/dev/null; }
click_at() { # X Y [BUTTON]: held for 120 ms
    xdotool mousemove "$1" "$2"
    sleep 0.4
    xdotool mousedown "${3:-3}"
    sleep 0.12
    xdotool mouseup "${3:-3}"
    sleep 1.5
}
press_escape() { xdotool key Escape; sleep 0.7; }
editor_ready() { sleep 7; }

command -v xdotool > /dev/null || { echo "FAIL  xdotool is missing from the test image"; fail=1; }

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
echo "== context menus =="
context_menu_checks

# GTK picks GLX on X11 when it can; a Wayland session always uses EGL, so the
# EGL platform is exercised here too, through GDK_DEBUG.
echo
echo "== video preview (mpv, ffms2, FFmpeg) =="
if [ -f /data/sample.mkv ]; then
    video_checks video-glx
    EDITOR_ENV=GDK_DEBUG=gl-egl
    video_checks video-egl
    EDITOR_ENV=
else
    echo "SKIP  no /data/sample.mkv"
fi

cli_gui_checks

kill $xvfb 2>/dev/null
finish
