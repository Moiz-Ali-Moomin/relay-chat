#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: bash assemble.sh OUTPUT_DIRECTORY [KAGGLE_MP4]" >&2
    exit 2
fi

project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
out="$1"
middle="${2:-$project/demo-kaggle-shot.mp4}"
for clip in "$out/shot-01.mp4" "$middle" "$out/shot-03.mp4"; do
    if [[ ! -s "$clip" ]]; then
        echo "Missing video: $clip" >&2
        exit 1
    fi
done

temp_video="$(mktemp -- "$out/.short-XXXXXX.mp4")"
trap 'rm -f -- "$temp_video"' EXIT
ffmpeg -v error -nostdin -y \
    -i "$out/shot-01.mp4" -i "$middle" -i "$out/shot-03.mp4" \
    -filter_complex "
        [0:v]scale=288:512:force_original_aspect_ratio=decrease,pad=288:512:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=24,setpts=PTS-STARTPTS[v0];
        [1:v]scale=288:512:force_original_aspect_ratio=decrease,pad=288:512:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=24,setpts=PTS-STARTPTS[v1];
        [2:v]scale=288:512:force_original_aspect_ratio=decrease,pad=288:512:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=24,setpts=PTS-STARTPTS[v2];
        [v0][v1][v2]concat=n=3:v=1:a=0[joined];
        [joined]setpts=N/(24*TB)[video]
    " -map '[video]' -r 24 -fps_mode cfr -c:v libx264 -pix_fmt yuv420p -movflags +faststart "$temp_video"
mv -f -- "$temp_video" "$out/short.mp4"
printf 'Created %s/short.mp4\n' "$out"
