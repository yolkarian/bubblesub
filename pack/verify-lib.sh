# Helpers shared by verify.sh (the X11 hosts) and verify-wayland.sh. Sourced,
# not run. Mount points of both: /bundle (the unpacked tree, read-only),
# /data (demo.ass, demo-video.ass, sample.mkv and the screenshots) and /pack
# (this directory).
#
# The host script defines these before it calls a scenario:
#   screenshot FILE    capture the whole screen into FILE
#   click_at X Y [B]   click at human speed (button B, default the right one)
#   press_escape       close whatever popup is open
#   editor_ready       wait until the editor just started has its window
# and may set EDITOR_ENV to extra `env` assignments for the editor.
#
# The launcher is the supported entry point: it sets LD_LIBRARY_PATH and the
# module search paths, so `bin/bubblesub` is never run directly here.

fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

# ---------------------------------------------------------------- static checks

bundle_checks() {
    echo "== bundle ($HOST_KIND host) =="
    if [ -n "${VERSION:-}" ]; then
        check "VERSION file says $VERSION" "[ \"$(cat /bundle/VERSION)\" = \"$VERSION\" ]"
    fi
    check "launcher is executable" "[ -x /bundle/bubblesub ]"
    check "editor binary is executable" "[ -x /bundle/bin/bubblesub ]"
    check "the icon theme is SVG, so GTK can recolour it" \
        "[ -n \"$(find /bundle/share/icons/Adwaita/symbolic -name '*-symbolic.svg' -print -quit 2>/dev/null)\" ]"
    check "the SVG loader is shipped and registered" \
        "[ -f /bundle/lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so ] && \
         grep -q 'libpixbufloader-svg' /bundle/share/gdk-pixbuf/loaders.cache.in"
    check "the MIME database is shipped" "[ -s /bundle/share/mime/mime.cache ]"
}

host_checks() {
    echo
    echo "== the host =="
    if [ "$HOST_KIND" = wayland ]; then
        # sway brings shared-mime-info along and wayvnc FFmpeg's libraries
        # (libavcodec, libass, libplacebo), so this host is not bare. The X11
        # hosts are where it is checked that the bundle carries its own.
        echo "SKIP  the host's libraries and MIME database (checked on the X11 hosts)"
        return
    fi
    leaked=""
    for lib in libgtk-4.so.1 libmpv.so.2 libffms2.so.5 libass.so.9 libplacebo.so.338 libavcodec.so.60; do
        ldconfig -p | grep -q "$lib" && leaked="$leaked $lib"
    done
    check "no GTK/mpv/ffms2/libass/FFmpeg on the host" "[ -z '$leaked' ]"
    [ -n "$leaked" ] && echo "      host has:$leaked"
    case $HOST_KIND in
        bare)
            check "no MIME database on the host (the bundle's own is what works)" \
                "[ ! -e /usr/share/mime/mime.cache ]"
            check "no icon theme on the host" "[ ! -d /usr/share/icons/Adwaita ] && [ ! -d /usr/share/icons/Yaru ]" ;;
        desktop)
            check "MIME database on the host" "[ -s /usr/share/mime/mime.cache ]"
            check "Yaru icon theme on the host" "[ -d /usr/share/icons/Yaru ]" ;;
    esac
}

command_line_checks() {
    echo
    echo "== command line =="
    /bundle/bubblesub --help > /tmp/help.txt 2>&1
    help_status=$?
    check "--help exits 0" "[ $help_status -eq 0 ]"
    check "--help prints the usage line" "grep -q '^usage: bubblesub' /tmp/help.txt"
    check "--help lists --no-config" "grep -q -- --no-config /tmp/help.txt"

    # With no display at all GTK must fail with a warning, not a loader error:
    # proof that the launcher resolved every bundled library.
    env -u DISPLAY -u WAYLAND_DISPLAY /bundle/bubblesub --no-config > /tmp/nodisplay.txt 2>&1
    check "reaches GTK without a display (all libraries resolved)" \
        "grep -qi 'failed to open display' /tmp/nodisplay.txt && \
         ! grep -qiE 'cannot open shared object|error while loading shared|undefined symbol' /tmp/nodisplay.txt"
}

# ------------------------------------------------------------ screenshot probes

