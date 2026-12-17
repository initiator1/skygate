#!/usr/bin/env zsh
set -euo pipefail
cd "${0:A:h}/.."

# Records a clean 12-second video of a selected region (or full main display) and converts to an optimized GIF.
# Usage: ./scripts/record-demo.sh [seconds]
SECS="${1:-12}"
RAW="build/demo-raw.mov"
OUT_GIF="resources/demo.gif"
OUT_MP4="build/demo-web.mp4"
mkdir -p build resources

echo "Recording for ${SECS}s in 2 seconds — select the region (or press Space for a window), then speak a quick Skydive command!"
sleep 2
screencapture -i -v -V "$SECS" "$RAW"

echo "Converting to crisp 15fps palette-optimized GIF + X/Twitter MP4..."
ffmpeg -y -i "$RAW" -vf "fps=15,scale=960:-1:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128[p];[s1][p]paletteuse=dither=bayer" "$OUT_GIF"
ffmpeg -y -i "$RAW" -c:v libx264 -pix_fmt yuv420p -movflags +faststart -vf "scale='min(1920,iw)':-2" "$OUT_MP4"

ls -lh "$OUT_GIF" "$OUT_MP4"
echo "Done! Embed resources/demo.gif in README.md and upload build/demo-web.mp4 to X/Reddit."
