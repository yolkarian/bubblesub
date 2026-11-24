#!/bin/bash
# Builds the portable Linux tarball.
#
#   pack/build-bundle.sh [version]
#
# Requires Docker. Steps:
#   1. build the pinned build image (Ubuntu 24.04 + Zig + the dev libraries),
#   2. `zig build -Doptimize=ReleaseSafe` inside it,
#   3. assemble the bundle (libraries, schemas, icons, fonts, loaders),
#   4. verify the tarball in a bare Ubuntu 24.04 with none of the libraries
#      installed: start-up, open a file, render, clean SIGTERM shutdown.
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)

# Bind-mount sources are resolved by the daemon, which runs on the host, while
# build contexts are read by this CLI. Inside the agent container the checkout
# is at /workspace/<path> and its host-side prefix is $WORKSPACE_HOST_ROOT, so
# mounts need to_host and contexts use the path as-is.
to_host() {
    local path=$1
    if [[ -n ${WORKSPACE_HOST_ROOT:-} && $path == /workspace/* ]]; then
        printf '%s\n' "$WORKSPACE_HOST_ROOT/${path#/workspace/}"
    else
        printf '%s\n' "$path"
    fi
}

repo_host=$(to_host "$repo")
out=${OUT:-$repo/dist}
# Media and the unpacked tarball for the verification run. It lives next to
# dist/ because bind mounts are resolved by the daemon, so the directory needs
# the same host/container mapping as the checkout.
work=$out/.verify
rm -rf "$work"
mkdir -p "$work" "$out"
work_host=$(to_host "$work")
out_host=$(to_host "$out")

version=${1:-$(sed -n 's/^ *\.version = "\(.*\)",/\1/p' "$repo/build.zig.zon" | head -1)}
version=${version:-0.1.0}

build_image=bubblesub-portable-build:24.04
test_image=bubblesub-portable-test:24.04

echo "== build image =="
docker build -t "$build_image" \
    --build-arg "ZIG_IMAGE=${ZIG_IMAGE:-bubblesub-zig-dev:fresh}" \
    -f "$repo/pack/Dockerfile.build" "$repo/pack"

echo "== compile $version =="
docker run --rm \
    -v "$repo_host":/bubblesub -w /bubblesub \
    "$build_image" \
    zig build -j"$(nproc)" -Doptimize=ReleaseSafe

echo "== assemble =="
docker run --rm \
    -v "$repo_host":/bubblesub \
    -v "$out_host":/out \
    "$build_image" \
    /bubblesub/pack/assemble.sh "$version"

echo "== verify in a bare host =="
docker build -t "$test_image" -f "$repo/pack/Dockerfile.test" "$repo/pack"

# Unpack with the build image, which has xz; the host may not. The verification
# run then works on exactly what a user would download.
docker run --rm -v "$out_host":/out "$build_image" \
    sh -c "tar -xJf /out/bubblesub-$version-linux-x86_64.tar.xz -C /out/.verify && \
           mv /out/.verify/bubblesub-$version-linux-x86_64 /out/.verify/bundle"

docker run --rm -v "$work_host":/data "$build_image" \
    ffmpeg -loglevel error -f lavfi -i testsrc2=size=640x360:rate=25:duration=10 \
        -f lavfi -i sine=frequency=440:duration=10 \
        -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest -y /data/sample.mkv

cat > "$work/demo.ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 640
PlayResY: 360

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,DejaVu Sans,32,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,Hello from bubblesub (Zig)
Dialogue: 0,0:00:04.50,0:00:07.50,Default,,0,0,0,,Second subtitle line
Dialogue: 0,0:00:08.00,0:00:10.00,Default,translator,0,0,0,,Third line
ASS

status=0
docker run --rm \
    -v "$work_host/bundle":/bundle:ro \
    -v "$work_host":/data \
    -v "$repo_host/pack/verify.sh":/verify.sh:ro \
    -e VERSION="$version" \
    "$test_image" \
    sh /verify.sh || status=$?

if [[ $status -ne 0 ]]; then
    echo
    echo "verification failed (status $status); the media is kept in $work" >&2
    exit "$status"
fi

# The tarball is the deliverable; the expanded tree was only for verification.
rm -rf "$work" "$out/bubblesub-$version-linux-x86_64"
echo
ls -lh "$out/bubblesub-$version-linux-x86_64.tar.xz"
