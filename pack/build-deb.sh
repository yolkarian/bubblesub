#!/bin/bash
# Builds and verifies the Ubuntu 24.04 .deb package.
#
#   pack/build-deb.sh [version]
#
# Writes dist/bubblesub_<version>-1_amd64.deb; a version that already contains
# '-' is used as the complete Debian version (e.g. 0.1.0-2). Requires Docker.
# The upstream version comes from build.zig.zon (the version the binary
# reports); a package version other than that must still use the same
# upstream version.
# Steps:
#   1. build the pinned build image (Ubuntu 24.04 + Zig + the dev libraries),
#   2. `zig build -Doptimize=ReleaseSafe` inside it,
#   3. assemble the .deb (binaries, desktop entry, icons, licenses, control),
#   4. verify the package in a clean Ubuntu 24.04 host (pack/Dockerfile.test):
#      apt installs it with every dependency from the archive, checks the
#      desktop entry, icons, libraries, CLI headless session, running GUI and
#      video preview, then purges it and checks nothing is left behind.
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)

# Bind-mount sources are resolved by the Docker daemon, build contexts by this
# CLI. When the daemon sees the checkout under another path (a remote or
# guarded daemon, or a container that shares the checkout with the host),
# DOCKER_PATH_MAP=<path here>:<path for the daemon> maps every bind mount.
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
work=$out/.verify-deb
mkdir -p "$out"
work_host=$(to_host "$work")
out_host=$(to_host "$out")

binary_version=$(sed -n 's/^ *\.version = "\(.*\)",/\1/p' "$repo/build.zig.zon" | head -1)
binary_version=${binary_version:-0.1.0}
deb_version=${1:-"$binary_version-1"}
case $deb_version in
    *-*) ;;
    *) deb_version="$deb_version-1" ;;
esac
case $deb_version in
    "$binary_version"-*) ;;
    *)
        echo "build-deb: package version '$deb_version' does not match upstream version '$binary_version'" >&2
        exit 1
        ;;
esac
upstream_version=$binary_version

build_image=bubblesub-portable-build:24.04
deb_file="bubblesub_${deb_version}_amd64.deb"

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
remove_in_out /out/.deb /out/.verify-deb "/out/$deb_file"
mkdir -p "$work"

echo "== compile $upstream_version =="
docker run --rm \
    -v "$repo_host":/bubblesub -w /bubblesub \
    "$build_image" \
    zig build -j"$(nproc)" -Doptimize=ReleaseSafe

echo "== assemble =="
docker run --rm \
    -v "$repo_host":/bubblesub \
    -v "$out_host":/out \
    -e "MAINTAINER=${MAINTAINER:-}" \
    "$build_image" \
    /bubblesub/pack/assemble-deb.sh "$deb_version"

echo "== verify =="
# A generated video and ASS files for the verification run, built inside the
# build image and written into the mounted directory.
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

awk '{ print } /^PlayResY:/ { print "Video File: sample.mkv"; print "Audio File: sample.mkv" }' \
    "$work/demo.ass" > "$work/demo-video.ass"

docker build -q --target bare -t bubblesub-portable-test-deb:24.04 \
    -f "$repo/pack/Dockerfile.test" "$repo/pack" > /dev/null

rm -f "$work/report.txt" "$work/status"
docker run --rm \
    -v "$out_host/$deb_file":/deb-package.deb:ro \
    -v "$work_host":/data \
    -v "$repo_host/pack":/pack:ro \
    -e "VERSION=$upstream_version" \
    -e "DEB_VERSION=$deb_version" \
    -e "DEB_FILE=$deb_file" \
    -e "DEB_PATH=/deb-package.deb" \
    bubblesub-portable-test-deb:24.04 \
    sh -c 'sh /pack/verify-deb.sh > /data/report.txt 2>&1; echo $? > /data/status' || true
cat "$work/report.txt"
status=0
[[ $(cat "$work/status" 2>/dev/null) == 0 ]] || status=1

if [[ $status -ne 0 ]]; then
    echo
    echo "verification failed; the report is kept in $work" >&2
    exit 1
fi

remove_in_out /out/.deb /out/.verify-deb
echo
ls -lh "$out/$deb_file"