# The darkest or brightest pixel over the glyphs of toolbar buttons 2-4, the
# column of icons left of the video preview (the separator above them stays
# outside the crop). A symbolic icon takes the button's foreground colour, so
# it has to be light on the dark theme and dark on the light one; an icon that
# stays one colour, or does not load at all, fails one of the two.
toolbar_luma() { # screenshot, minima|maxima
    convert "$1" -crop 34x100+8+80 +repage -colorspace Gray -format "%[fx:$2]" info:
}

# A checksum of each of the eight toolbar buttons' glyphs, top to bottom. An icon
# GTK cannot load is drawn as the same "image missing" placeholder on every
# button, which neither a log line nor the brightness check above notices, so
# the eight glyphs have to be pairwise different. The rows are the buttons'
# centres in the 1600x1000 screen with the bundled fonts, where the light and
# the dark theme space the column differently; if the layout moves the crops
# land on the background, come out identical and fail loudly.
glyph_sums() { # screenshot, light|dark
    case $2 in
        dark)  rows="58 95 129 163 197 231 265 299" ;;
        light) rows="49 88 124 160 196 231 267 303" ;;
    esac
    for y in $rows; do
        convert "$1" -crop 20x20+15+$((y - 10)) +repage -depth 8 rgb:- | md5sum | cut -d' ' -f1
    done
}

# changed_pixels BEFORE AFTER X: how many pixels differ between two
# screenshots in the 300x700 strip that starts at column X and runs from row
# 300 to the bottom of the screen. A context menu opens with its left edge at
# the pointer and is 160-280 px wide and 400-480 px tall, so a popup changes
# 75 000-120 000 pixels of the strip; an idle editor changes none.
changed_pixels() {
    convert "$1" -crop "300x700+$3+300" +repage /tmp/strip-a.png
    convert "$2" -crop "300x700+$3+300" +repage /tmp/strip-b.png
    compare -metric AE -fuzz 2% /tmp/strip-a.png /tmp/strip-b.png null: 2>&1 | awk '{ print int($1) }'
}

# selected_rows SCREENSHOT: one digit per row of the three-line demo file, 1
# for a row painted in the selection colour. The probe sits in the padding of
# the number column, clear of the text and of any popup.
selected_rows() {
    rows=
    for y in 544 578 612; do
        v=$(convert "$1" -crop 1x1+12+$y +repage -format '%[fx:b-r]' info:)
        if gt "$v" 0.3; then rows="${rows}1"; else rows="${rows}0"; fi
    done
    echo "$rows"
}

# video_luma SCREENSHOT: the mean brightness (0-1) of the video preview in the
# dark theme's layout. The test pattern averages 0.49; an empty preview is 0.
video_luma() {
    convert "$1" -crop 560x330+48+80 +repage -colorspace Gray -format '%[fx:mean]' info:
}

# -------------------------------------------------------------- running the editor

# editor_start NAME THEME [ICON_THEME] [FILE]: starts the editor with a fresh
# configuration (the app theme, and the icon theme the way a desktop selects
# it, through GTK's settings) and waits for its window. Leaves the log in
# /tmp/NAME.log and the process id in `pid`. FILE is a new document if empty.
editor_start() {
    name=$1 theme=$2 icons=${3:-} file=${4:-}
    cfg=/tmp/cfg-$name
    mkdir -p "$cfg/bubblesub" "$cfg/gtk-4.0"
    printf 'gui:\n    current_theme: "%s"\n' "$theme" > "$cfg/bubblesub/options.yaml"
    {
        echo "[Settings]"
        [ -n "$icons" ] && echo "gtk-icon-theme-name=$icons"
    } > "$cfg/gtk-4.0/settings.ini"
    env ${EDITOR_ENV:-} XDG_CONFIG_HOME="$cfg" XDG_CACHE_HOME="/tmp/cache-$name" \
        /bundle/bubblesub $file > "/tmp/$name.log" 2>&1 &
    pid=$!
    editor_ready
}

