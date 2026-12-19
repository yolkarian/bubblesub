#!/bin/bash
# Builds the macOS app bundle and its disk image from the Homebrew libraries
# the editor links against (docs/content/install.smd, "Build from source").
#
#   pack/macos/build-app.sh [version]
#
# Writes dist/bubblesub.app and dist/bubblesub-<version>-macos-<arch>.dmg:
#   1. `zig build -Doptimize=ReleaseSafe`,
#   2. copy the editor and bubblesub-cli into Contents/MacOS and every
#      non-system library they load, followed through the load commands, into
#      Contents/Resources/lib, and point every reference at @rpath,
#   3. add what the libraries find by path rather than by linking: the
#      compiled GSettings schemas, the Adwaita icons, enchant's providers
#      with aspell's English dictionaries, the UI font (JetBrains Maple Mono)
#      and the cli skill,
#   4. sign every binary ad hoc: arm64 macOS runs no unsigned code, and
#      rewriting the load commands invalidates Homebrew's signatures,
#   5. check the bundle with pack/macos/verify-app.sh, then pack the image.
#
# Contents/Resources is laid out like an install prefix (lib, share) because
# enchant looks for its providers and its ordering next to its own library,
# in lib/enchant-2 and share/enchant-2; the editor points GLib, GTK and aspell
# at the bundle's data when it starts from a bundle (src/ui/macos.zig,
# useAppBundle).
#
# The bundle runs on the macOS release the Homebrew bottles were built for
# (the build machine's) and later. It is signed ad hoc, not notarized.
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
out=${OUT:-$repo/dist}
version=${1:-$(sed -n 's/^ *\.version = "\(.*\)",/\1/p' "$repo/build.zig.zon" | head -1)}
arch=$(uname -m)
brew=$(brew --prefix)
app=$out/bubblesub.app
contents=$app/Contents
res=$contents/Resources
lib=$res/lib
dmg=$out/bubblesub-$version-macos-$arch.dmg

# The UI font (src/ui/themes.zig, replaceSystemUiFont): JetBrains Mono with
# Maple Mono's Chinese and Japanese, OFL-1.1. The release without ligatures,
# which would draw `->` or `!=` in subtitle text as one glyph. Upstream
# rebuilds a release's files in place (Homebrew's cask skips the checksum for
# that reason), so the download is cached per release, not pinned by hash.
font_release=1.2304.79
font_zip=JetBrainsMapleMono-XX-XX-NL-XX.zip
font_url=https://github.com/SpaceTimee/Fusion-JetBrainsMapleMono/releases/download/$font_release/$font_zip
font_cache=${XDG_CACHE_HOME:-$HOME/.cache}/bubblesub-pack/jetbrains-maple-mono-$font_release

echo "== compile $version =="
(cd "$repo" && zig build -Doptimize=ReleaseSafe)

rm -rf "$app" "$dmg"
mkdir -p "$contents/MacOS" "$lib/enchant-2" "$res/share" "$res/fonts"
install -m755 "$repo/zig-out/bin/bubblesub" "$repo/zig-out/bin/bubblesub-cli" "$contents/MacOS/"
# Spelling: aspell with its English dictionaries for English, as the Linux
# bundle ships hunspell's en_US, and AppleSpell, which checks with the
# system's dictionaries, for every other language. AppleSpell would cover
# English too but lets misspellings such as "speling" through. Homebrew's
# enchant.ordering puts aspell first for English.
install -m644 "$brew/lib/enchant-2/enchant_applespell.so" "$brew/lib/enchant-2/enchant_aspell.so" "$lib/enchant-2/"
aspell_data=$(brew --prefix aspell)/lib/aspell-0.60
mkdir -p "$lib/aspell-0.60" "$res/share/enchant-2"
install -m644 "$aspell_data"/en* "$aspell_data"/iso-8859-1.* "$aspell_data"/standard.kbd \
    "$aspell_data"/url.amf "$aspell_data"/none.amf "$lib/aspell-0.60/"
cp "$(brew --prefix enchant)/share/enchant-2/enchant.ordering" "$res/share/enchant-2/"

# ---------------------------------------------------------------- libraries
echo "== libraries =="

# rpaths IMAGE: the image's LC_RPATH entries.
rpaths() {
    otool -l "$1" | awk '$1 == "cmd" && $2 == "LC_RPATH" { getline; getline; print $2 }'
}

