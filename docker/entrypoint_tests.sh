#!/bin/sh
# Test image entry point: start a virtual X server, then run the unit tests
# and a smoke run of the actual binary.
#
# Extra arguments are appended to the smoke run script (the test binary takes
# no arguments), so `docker run bubblesub-tests` runs everything.
set -eu

# A virtual X server for the GUI smoke test; the tests themselves are
# headless.
/sbin/start-stop-daemon --start --quiet --pidfile /tmp/custom_xvfb_99.pid \
    --make-pidfile --background --exec /usr/bin/Xvfb -- \
    :99 -screen 0 1920x1200x24 -ac +extension GLX
sleep 1

export DISPLAY=:99
export GTK_A11Y=none
export LIBGL_ALWAYS_SOFTWARE=1

cd /bubblesub

echo "== zig build test =="
zig build -j"${ZIG_JOBS:-4}" test --test-timeout 300s

echo "== smoke run =="
sh docker/smoke_test.sh
