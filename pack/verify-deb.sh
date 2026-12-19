#!/bin/sh
# Verifies the Ubuntu .deb inside a clean Ubuntu 24.04 host image. Mount
# points: /deb-package.deb (the package file, read-only), /data (the generated
# demo files, sample.mkv and screenshots), /pack (this directory).
# Environment:
#   VERSION      upstream version (matches `bubblesub-cli version`)
#   DEB_VERSION  package version, e.g. 0.1.0-1
#   DEB_FILE     package file name (for messages)
#   DEB_PATH     mounted package path
set -u

version=${VERSION:?VERSION is missing}
deb_version=${DEB_VERSION:-$version-1}
deb_file=${DEB_FILE:-bubblesub_${deb_version}_amd64.deb}
deb=${DEB_PATH:-/deb-package.deb}

fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }
installed() {
    status=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) || return 1
    [ "$status" = "install ok installed" ]
}

echo "== package metadata =="
check "the package exists" "[ -f '$deb' ]"
package=$(dpkg-deb -f "$deb" Package 2>/dev/null)
package_version=$(dpkg-deb -f "$deb" Version 2>/dev/null)
architecture=$(dpkg-deb -f "$deb" Architecture 2>/dev/null)
depends=$(dpkg-deb -f "$deb" Depends 2>/dev/null)
check "package name is bubblesub" "[ '$package' = bubblesub ]"
check "package version is $deb_version" "[ '$package_version' = '$deb_version' ]"
check "package architecture is amd64" "[ '$architecture' = amd64 ]"
for dep in libgtk-4-1 libmpv2 libffms2-5 libenchant-2-2 libass9 librsvg2-common \
    libgl1 libegl1 fonts-dejavu-core hunspell-en-us; do
    check "depends on $dep" "printf '%s\n' \"\$depends\" | grep -q '$dep'"
done

dpkg-deb --contents "$deb" > /tmp/contents.txt 2>/dev/null
check "the package contains the editor binary" \
    "grep -q '\./usr/bin/bubblesub$' /tmp/contents.txt"
check "the package contains bubblesub-cli" \
    "grep -q '\./usr/bin/bubblesub-cli$' /tmp/contents.txt"
check "the package contains the desktop entry" \
    "grep -q '\./usr/share/applications/bubblesub\.desktop$' /tmp/contents.txt"
check "the package ships the license and third-party notices" \
    "grep -q '\./usr/share/doc/bubblesub/LICENSE\.md$' /tmp/contents.txt && \
     grep -q '\./usr/share/doc/bubblesub/THIRD-PARTY-NOTICES\.md$' /tmp/contents.txt"
check "the package carries no bundled shared libraries" \
    "! grep -q '\./usr/lib/.*\.so' /tmp/contents.txt"
bin_owner=$(dpkg-deb --contents "$deb" 2>/dev/null | awk '/\.\/usr\/bin\/bubblesub$/ { print $2; exit }')
check "the binaries are owned by root" "[ '$bin_owner' = root/root ]"

leaked=""
for lib in libgtk-4.so.1 libmpv.so.2 libffms2.so.5 libass.so.9 libavcodec.so.60; do
    ldconfig -p | grep -q "$lib" && leaked="$leaked $lib"
done
check "the host has none of the editor's libraries before installing" "[ -z '$leaked' ]"

echo
echo "== install with its dependencies =="
update=1
apt-get update -qq > /tmp/apt-update.log 2>&1 || update=0
check "apt-get update succeeds" "[ $update -eq 1 ]"
[ $update -eq 1 ] || cat /tmp/apt-update.log

install=1
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    "$deb" desktop-file-utils x11-utils > /tmp/apt-install.log 2>&1 || install=0
check "apt-get install of $deb_file and its dependencies succeeds" "[ $install -eq 1 ]"
if [ $install -ne 1 ]; then
    cat /tmp/apt-install.log
fi

installed_version=$(dpkg-query -W -f='${Version}' bubblesub 2>/dev/null)
check "bubblesub is installed" "installed bubblesub"
check "the installed version is $deb_version" "[ '$installed_version' = '$deb_version' ]"
for pkg in libgtk-4-1 libmpv2 libffms2-5 libenchant-2-2 librsvg2-2 \
    libgl1 libegl1 libgl1-mesa-dri libegl-mesa0 fonts-dejavu-core hunspell-en-us; do
    check "$pkg is installed" "installed $pkg"
done

