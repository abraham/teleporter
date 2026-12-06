#!/usr/bin/env bash
set -euo pipefail

# Builds Teleporter Studio (Debug) and assembles an ad-hoc-signed `Teleporter Studio.app`
# bundle inside `macos/.build/debug/` so VS Code Run & Debug launches a proper macOS app
# (window activation, Dock icon, menu bar, Info.plist) with full LLDB debug symbols.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MACOS_DIR="$ROOT_DIR/macos"

swift build --package-path "$MACOS_DIR" --product TeleporterStudio
BIN_DIR="$(swift build --package-path "$MACOS_DIR" --show-bin-path)"
BINARY_PATH="$BIN_DIR/TeleporterStudio"

if [ ! -x "$BINARY_PATH" ]; then
  echo "Expected binary not found at $BINARY_PATH" >&2
  exit 1
fi

DEBUG_DIR="$MACOS_DIR/.build/debug"
if [ ! -e "$DEBUG_DIR" ]; then
  ln -s "$BIN_DIR" "$DEBUG_DIR"
fi

APP_BUNDLE="$BIN_DIR/Teleporter Studio.app"
ICON_PATH="$MACOS_DIR/Packaging/AppIcon.icns"
INFO_PLIST_TEMPLATE="$MACOS_DIR/Packaging/Info.plist.template"
COPYRIGHT_YEAR="${COPYRIGHT_YEAR:-$(date +%Y)}"

mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BINARY_PATH" "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
chmod +x "$APP_BUNDLE/Contents/MacOS/TeleporterStudio"
cp "$ICON_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

python3 - \
  "$INFO_PLIST_TEMPLATE" \
  "$APP_BUNDLE/Contents/Info.plist" \
  "0.2.0-dev" \
  "dev" \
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

# Embed debuggable ad-hoc entitlements (get-task-allow so LLDB can attach/launch cleanly).
DEBUG_ENTITLEMENTS="$BIN_DIR/TeleporterStudio.debug.entitlements"
cat > "$DEBUG_ENTITLEMENTS" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <false/>
    <key>com.apple.security.get-task-allow</key>
    <true/>
</dict>
</plist>
PLIST

xattr -cr "$APP_BUNDLE"
codesign --force --entitlements "$DEBUG_ENTITLEMENTS" --sign - \
  "$APP_BUNDLE/Contents/MacOS/TeleporterStudio" >/dev/null 2>&1
codesign --force --entitlements "$DEBUG_ENTITLEMENTS" --sign - \
  "$APP_BUNDLE" >/dev/null 2>&1

echo "Built debug app bundle: $APP_BUNDLE"
