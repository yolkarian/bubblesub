# bubblesub — development, test and runtime images.
#
#   docker build --target base   -t bubblesub-dev   -f docker/Dockerfile .   # dev environment
#   docker build --target tests  -t bubblesub-tests -f docker/Dockerfile .   # CI: unit tests + smoke run
#   docker build --target bubblesub -t bubblesub    -f docker/Dockerfile .   # runnable editor
#
# The `base` stage has everything needed to build and test the editor (Zig,
# GTK 4, libmpv, ffms2, libass, enchant, Xvfb); `tests` runs the unit tests and
# a headless smoke run of the binary, and `bubblesub` ships the release build.

FROM debian:trixie AS base

ARG ZIG_VERSION=0.17.0

ENV DEBIAN_FRONTEND=noninteractive
ENV SYSTEM_PACKAGES="\
    ca-certificates curl xz-utils git pkg-config"
ENV BUBBLESUB_PACKAGES="\
    libgtk-4-dev libmpv-dev libffms2-dev libenchant-2-dev libass-dev \
    libepoxy-dev librsvg2-common libyaml-dev libpcre2-dev libfftw3-dev \
    libpng-dev libsndfile1-dev libswscale-dev libpixman-1-dev libmsgpack-c-dev \
    hunspell-en-us fonts-dejavu-core fonts-noto-cjk"
ENV TEST_PACKAGES="\
    xvfb xauth xdotool x11-utils imagemagick ffmpeg \
    libgl1-mesa-dri libegl-mesa0 libglx-mesa0"
ENV EXTRA_PACKAGES="\
    neovim"

RUN apt-get update && \
    apt-get install --no-install-suggests --no-install-recommends -y \
        $SYSTEM_PACKAGES \
        $BUBBLESUB_PACKAGES \
        $TEST_PACKAGES \
        $EXTRA_PACKAGES && \
    apt-get clean -y && \
    rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" \
        | tar -xJ -C /opt && \
    ln -s "/opt/zig-x86_64-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig

# GTK and mpv run headless in tests; keep them quiet and software-rendered.
ENV GTK_A11Y=none
ENV LIBGL_ALWAYS_SOFTWARE=1

# Parallel compile jobs. Each job of the big modules needs ~1 GiB, so the
# default stays low enough for small CI runners and shared build hosts.
ARG ZIG_JOBS=4
ENV ZIG_JOBS=${ZIG_JOBS}

WORKDIR /bubblesub

# Dependencies first (they change rarely), sources second, so a source edit
# does not re-resolve the Zig package cache. `zig build` also fetches the
# build dependencies (`translate-c`), which needs the network.
COPY build.zig build.zig.zon ./
RUN zig build --fetch

COPY src src
COPY examples examples
COPY docs docs
COPY docker docker

# Cache the whole compile here: both the `tests` and the `bubblesub` stage
# reuse these artifacts instead of rebuilding from scratch. A hanging test
# fails the build instead of blocking it forever.
RUN zig build -j"$ZIG_JOBS" test --test-timeout 300s && \
    zig build -j"$ZIG_JOBS" -Doptimize=ReleaseSafe

# Development environment: interactive shell in /bubblesub with the sources.
FROM base AS base-dev
CMD ["bash"]

# CI: unit tests plus a smoke run of the real binary under Xvfb.
FROM base AS tests

COPY docker/entrypoint_tests.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

# Runnable editor: the release build plus the PulseAudio plumbing of the old
# entrypoint (the container plays audio through the host's PulseAudio socket).
FROM base AS bubblesub

RUN apt-get update && \
    apt-get -y --no-install-recommends install \
        gosu \
        pulseaudio && \
    apt-get clean -y && \
    rm -rf /var/lib/apt/lists/*

ENV PULSE_SERVER=unix:/tmp/pulseaudio.socket
RUN mkdir /home/user && cp -r /bubblesub /home/user

COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh
WORKDIR /home/user
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
