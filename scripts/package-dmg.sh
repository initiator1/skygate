#!/usr/bin/env zsh
set -euo pipefail
cd "${0:A:h}/.."

VERSION=$(plutil -extract CFBundleShortVersionString raw resources/Info.plist)
./scripts/build.sh

STAGE="build/dmg-stage"
rm -rf "$STAGE" dist
mkdir -p "$STAGE" dist
ditto build/Skygate.app "$STAGE/Skygate.app"
ln -s /Applications "$STAGE/Applications"

OUT="dist/Skygate-${VERSION}.dmg"
hdiutil create -volname "Skygate" -srcfolder "$STAGE" -ov -format UDZO "$OUT"

if [[ -n "${CODESIGN_IDENTITY:-}" && "$CODESIGN_IDENTITY" == "Developer ID Application:"* ]]; then
  codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$OUT"
fi

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "Submitting $OUT for Apple notarization (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$OUT" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$OUT"
  xcrun stapler validate "$OUT"
fi

echo "Packaged: $PWD/$OUT"
