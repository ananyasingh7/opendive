#!/usr/bin/env bash
# ABOUTME: Builds the SwiftPM executable and assembles a signed OpenDive.app bundle under app/build/.
# ABOUTME: Usage: scripts/bundle.sh [debug|release]   (env: CODESIGN_IDENTITY, default "-" = ad-hoc)

set -euo pipefail

CONFIG="${1:-release}"
case "$CONFIG" in
  debug|release) ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 64 ;;
esac

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$APP_DIR/build"
BUNDLE="$BUILD_DIR/OpenDive.app"
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  IDENTITY="$CODESIGN_IDENTITY"
else
  # Prefer an existing valid local/developer code-signing identity so macOS TCC permissions persist across rebuilds.
  DETECTED="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*[A-F0-9]\{40\}[[:space:]]*"\(.*\)"$/\1/p' | head -n 1 || true)"
  IDENTITY="${DETECTED:--}"
fi

echo "==> swift build -c $CONFIG"
swift build --package-path "$APP_DIR" -c "$CONFIG" --product OpenDive
BIN_DIR="$(swift build --package-path "$APP_DIR" -c "$CONFIG" --show-bin-path)"

echo "==> assembling $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$BIN_DIR/OpenDive" "$BUNDLE/Contents/MacOS/OpenDive"
cp "$APP_DIR/Resources/Info.plist" "$BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"
plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null

echo "==> codesign (identity: $IDENTITY)"
SIGN_ARGS=(--force --sign "$IDENTITY" --entitlements "$APP_DIR/Resources/OpenDive.entitlements")
if [[ "$IDENTITY" == Developer\ ID* || "$IDENTITY" == Apple\ Development* ]]; then
  SIGN_ARGS+=(--options runtime --timestamp)
elif [[ "$IDENTITY" != "-" ]]; then
  SIGN_ARGS+=(--timestamp=none)
fi
codesign "${SIGN_ARGS[@]}" "$BUNDLE"
codesign --verify --strict "$BUNDLE"

echo "==> done: $BUNDLE (signed with: $IDENTITY)"
