#!/usr/bin/env bash
# Makes the demo server's video: a slow push into a still from Sintel (Blender Foundation, CC BY 3.0,
# credited in CREDITS.md), with a quiet tone for sound.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ffmpeg -y -loglevel error -loop 1 -i "$here/artwork/sintel-backdrop.jpg" \
  -f lavfi -i "sine=frequency=220:sample_rate=48000" \
  -filter_complex "[0:v]scale=2560:1440,zoompan=z='1+0.0006*on':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=1:s=1920x1080:fps=24,format=yuv420p[v];[1:a]volume=0.05[a]" \
  -map "[v]" -map "[a]" -t 60 -c:v libx264 -profile:v high -preset veryfast -crf 26 -c:a aac -b:a 96k \
  -movflags +faststart "$here/demo.mp4"
ls -l "$here/demo.mp4"
