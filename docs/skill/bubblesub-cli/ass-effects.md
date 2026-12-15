# ASS effects with bubblesub-cli

How to typeset signs and write effects with ASS override tags: the blocks in braces that
start with a backslash, in the text of a line. bubblesub renders them with libass (the
renderer of mpv and most players); every tag on this page is standard ASS, understood by
libass and VSFilter alike, and every example in braces parses with bubblesub's own tag parser.

## Writing tags

- `sub-set` treats `{` and `}` in its values as placeholders (`{text}` is the old text), so
  tags go in with `--literal`, or with doubled braces when the old text is kept:

  ```sh
  bubblesub-cli sub-set -t 7 --literal --text '{\an8\pos(640,40)}NO ENTRY'
  bubblesub-cli sub-set -t 7 --text '{{\fad(200,300)}}{text}'      # prepend to the old text
  bubblesub-cli sub-insert --at 1:02.000 --duration 3s --text '{\an8}SIGN'
  ```
- To many lines at once, prepend to each line's own text: `sub-set -t 10..20 --text
  '{{\fad(150,150)}}{text}'`. With `sub-replace --regex` the replacement is a template where
  `\` starts an escape (`\f` is a form feed): write every backslash of a tag twice there.
- Position, rotation, shear and scale have their own command, which replaces a tag of the
  same kind instead of adding another one: `sub-tag -t 7 --pos 640,80 --frz 5`,
  `sub-tag -t 7 --clear pos,frz`.
- Karaoke: `sub-merge-karaoke` joins lines into one line with `\k` timing,
  `sub-split-karaoke` cuts a karaoke line into one line per syllable.
- Coordinates are script pixels: `info-list` shows `PlayResX` and `PlayResY` (typically 1920
  by 1080 or 1280 by 720), whatever the size of the video. `info-set-resolution 1920 1080
  --rescale` changes them and scales the existing tags along.
- Recurring looks belong in a style (`style-add Sign --from Default --alignment 8 --size 48
  --outline 2 --primary-color '#FFFFFF'`), lines pick it with `sub-set -t 7 --style Sign`, and
  tags only add what differs.
- Several layers make one effect (glow, box behind text): give each line its `--layer`;
  higher layers are drawn on top.
- Check the result on the frame: `save-screenshot --pts 's7.s+200ms' -p /tmp/s7.png -i`
  (`-i` burns the subtitles in), then look at the image. `video-frames --from s7.s --to
  s7.e` gives the frame times for frame-accurate effects.
- bubblesub keeps a line's note as `{NOTE:…}` at the end of its text: leave that block alone
  and use `--note` instead.

## Syntax

- `{\i1\bord3}` changes how the text after it looks, up to the end of the line or the next
  block that changes the same thing: `Normal {\i1}italic{\i0} normal`.
- A block without `\` is a comment and does not render: `{like this}`.
- `\N` is a line break, `\n` a break that only counts with `\q2`, `\h` a non-breaking space.
- Colors are `&HBBGGRR&`, blue first: `&H0000FF&` is red, `&H00FFFF&` yellow, `&HFF0000&`
  blue. Alpha is `&HAA&`: `&H00&` is opaque, `&HFF&` invisible.
- Times inside tags (`\t`, `\move`, `\fad`, `\fade`) are milliseconds from the start of the
  line; karaoke durations are centiseconds.
- Tags that position or show the whole line (`\pos`, `\move`, `\org`, `\fad`, `\fade`, `\an`,
  `\clip`, `\iclip`, `\q`) belong in the first block, once: a second `\pos` or `\move` is
  ignored.

## Tags

| Tag | Arguments | Effect |
|---|---|---|
| `\b1` `\b0` | 0, 1, or a weight such as 700 | bold |
| `\i1` `\u1` `\s1` | 0 or 1 | italic, underline, strike-out |
| `\fnArial` | font name | font |
| `\fs48` | size | font size |
| `\fscx120` `\fscy80` | percent | horizontal, vertical scale |
| `\fsp2` | pixels | letter spacing |
| `\fe1` | charset number | font encoding (rarely needed) |
| `\bord3` `\xbord3` `\ybord1` | pixels | outline width (both axes, or one) |
| `\shad2` `\xshad2` `\yshad-1` | pixels | shadow distance |
| `\be1` | strength | soft edges |
| `\blur2` | radius | Gaussian blur of the edges (of the outline when there is one) |
| `\c&HFFFFFF&` `\1c` | color | fill (primary) color; `\c` is `\1c` |
| `\2c&H00FFFF&` | color | secondary color: karaoke before the highlight |
| `\3c&H000000&` | color | outline color |
| `\4c&H000000&` | color | shadow color |
| `\alpha&H80&` | alpha | alpha of everything |
| `\1a&H00&` … `\4a&HFF&` | alpha | alpha of the fill, secondary, outline, shadow |
| `\an8` | 1–9 | alignment, laid out like a numeric keypad: 1 bottom left, 2 bottom centre, 3 bottom right, 4–6 middle, 7–9 top |
| `\a6` | legacy | the old alignment numbers; use `\an` |
| `\pos(640,360)` | x, y | puts the alignment point (`\an`) of the line there |
| `\move(100,600,900,600)` | x1, y1, x2, y2 [, t1, t2] | moves from one point to the other, over the line or from t1 to t2 |
| `\org(640,360)` | x, y | origin of the rotations (default: the position) |
| `\frz30` `\fr30` | degrees | rotation in the screen plane, counter-clockwise |
| `\frx20` `\fry-30` | degrees | 3D rotation around the horizontal, vertical axis |
| `\fax0.2` `\fay-0.1` | factor | shear |
| `\q2` | 0–3 | wrapping: 0 smart (top line wider), 1 at the end, 2 only at `\N` and `\n`, 3 smart (bottom line wider) |
| `\r` `\rSign` | style name | back to the line's style, or to another style |
| `\fad(300,500)` | fade in, fade out | fades in and out over those milliseconds |
| `\fade(255,0,255,0,300,1700,2000)` | a1, a2, a3, t1, t2, t3, t4 | alpha a1 until t1, a2 from t2 to t3, a3 after t4 (0–255, 255 invisible) |
| `\t(0,500,\fs60)` | [t1, t2,] [accel,] tags | animates tags from the state before to the given values; without times over the whole line; accel 1 is linear, below 1 starts fast, above 1 starts slow |
| `\clip(0,0,640,720)` | x1, y1, x2, y2 | only the inside of the rectangle shows |
| `\iclip(0,0,640,720)` | x1, y1, x2, y2 | only the outside shows |
| `\clip(m 0 0 l 640 0 640 720)` | [scale,] drawing | the inside of a shape shows |
| `\k25` | centiseconds | karaoke: the syllable switches from `\2c` to `\1c` when its time comes |
| `\kf25` `\K25` | centiseconds | karaoke: the syllable fills from left to right over its duration |
| `\ko25` | centiseconds | karaoke: like `\k`, and the outline appears then too |
| `\p1` … `\p0` | scale | drawing mode: the text up to `{\p0}` is a shape (below) |

`\t` animates `\fs`, `\fsp`, `\fscx`, `\fscy`, the colors and alphas, `\bord`, `\shad` (and
their x/y forms), `\frx`, `\fry`, `\frz`, `\fax`, `\fay`, `\be`, `\blur` and a rectangular
`\clip`; it cannot move a line (`\move` does that) or change the font, the alignment or bold.
Several `\t` in one block run side by side: `{\t(0,300,\fscx120\fscy120)\t(300,600,\fscx100\fscy100)}`.

## Drawings

After `\p1` the text is a shape in drawing commands; `\p2`, `\p3`, … divide the coordinates by
2, 4, … for sub-pixel precision. The shape is placed by `\pos` and `\an` like text, filled with
`\1c` and outlined with `\3c` and `\bord`:

| Command | Meaning |
|---|---|
| `m x y` | start a shape at x, y (closes the previous one) |
| `n x y` | move to x, y without closing the shape |
| `l x y …` | straight lines to the points |
| `b x1 y1 x2 y2 x3 y3` | a cubic Bézier curve with two control points |
| `s x1 y1 x2 y2 x3 y3 …` | a B-spline through three or more points; `p x y` extends it, `c` closes it |

A box: `{\an7\pos(100,500)\p1}m 0 0 l 400 0 400 100 0 100{\p0}`. Text may follow the shape on
the same line after `{\p0}`.

What follows is how libass (and so bubblesub's preview) draws; every shape here was rendered
and measured.

- **Placing.** With `\an7` the coordinates are offsets from `\pos`, so `{\an7\pos(0,0)\p1}`
  makes them script pixels: the simplest way to draw at exact screen positions. The other
  alignments align the shape's width and height but still measure from 0,0, so keep the
  top-left corner of a shape at 0,0 when centring it with `\an5`.
- **Several shapes and holes.** Every `m` starts another shape of the same drawing, and
  overlapping shapes add up (nonzero winding): a shape drawn inside another in the opposite
  direction is a hole. A ring:
  `{\an7\pos(100,100)\p1}m 100 0 b 155 0 200 45 200 100 b 200 155 155 200 100 200 b 45 200 0 155 0 100 b 0 45 45 0 100 0 m 100 40 b 67 40 40 67 40 100 b 40 133 67 160 100 160 b 133 160 160 133 160 100 b 160 67 133 40 100 40`.
- **Curves.** `b` takes one or more groups of three points. A circle of radius r is four
  curves whose control points sit 0.552·r from the ends along the tangents (r = 100:
  `{\an7\pos(100,100)\p1}m 100 0 b 155 0 200 45 200 100 b 200 155 155 200 100 200 b 45 200 0 155 0 100 b 0 45 45 0 100 0`);
  a rounded rectangle is lines with a quarter circle at each corner (400 × 120, radius 20):
  `{\an7\pos(100,100)\p1}m 20 0 l 380 0 b 391 0 400 9 400 20 l 400 100 b 400 111 391 120 380 120 l 20 120 b 9 120 0 111 0 100 l 0 20 b 0 9 9 0 20 0`.
  `s` … `c` gives a smooth closed shape inside its control points:
  `{\an7\pos(100,100)\p1}m 0 0 s 200 0 200 200 0 200 c`.
- **Precision.** `\p1` coordinates are pixels; with `\p3` they are quarter pixels (write
  them four times larger), for small or animated shapes that should not snap to the grid.
- **Transforming.** `\fscx`, `\fscy`, `\frx`, `\fry`, `\frz`, `\fax` and `\fay` work on
  shapes as on text, around `\org` (the position by default), and `\t` animates them:
  `{\an5\pos(960,540)\t(0,1000,\frz90\fscx50)\p1}m 0 0 l 400 0 400 100 0 100`. `\bord` and
  `\3c` outline a shape, `\blur` softens it, `\1a` makes it translucent. The points
  themselves cannot be animated: a shape that changes form is one line per frame.
- **Masks.** `\clip` and `\iclip` take the same commands, in script pixels whatever `\pos`
  is; `\clip(2,…)` divides the coordinates like `\p2`. Text seen only through a triangle:
  `{\clip(m 960 340 l 1160 740 760 740)}`; everything but a square:
  `{\iclip(m 760 340 l 1160 340 1160 740 760 740)}`. Only a rectangular clip can be animated.
- **Generated shapes.** Stars, waves, masks that follow something: compute the points in a
  script and write the commands, e.g. a five-pointed star (outer radius 100, inner 40):
  `{\an7\pos(860,440)\p1}m 100 0 l 124 68 195 69 138 112 159 181 100 140 41 181 62 112 5 69 76 68`.

## Recipes

- Sign at the top centre: `{\an8\pos(960,60)\fs52\bord3\shad0\blur0.6}OPEN 24 HOURS`.
- Fade in and out: `{\fad(250,250)}`.
- Slide in from the left during the first 400 ms: `{\an5\move(-300,540,960,540,0,400)}`.
- Pop in: `{\fscx40\fscy40\t(0,150,\fscx100\fscy100)}`.
- Turn yellow over half a second: `{\1c&HFFFFFF&\t(0,500,\1c&H00FFFF&)}`.
- Spin around its centre: `{\an5\pos(960,540)\t(0,2000,\frz360)}`.
- Lean back in 3D: `{\an2\pos(960,900)\frx40\fry-10}`.
- Wipe on from the left over one second: `{\clip(0,0,0,1080)\t(0,1000,\clip(0,0,1920,1080))}`.
- Glow: the same text twice, layer 0 `{\bord8\blur8\3c&HFFA040&\1a&HFF&}` (only the blurred
  outline shows) and layer 1 the plain text on top.
- Translucent box behind a line: layer 0
  `{\an7\pos(560,940)\p1\1c&H000000&\1a&H60&\bord0\shad0}m 0 0 l 800 0 800 110 0 110{\p0}`,
  layer 1 the text.
- Karaoke: `{\k25}Ka{\k30}ra{\k20}o{\k35}ke`, with the colors before and after in `\2c` and
  `\1c` (or the style's secondary and primary colors); `\kf` for a sweep.
- Follow something on screen: one line per frame (`video-frames` gives the times), each with
  its own `\pos`, written with a `batch`.
- Text that wraps badly: break it yourself with `\N`, or `{\q2}` for no automatic wrapping.

## Pitfalls

- The colors are blue-green-red, and alpha `&HFF&` is invisible, not opaque.
- `\N` with a capital N breaks the line; `\n` does nothing unless the line has `\q2`.
- `\t` cannot animate `\pos`: use `\move`.
- A line keeps drawing shapes until `{\p0}`.
- A `\pos` without `\an` places the style's alignment point (usually the bottom centre).
- Tags measured in pixels follow `PlayResX`/`PlayResY`, not the video size; change the
  resolution with `--rescale` so they follow.
- Place drawings with `\pos`: `\pbo` (a drawing's baseline offset) is handled differently by
  renderers, and libass ignores positive values.