echo
echo "== installed files and desktop integration =="
check "editor binary is executable" "[ -x /usr/bin/bubblesub ]"
check "bubblesub-cli is executable" "[ -x /usr/bin/bubblesub-cli ]"
check "bubblesub-cli is static" \
    "ldd /usr/bin/bubblesub-cli 2>&1 | grep -q 'not a dynamic executable'"
check "every library of the editor resolves" \
    "! ldd /usr/bin/bubblesub 2>&1 | grep -q 'not found'"
check "desktop entry is installed" "[ -f /usr/share/applications/bubblesub.desktop ]"
check "desktop entry validates" "desktop-file-validate /usr/share/applications/bubblesub.desktop"
check "desktop entry launches bubblesub with a file" \
    "grep -qx 'Exec=bubblesub %F' /usr/share/applications/bubblesub.desktop"
check "desktop entry uses the application icon" \
    "grep -qx 'Icon=bubblesub' /usr/share/applications/bubblesub.desktop"
check "desktop entry claims ASS/SSA subtitles" \
    "grep -q 'MimeType=.*text/x-ssa' /usr/share/applications/bubblesub.desktop"
check "desktop entry matches the window class" \
    "grep -qx 'StartupWMClass=bubblesub' /usr/share/applications/bubblesub.desktop"
for size in 16 32 64 256; do
    check "application icon ${size}x${size} is installed" \
        "[ -f /usr/share/icons/hicolor/${size}x${size}/apps/bubblesub.png ]"
done
check "SVG pixbuf loader is installed (for the icon themes)" \
    "[ -f /usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so ]"
check "the ASS MIME type is registered" \
    "grep -q '^50:text/x-ssa:.*\.ass' /usr/share/mime/globs2"
check "the en_US hunspell dictionary is installed" "[ -f /usr/share/hunspell/en_US.dic ]"
check "copyright is installed" "[ -f /usr/share/doc/bubblesub/copyright ]"
check "the CLI skill is installed" \
    "[ -f /usr/share/bubblesub/skill/bubblesub-cli/SKILL.md ] && \
     [ -f /usr/share/bubblesub/skill/bubblesub-cli/ass-effects.md ]"

echo
echo "== command line =="
bubblesub --help > /tmp/help.txt 2>&1
help_status=$?
check "--help exits 0" "[ $help_status -eq 0 ]"
check "--help prints the usage line" "grep -q '^usage: bubblesub' /tmp/help.txt"
check "--help lists --no-config" "grep -q -- --no-config /tmp/help.txt"
env -u DISPLAY -u WAYLAND_DISPLAY bubblesub --no-config > /tmp/nodisplay.txt 2>&1
check "reaches GTK without a display (all libraries resolved)" \
    "grep -qi 'failed to open display' /tmp/nodisplay.txt && \
     ! grep -qiE 'cannot open shared object|error while loading shared|undefined symbol' /tmp/nodisplay.txt"

bubblesub-cli version > /tmp/cli-version.json 2>&1
check "bubblesub-cli version answers" \
    "grep -q '\"protocol\":1' /tmp/cli-version.json && grep -q '\"cli\":\"$version\"' /tmp/cli-version.json"
bubblesub-cli skill > /tmp/cli-skill.md 2>&1
check "the skill it prints is the shipped SKILL.md" \
    "cmp -s /tmp/cli-skill.md /usr/share/bubblesub/skill/bubblesub-cli/SKILL.md"
bubblesub-cli skill ass-effects > /tmp/cli-effects.md 2>&1
check "the effects reference it prints is the shipped ass-effects.md" \
    "cmp -s /tmp/cli-effects.md /usr/share/bubblesub/skill/bubblesub-cli/ass-effects.md"

echo
echo "== bubblesub-cli: headless session =="
export XDG_CONFIG_HOME=/tmp/cfg-cli XDG_CACHE_HOME=/tmp/cache-cli
bubblesub-cli start --name verify /data/demo-video.ass > /tmp/cli-start.json 2>&1
check "start opens a headless session" "grep -q '\"ok\":true' /tmp/cli-start.json"
bubblesub-cli -S verify --timeout 60 wait media-ready > /tmp/cli-media.json 2>&1
check "the session loads the video and the audio" \
    "grep -q '\"video\":\"ready\",\"audio\":\"ready\"' /tmp/cli-media.json"
