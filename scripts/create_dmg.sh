#!/bin/zsh
set -euo pipefail

ROOT=${0:A:h:h}
OUTPUT_ROOT=${OUTPUT_ROOT:-$ROOT/dist}
APP="$OUTPUT_ROOT/CopyPhoto.app"
STAGE="$OUTPUT_ROOT/dmg-root"
DMG="$OUTPUT_ROOT/CopyPhoto.dmg"

[[ -d "$APP" ]] || "$ROOT/scripts/build_app.sh"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/CopyPhoto.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname CopyPhoto -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"
ditto -c -k --keepParent "$APP" "$OUTPUT_ROOT/CopyPhoto.zip"
shasum -a 256 "$DMG" "$OUTPUT_ROOT/CopyPhoto.zip" > "$OUTPUT_ROOT/SHA256SUMS.txt"
echo "$DMG"