# editor_stop: SIGTERM, then SIGKILL after 5 s. Sets `exit_status` (the exit
# code, or "hung").
editor_stop() {
    exit_status=
    kill -TERM $pid 2>/dev/null
    i=0
    while kill -0 $pid 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    if kill -0 $pid 2>/dev/null; then
        kill -KILL $pid
        wait $pid 2>/dev/null
        exit_status=hung
        return
    fi
    wait $pid
    exit_status=$?
}

# scenario NAME THEME [ICON_THEME]: the editor on demo.ass, screenshotted into
# /data/NAME.png, then stopped. Sets `alive` and `exit_status`.
scenario() {
    editor_start "$1" "$2" "${3:-}" /data/demo.ass
    alive=0
    if kill -0 $pid 2>/dev/null; then
        alive=1
        screenshot "/data/$1.png"
    fi
    editor_stop
}

# expect NAME light|dark: what scenario NAME has to have produced.
expect() {
    name=$1 tone=$2
    check "$name: alive after the start-up" "[ $alive -eq 1 ]"
    check "$name: clean shutdown (exit $exit_status)" "[ \"$exit_status\" = 0 ]"
    check "$name: no loader or GLib criticals" \
        "! grep -qiE 'cannot open shared object|undefined symbol|CRITICAL \*\*|GLib-GIO-ERROR' /tmp/$name.log"
    check "$name: no icon failed to load" "! grep -q 'Failed to load icon' /tmp/$name.log"
    check "$name: opened /data/demo.ass" "grep -q 'opened /data/demo.ass' /tmp/$name.log"
    check "$name: screenshot rendered" "[ -s /data/$name.png ]"
    [ -s "/data/$name.png" ] || return
    same=$(glyph_sums "/data/$name.png" "$tone" | sort | uniq -d | wc -l)
    check "$name: the eight toolbar icons are all different (none is a placeholder)" "[ $same -eq 0 ]"
    if [ "$tone" = dark ]; then
        v=$(toolbar_luma "/data/$name.png" maxima)
        check "$name: toolbar icons are light on the dark theme (brightest pixel $v)" "gt $v 0.7"
    else
        v=$(toolbar_luma "/data/$name.png" minima)
        check "$name: toolbar icons are dark on the light theme (darkest pixel $v)" "lt $v 0.3"
    fi
}

# rightclick NAME LABEL X Y: right-clicks, screenshots into /data/NAME-LABEL.png
# (`last_shot`), closes the popup and sets `changed`, the pixels the popup
# changed against the idle screenshot /data/NAME-idle.png.
rightclick() {
    click_at "$3" "$4" 3
    last_shot=/data/$1-$2.png
    screenshot "$last_shot"
    press_escape
    changed=$(changed_pixels "/data/$1-idle.png" "$last_shot" "$3")
}

context_menu_checks() {
    # A new empty document is what a first launch shows: no rows, so no cell to
    # right-click, and the editor panel disabled. The subtitles menu has to open
    # in the empty grid all the same, as it did in the Qt original, whose menu
    # was bound to the whole viewport. The column headers keep their own menu;
    # the video preview has none (a right drag pans it). Clicking it still moves
    # the keyboard focus there, so a few pixels change where the grid header's
    # focus outline was (about 140 on a Wayland compositor, where the window has
    # the focus from the start); a popup changes more than 75 000.
    editor_start ctx-empty dark
    check "ctx-empty: alive after the start-up" "kill -0 $pid 2>/dev/null"
    screenshot /data/ctx-empty-idle.png
    rightclick ctx-empty video 240 240
    check "empty document: right click on the video preview opens no menu ($changed px)" "lt $changed 2000"
    rightclick ctx-empty grid 700 700
    check "empty document: right click in the grid opens the subtitles menu ($changed px)" "gt $changed 30000"
    rightclick ctx-empty header 600 512
    check "empty document: right click on a column header opens the column menu ($changed px)" "gt $changed 30000"
    editor_stop
    check "ctx-empty: clean shutdown (exit $exit_status)" "[ \"$exit_status\" = 0 ]"

    # With rows, the right click selects the row under the pointer first (as a
    # QTableView does) and opens the menu there; the empty space below the rows
    # opens it without touching the selection.
    editor_start ctx-rows dark "" /data/demo.ass
    check "ctx-rows: alive after the start-up" "kill -0 $pid 2>/dev/null"
    screenshot /data/ctx-rows-idle.png
    check "demo: no row is selected to begin with" "[ \"$(selected_rows /data/ctx-rows-idle.png)\" = 000 ]"
    rightclick ctx-rows row2 700 578
    check "right click on an unselected row opens the menu ($changed px)" "gt $changed 30000"
    check "right click on an unselected row selects it" "[ \"$(selected_rows $last_shot)\" = 010 ]"
    rightclick ctx-rows row3 700 612
    check "right click on another row moves the selection to it" "[ \"$(selected_rows $last_shot)\" = 001 ]"
    rightclick ctx-rows below 700 800
    check "right click in the empty space below the rows opens the menu ($changed px)" "gt $changed 30000"
    check "right click in the empty space leaves the selection alone" "[ \"$(selected_rows $last_shot)\" = 001 ]"
    editor_stop
    check "ctx-rows: clean shutdown (exit $exit_status)" "[ \"$exit_status\" = 0 ]"
}

