#!/bin/bash
# Packs Swiftty.app into the installer disk image: a Finder window with the app,
# an Applications link and artwork (scripts/make-dmg-background.swift) that shows
# the `mv Swiftty.app /Applications` it stands for.
#
# The window layout (size, icon positions, background) is Resources/dmg/DS_Store,
# made once by Finder for a volume named "Swiftty". It only refers to
# .background/background.tiff, Swiftty.app and Applications, so the artwork can
# change freely; if those names or the positions change, lay the window out in
# Finder again and copy the volume's .DS_Store back.
#
# Usage: scripts/make-dmg.sh <path/to/Swiftty.app> <out.dmg>
set -euo pipefail

APP="$1"
OUT_DMG="$2"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/build/dmg"
STAGE="$WORK/stage"

rm -rf "$STAGE"
mkdir -p "$STAGE/.background"

swift "$ROOT/scripts/make-dmg-background.swift" "$WORK" >/dev/null
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" \
    -out "$STAGE/.background/background.tiff" 2>/dev/null

ditto "$APP" "$STAGE/Swiftty.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/Resources/dmg/DS_Store" "$STAGE/.DS_Store"

rm -f "$OUT_DMG"
hdiutil create -quiet -volname Swiftty -srcfolder "$STAGE" -fs HFS+ -format ULFO "$OUT_DMG"
echo "› Built $OUT_DMG"
