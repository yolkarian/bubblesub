#!/bin/bash
# Assembles the Ubuntu/Debian package. Runs INSIDE the build image:
#   /bubblesub  the checkout with a ReleaseSafe build in zig-out/bin
#   /out        the output directory
#   $1          Debian version string (upstream-revision, e.g. 0.1.0-1)
set -euo pipefail

deb_version=${1:?usage: assemble-deb.sh DEB_VERSION}
BIN=/bubblesub/zig-out/bin/bubblesub
CLI=/bubblesub/zig-out/bin/bubblesub-cli
ROOT=/out/.deb/bubblesub

[[ -x $BIN ]] || { echo "assemble-deb: $BIN is missing" >&2; exit 1; }
[[ -x $CLI ]] || { echo "assemble-deb: $CLI is missing" >&2; exit 1; }
dpkg --validate-version "$deb_version" >/dev/null 2>&1 || {
    echo "assemble-deb: invalid Debian version '$deb_version'" >&2
    exit 1
}

arch=$(dpkg --print-architecture)
if [[ $arch != amd64 ]]; then
    echo "assemble-deb: expected amd64, got $arch" >&2
    exit 1
fi
maintainer=${MAINTAINER:-yolkarian <yolkarian@outlook.de>}

rm -rf /out/.deb
mkdir -p "$ROOT/DEBIAN" "$ROOT/usr/bin" "$ROOT/usr/share/doc/bubblesub" \
         "$ROOT/usr/share/applications" "$ROOT/usr/share/bubblesub/skill/bubblesub-cli"

# ----------------------------------------------------------------- binaries
install -Dm755 "$BIN" "$ROOT/usr/bin/bubblesub"
install -Dm755 "$CLI" "$ROOT/usr/bin/bubblesub-cli"
strip --strip-unneeded "$ROOT/usr/bin/bubblesub" "$ROOT/usr/bin/bubblesub-cli"

# --------------------------------------------------------------- data files
install -Dm644 /bubblesub/LICENSE.md /bubblesub/THIRD-PARTY-NOTICES.md \
    /bubblesub/README.md /bubblesub/pack/deb/copyright \
    "$ROOT/usr/share/doc/bubblesub/"
install -Dm644 /bubblesub/pack/bubblesub.desktop \
    "$ROOT/usr/share/applications/bubblesub.desktop"
desktop-file-validate "$ROOT/usr/share/applications/bubblesub.desktop"

for size in 16 32 64 256; do
    install -Dm644 "/bubblesub/src/ui/assets/bubblesub-icon-${size}.png" \
        "$ROOT/usr/share/icons/hicolor/${size}x${size}/apps/bubblesub.png"
done
for size in 48 128; do
    mkdir -p "$ROOT/usr/share/icons/hicolor/${size}x${size}/apps"
    convert "/bubblesub/src/ui/assets/bubblesub-icon-256.png" -strip \
        -resize "${size}x${size}" "PNG32:$ROOT/usr/share/icons/hicolor/${size}x${size}/apps/bubblesub.png"
done
install -Dm644 /bubblesub/docs/skill/bubblesub-cli/SKILL.md \
    /bubblesub/docs/skill/bubblesub-cli/ass-effects.md \
    "$ROOT/usr/share/bubblesub/skill/bubblesub-cli/"

# ---------------------------------------------------------------- metadata
# Library dependencies from the binary's DT_NEEDED closure; the extra entries
# are runtime resources the editor loads at run time rather than links.
shlib_tmp=$(mktemp -d)
mkdir -p "$shlib_tmp/debian"
cat > "$shlib_tmp/debian/control" <<EOF
Source: bubblesub
Maintainer: $maintainer

Package: bubblesub
Architecture: $arch
EOF
if ! shlibs_output=$(cd "$shlib_tmp" && dpkg-shlibdeps -O "$ROOT/usr/bin/bubblesub" 2>"$shlib_tmp/err"); then
    cat "$shlib_tmp/err" >&2
    exit 1
fi
rm -rf "$shlib_tmp"
shlibs_depends=$(printf '%s\n' "$shlibs_output" | sed -n 's/^shlibs:Depends=//p')
[[ -n $shlibs_depends ]] || {
    echo "assemble-deb: dpkg-shlibdeps produced no dependencies" >&2
    exit 1
}
depends="$shlibs_depends, libgl1, libegl1, librsvg2-common, fonts-dejavu-core, hunspell-en-us"
installed_size=$(du -sk "$ROOT/usr" | cut -f1)

cat > "$ROOT/DEBIAN/control" <<EOF
Package: bubblesub
Version: $deb_version
Architecture: $arch
Maintainer: $maintainer
Installed-Size: $installed_size
Depends: $depends
Recommends: desktop-file-utils, fonts-noto-cjk, pulseaudio | pipewire-pulse
Suggests: neovim
Section: video
Priority: optional
Homepage: https://github.com/bubblesub/bubblesub
Description: Simple extensible ASS subtitle editor
 bubblesub is a simple extensible ASS subtitle editor for Linux and macOS with
 a GTK 4 front-end, a Lua 5.5 plugin API and a static bubblesub-cli client for
 scripting running or headless sessions.
EOF
chmod 644 "$ROOT/DEBIAN/control"

(cd "$ROOT" && find usr -type f -print0 | sort -z | xargs -0 md5sum > DEBIAN/md5sums)
chmod 644 "$ROOT/DEBIAN/md5sums"
find "$ROOT/usr" -type d -exec chmod 755 {} +
find "$ROOT/usr" -type f ! -perm -u+x -exec chmod 644 {} +

deb="/out/bubblesub_${deb_version}_${arch}.deb"
dpkg-deb --root-owner-group -Zxz -z9 -b "$ROOT" "$deb"
echo "package: $(du -h "$deb" | cut -f1)  $(basename "$deb")"
