FROM debian:trixie AS base

ARG ZIG_VERSION=0.17.0

ENV DEBIAN_FRONTEND=noninteractive
ENV SYSTEM_PACKAGES="\
    ca-certificates curl xz-utils git pkg-config"
ENV BUBBLESUB_PACKAGES="\
    libgtk-4-dev libmpv-dev libffms2-dev libenchant-2-dev libass-dev \
    libepoxy-dev hunspell-en-us fonts-dejavu-core fonts-noto-cjk"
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

WORKDIR /bubblesub
