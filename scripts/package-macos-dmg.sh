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

if [ $# -lt 1 ]; then
  echo "Usage: $0 <version> [output_dir]" >&2
  exit 1
fi

VERSION="${1#v}"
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
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BINARY_PATH" "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
chmod +x "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"

sed \
  -e "s/__VERSION__/${VERSION}/g" \
  -e "s/__BUILD_NUMBER__/${BUILD_NUMBER}/g" \
  "$ROOT_DIR/macos/Packaging/Info.plist.template" > "$APP_BUNDLE/Contents/Info.plist"

if [ -n "${MACOS_SIGNING_IDENTITY:-}" ]; then
  echo "Signing app bundle with Developer ID identity..."
  codesign --force --deep --options runtime --timestamp \
    --entitlements "$ROOT_DIR/macos/Packaging/TeleporterStudio.entitlements" \
    --sign "$MACOS_SIGNING_IDENTITY" \
    "$APP_BUNDLE"
else
  echo "MACOS_SIGNING_IDENTITY unset; applying ad-hoc signature..."
  codesign --force --deep --sign - "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"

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
