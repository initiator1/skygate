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
echo "Packaged: $PWD/$OUT"
