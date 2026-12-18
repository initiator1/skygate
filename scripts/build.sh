#!/usr/bin/env zsh
set -euo pipefail
cd "${0:A:h}/.."

APP="build/Skygate.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp resources/Info.plist "$APP/Contents/"
if [[ -f resources/AppIcon.icns ]]; then
  cp resources/AppIcon.icns "$APP/Contents/Resources/"
fi

# Locate Homebrew PortAudio on Apple Silicon or Intel Macs
if [[ -n "${PORTAUDIO_PREFIX:-}" ]]; then
  PA="$PORTAUDIO_PREFIX"
elif command -v brew >/dev/null 2>&1 && brew --prefix portaudio >/dev/null 2>&1; then
  PA="$(brew --prefix portaudio)"
elif [[ -d /opt/homebrew/opt/portaudio ]]; then
  PA="/opt/homebrew/opt/portaudio"
elif [[ -d /usr/local/opt/portaudio ]]; then
  PA="/usr/local/opt/portaudio"
else
  echo "Error: PortAudio not found. Install it with: brew install portaudio" >&2
  exit 1
fi

xcrun clang -O2 -fobjc-arc -Wall -Werror \
  -framework Cocoa \
  -framework AVFoundation \
  -framework ApplicationServices \
  -framework AudioToolbox \
  -framework CoreAudio \
  -framework CoreFoundation \
  -framework CoreServices \
  -framework Carbon \
  -framework ServiceManagement \
  -framework Speech \
  -I"$PA/include" \
  src/Preferences.m src/AudioEngine.m src/WakeWordEngine.m src/SkydiveController.m src/CalibrationPanel.m src/StatusToast.m src/main.m \
  "$PA/lib/libportaudio.a" \
  -o "$APP/Contents/MacOS/Skygate"

# Default to ad-hoc signing for open-source local builds; pass CODESIGN_IDENTITY for persistent TCC / Developer ID notarization.
SIGN_ID="${CODESIGN_IDENTITY:--}"
if [[ "$SIGN_ID" == "-" ]]; then
  codesign --force --sign - "$APP"
elif [[ "$SIGN_ID" == "Developer ID Application:"* ]]; then
  codesign --force --options runtime --timestamp --entitlements resources/Skygate.entitlements --sign "$SIGN_ID" "$APP"
else
  codesign --force --timestamp=none --sign "$SIGN_ID" "$APP"
fi
codesign --verify --strict "$APP"

echo "Built & signed ($SIGN_ID): $PWD/$APP"
