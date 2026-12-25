#!/usr/bin/env bash
# Runs the tests of the core package on Linux. Test files go to a folder that is emptied afterwards.
set -euo pipefail
cd "$(dirname "$0")/../Core"

scratch="${XDG_CACHE_HOME:-$HOME/.cache}/streamify-tests"
mkdir -p "$scratch/tmp" "$scratch/media"
trap 'rm -rf "$scratch/tmp"' EXIT

# Two minutes of noisy test video, so the player tests have something realistic to stream.
if command -v ffmpeg >/dev/null && [ ! -f "$scratch/media/clip.mp4" ]; then
    ffmpeg -v error -y -f lavfi -i "testsrc2=size=1920x1080:rate=24,noise=alls=40:allf=t" \
        -f lavfi -i "sine=frequency=440" -map 0 -map 1 -t 120 \
        -c:v libx264 -preset ultrafast -b:v 12M -maxrate 14M -bufsize 20M -c:a aac "$scratch/media/clip.mkv"
    ffmpeg -v error -y -i "$scratch/media/clip.mkv" -map 0 -c copy "$scratch/media/clip.mp4"
fi
[ -f "$scratch/media/clip.mp4" ] && export STREAMIFY_TEST_MEDIA="$scratch/media"

TMPDIR="$scratch/tmp" swift test -j "${JOBS:-6}" "$@"