# video_checks NAME: the editor on demo-video.ass, which remembers sample.mkv.
# Selecting the first subtitle moves the playhead to it; the preview then has
# to show the frame. A GL area that renders nothing stays black, so this is
# what notices a broken GL platform, which no log line does.
#
# The hosts only have software GL, and Mesa's llvmpipe renders the video black
# on about every other start -- X11 and Wayland, GLX and EGL alike. The
# framebuffer is already black when mpv returns from drawing into it, and it
# stays black for the whole run; nothing in the editor or in the display
# protocol is involved. Mesa's reference rasterizer, softpipe, mostly avoids
# it, so this check runs on that -- same GL platform, same bundled libraries --
# and starts the editor up to three times: one frame is enough, and a platform
# that never renders fails all three.
video_checks() {
    name=$1
    saved_env=${EDITOR_ENV:-}
    EDITOR_ENV="$saved_env GALLIUM_DRIVER=softpipe"
    attempt=1
    while :; do
        editor_start "$name" dark "" /data/demo-video.ass
        luma=0
        if kill -0 $pid 2> /dev/null; then
            click_at 700 544 1
            tries=0
            while [ $tries -lt 6 ]; do
                screenshot "/data/$name.png"
                luma=$(video_luma "/data/$name.png")
                gt "$luma" 0.15 && break
                sleep 1
                tries=$((tries + 1))
            done
        fi
        editor_stop
        gt "$luma" 0.15 && break
        [ $attempt -ge 3 ] && break
        attempt=$((attempt + 1))
    done
    EDITOR_ENV=$saved_env
    check "$name: the video preview shows the frame (start $attempt of 3, mean brightness $luma)" "gt $luma 0.15"
    check "$name: no mpv/FFmpeg load errors" \
        "! grep -qiE 'cannot open shared object|undefined symbol|mpv_create failed|cannot create the' /tmp/$name.log"
    check "$name: clean shutdown (exit $exit_status)" "[ \"$exit_status\" = 0 ]"
}

# ---------------------------------------------------------------- bubblesub-cli

cli=/bundle/bubblesub-cli

