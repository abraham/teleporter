#!/usr/bin/env bash
set -euo pipefail

# Builds Teleporter Studio (Release), assembles `Teleporter Studio.app`, signs it with
# Developer ID (when MACOS_SIGNING_IDENTITY is set) or ad-hoc (`-`), and packages a DMG + SHA-256.
#
# Usage: ./scripts/package-macos-dmg.sh <version> [output_dir]
# Optional env:
#   MACOS_SIGNING_IDENTITY   Developer ID Application identity (ad-hoc `-` if unset)
#   BUILD_NUMBER             CFBundleVersion (defaults to version)
#   MACOS_UNIVERSAL          Set to "1" to build arm64 + x86_64 universal binary

VERSION="${1:-0.3.0}"
VERSION="${VERSION#v}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${2:-$ROOT_DIR/dist/macos}"
BUILD_NUMBER="${BUILD_NUMBER:-$VERSION}"

mkdir -p "$OUT_DIR"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Building TeleporterStudio v${VERSION} (Release)..."
if [ "${MACOS_UNIVERSAL:-0}" = "1" ]; then
  swift build -c release --package-path "$ROOT_DIR/macos" --arch arm64 --arch x86_64 --product TeleporterStudio
  BIN_DIR="$(swift build -c release --package-path "$ROOT_DIR/macos" --arch arm64 --arch x86_64 --show-bin-path)"
else
  swift build -c release --package-path "$ROOT_DIR/macos" --product TeleporterStudio
  BIN_DIR="$(swift build -c release --package-path "$ROOT_DIR/macos" --show-bin-path)"
fi

BINARY_PATH="$BIN_DIR/TeleporterStudio"
if [ ! -x "$BINARY_PATH" ]; then
  echo "Expected binary not found at $BINARY_PATH" >&2
  exit 1
fi

APP_BUNDLE="$WORK_DIR/dmg-stage/Teleporter Studio.app"
ENTITLEMENTS_PATH="$ROOT_DIR/macos/Packaging/TeleporterStudio.entitlements"
ICON_PATH="$ROOT_DIR/macos/Packaging/AppIcon.icns"
COPYRIGHT_YEAR="${COPYRIGHT_YEAR:-$(date +%Y)}"

if [ ! -f "$ICON_PATH" ]; then
  echo "Expected app icon not found at $ICON_PATH" >&2
  exit 1
fi

mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BINARY_PATH" "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
chmod +x "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
cp "$ICON_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

python3 - \
  "$ROOT_DIR/macos/Packaging/Info.plist.template" \
  "$APP_BUNDLE/Contents/Info.plist" \
  "$VERSION" \
  "$BUILD_NUMBER" \
  "$COPYRIGHT_YEAR" <<'PY'
import sys
src, dst, version, build_number, year = sys.argv[1:6]
with open(src, "r", encoding="utf-8") as f:
    text = f.read()
text = (
    text.replace("__VERSION__", version)
    .replace("__BUILD_NUMBER__", build_number)
    .replace("__COPYRIGHT_YEAR__", year)
)
with open(dst, "w", encoding="utf-8") as f:
    f.write(text)
PY

plutil -lint "$APP_BUNDLE/Contents/Info.plist" >/dev/null
xattr -cr "$APP_BUNDLE"

# Sign nested executable first, then the outer .app bundle (inside-out; avoids deprecated --deep).
if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
  echo "Signing app bundle inside-out with Developer ID identity..."
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS_PATH" \
    --sign "$MACOS_SIGNING_IDENTITY" \
    "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS_PATH" \
    --sign "$MACOS_SIGNING_IDENTITY" \
    "$APP_BUNDLE"
else
  echo "MACOS_SIGNING_IDENTITY unset; applying inside-out ad-hoc signature..."
  codesign --force --entitlements "$ENTITLEMENTS_PATH" --sign - \
    "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
  codesign --force --entitlements "$ENTITLEMENTS_PATH" --sign - \
    "$APP_BUNDLE"
fi

codesign --verify --strict --verbose=2 "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
codesign --verify --strict --verbose=2 "$APP_BUNDLE"

ln -s /Applications "$WORK_DIR/dmg-stage/Applications"

DMG_PATH="$OUT_DIR/TeleporterStudio-${VERSION}.dmg"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "Teleporter Studio" \
  -srcfolder "$WORK_DIR/dmg-stage" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$MACOS_SIGNING_IDENTITY" "$DMG_PATH"
fi

SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
printf '%s  %s\n' "$SHA256" "$(basename "$DMG_PATH")" > "${DMG_PATH}.sha256"

echo "Packaged: $DMG_PATH"
echo "SHA-256:  $SHA256"
