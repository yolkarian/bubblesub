#!/bin/bash
# Builds the portable Linux tarball.
#
#   pack/build-bundle.sh [version]
#
# Requires Docker. Steps:
#   1. build the pinned build image (Ubuntu 24.04 + Zig + the dev libraries),
#   2. `zig build -Doptimize=ReleaseSafe` inside it,
#   3. assemble the bundle (libraries, schemas, icons, fonts, loaders),
#   4. verify the tarball on three Ubuntu 24.04 hosts that have none of the
#      editor's libraries (pack/Dockerfile.test): a bare one and one with the
#      MIME database and the Yaru icons a desktop adds, both under an X
#      server, and one under a Wayland compositor. All start the editor,
#      render it on the dark theme (the X hosts on the light one too),
#      right-click the grid, its column headers and its rows, play a video
#      and shut the editor down with SIGTERM; the Wayland host also checks
#      that the editor is a native Wayland client, not an X11 one on XWayland.
#      Every host also drives a headless session and the running GUI with
#      bubblesub-cli.
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)

# Bind-mount sources are resolved by the Docker daemon, build contexts by this
# CLI. When the daemon sees the checkout under another path (a remote or
# guarded daemon, or a container that shares the checkout with the host),
# DOCKER_PATH_MAP=<path here>:<path for the daemon> translates every bind-mount
# source; unset, paths are used as they are.
to_host() {
    local path=$1 map=${DOCKER_PATH_MAP:-}
    if [[ -n $map && $path == "${map%%:*}"/* ]]; then
        printf '%s\n' "${map#*:}/${path#"${map%%:*}"/}"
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
mkdir -p "$out"
work_host=$(to_host "$work")
out_host=$(to_host "$out")

version=${1:-$(sed -n 's/^ *\.version = "\(.*\)",/\1/p' "$repo/build.zig.zon" | head -1)}
version=${version:-0.1.0}

build_image=bubblesub-portable-build:24.04

# ZIG_IMAGE: an image holding the pinned Zig in /opt (see Dockerfile.build);
# unset, the build image downloads it.
build_args=()
[[ -n ${ZIG_IMAGE:-} ]] && build_args+=(--build-arg "ZIG_IMAGE=$ZIG_IMAGE")

echo "== build image =="
docker build -t "$build_image" "${build_args[@]}" \
    -f "$repo/pack/Dockerfile.build" "$repo/pack"

# What the containers write belongs to root, which a plain `rm` of a user
# without root rights cannot remove: clean up through a container as well.
remove_in_out() {
    docker run --rm -v "$out_host":/out "$build_image" rm -rf "$@"
}
remove_in_out /out/.verify
mkdir -p "$work"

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

echo "== verify =="
# Unpack with the build image, which has xz; the host may not. The verification
# runs on exactly what a user would download.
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

# The same file remembering a video and an audio file, for the video preview
# and the spectrogram.
awk '{ print } /^PlayResY:/ { print "Video File: sample.mkv"; print "Audio File: sample.mkv" }' \
    "$work/demo.ass" > "$work/demo-video.ass"

# The verifier runs inside the container and writes its report and exit status
# into the mounted directory, which is read back here: a Docker daemon behind a
# guard socket does not always hand a container's output to the client.
status=0
for kind in bare desktop wayland; do
    echo "-- $kind host --"
    docker build -q --target "$kind" -t "bubblesub-portable-test-$kind:24.04" \
        -f "$repo/pack/Dockerfile.test" "$repo/pack" > /dev/null
    script=verify.sh
    [[ $kind == wayland ]] && script=verify-wayland.sh
    rm -f "$work/report-$kind.txt" "$work/status-$kind"
    docker run --rm \
        -v "$work_host/bundle":/bundle:ro \
        -v "$work_host":/data \
        -v "$repo_host/pack":/pack:ro \
        -e VERSION="$version" -e HOST_KIND="$kind" \
        "bubblesub-portable-test-$kind:24.04" \
        sh -c 'sh /pack/'"$script"' > /data/report-'"$kind"'.txt 2>&1; echo $? > /data/status-'"$kind" || true
    cat "$work/report-$kind.txt"
    [[ $(cat "$work/status-$kind" 2>/dev/null) == 0 ]] || status=1
done

if [[ $status -ne 0 ]]; then
    echo
    echo "verification failed; the screenshots and reports are kept in $work" >&2
    exit 1
fi

# The tarball is the deliverable; the expanded tree was only for verification.
remove_in_out /out/.verify "/out/bubblesub-$version-linux-x86_64"
echo
ls -lh "$out/bubblesub-$version-linux-x86_64.tar.xz"
