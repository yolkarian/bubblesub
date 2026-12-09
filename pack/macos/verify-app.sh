#!/bin/bash
# Checks a bubblesub.app built by pack/macos/build-app.sh:
#   1. every binary in the bundle loads only the system's libraries and
#      bundled ones, and searches no directory outside the bundle,
#   2. the signatures hold,
#   3. with the Homebrew prefix, /usr/local and /opt/local unreadable (a Mac
#      without Homebrew or MacPorts), the bundled bubblesub-cli drives a
#      headless session on a generated video -- media, libass, audio, the
#      AppleSpell provider, saving -- and the editor starts, serves
#      bubblesub-cli as the session "gui" and quits on SIGTERM with a clean log.
#
#   pack/macos/verify-app.sh path/to/bubblesub.app
#
# Needs ffmpeg for the test video. The editor opens a window for a few
# seconds.
set -euo pipefail

app=$(cd -- "${1:?usage: verify-app.sh path/to/bubblesub.app}" && pwd)
lib=$app/Contents/Resources/lib
cli=$app/Contents/MacOS/bubblesub-cli
editor=$app/Contents/MacOS/bubblesub
work=$(mktemp -d)
gui_pid=
cleanup() {
    [[ -n $gui_pid ]] && kill "$gui_pid" 2> /dev/null
    rm -rf "$work"
}
trap cleanup EXIT

failed=0
# check DESCRIPTION COMMAND [FILE]: FILE is shown when the check fails.
check() {
    if eval "$2"; then
        echo "ok   $1"
    else
        echo "FAIL $1"
        [[ -n ${3:-} && -f ${3:-} ]] && head -c 800 "$3" && echo
        failed=1
    fi
}

# cli NAME ARGS...: bubblesub-cli's answer goes to $work/NAME.json, which the
# checks read; a failing command is a failed check, not the end of the run.
cli() {
    local name=$1
    shift
    "$cli" "$@" > "$work/$name.json" 2>&1 || true
}