# deps IMAGE: the install names IMAGE loads, its own excluded.
deps() {
    local id
    id=$(otool -D "$1" | sed -n 2p)
    otool -L "$1" | sed -n 's/^[[:space:]]*\(.*\) (compatibility version.*/\1/p' |
        grep -vxF -- "${id:-/}" || true
}

is_system() {
    case $1 in /System/* | /usr/lib/*) return 0 ;; esac
    return 1
}

# resolve DEP IMAGE: the file behind the load command DEP of IMAGE.
resolve() {
    local dep=$1 image=$2 dir rpath
    dir=$(dirname "$image")
    case $dep in
        @loader_path/*)
            [[ -e $dir/${dep#@loader_path/} ]] && { realpath "$dir/${dep#@loader_path/}"; return; } ;;
        @rpath/*)
            while read -r rpath; do
                rpath=${rpath/#@loader_path/$dir}
                [[ -e $rpath/${dep#@rpath/} ]] && { realpath "$rpath/${dep#@rpath/}"; return; }
            done < <(rpaths "$image"; echo "$brew/lib")
            ;;
        /*) [[ -e $dep ]] && { realpath "$dep"; return; } ;;
    esac
    echo "build-app: cannot resolve $dep (loaded by $image)" >&2
    return 1
}

# Every library the editor and the provider load, transitively.
closure=$(mktemp)
seen=" "
walk() {
    local -a queue=("$@")
    local cur dep path
    while ((${#queue[@]})); do
        cur=${queue[0]}
        queue=("${queue[@]:1}")
        case $seen in *" $cur "*) continue ;; esac
        seen+="$cur "
        printf '%s\n' "$cur" >> "$closure"
        while read -r dep; do
            is_system "$dep" && continue
            path=$(resolve "$dep" "$cur") || exit 1
            queue+=("$path")
        done < <(deps "$cur")
    done
}
walk "$contents/MacOS/bubblesub" "$contents/MacOS/bubblesub-cli" "$lib"/enchant-2/*.so

# Each library is copied under the last component of its install name, which
# is how the others refer to it (`@rpath/<name>` below).
copied=0
while read -r f; do
    case $f in "$app"/*) continue ;; esac
    id=$(otool -D "$f" | sed -n 2p)
    name=$(basename "${id:-$f}")
    if [[ -e $lib/$name ]]; then
        echo "build-app: two libraries named $name ($f)" >&2
        exit 1
    fi
    install -m644 "$f" "$lib/$name"
    copied=$((copied + 1))
done < "$closure"
rm -f "$closure"

# relink FILE RPATH: every non-system reference to @rpath/<name>, the
# library's own install name too, and RPATH as the only search path.
relink() {
    local file=$1 rpath=$2 dep old
    local -a args=()
    chmod u+w "$file"
    if [[ $(otool -D "$file" | sed -n 2p) != "" ]]; then
        args+=(-id "@rpath/$(basename "$file")")
    fi
    while read -r dep; do
        is_system "$dep" || args+=(-change "$dep" "@rpath/${dep##*/}")
    done < <(deps "$file")
    while read -r old; do
        args+=(-delete_rpath "$old")
    done < <(rpaths "$file" | sort -u)
    args+=(-add_rpath "$rpath")
    install_name_tool "${args[@]}" "$file" 2>&1 |
        { grep -v 'will invalidate the code signature' || true; } >&2
}

for f in "$contents/MacOS/bubblesub" "$contents/MacOS/bubblesub-cli"; do
    relink "$f" @executable_path/../Resources/lib
