#!/usr/bin/env zsh
set -euo pipefail
cd "${0:A:h}/.."

./scripts/build.sh

DEST="$HOME/Applications/Skygate.app"
mkdir -p "$HOME/Applications"

if pgrep -x Skygate >/dev/null 2>&1; then
  killall -TERM Skygate 2>/dev/null || true
  for _ in {1..25}; do
    pgrep -x Skygate >/dev/null 2>&1 || break
    sleep 0.15
  done
fi

rm -rf "$DEST"
ditto build/Skygate.app "$DEST"
codesign --verify --strict "$DEST"

echo "Installed: $DEST"
sleep 0.3
open "$DEST"
