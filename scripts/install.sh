#!/usr/bin/env bash
# Build the app and put it in /Applications, where Launchpad and Open at Login find it.
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/bundle.sh
DEST="/Applications/SaidDone.app"
WAS_RUNNING=0
pgrep -x SaidDone >/dev/null && WAS_RUNNING=1 && killall SaidDone 2>/dev/null && sleep 1
rm -rf "$DEST" 2>/dev/null || { echo "Can't write $DEST. Drag dist/SaidDone.app into /Applications instead."; exit 1; }
cp -R dist/SaidDone.app "$DEST"
if [[ $WAS_RUNNING == 1 ]]; then open "$DEST"; fi
echo "Installed $DEST"
