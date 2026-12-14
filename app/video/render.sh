#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: bash render.sh OUTPUT_DIRECTORY" >&2
    exit 2
fi

project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
for tool in blender ffmpeg; do
    if ! command -v "$tool" >/dev/null; then
        echo "Install $tool on the VPS and run this again." >&2
        exit 1
    fi
done

if [[ -e "$1" ]]; then
    echo "Choose a new output directory. Already exists: $1" >&2
    exit 2
fi
mkdir -p -- "$(dirname -- "$1")"
mkdir -- "$1"
out="$(cd -- "$1" && pwd)"

blender -b --factory-startup --python-exit-code 1 --python "$project/render_scene.py" -- "$out" > "$out/prepare.log" 2>&1 || {
    tail -n 30 "$out/prepare.log" >&2
    exit 1
}
echo "Rendering two Blender shots. Progress: $out/render.log"
blender -b "$out/museum.blend" -t "${BLENDER_THREADS:-2}" -o "$out/frames/frame_####" -F PNG -a > "$out/render.log" 2>&1 || {
    tail -n 30 "$out/render.log" >&2
    exit 1
}

ffmpeg -v error -framerate 12 -start_number 1 -i "$out/frames/frame_%04d.png" \
    -t 4 -c:v libx264 -pix_fmt yuv420p -movflags +faststart "$out/shot-01.mp4"
ffmpeg -v error -framerate 12 -start_number 49 -i "$out/frames/frame_%04d.png" \
    -t 4 -c:v libx264 -pix_fmt yuv420p -movflags +faststart "$out/shot-03.mp4"

printf 'Created the two Blender shots and ltx-input.png in %s\n' "$out"