# cli_headless_checks: a headless session that bubblesub-cli starts on the demo
# file with its video. Needs no display, so it runs on every host.
cli_headless_checks() {
    echo
    echo "== bubblesub-cli: headless session =="
    check "bubblesub-cli is a static executable" "[ -x $cli ] && ldd $cli 2>&1 | grep -q 'not a dynamic executable'"
    $cli version > /tmp/cli-version.json 2>&1
    check "version answers" "grep -q '\"protocol\":1' /tmp/cli-version.json"
    $cli skill > /tmp/cli-skill.md 2>&1
    check "the skill it prints is the shipped SKILL.md" \
        "cmp -s /tmp/cli-skill.md /bundle/share/bubblesub/skill/bubblesub-cli/SKILL.md"

    env XDG_CONFIG_HOME=/tmp/cfg-cli XDG_CACHE_HOME=/tmp/cache-cli \
        $cli start --name verify /data/demo-video.ass > /tmp/cli-start.json 2>&1
    check "start opens a headless session" "grep -q '\"ok\":true' /tmp/cli-start.json"
    $cli -S verify --timeout 60 wait media-ready > /tmp/cli-media.json 2>&1
    check "the session loads the video and the audio" "grep -q '\"video\":\"ready\",\"audio\":\"ready\"' /tmp/cli-media.json"
    $cli -S verify sub-list --fields index,text > /tmp/cli-list.json 2>&1
    check "sub-list returns the three lines" "grep -q '\"total\":3' /tmp/cli-list.json"
    $cli -S verify sub-set -t 2 --text 'Edited by bubblesub-cli' > /tmp/cli-set.json 2>&1
    check "sub-set changes line 2" "grep -q '\"modified\":\\[2\\]' /tmp/cli-set.json"
    $cli -S verify save-screenshot --pts 2000 -i -p /tmp/cli-shot.png > /tmp/cli-shot.json 2>&1
    check "save-screenshot writes a 640x360 frame" "grep -q '\"width\":640' /tmp/cli-shot.json && [ -s /tmp/cli-shot.png ]"
    $cli -S verify audio-levels --from 0 --to 2000 --step 1000 > /tmp/cli-levels.json 2>&1
    check "audio-levels hears the test tone" "grep -q '\"rms\":-[0-9]' /tmp/cli-levels.json && ! grep -q '\"rms\":-100' /tmp/cli-levels.json"
    $cli -S verify save-as -p /tmp/cli-out.ass > /tmp/cli-save.json 2>&1
    check "save-as writes the edit" "grep -q 'Edited by bubblesub-cli' /tmp/cli-out.ass"
    $cli -S verify stop > /tmp/cli-stop.json 2>&1
    stop_status=$?
    check "stop quits the session (exit $stop_status)" "[ $stop_status -eq 0 ]"
    $cli sessions > /tmp/cli-sessions.json 2>&1
    check "no session is left behind" "grep -q '\"sessions\":\\[\\]' /tmp/cli-sessions.json"
}

# row_pixels BEFORE AFTER Y: changed pixels of the text column of the grid row
# at height Y (the rows of demo.ass on the dark theme are at 544, 578, 612).
row_pixels() {
    convert "$1" -crop "500x24+470+$(($3 - 12))" +repage /tmp/row-a.png
    convert "$2" -crop "500x24+470+$(($3 - 12))" +repage /tmp/row-b.png
    compare -metric AE -fuzz 2% /tmp/row-a.png /tmp/row-b.png null: 2>&1 | awk '{ print int($1) }'
}

# cli_gui_checks: the GUI serves bubblesub-cli; an edit shows up in the grid
# at once, and the session goes away with the editor.
cli_gui_checks() {
    echo
    echo "== bubblesub-cli: the running GUI =="
    editor_start cli-gui dark "" /data/demo.ass
    i=0
    while ! $cli sessions 2>/dev/null | grep -q '"name":"gui"' && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
    check "the GUI registers the session gui" "$cli sessions | grep -q '\"name\":\"gui\"'"
    screenshot /data/cli-gui-before.png
    $cli -S gui sub-set -t 1 --text 'LIVE FROM BUBBLESUB-CLI' > /tmp/cli-gui-set.json 2>&1
    sleep 1.5
    screenshot /data/cli-gui-after.png
    check "sub-set reaches the GUI" "grep -q '\"ok\":true' /tmp/cli-gui-set.json"
    edited=$(row_pixels /data/cli-gui-before.png /data/cli-gui-after.png 544)
    untouched=$(row_pixels /data/cli-gui-before.png /data/cli-gui-after.png 612)
    check "the grid shows the edit at once ($edited px changed in line 1, $untouched in line 3)" \
        "gt $edited 200 && lt $untouched 50"
    $cli -S gui manage-styles > /tmp/cli-gui-dialog.json 2>&1
    check "a dialog command asks for --interactive" "grep -q '\"code\":\"interactive_only\"' /tmp/cli-gui-dialog.json"
    editor_stop
    check "cli-gui: clean shutdown (exit $exit_status)" "[ \"$exit_status\" = 0 ]"
    check "the session is gone with the editor" "! $cli sessions | grep -q '\"name\":\"gui\"'"
}

finish() {
    echo
    if [ $fail -eq 0 ]; then echo "RESULT: all checks passed"; else echo "RESULT: FAILURES"; fi
    exit $fail
}