# ------------------------------------------------------------ load commands
echo "== load commands =="
while IFS= read -r -d '' f; do
    file -b "$f" | grep -q '^Mach-O' || continue
    otool -L "$f" | sed -n 's/^[[:space:]]*\(.*\) (compatibility version.*/\1/p' |
        while read -r dep; do
            case $dep in
                /System/* | /usr/lib/*) ;;
                @rpath/*) [[ -e $lib/${dep#@rpath/} ]] || echo "$f: $dep" ;;
                *) echo "$f: $dep" ;;
            esac
        done
    otool -l "$f" | awk '$1 == "cmd" && $2 == "LC_RPATH" { getline; getline; print $2 }' |
        while read -r rpath; do
            case $rpath in @executable_path/* | @loader_path | @loader_path/*) ;; *) echo "$f: rpath $rpath" ;; esac
        done
done < <(find "$app" -type f -print0) > "$work/outside.txt"
check "every binary loads only system and bundled libraries" "[ ! -s $work/outside.txt ]"
head -5 "$work/outside.txt"
check "the signatures hold" "codesign --verify --deep --strict '$app' 2> $work/codesign.txt"
head -5 "$work/codesign.txt"

# ---------------------------------------------------------------- test data
ffmpeg -loglevel error -f lavfi -i testsrc2=size=640x360:rate=25:duration=10 \
    -f lavfi -i sine=frequency=440:duration=10 \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest -y "$work/sample.mkv"
cat > "$work/demo.ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 640
PlayResY: 360
Video File: sample.mkv
Audio File: sample.mkv

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Helvetica,32,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,Hello from bubblesub
Dialogue: 0,0:00:04.50,0:00:07.50,Default,,0,0,0,,字幕测试 日本語テスト 한국어
Dialogue: 0,0:00:08.00,0:00:10.00,Default,translator,0,0,0,,A sentense with a speling mistake
ASS

# ------------------------------------------------------------- without brew
deny=""
for dir in ${HOMEBREW_PREFIX:-$(brew --prefix 2> /dev/null || true)} /usr/local /opt/local; do
    [[ -d $dir ]] && deny+=" (subpath \"$(realpath "$dir")\")"
done
profile="(version 1) (allow default)${deny:+ (deny file-read*$deny)}"
echo "sandbox: $profile"
sandboxed() { sandbox-exec -p "$profile" "$@"; }

export XDG_CONFIG_HOME=$work/config XDG_CACHE_HOME=$work/cache
# A session directory of its own, so an editor the user runs is not in the way.
export XDG_RUNTIME_DIR=$work/run
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

echo "== bubblesub-cli: headless session =="
sandboxed "$cli" version > "$work/version.json" 2>&1 || true
check "version answers" "grep -q '\"protocol\":1' $work/version.json" "$work/version.json"
sandboxed "$cli" start --name verify "$work/demo.ass" > "$work/start.json" 2>&1 || true
check "start opens a headless session" "grep -q '\"ok\":true' $work/start.json" "$work/start.json"
cli media -S verify --timeout 60 wait media-ready
check "the session loads the video and the audio" "grep -q '\"video\":\"ready\",\"audio\":\"ready\"' $work/media.json" "$work/media.json"
cli list -S verify sub-list --fields index,text
check "sub-list returns the three lines" "grep -q '\"total\":3' $work/list.json" "$work/list.json"
cli shot -S verify save-screenshot --pts 2000 -i -p "$work/shot.png"
check "save-screenshot writes a 640x360 frame with the subtitle" "grep -q '\"width\":640' $work/shot.json && [ -s $work/shot.png ]" "$work/shot.json"
cli levels -S verify audio-levels --from 0 --to 2000 --step 1000
check "audio-levels hears the test tone" "grep -q '\"rms\":-[0-9]' $work/levels.json && ! grep -q '\"rms\":-100' $work/levels.json" "$work/levels.json"
cli spell -S verify spell-list --language en_US
check "spell-list finds the misspelt words (aspell, English)" "grep -q '\"word\":\"sentense\"' $work/spell.json && grep -q '\"word\":\"speling\"' $work/spell.json" "$work/spell.json"
# AppleSpell identifies the language of each word itself, so which words it
# flags varies; without the provider the command fails ("Dictionary de not
# installed").
cli spell-de -S verify spell-list --language de
check "spell-list checks German (AppleSpell)" "grep -q '\"ok\":true.*\"language\":\"de\"' $work/spell-de.json" "$work/spell-de.json"
cli set -S verify sub-set -t 2 --text 'Edited by bubblesub-cli'
cli save -S verify save-as -p "$work/out.ass"
check "save-as writes the edit" "grep -q 'Edited by bubblesub-cli' $work/out.ass" "$work/save.json"
cli stop -S verify stop
check "stop ends the session" "grep -q '\"ok\":true' $work/stop.json" "$work/stop.json"

echo "== the editor =="
# sandbox-exec execs the editor, so $! is the editor itself (a function in the
# background would be a subshell).
sandbox-exec -p "$profile" "$editor" "$work/demo.ass" > "$work/gui.log" 2>&1 &
gui_pid=$!
for _ in $(seq 1 100); do
    "$cli" sessions 2> /dev/null | grep -q '"name":"gui"' && break
    sleep 0.2
done
cli sessions sessions
check "the editor starts and serves the session gui" "grep -q '\"name\":\"gui\"' $work/sessions.json" "$work/sessions.json"
# The session is up before the file is open; media-ready answers "none"
# until the file names its video.
for _ in $(seq 1 30); do
    cli gui-media -S gui --timeout 10 wait media-ready
    grep -q '"video":"none"' "$work/gui-media.json" || break
    sleep 0.5
done
check "the editor loads the video and the audio" "grep -q '\"video\":\"ready\",\"audio\":\"ready\"' $work/gui-media.json" "$work/gui-media.json"
cli gui-set -S gui sub-set -t 1 --text 'LIVE FROM BUBBLESUB-CLI'
check "sub-set reaches the editor" "grep -q '\"ok\":true' $work/gui-set.json" "$work/gui-set.json"
sleep 1
kill -TERM "$gui_pid"
status=0
wait "$gui_pid" 2> /dev/null || status=$?
gui_pid=
check "the editor quits on SIGTERM (exit $status)" "[ $status -eq 0 ]"
# GTK's macOS backend now and then reports frame timings for a frame its
# clock skipped, with or without the bundle.
grep -E 'CRITICAL|WARNING|ERROR|rror loading|annot load|ailed to' "$work/gui.log" |
    grep -v -e 'gdk_frame_timings_presented() called on skipped frame' > "$work/gui-problems.txt" || true
check "the editor's log is clean" "[ ! -s $work/gui-problems.txt ]" "$work/gui-problems.txt"

if ((failed)); then
    echo "verify-app: FAILED"
    exit 1
fi
echo "verify-app: all checks passed"
