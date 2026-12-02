#!/usr/bin/env bash
# Build NumpadLuma (ad-hoc signed), replace /Applications/NumpadLuma.app, and relaunch it.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="NumpadLuma.app"
DEST="/Applications/$APP_NAME"

bash scripts/build-app.sh

pkill -x TrackpadNumpad || true
if [ -e "$DEST" ]; then trash "$DEST"; fi
ditto "dist/$APP_NAME" "$DEST"
codesign -v "$DEST"
open "$DEST"
echo "Installed: $DEST"
