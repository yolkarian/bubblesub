---
name: bubblesub-cli
description: Edit ASS subtitles with bubblesub from the shell — list and change lines, timing, per-line notes, styles and script info, find and replace, spell check, video frames and audio levels, typesetting and effects with ASS tags — in a headless session or in the bubblesub GUI a person is using. Use for .ass subtitle work, including subtitling a video from a transcript, when bubblesub-cli is available.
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
  `max` and `dsd` (default duration). They combine: `s3.e+500ms`.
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
sub-shift -t 10..last --by 250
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
- `--reveal` selects the lines you changed, so the grid scrolls to them.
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
- `media-info`, `video-frames --from T --to T` and `video-keyframes` give the frame timing;
  `save-screenshot --pts T -p shot.png -i` saves a frame with the subtitles burned in.
- `audio-levels --from T --to T --step 50` measures the loudness (dBFS) to find where speech
  starts and ends; `render-spectrogram --from T --to T --lines -p spec.png` draws the audio with
  the subtitle boundaries.
- Headless playback is a silent clock: `seek -p T` (it plays on unless `-P`), `play-region`,
  `pause`, then `wait playback-stopped`.

## Subtitling a video from scratch

bubblesub does not recognize speech: a recognizer (whisper and the like) gives the text with
rough times, and bubblesub turns it into timed subtitles.

1. `start --name ep01` (an empty document), `load-video -p ep01.mkv --audio`,
   `wait media-ready`.
2. One line per sentence, as a batch file with one JSON array per line:
   `["sub-insert", "--at", "61230", "--duration", "2400", "--text", "…"]`, plus
   `"--note", "unsure: …"` where the recognizer was unsure; then `batch -f lines.batch`.
3. Fit the times to the speech: `audio-levels --from 0 --to max --step 20 --limit 0` gives the
   loudness every 20 ms; start each line where the loud part (rms above about -40 dBFS) under
   it begins and end it a little after that part ends, and write the times with a batch of
   `sub-set -t N -s START -e END`. A keyframe (`video-keyframes`) close to an end is worth
   snapping to.
4. Check: `sub-list --fields index,start,end,cps,text --limit 0` (above about 20 characters
   per second reads too fast: split or shorten the line), `spell-list`, and no line starting
   before the previous one ends.
5. `save-as -p ep01.ass`: the file remembers the video, so `start ep01.ass` loads it again.

## Effects and typesetting

Signs, positions, fades, moves, karaoke and other effects are ASS override tags in the text of
a line. `ass-effects.md` next to this file (also printed by `bubblesub-cli skill ass-effects`)
is the reference: writing tags with the CLI, every tag, drawings, recipes and pitfalls. In
short: `sub-set -t 7 --literal --text '{\an8\pos(960,60)}SIGN'`, `sub-tag` for position and
rotation, and `save-screenshot --pts T -p shot.png -i` to look at the result.

## Recipes

- Time a line to its speech: `audio-levels --from 's12.s-500ms' --to 's12.e+500ms' --step 20`,
  then `sub-set -t 12 -s 41230 -e 43900`.
- Shift everything: `sub-shift -t all --by -1001`; move lines 10 onward so that line 10 starts
  at 1:02: `sub-shift -t 10..last --to 1:02.000`.
- Find and replace: `sub-find --regex 'colou?r'`, `sub-replace colour color`.
- Styles: `style-list`, `style-add Sign --from Default --alignment 8`,
  `style-set Default --size 52`, `style-rename Old New` (renames it in the lines too).
- Script info: `info-list`, `info-set Title 'Episode 1'`, `info-set-resolution 1920 1080 --rescale`.
- Spelling: `spell-list` (words and suggestions), `spell-ignore WORD`, `spell-add WORD`.
- Position: `sub-tag -t 7 --pos 640,80`, `sub-tag -t 7 --clear pos`.

`bubblesub-cli help` lists the commands, `bubblesub-cli help COMMAND` shows the arguments with
their types and defaults, `bubblesub-cli schema COMMAND` the same as JSON. `--live` asks the
session instead, which includes the commands of plugins.