bubblesub-cli -S verify sub-list --fields index,text > /tmp/cli-list.json 2>&1
check "sub-list returns the three lines" "grep -q '\"total\":3' /tmp/cli-list.json"
bubblesub-cli -S verify sub-set -t 2 --text 'Edited wrold' > /tmp/cli-set.json 2>&1
check "sub-set changes line 2" "grep -q '\"modified\":\\[2\\]' /tmp/cli-set.json"
bubblesub-cli -S verify spell-list > /tmp/cli-spell.json 2>&1
check "spell-list finds a typo with the en_US dictionary" \
    "grep -q '\"word\":\"wrold\"' /tmp/cli-spell.json && grep -q '\"world\"' /tmp/cli-spell.json"
bubblesub-cli -S verify save-screenshot --pts 1000 -i -p /tmp/deb-shot.png > /tmp/cli-shot.json 2>&1
check "save-screenshot writes a 640x360 frame" \
    "grep -q '\"width\":640' /tmp/cli-shot.json && [ -s /tmp/deb-shot.png ]"
bubblesub-cli -S verify audio-levels --from 0 --to 2000 --step 1000 > /tmp/cli-levels.json 2>&1
check "audio-levels hears the test tone" \
    "grep -q '\"rms\":-[0-9]' /tmp/cli-levels.json && ! grep -q '\"rms\":-100' /tmp/cli-levels.json"
bubblesub-cli -S verify save-as -p /tmp/cli-out.ass > /tmp/cli-save.json 2>&1
check "save-as writes the edit" "grep -q 'Edited wrold' /tmp/cli-out.ass"
bubblesub-cli -S verify stop > /tmp/cli-stop.json 2>&1
stop_status=$?
check "stop quits the session (exit $stop_status)" "[ $stop_status -eq 0 ]"
bubblesub-cli sessions > /tmp/cli-sessions.json 2>&1
check "no session is left behind" "grep -q '\"sessions\":\\[\\]' /tmp/cli-sessions.json"

echo
echo "== the running GUI under Xvfb =="
Xvfb :99 -screen 0 1600x1000x24 -ac +extension GLX > /tmp/xvfb.log 2>&1 &
xvfb=$!
sleep 2
export DISPLAY=:99
export GTK_A11Y=none LIBGL_ALWAYS_SOFTWARE=1

screenshot() { import -window root "$1" 2>/dev/null; }
click_at() {
    xdotool mousemove "$1" "$2"
    sleep 0.4
    xdotool mousedown 1
    sleep 0.12
    xdotool mouseup 1
    sleep 1.5
}

gui_cfg=/tmp/cfg-gui
mkdir -p "$gui_cfg/bubblesub"
printf 'gui:\n    current_theme: "dark"\n' > "$gui_cfg/bubblesub/options.yaml"
env XDG_CONFIG_HOME="$gui_cfg" XDG_CACHE_HOME=/tmp/cache-gui \
    /usr/bin/bubblesub /data/demo.ass > /tmp/gui.log 2>&1 &
gui_pid=$!
sleep 7
check "gui: alive after the start-up" "kill -0 $gui_pid 2>/dev/null"
wid=$(xdotool search --onlyvisible --class bubblesub 2>/dev/null | head -1)
check "gui: window is mapped" "[ -n '$wid' ]"
check "gui: window title names the opened document" \
    "xprop -id '$wid' _NET_WM_NAME 2>/dev/null | grep -q '^_NET_WM_NAME(UTF8_STRING) = \"bubblesub - /data/demo.ass\"$'"
check "gui: WM_CLASS is bubblesub" \
    "xprop -id '$wid' WM_CLASS 2>/dev/null | grep -q '\"bubblesub\", \"bubblesub\"'"
check "gui: the window has an icon" \
    "xprop -id '$wid' _NET_WM_ICON 2>/dev/null | grep -q '_NET_WM_ICON(CARDINAL)'"
screenshot /data/gui.png
check "gui: screenshot rendered" "[ -s /data/gui.png ]"
check "gui: no loader or GLib criticals" \
    "! grep -qiE 'cannot open shared object|undefined symbol|CRITICAL \*\*|GLib-GIO-ERROR' /tmp/gui.log"
check "gui: no icon failed to load" "! grep -q 'Failed to load icon' /tmp/gui.log"
check "gui: opened /data/demo.ass" "grep -q 'opened /data/demo.ass' /tmp/gui.log"
if [ -s /data/gui.png ]; then
    mean=$(convert /data/gui.png -colorspace Gray -format '%[fx:mean]' info:)
    check "gui: rendered a non-empty window (mean $mean)" "gt $mean 0.02"
    luma=$(convert /data/gui.png -crop 34x100+8+80 +repage -colorspace Gray -format '%[fx:maxima]' info:)
    check "gui: toolbar icons are light on the dark theme (brightest pixel $luma)" "gt $luma 0.7"
