#!/bin/sh
# Headless smoke run of the real editor, the successor of the old
# `tests/test_run.py`:
#
#   1. start `bubblesub` on an empty file under the X server in $DISPLAY
#      (or the window server of the logged-in session on macOS),
#   2. wait 4 s and check that it is still running,
#   3. send SIGTERM and check that it shuts down cleanly (exit status 0).
#
# A crash during start-up, a hang, or a non-zero exit after the signal all
# fail the script. Run it inside the `tests` image (the entry point starts
# Xvfb), from a dev container with an X server running, or on macOS with
# `BUBBLESUB_BIN=zig-out/bin/bubblesub`.
set -eu

BIN=${BUBBLESUB_BIN:-/bubblesub/zig-out/bin/bubblesub}
TIMEOUT=${TIMEOUT:-4}

if [ ! -x "$BIN" ]; then
    echo "smoke: $BIN is missing (run 'zig build -Doptimize=ReleaseSafe' first)" >&2
    exit 1
fi

work=$(mktemp -d)
export XDG_CONFIG_HOME="$work/cfg"
export XDG_CACHE_HOME="$work/cache"
export GTK_A11Y=none
export LIBGL_ALWAYS_SOFTWARE=1

"$BIN" --no-video >"$work/log" 2>&1 &
pid=$!

sleep "$TIMEOUT"

if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" || status=$?
    echo "smoke: the editor died within ${TIMEOUT}s (exit ${status:-0})" >&2
    cat "$work/log" >&2
    rm -rf "$work"
    exit 1
fi
echo "smoke: alive after ${TIMEOUT}s"

kill -TERM "$pid"

# Give the shutdown path (save the configuration, join the media threads) a
# moment; a hung process is a failure and must not stall the container.
status=0
i=0
while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 20 ]; then
        echo "smoke: the editor did not exit 2s after SIGTERM" >&2
        kill -KILL "$pid" 2>/dev/null || true
        cat "$work/log" >&2
        rm -rf "$work"
        exit 1
    fi
    sleep 0.1
done
wait "$pid" || status=$?

if [ "$status" -ne 0 ]; then
    echo "smoke: the editor exited with status $status after SIGTERM" >&2
    cat "$work/log" >&2
    rm -rf "$work"
    exit 1
fi

# A clean shutdown must not have logged a crash, a leak (debug and safe builds
# check the allocator at exit) or a GLib/GTK critical (the criticals of a
# half-torn-down widget tree are a bug too, so any of these fail the run).
if grep -qE "panic: |Segmentation fault|General protection|use-after-free|leaked \[addr|-CRITICAL \*\*" "$work/log"; then
    echo "smoke: crash output in the log" >&2
    cat "$work/log" >&2
    rm -rf "$work"
    exit 1
fi

echo "smoke: exited cleanly"
rm -rf "$work"
