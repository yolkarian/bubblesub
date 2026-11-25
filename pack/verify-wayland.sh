#!/bin/sh
# Verifies a portable bundle as a native Wayland client: the `wayland` image
# of Dockerfile.test runs a headless sway, with wayvnc and wayland-input.py
# supplying the pointer and keyboard a compositor without input hardware does
# not have, and grim for the screenshots. The mount points are those of
# verify-lib.sh.
# Environment:
#   VERSION    must equal the bundle's VERSION file
set -u

HOST_KIND=wayland
. /pack/verify-lib.sh

bundle_checks
host_checks
command_line_checks
cli_headless_checks

echo
echo "== the Wayland session =="
export XDG_RUNTIME_DIR=/tmp/xdg
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
export WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman
cat > /tmp/sway.conf <<'CONF'
output HEADLESS-1 resolution 1600x1000 position 0 0
default_border none
focus_follows_mouse yes
CONF
# --unsupported-gpu: sway refuses to start when it sees the NVIDIA driver's
# files, even though the headless backend never touches the GPU.
sway --unsupported-gpu -c /tmp/sway.conf > /tmp/sway.log 2>&1 &
sway=$!

# wait_for SECONDS COMMAND: polls COMMAND every half second.
wait_for() {
    n=0
    while [ $n -lt $(($1 * 2)) ]; do
        sh -c "$2" > /dev/null 2>&1 && return 0
        sleep 0.5
        n=$((n + 1))
    done
    return 1
}

wait_for 20 'ls /tmp/xdg/ | grep -q "^wayland-[0-9]*$" && ls /tmp/xdg/sway-ipc.*.sock'
export WAYLAND_DISPLAY=$(ls "$XDG_RUNTIME_DIR" | grep '^wayland-[0-9]*$' | head -1)
export SWAYSOCK=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock 2> /dev/null | head -1)
check "the compositor is up ($WAYLAND_DISPLAY)" "[ -n \"$WAYLAND_DISPLAY\" ] && swaymsg -t get_outputs > /dev/null 2>&1"

wayvnc 127.0.0.1 5900 > /tmp/wayvnc.log 2>&1 &
mkfifo /tmp/input.fifo
python3 /pack/wayland-input.py /tmp/input.fifo > /tmp/input.log 2>&1 &
input=$!
wait_for 30 'grep -q connected /tmp/input.log'
exec 3> /tmp/input.fifo
send() { echo "$*" >&3; }
send move 800 500
wait_for 10 'swaymsg -t get_seats | grep -q "\"capabilities\": 3"'
check "the seat has a pointer and a keyboard" "swaymsg -t get_seats | grep -q '\"capabilities\": 3'"

screenshot() { grim "$1"; }
click_at() { # X Y [BUTTON]
    send move "$1" "$2"
    sleep 0.4
    send click "${3:-3}"
    sleep 1.5
}
press_escape() { send key Escape; sleep 0.7; }
editor_ready() {
    wait_for 30 'swaymsg -t get_tree | grep -qE "\"app_id\": \"bubblesub\"|\"shell\": \"xwayland\""'
    sleep 5
}

# The editor starts exactly as a user's does: nothing in its environment
# prefers Wayland, and XWayland is available (sway starts it on demand), so an
# editor that preferred X11 would run on it and be caught below.
export DISPLAY=:0
unset GDK_BACKEND

echo
echo "== native client =="
editor_start wl-dark dark "" /data/demo.ass
alive=0
kill -0 $pid 2>/dev/null && alive=1
swaymsg -t get_tree > /tmp/tree.json 2>&1
screenshot /data/wl-dark.png
editor_stop
check "the editor is a Wayland client: xdg_shell, app_id bubblesub" \
    "grep -q '\"shell\": \"xdg_shell\"' /tmp/tree.json && grep -q '\"app_id\": \"bubblesub\"' /tmp/tree.json"
check "the editor does not run on XWayland" "! grep -q '\"shell\": \"xwayland\"' /tmp/tree.json"
expect wl-dark dark

echo
echo "== context menus =="
context_menu_checks

echo
echo "== video preview (mpv, ffms2, FFmpeg) =="
if [ -f /data/sample.mkv ]; then
    video_checks video-wayland
else
    echo "SKIP  no /data/sample.mkv"
fi

cli_gui_checks

exec 3>&-
kill $input $sway 2> /dev/null
finish
