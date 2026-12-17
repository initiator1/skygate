#!/usr/bin/env zsh
set -euo pipefail
cd "${0:A:h}/.."

# Records hardware-synced screen video (clean right half) + Scarlett 2i2 voice audio
# in a single .mov using macOS native `screencapture -G`, while temporarily disabling
# Skygate's other-mic call guard so capture doesn't suppress Skygate.
SECS="${1:-50}"
RECT="${2:-1805,0,2035,1200}"
AUDIO_UID="${3:-AppleUSBAudioEngine:Focusrite:Scarlett 2i2 4th Gen:S2BVTQX59B7280:1,2}"

mkdir -p build
rm -f build/demo-voiced-raw.mov

cleanup() {
  defaults write io.github.initiator1.skygate suppressWhenOtherMicActive -bool true || true
}
trap cleanup EXIT

# Pause call-guard briefly so screencapture capturing Scarlett doesn't suppress Skygate wake
defaults write io.github.initiator1.skygate suppressWhenOtherMicActive -bool false
sleep 0.35

echo "Recording ${SECS}s hardware-synced video (${RECT}) + Scarlett mic..."
screencapture -R "$RECT" -v -V "$SECS" -G "$AUDIO_UID" build/demo-voiced-raw.mov

cleanup
echo "Raw capture complete: build/demo-voiced-raw.mov"
