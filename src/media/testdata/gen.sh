#!/bin/bash
# Regenerates `sample.mkv`, the test media used by `src/media/*.zig`.
#
#   ffmpeg -hide_banner -loglevel error -y \
#     -f lavfi -i "testsrc2=size=64x48:rate=24000/1001:duration=2" \
#     -f lavfi -i "sine=frequency=1000:sample_rate=44100:duration=2" \
#     -c:v ffv1 -g 12 -level 3 \
#     -c:a flac -sample_fmt s16 -ac 2 \
#     -map 0:v -map 1:a sample.mkv
#
# 64x48 FFV1, 24000/1001 fps, 48 frames, a keyframe every 12 frames, plus a
# 2 s long 1 kHz sine wave as 44.1 kHz stereo s16 FLAC. 75 KB.
set -eu
cd "$(dirname "$0")"
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=64x48:rate=24000/1001:duration=2" \
    -f lavfi -i "sine=frequency=1000:sample_rate=44100:duration=2" \
    -c:v ffv1 -g 12 -level 3 \
    -c:a flac -sample_fmt s16 -ac 2 \
    -map 0:v -map 1:a sample.mkv
