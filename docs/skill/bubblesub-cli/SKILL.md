---
name: bubblesub-cli
description: Edit ASS subtitles with bubblesub from the shell — list and change lines, timing to the speech (speech detection and pictures of the audio), per-line notes, styles and script info, find and replace, spell check, video frames, typesetting and effects with ASS tags — in a headless session or in the bubblesub GUI a person is using. Use for .ass subtitle work, including subtitling a video from a transcript, when bubblesub-cli is available.
---

# bubblesub-cli

`bubblesub-cli` drives bubblesub, an ASS subtitle editor. A **session** is a running bubblesub:
a headless one you start yourself, or the GUI a person works in (the GUI accepts the CLI unless
it was started with `--no-control`). Every editor command — the ones behind the GUI's menus and
hotkeys — is a CLI verb; the session runs it like a menu click and answers with one JSON object.

## Quick start

```sh
bubblesub-cli start ep01.ass                 # headless session; prints its name
bubblesub-cli sub-list --limit 20            # the first 20 lines
bubblesub-cli sub-set -t 3 --text 'Hello'    # change line 3
bubblesub-cli save                           # write ep01.ass
bubblesub-cli stop                           # quit the session
```

With one session running, every command goes to it; otherwise choose with `-S NAME` or
`BUBBLESUB_SESSION=NAME` (`bubblesub-cli sessions` lists them; a person's GUI is usually `gui`).
The client's options (`-S`, `--dry-run`, `--unsaved`, …) go **before** the command, the
command's own arguments after it. A headless session reads the bubblesub configuration but
never writes it.

## Responses

stdout is one JSON object (text on a terminal; `--format json` forces JSON, `--pretty` indents):

```json
{"ok":true,"command":"sub-set","rev":7,"changes":{"rev_before":6,"events":{"inserted":[],"modified":[3],"removed":[]}}}
```

- `rev` counts the changes of the document. `changes` says what the command changed: line
  numbers after the change (`removed`: before it), `styles`, `info`, and `selection` when the
  selection moved. `--diff` adds the changed lines before and after; `--quiet` drops `changes`
  and `log`.
- Queries answer in `result`, e.g. `sub-list` →
  `{"total":312,"offset":0,"count":200,"next_offset":200,"events":[{"index":1,"start":1000,…}]}`.
- `log` has the messages the command logged.
- A failure is `{"ok":false,"error":{"code":…,"message":…,"hint":…}}` with an exit status:

| exit | `error.code` | meaning |
|---|---|---|
| 1 | `command_error`, `internal` | the command failed (bad value, nothing matched, …) |
| 2 | `usage`, `unknown_command` | wrong arguments; `error.usage` shows the right ones |
| 3 | `unavailable`, `canceled` | not possible now (no video loaded, nothing to change, …) |
| 4 | `needs_input`, `interactive_only` | it would need a dialog: pass the value as an argument, or use the command `hint` names |
| 5 | `conflict`, `unsaved_changes` | the document changed since `--if-rev`, or unsaved changes would be lost |
| 6 | `no_session`, `ambiguous_session`, `connection` | no single session to talk to |
| 7 | `timeout`, `busy` | no answer in time (a dialog may be open in the GUI); `--timeout SECONDS` |

## Lines and times

- Lines are numbered from 1, like the grid. `-t/--target` takes `3`, `1,4`, `2..5`, `all`,
  `none`, `selected`, `first`, `last`, `one-above`, `one-below`, `at=TIME` (the lines shown at
  TIME), `nearest=TIME` (the line closest to TIME), `with-note` (every line with a note) and
  `note-above`, `note-below` (the closest line with a note above or below the selection).
  Editing commands default to `selected`; `sub-list`, `sub-find` and `sub-replace` to `all`.
- Times print as integer milliseconds (`--time clock` prints `00:01:23.450`). Time arguments
  take a bare number (milliseconds), `250ms`, `1.5s`, `2m3s`, `1:23.450`, a frame `12f`, offsets
  `+500ms` or `-2f`, and anchors: `cf`, `pf`, `nf` (current, previous, next frame), `pkf`, `nkf`
  (keyframes), `s3.s`, `s3.e` (start and end of line 3), `cs.s`, `ps.e`, `ns.s` (the selected,
  previous and next line), `a.s`, `a.e` (audio selection), `av.s`, `av.e` (audio view), `min`,
  `max` and `dsd` (default duration). They combine: `s3.e+500ms`. A negative
  time with a unit must be attached with `=` (`--by=-250ms`, `-s=-2f`), because
  argparse reads `-250ms` as an option; bare negative integers (`--by -250`)
  work as values.
- With a video loaded, edited times snap to its frames unless `--no-align`.

## Editing safely

- Every command is one undo step (`undo`, `redo`); a `batch` is one step altogether.
- `--if-rev REV` runs only if the document is still at the `rev` you read (else `conflict`).
- `--dry-run [--diff]` reports what an edit would change and changes nothing.
- `open`, `new`, `reopen` and `stop` refuse to drop unsaved changes (`unsaved_changes`) unless
  you pass `--unsaved save` or `--unsaved discard`.
- `sub-set --text` replaces `{text}`, `{note}`, `{actor}` and `{style}` with the old values
  (`{{` and `}}` for braces); `--literal` takes the text as it is, simpler for ASS tags like
  `{\i1}`. Relative paths are relative to your working directory.

```sh
bubblesub-cli batch <<'EOF'
sub-shift -t 10..9999 --by 250
sub-set -t 12 --literal --text '{\an8}SIGN'
["sub-insert", "--at", "61000", "--duration", "1500", "--text", "New line"]
EOF
```

Each batch line is a command line or a JSON array of arguments (`#` starts a comment). A
failure rolls the whole batch back (`--no-atomic` keeps what ran); a typo stops it before
anything runs.

## Next to a person (GUI session)

- Changes appear in the GUI at once and the person can undo them with Ctrl+Z. Read `rev`
  (or use `--if-rev`) before building on what you read earlier.
- `--reveal` selects the lines you changed, so the grid scrolls to them without moving keyboard focus
  away from the widget or window you are working in. Normal CLI commands never raise or focus the
  bubblesub window; only `focus-widget` and interactive dialogs (`--interactive`) change focus.
- Dialog commands (`manage-styles`, `file-properties`, `spell-check`, `search`, …) answer
  `interactive_only` with the scriptable alternative in `hint`. `--interactive` opens the
  dialog for the person and waits until it is closed.
- While a dialog is open in the GUI, requests wait (and may end in `timeout`).
- `watch [subs selection playback media log session]` prints one JSON line per change;
  `wait subs-changed` blocks until the next edit.

## Notes

Every line has a note next to its text: the GUI shows it in the grid's Note column and in the
note editor, players never show it (the .ass file keeps it as `{NOTE:…}` at the end of the
line's text). Notes are where you and a person leave each other remarks on a line.

- Read: `sub-list -t with-note --fields index,start,end,text,note`; search:
  `sub-find --field note PATTERN` (`sub-replace --field note` changes them).
- Write: `sub-set -t 12 --literal --note 'Sato or Satou?'` (`--literal` keeps braces as they
  are); `sub-insert … --note TEXT` gives a new line its note. `\N` breaks a note like a text.
- Remove: `sub-set -t 12 --note ''`; all of them: `sub-set -t with-note --note ''`.
- Keep the original when translating: `sub-set -t 12 --note '{text}' --text 'Bonjour'`.
- A person in the GUI steps through the lines with notes with Alt+N and Alt+Shift+N (Edit →
  Select next/previous subtitle with a note) and writes the note of the selected line after
  Alt+Shift+D (Ctrl+J and Ctrl+K go to the next and previous line, Alt+S back to the grid).
  `wait subs-changed` or `watch subs` tells you when they changed something.

## Media

- `start FILE` loads the video and audio the file refers to (`--no-media` skips them);
  `load-video -p FILE --audio` loads them later. Loading runs in the background:
  `bubblesub-cli wait media-ready` before the media commands.
- `media-info`, `video-frames --from T --to T`, `video-keyframes` and `video-cuts -s T -e T`
  give frame timing and true visual shot cuts (filtering out periodic GOP keyframes);
  `save-screenshot --pts T -p shot.png -i` saves one frame with subtitles burned in, and
  `render-video -s T -e +1.5s -p strip.png` renders a Set-of-Mark multi-frame contact sheet
  (with optional `--crop X,Y,W,H` native-resolution zoom onto a speaker's face/mouth).
- `audio-speech`, `render-audio` and `sub-check-timing` find where people speak, draw it, and
  check the lines against it (next section); `audio-levels --from T --to T --step 50` gives the
  raw loudness (dBFS).
- Headless playback is a silent clock: `seek -p T` (it plays on unless `-P`), `play-region`,
  `pause`, then `wait playback-stopped`.

## Timing to the speech

You cannot listen, so read the audio two ways and let each check the other:

- **Numbers.** `audio-speech -s T -e T` (also accepts `--from`/`--to`, `-e +N` relative to `-s`)
  lists speech (`kind: "speech"`) and unvoiced centre-dominant vocal sounds (`kind: "vocal"`, such
  as gasps, screams and whispers). On surround and stereo tracks (`--channel auto`, default), it
  compares centre/mid energy against the surround/side channels (`center_ratio` in dB) to keep out
  wide-stereo BGM and ambience (`--channel mix` disables spatial filtering). Each stretch reports
  `start`, `end`, `voiced`, `snr`, `f0_hz` (median pitch), `center_ratio`, `syllables` (estimated
  syllable peaks), and for speech its `dips`: pauses inside continuous speech with `at`, `width_ms`
  (short 30–60 ms dips are stop consonants; >120 ms dips are phrase/sentence pauses), `depth`,
  `floor_snr`, `f0_before`/`f0_after`, `delta_f0_st` (pitch jump in semitones), `timbre_delta`
  (speaker timbre shift), composite split `score`, and `peaks_before`/`peaks_after` (syllable count
  on each side of the dip, to match line text length). Lowering `--threshold` is strictly monotone
  and never drops previously found speech.
- **Picture.** `render-audio -s T -e +6s --speech -p a.png`, then look at the PNG and its JSON
  answer:
  - **Set-of-Mark badges** (`D1, D2…` for top dips, `U1…` for unvoiced vocal bursts, `K1…` for
    video keyframes) sit above the ruler and match the `anchors` array in JSON — pick the right
    landmark visually by ID (`D2`, `U1`, `K1`) and read its exact millisecond timestamp from JSON
    instead of estimating pixel coordinates.
  - **Speech level** over the floor: blue = centre voiced, amber = unvoiced/sibilant/gasp, muted
    grey = side/BGM, white dots = syllable peaks, dotted lines = `--threshold`.
  - **Pitch F0 (75–450 Hz) & timbre shift**: pitch dots coloured by register (low male blue, mid
    green, female yellow, high magenta) with red spikes along the bottom at speaker switches —
    distinct voices separate visually by height and colour, while music notes look flat and straight.
  - **Spectrogram** (0–5000 Hz, 1 kHz guide lines) and **numbered subtitle bars** (green start,
    red end, marked only at panel edges).
  - **Speech lane** (`--speech`): yellow speech (`S1, S2…`), orange vocal (`U1`), grey noise, and
    white dip ticks scaled by split `score`. `--mark T,T` draws cyan lines on top of every panel.
  - Move and zoom with `-s`/`-e` (default 6 s, at most 60 s; 30–60 s overview, 4–6 s for timing,
    2–3 s to inspect a disputed split).
- **Cross-check.** `sub-check-timing` (or `-t 10..20`) lists lines that do not fit the speech or
  share it with a neighbour: `start_late`/`end_early` (at a boundary not shared with a neighbour,
  the line cuts speech by more than `--tolerance`), `start_early`/`end_late` (more than `--slack`
  of silence), `no_speech` (with `nearby_vocal` listing any unvoiced vocal burst like a gasp or
  scream), plus `cps` and `audio_peaks` per line.
  Shared boundaries (`start_shared`/`end_shared`) list `start_dips`/`end_dips` with full split
  metrics (`width_ms`, `delta_f0_st`, `timbre_delta`, `score`, `peaks_before`/`peaks_after`).
- **Final video filter (optional, after audio passes).** Once audio metrics and `render-audio`
  have aligned the lines, run `sub-check-timing --video` (or `video-cuts -s T -e T`) to check
  boundaries against true visual shot cuts (`end_bleeds_past_cut`, `start_crosses_cut`,
  `start_after_cut`, `end_short_of_cut`). For any remaining ambiguous start, whisper/gasp, or
  shot-cut boundary, call `render-video -s T -e +1.2s -p strip.png` to inspect 8 timestamped frames
  (`F1..F8`, gold `CUT` borders, `#index` bars, and `motion_boxes` in JSON); pass `--crop X,Y,W,H`
  to zoom onto a speaker's face/mouth at native resolution and verify the exact frame the mouth
  opens or closes.

  **Important caveat for Vision LLMs (dubbed / audio-only tracks):** shot cuts and mouth movement
  in the picture belong to the original-language animation. Original-language tracks and subtitles
  that follow shot cuts can use `CUT` borders and zoomed mouths for exact boundaries. Dubbed tracks
  and pure audio-timed subtitle conventions often do not snap to shot cuts, and a dub line can start
  or end at a different moment from the on-screen mouth flaps or keep speaking across a cut. For
  those tracks, do **not** use visual mouth motion or shot-cut snapping to decide exact subtitle
  timing: treat the audio track's own speech metrics as primary, and use `render-video` only for
  coarse checks (obvious silence/bleed past a cut into unrelated visuals, speaker presence, or
  verifying which visible character is speaking) unless the target subtitle convention is known to
  follow shot cuts.

Where audio numbers and picture disagree, render that spot zoomed with `--speech` and decide from
the picture and anchor metrics: use `D*` anchors where width, pitch/timbre jump and syllable counts
match the two lines; check `U*` / `nearby_vocal` for cries or whispers; check muted-grey regions
when BGM bleeds into the track; use `--threshold 4` for quiet speech. Keep video matching as the
final tie-breaker only when the track follows the picture's shot cuts: never let a subtitle bleed a
few frames past a shot cut into an unrelated scene, snap shot-bounded starts to the cut (`C*.pts`)
and shot-bounded ends to `two_frames_before` when appropriate, and use zoomed `render-video --crop`
to confirm exact mouth openings on quiet onsets in original-language audio. For a dub that does
not follow shot cuts, ignore those visual snaps and rely on `audio-speech` / `render-audio` /
`sub-check-timing`.

## Subtitling a video from scratch

bubblesub does not recognize speech: a recognizer (whisper and the like) gives the text with
rough times, and bubblesub turns it into timed subtitles.

1. `start --name ep01` (an empty document), `load-video -p ep01.mkv --audio`,
   `wait media-ready`.
2. One line per sentence, as a batch file with one JSON array per line:
   `["sub-insert", "--at", "61230", "--duration", "2400", "--text", "…"]`, plus
   `"--note", "unsure: …"` where the recognizer was unsure; then `batch -f lines.batch`.
3. Fit the times to the speech (see Timing to the speech): `audio-speech` for the stretches,
   `render-audio` window by window to see which stretch is which line, a batch of
   `sub-set -t N -s START -e END`, then `sub-check-timing`. A keyframe (`video-keyframes`) close
   to an end is worth snapping to.
4. Check: `sub-list --fields index,start,end,cps,text --limit 0` (above
   `subs.max_characters_per_second`, 15 by default and highlighted in the grid, reads too fast:
   split or shorten the line), `spell-list`, and no line starting
   before the previous one ends.
5. `save-as -p ep01.ass`: the file remembers the video, so `start ep01.ass` loads it again.

## Effects and typesetting

Signs, positions, fades, moves, karaoke and other effects are ASS override tags in the text of
a line. `ass-effects.md` next to this file (also printed by `bubblesub-cli skill ass-effects`)
is the reference: writing tags with the CLI, every tag, drawings, recipes and pitfalls. In
short: `sub-set -t 7 --literal --text '{\an8\pos(960,60)}SIGN'`, `sub-tag` for position and
rotation, and `save-screenshot --pts T -p shot.png -i` to look at the result.

## Recipes

- Time a line to its speech: `audio-speech -s 's12.s-2s' -e 's12.e+2s'` and
  `render-audio -s 's12.s-1s' -e 's12.e+1s' --speech -p l12.png`, then
  `sub-set -t 12 -s 41230 -e 43900`.
- Shift everything: `sub-shift -t all --by -1001`; move lines 10 onward so that line 10 starts
  at 1:02: `sub-shift -t 10..9999 --to 1:02.000` (range bounds are numeric indexes; out-of-file
  indexes are dropped).
- Find and replace: `sub-find --regex 'colou?r'`, `sub-replace colour color`.
- Styles: `style-list`, `style-add Sign --from Default --alignment 8`,
  `style-set Default --size 52`, `style-rename Old New` (renames it in the lines too).
- Script info: `info-list`, `info-set Title 'Episode 1'`, `info-set-resolution 1920 1080 --rescale`.
- Spelling: `spell-list` (words and suggestions), `spell-ignore WORD`, `spell-add WORD`.
- Position: `sub-tag -t 7 --pos 640,80`, `sub-tag -t 7 --clear pos`.

`bubblesub-cli help` lists the commands, `bubblesub-cli help COMMAND` shows the arguments with
their types and defaults, `bubblesub-cli schema COMMAND` the same as JSON. `--live` asks the
session instead, which includes the commands of plugins.

## Command reference

Generated from the commands of this version; `bubblesub-cli help COMMAND` shows the arguments
with their types and defaults, `bubblesub-cli schema COMMAND` the same as JSON.
Kinds: `query` reads only, `edit` changes the document (one undo step), `state` changes
the session (selection, playback, views, files), `presentation` changes the GUI only,
`interactive` opens a dialog (GUI with `--interactive` only), `app` controls the program.

### Client commands

- `sessions` — List the running sessions.
- `start [--name NAME] [--gui] [--no-media] [--no-video] [--no-config] [FILE]` — Start a session (headless unless --gui) and wait until it accepts commands.
- `stop` — Quit the session (refused with unsaved changes unless --unsaved save|discard).
- `batch [-f FILE|-] [--no-atomic]` — Run commands (one per line: a command line or a JSON argv array) as one undo step.
- `watch [TOPIC...]` — Print notifications as JSON lines: subs, selection, playback, media, log, session.
- `wait CONDITION` — Block until media-ready, selection-changed, subs-changed or playback-stopped.
- `help [--live] [COMMAND]` — Show this list or the details of one command.
- `schema [--live] [COMMAND]` — Print the machine-readable command description (JSON).
- `skill [ass-effects]` — Print the agent skill (SKILL.md) for this version, or its ASS effects reference.
- `version` — Print the client and protocol versions.

### Files

- `new` (edit) — Opens a new file.
- `open [-p|--path=…]` (edit) — Opens an existing subtitles file.
- `reopen [-p|--path=…]` (edit) — Reloads the currently loaded subtitles file from disk.
- `save` (state) — Saves the current subtitles to an ASS file.
- `save-as [-p|--path=…]` (state) — Saves the current subtitles to an ASS file.

### Editing subtitles

- `sub-clone [-t|--target=selected]` (edit) — Duplicates given subtitles.
- `sub-delete [-t|--target=selected]` (edit) — Deletes given subtitles.
- `sub-insert [-o|--origin=selected] [--no-align] [--before] [--after] [--at=…] [--duration=…] [--text=…] [--note=…] [--style=…] [--actor=…]` (edit) — Inserts one empty subtitle.
- `sub-merge [-t|--target=selected] [--concat|--concatenate] [--separator=newline]` (edit) — Merges given subtitles together.
- `sub-merge-karaoke [-t|--target=selected] [--invisible]` (edit) — Merges given subtitles adding karaoke timing tags inbetween.
- `sub-move [-t|--target=selected] [--above] [--below] [--to-line=…] [--gui]` (edit) — Moves given subtitles around.
- `sub-paste [-o|--origin=selected] [--before] [--after]` (edit) — Pastes subtitles from clipboard.
- `sub-paste-into [-t|--target=selected] -s|--subject=…` (edit) — Pastes text or times into the given subtitles.
- `sub-set [-t|--target=selected] [--text=…] [--note=…] [--actor=…] [--style=…] [--effect=…] [--comment] [--no-comment] [--layer=…] [--margin-left=…] [--margin-right=…] [--margin-vertical=…] [-s|--start=…] [-e|--end=…] [--duration=…] [--no-align] [--literal]` (edit) — Updates given subtitles parameters.
- `sub-shift [-t|--target=selected] [--by=…] [--to=…] [--no-align]` (edit) — Shifts given subtitles.
- `sub-sort [-t|--target=selected] [-s|--style=start]` (edit) — Sorts all subtitles by their start time.
- `sub-split [-t|--target=selected] [--no-align] [-p|--position=…]` (edit) — Splits given subtitles at specified time.
- `sub-split-karaoke [-t|--target=selected]` (edit) — Splits given subtitles according to the karaoke tags inside.
- `sub-stretch [-t|--target=selected] [--no-align] -s|--start=… -e|--end=…` (edit) — Stretches given subtitles to fit between new timestamp range.
- `sub-tag [-t|--target=selected] [--pos=…] [--org=…] [--frx=…] [--fry=…] [--frz=…] [--fax=…] [--fay=…] [--fscx=…] [--fscy=…] [--clear=…]` (edit) — Sets or clears the position, rotation, shear and scale tags of subtitles.

### Selection and clipboard

- `sub-copy [-t|--target=selected] [-s|--subject=all]` (state) — Copies given subtitles to clipboard.
- `sub-select target` (state) — Selects given subtitles.

### Undo

- `redo` (edit) — Redoes last edit operation.
- `undo` (edit) — Undoes last edit operation.

### Styles

- `manage-styles` (interactive) — Opens up the style manager.
- `style-add name [--from=…] [--font=…] [--size=…] [--bold=…] [--italic=…] [--underline=…] [--strike-out=…] [--primary-color=…] [--secondary-color=…] [--outline-color=…] [--back-color=…] [--scale-x=…] [--scale-y=…] [--spacing=…] [--angle=…] [--border-style=…] [--outline=…] [--shadow=…] [--alignment=…] [--margin-left=…] [--margin-right=…] [--margin-vertical=…] [--encoding=…]` (edit) — Adds a new style.
- `style-clone name new_name` (edit) — Copies a style under a new name.
- `style-delete name [--replace-with=…] [--force]` (edit) — Deletes a style.
- `style-move name [--up] [--down] [--to=…]` (edit) — Moves a style up or down the style list.
- `style-rename name new_name` (edit) — Renames a style and the lines that use it.
- `style-set name [--font=…] [--size=…] [--bold=…] [--italic=…] [--underline=…] [--strike-out=…] [--primary-color=…] [--secondary-color=…] [--outline-color=…] [--back-color=…] [--scale-x=…] [--scale-y=…] [--spacing=…] [--angle=…] [--border-style=…] [--outline=…] [--shadow=…] [--alignment=…] [--margin-left=…] [--margin-right=…] [--margin-vertical=…] [--encoding=…]` (edit) — Changes properties of a style.

### Script info

- `file-properties` (interactive) — Opens up the metadata editor dialog.
- `info-set key value` (edit) — Sets a script info entry.
- `info-set-resolution width height [--rescale]` (edit) — Sets the script resolution (PlayResX and PlayResY).
- `info-unset key` (edit) — Removes a script info entry.

### Search and replace

- `search` (interactive) — Opens up the search dialog.
- `search-and-replace` (interactive) — Opens up the search and replace dialog.
- `search-repeat [--above] [--below]` (state) — Repeats last search operation.
- `sub-find pattern [-t|--target=all] [--field=text] [--regex] [--case-sensitive] [--select] [--limit=200]` (query) — Finds the subtitles that contain a text or pattern.
- `sub-replace pattern replacement [-t|--target=all] [--field=text] [--regex] [--case-sensitive]` (edit) — Replaces a text or pattern in the subtitles.

### Spell checking

- `spell-add word [--language=…]` (state) — Adds a word to the personal dictionary.
- `spell-check` (interactive) — Opens up the spell check dialog.
- `spell-ignore word [--language=…]` (state) — Ignores a word until the session ends.
- `spell-list [-t|--target=all] [--language=…] [--suggestions=5] [--limit=200]` (query) — Lists the misspelt words of the subtitles with suggestions.

### Video and audio streams

- `cycle-audio` (state) — Switches to the next loaded audio stream.
- `cycle-video` (state) — Switches to the next loaded video stream.
- `list-audio` (query) — Lists loaded audio streams in the console.
- `list-video` (query) — Lists loaded video streams in the console.
- `load-audio [-p|--path=…]` (state) — Loads an audio file for audio playback.
- `load-video [-p|--path=…] [--audio] [--no-audio]` (state) — Loads a video file for video playback.
- `set-audio-delay delay` (state) — Sets a delay to the currently loaded audio stream.
- `switch-audio index` (state) — Switches to the chosen loaded audio stream.
- `switch-video index` (state) — Switches to the chosen loaded video stream.
- `unload-audio` (state) — Unloads currently loaded audio file.
- `unload-video` (state) — Unloads currently loaded video file.
- `video-frames [--from=…] [--to=…] [--limit=500]` (query) — Lists the frames of the current video with their times.
- `video-keyframes [--from=…] [--to=…] [--limit=1000]` (query) — Lists the keyframes of the current video.

### Playback

- `mute operation` (state) — Mutes or unmutes the video audio.
- `pause operation` (state) — Pauses or unpauses the video playback.
- `play-region [-s|--start=cf] [-e|--end=…]` (state) — Seeks to region start and plays audio/video until region end.
- `seek -p|--pos=… [--precise] [-P|--pause] [-U|--unpause]` (state) — Changes the video playback position to desired place.
- `set-playback-speed expression` (state) — Adjusts the video playback speed.
- `set-volume expression` (state) — Adjusts the video volume.

### Spectrogram view

- `audio-scroll-view -d|--delta=…` (state) — Scrolls the spectrogram horizontally by its width's percentage.
- `audio-set-sel [-s|--start=…] [-e|--end=…] [--no-align]` (state) — Sets the spectrogram selection.
- `audio-set-view [-s|--start=…] [-e|--end=…] [--no-align]` (state) — Sets the spectrogram viewport.
- `audio-zoom-view -d|--delta=…` (state) — Zooms the spectrogram in or out by the specified factor.

### Video view

- `video-pan expr_x expr_y` (state) — Pans the video to specific position.
- `video-zoom expression` (state) — Zooms the video in or out by the specified factor.

### Rendering and export

- `audio-levels [-s|--start|--from=av.s] [-e|--end|--to=av.e] [--channel=auto] [--step=100ms] [--limit=2000]` (query) — Measures the loudness of the audio over time.
- `audio-speech [-s|--start|--from=av.s] [-e|--end|--to=av.e] [--noise] [--limit=500] [--channel=auto] [--threshold=6] [--min-gap=150ms] [--min-speech=100ms]` (query) — Finds the stretches of speech and unvoiced vocal sounds in the audio.
- `render-audio [-s|--start|--from=av.s] [-e|--end|--to=…] [-p|--path=…] [--width=1200] [--max-freq=5000] [--speech] [--mark=…] [--channel=auto] [--threshold=6] [--min-gap=150ms] [--min-speech=100ms]` (query) — Saves a picture of a few seconds of audio as a PNG image, to time subtitles by eye.
- `render-video [-s|--start|--from=cf] [-e|--end|--to=…] [-p|--path=…] [--frames=8] [--cols=4] [--tile-width=320] [--crop=…] [--times=…] [--no-subs] [--threshold=0.10]` (query) — Saves a tiled contact sheet of video frames as a PNG image, to check mouths and shot cuts.
- `save-audio-sample [-s|--start=a.s] [-e|--end=a.e] [-p|--path=…]` (query) — Saves given subtitles to a WAV file.
- `save-screenshot [--pts=cf] [-p|--path=…] [-i|--include-subs] [--width=…] [--height=…]` (query) — Makes a screenshot of given video frame.

### Queries

- `info-list` (query) — Lists the script info entries (resolution, title, and so on).
- `media-info` (query) — Lists the loaded video and audio streams with their properties.
- `state` (query) — Reports the session, the file, the selection, playback and media at a glance.
- `style-list` (query) — Lists the styles with all their properties.
- `sub-check-timing [-t|--target=all] [--tolerance=150ms] [--slack=1000ms] [--all] [--video] [--limit=200] [--channel=auto] [--threshold=6] [--min-gap=150ms] [--min-speech=100ms]` (query) — Checks the times of subtitles against the speech in the audio.
- `sub-list [-t|--target=all] [--limit=200] [--offset=0] [--fields=…]` (query) — Lists subtitles with their times, style and text.
- `video-cuts [-s|--start|--from=0] [-e|--end|--to=…] [--threshold=0.10]` (query) — Finds visual shot cuts in the loaded video.

### GUI layout

- `focus-widget target [-s|--select]` (presentation) — Focuses given widget.
- `set-theme theme_name` (presentation) — Changes the GUI color theme.
- `show-view view` (presentation) — Switches to a different view layout.
- `show-widget target [-m|--mode=toggle]` (presentation) — Shows or hides given widget.

### Application

- `help [cmd]` (query) — Lists available commands.
- `noop` (query) — Does nothing.
- `option-get [path]` (query) — Shows the value of an option, or of all of them.
- `option-set path value` (state) — Changes an option for this session.
- `quit` (app) — Quits the application.
- `reload-cmds` (app) — Rescans filesystem for commands.
