# Zig workflow: build and test directly, or through Docker.
#
#   just build     # docker images (dev, tests, release binary)
#   just test      # unit tests in the tests image
#   just run       # the editor in the tests image, with the host's X11/PulseAudio
#   just docs      # regenerate docs/doc.md
#   just portable  # portable Linux tarball in dist/ (built and verified in Docker)
#   just deb       # Ubuntu 24.04 .deb in dist/ (built and verified in Docker)
#   just macos-app # macOS app bundle and disk image in dist/ (native, Homebrew)

# Native builds need Zig 0.17.1 and the GTK/mpv/ffms2/enchant/libass dev
# packages (see docs/content/install.smd); everything below runs inside the dev
# container instead.
zig-build:
    docker run --rm -v $(pwd):/bubblesub -w /bubblesub bubblesub-dev zig build -Doptimize=ReleaseSafe

zig-test:
    docker run --rm -v $(pwd):/bubblesub -w /bubblesub bubblesub-dev zig build test --test-timeout 300s

build:
    docker build . --target base -t bubblesub-dev -f docker/Dockerfile
    docker build . --target bubblesub -t bubblesub -f docker/Dockerfile
    docker build . --target tests -t bubblesub-tests -f docker/Dockerfile

test *args:
    docker run --env DISPLAY=':99.0' --rm bubblesub-tests {{args}}

run:
    [ ! -S /tmp/pulseaudio.socket ] && pactl load-module module-native-protocol-unix socket=/tmp/pulseaudio.socket || /bin/true
    docker run \
        -e LOCAL_USER_ID=$(id -u) \
        -v /tmp/.X11-unix:/tmp/.X11-unix \
        -e DISPLAY=$DISPLAY \
        --env PULSE_SERVER=unix:/tmp/pulseaudio.socket \
        --env PULSE_COOKIE=/tmp/pulseaudio.cookie \
        --volume /tmp/pulseaudio.socket:/tmp/pulseaudio.socket \
        -h $HOSTNAME \
        -v $HOME/.Xauthority:/home/user/.Xauthority \
        -v $HOME/.config/bubblesub/:/home/user/.config/bubblesub/:rw \
        -v $(pwd)/data/:/home/user/data/:rw \
        --rm -it bubblesub
    # pactl unload-module module-native-protocol-unix

# Regenerates docs/doc.md in the source tree (`src/doc_main.zig`).
docs:
    docker run --rm -v $(pwd):/bubblesub -w /bubblesub bubblesub-dev zig build docs

# Portable Linux tarball: builds on Ubuntu 24.04 (GTK 4.14, glibc 2.39) and
# verifies the bundle in a bare image without any of the editor's libraries.
portable *args:
    ./pack/build-bundle.sh {{args}}

# Ubuntu 24.04 .deb: builds and verifies it in a clean Ubuntu image (apt
# dependencies, desktop entry, icons, CLI, GUI, video preview, purge).
deb *args:
    ./pack/build-deb.sh {{args}}

# macOS app bundle and disk image, built natively from the Homebrew libraries
# and verified with Homebrew hidden from the editor (pack/macos/verify-app.sh).
macos-app *args:
    ./pack/macos/build-app.sh {{args}}

# `zig fmt` over everything the build compiles.
fmt:
    docker run --rm -v $(pwd):/bubblesub -w /bubblesub bubblesub-dev zig fmt --check build.zig src examples