fi

i=0
while ! bubblesub-cli sessions 2>/dev/null | grep -q '"name":"gui"' && [ $i -lt 50 ]; do
    sleep 0.2
    i=$((i + 1))
done
check "gui: registers the bubblesub-cli session gui" \
    "bubblesub-cli sessions | grep -q '\"name\":\"gui\"'"
bubblesub-cli -S gui sub-set -t 1 --text 'PACKAGED GUI EDIT' > /tmp/gui-set.json 2>&1
check "gui: sub-set reaches the running editor" "grep -q '\"ok\":true' /tmp/gui-set.json"
bubblesub-cli -S gui save-as -p /tmp/gui-out.ass > /tmp/gui-save.json 2>&1
check "gui: save-as writes the edit" "grep -q 'PACKAGED GUI EDIT' /tmp/gui-out.ass"

kill -TERM $gui_pid 2>/dev/null
i=0
while kill -0 $gui_pid 2>/dev/null && [ $i -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
if kill -0 $gui_pid 2>/dev/null; then
    kill -KILL $gui_pid 2>/dev/null
    wait $gui_pid 2>/dev/null
    gui_status=hung
else
    wait $gui_pid
    gui_status=$?
fi
check "gui: clean shutdown (exit $gui_status)" "[ '$gui_status' = 0 ]"
check "gui: no criticals on shutdown" \
    "! grep -qiE 'CRITICAL \*\*|GLib-GIO-ERROR|leaked \[addr' /tmp/gui.log"
bubblesub-cli sessions > /tmp/gui-sessions.json 2>&1
check "gui: the session is gone with the editor" \
    "! grep -q '\"name\":\"gui\"' /tmp/gui-sessions.json"

echo
echo "== video preview =="
if [ -f /data/sample.mkv ]; then
    env XDG_CONFIG_HOME="$gui_cfg" XDG_CACHE_HOME=/tmp/cache-video \
        /usr/bin/bubblesub /data/demo-video.ass > /tmp/video.log 2>&1 &
    video_pid=$!
    sleep 7
    click_at 700 544
    luma=0
    tries=0
    while [ $tries -lt 6 ]; do
        screenshot /data/video.png
        luma=$(convert /data/video.png -crop 560x330+48+80 +repage -colorspace Gray -format '%[fx:mean]' info:)
        gt "$luma" 0.15 && break
        sleep 1
        tries=$((tries + 1))
    done
    kill -TERM $video_pid 2>/dev/null
    i=0
    while kill -0 $video_pid 2>/dev/null && [ $i -lt 50 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if kill -0 $video_pid 2>/dev/null; then
        kill -KILL $video_pid 2>/dev/null
        wait $video_pid 2>/dev/null
        video_status=hung
    else
        wait $video_pid
        video_status=$?
    fi
    check "video: the preview shows the frame (mean brightness $luma)" "gt $luma 0.15"
    check "video: uses the software GL path" "grep -q 'software OpenGL (llvmpipe' /tmp/video.log"
    check "video: no mpv/FFmpeg load errors" \
        "! grep -qiE 'cannot open shared object|undefined symbol|mpv_create failed|cannot create the' /tmp/video.log"
    check "video: clean shutdown (exit $video_status)" "[ '$video_status' = 0 ]"
else
    echo "SKIP  no /data/sample.mkv"
fi

kill $xvfb 2>/dev/null

echo
echo "== purge =="
purge_status=0
DEBIAN_FRONTEND=noninteractive apt-get purge -y bubblesub > /tmp/purge.log 2>&1 || purge_status=$?
check "apt-get purge succeeds (exit $purge_status)" "[ $purge_status -eq 0 ]"
check "the package is gone" "! dpkg-query -W bubblesub >/dev/null 2>&1"
for path in /usr/bin/bubblesub /usr/bin/bubblesub-cli \
    /usr/share/applications/bubblesub.desktop \
    /usr/share/icons/hicolor/256x256/apps/bubblesub.png \
    /usr/share/doc/bubblesub /usr/share/bubblesub/skill/bubblesub-cli/SKILL.md; do
    check "purge removed $path" "[ ! -e '$path' ]"
done
check "dpkg database is consistent" "[ -z \"\$(dpkg --audit)\" ]"

echo
if [ $fail -eq 0 ]; then echo "RESULT: all checks passed"; else echo "RESULT: FAILURES"; fi
exit $fail