done
for f in "$lib"/*.dylib; do relink "$f" @loader_path; done
for f in "$lib"/enchant-2/*.so; do relink "$f" @loader_path/..; done
echo "libraries: $copied files, $(du -sh "$lib" | cut -f1)"

# --------------------------------------------------------------- data files
echo "== data =="

# GSettings: GTK refuses to start without the compiled schemas of the
# settings it reads.
mkdir -p "$res/share/glib-2.0/schemas"
cp "$(brew --prefix gtk4)"/share/glib-2.0/schemas/org.gtk.gtk4.*.gschema.xml "$res/share/glib-2.0/schemas/"
"$brew/bin/glib-compile-schemas" "$res/share/glib-2.0/schemas"

# Icons: Adwaita's symbolic SVGs, which GTK recolours to the theme, and
# hicolor's index.theme, the fallback theme's directory list. The cursors
# stay behind: GTK uses the system's cursors on macOS.
mkdir -p "$res/share/icons/hicolor"
rsync -a --exclude cursors --exclude icon-theme.cache \
    "$(brew --prefix adwaita-icon-theme)/share/icons/Adwaita" "$res/share/icons/"
cp "$(brew --prefix hicolor-icon-theme)/share/icons/hicolor/index.theme" "$res/share/icons/hicolor/"
"$brew/bin/gtk4-update-icon-cache" -q -t -f "$res/share/icons/Adwaita"

# The UI font, registered for the process through ATSApplicationFontsPath.
# Medium is the UI weight, Bold what GTK uses for emphasis.
mkdir -p "$font_cache"
if ! unzip -tq "$font_cache/$font_zip" > /dev/null 2>&1; then
    curl -fL --retry 3 -o "$font_cache/$font_zip.part" "$font_url"
    mv "$font_cache/$font_zip.part" "$font_cache/$font_zip"
fi
echo "font: $font_zip $(shasum -a 256 "$font_cache/$font_zip" | cut -d' ' -f1)"
unzip -q -o -j "$font_cache/$font_zip" \
    JetBrainsMapleMono-Medium.ttf JetBrainsMapleMono-Bold.ttf LICENSE.txt -d "$res/fonts"
mv "$res/fonts/LICENSE.txt" "$res/fonts/JetBrainsMapleMono-LICENSE.txt"

mkdir -p "$res/share/bubblesub/skill/bubblesub-cli"
install -m644 "$repo/docs/skill/bubblesub-cli/SKILL.md" "$repo/docs/skill/bubblesub-cli/ass-effects.md" \
    "$res/share/bubblesub/skill/bubblesub-cli/"
install -m644 "$repo/LICENSE.md" "$repo/THIRD-PARTY-NOTICES.md" "$res/"

# The Dock and Finder icon: the macOS app icon (the editor's icon on a plate
# of the macOS icon grid, which macOS 26 shows as it is rather than shrunk
# onto a grey plate) in every size an .icns holds.
iconset=$(mktemp -d)/bubblesub.iconset
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z $size $size "$repo/src/ui/assets/bubblesub-icon-macos.png" \
        --out "$iconset/icon_${size}x${size}.png" > /dev/null
    sips -z $((size * 2)) $((size * 2)) "$repo/src/ui/assets/bubblesub-icon-macos.png" \
        --out "$iconset/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$iconset" -o "$res/bubblesub.icns"
rm -rf "$(dirname "$iconset")"

# The oldest macOS every binary in the bundle runs on.
minos=$(find "$contents/MacOS" "$lib" -type f -print0 |
    xargs -0 otool -l 2>/dev/null |
    awk '$1 == "minos" { print $2 }' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)

cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>bubblesub</string>
    <key>CFBundleIconFile</key>
    <string>bubblesub</string>
    <key>CFBundleIdentifier</key>
    <string>net.marcinkurczewski.bubblesub</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>bubblesub</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$version</string>
    <key>LSMinimumSystemVersion</key>
    <string>$minos</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>ATSApplicationFontsPath</key>
    <string>fonts</string>
</dict>
</plist>
PLIST
plutil -lint -s "$contents/Info.plist"

# ------------------------------------------------------------------ signing
echo "== sign =="
sign() {
    codesign --force --sign - --timestamp=none "$@" 2>&1 |
        { grep -v 'replacing existing signature' || true; } >&2
}
# Inside out: the libraries and the providers, the helper executable, then
# the bundle, whose signature covers the main executable and the resources.
while IFS= read -r -d '' f; do
    sign "$f"
done < <(find "$lib" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)
sign "$contents/MacOS/bubblesub-cli"
sign "$app"

echo "== verify =="
"$repo/pack/macos/verify-app.sh" "$app"

echo "== disk image =="
stage=$(mktemp -d)
cp -R "$app" "$stage/"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "bubblesub $version" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$dmg"
rm -rf "$stage"
echo "app: $app ($(du -sh "$app" | cut -f1), macOS $minos or later)"
echo "dmg: $dmg ($(du -h "$dmg" | cut -f1))"
