#!/bin/zsh
set -euo pipefail

ROOT=${0:A:h:h}
CONFIGURATION=${CONFIGURATION:-release}
BUILD_ROOT=${BUILD_ROOT:-$ROOT/.build-release}
OUTPUT_ROOT=${OUTPUT_ROOT:-$ROOT/dist}
APP="$OUTPUT_ROOT/CopyPhoto.app"
# Keep compiler caches inside the workspace so automated/nested-sandbox builds
# do not depend on writable user cache directories.
export SWIFTPM_MODULECACHE_OVERRIDE=${SWIFTPM_MODULECACHE_OVERRIDE:-$BUILD_ROOT/ModuleCache}
export CLANG_MODULE_CACHE_PATH=${CLANG_MODULE_CACHE_PATH:-$BUILD_ROOT/ModuleCache}
mkdir -p "$SWIFTPM_MODULECACHE_OVERRIDE"
ARCHITECTURES=(arm64 x86_64)
ARCH_FLAGS=()
for architecture in $ARCHITECTURES; do ARCH_FLAGS+=(--arch "$architecture"); done

cd "$ROOT"
# Codex/CI may already run this script inside an OS sandbox. Disabling only
# SwiftPM's nested sandbox avoids `sandbox_apply` failures while the outer
# environment continues to constrain filesystem and network access.
xcrun swift build --disable-sandbox -c "$CONFIGURATION" $ARCH_FLAGS --scratch-path "$BUILD_ROOT"
BIN_DIR=$(xcrun swift build --disable-sandbox -c "$CONFIGURATION" $ARCH_FLAGS --scratch-path "$BUILD_ROOT" --show-bin-path)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/CopyPhotoApp" "$APP/Contents/MacOS/CopyPhotoApp"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
xcrun actool "$ROOT/Assets/Assets.xcassets" \
  --compile "$APP/Contents/Resources" \
  --platform macosx \
  --minimum-deployment-target 14.0 \
  --app-icon AppIcon \
  --output-partial-info-plist "$BUILD_ROOT/AppIcon-Info.plist"

IDENTITY=${CODE_SIGN_IDENTITY:--}
codesign --force --deep --options runtime --entitlements "$ROOT/CopyPhoto.entitlements" --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "$APP"
