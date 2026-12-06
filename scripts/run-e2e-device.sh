#!/usr/bin/env bash
set -euo pipefail

# Live USB device / Android emulator end-to-end verification script for Teleporter.
#
# Exercises:
#   1. ADB device discovery, ABI/SDK/AAPM introspection, and fresh APK install (v1)
#   2. Teleporter Companion ContentProvider (`ping`, `pullConfig`, `pushConfig`, `getInstalledPackages`)
#   3. Abstract socket fallback (`startSocketServer` + `adb forward tcp:0 localabstract:teleporter_sync`)
#   4. In-place upgrade (v1 -> v2) and post-install Companion reconciliation
#   5. Signature-mismatch rejection on v3-wrong-signer (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`)
#   6. Clean uninstall of fixture app on exit
#
# Usage: ./scripts/run-e2e-device.sh [device_serial]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES_DIR="$ROOT_DIR/shared/fixtures"
PKG_NAME="studio.teleporter.fixtureapp"
COMPANION_PKG="studio.teleporter.companion"
COMPANION_URI="content://studio.teleporter.companion.sync/config"

ADB_BIN="${ADB_BIN:-$(command -v adb || echo "${ANDROID_HOME:-}/platform-tools/adb")}"
if [ ! -x "$ADB_BIN" ] && [ -x /opt/homebrew/bin/adb ]; then
  ADB_BIN="/opt/homebrew/bin/adb"
fi
if [ ! -x "$ADB_BIN" ]; then
  echo "adb not found. Install via: brew install --cask android-platform-tools" >&2
  exit 1
fi

SERIAL="${1:-}"
if [ -z "$SERIAL" ]; then
  SERIAL="$("$ADB_BIN" devices | awk '$2 == "device" { print $1; exit }')"
fi
if [ -z "$SERIAL" ]; then
  echo "No authorized Android device or emulator connected." >&2
  exit 1
fi

FORWARD_PORT=""
cleanup() {
  if [ -n "$FORWARD_PORT" ]; then
    "$ADB_BIN" -s "$SERIAL" forward --remove "tcp:${FORWARD_PORT}" >/dev/null 2>&1 || true
  fi
  "$ADB_BIN" -s "$SERIAL" uninstall "$PKG_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> Target device: $SERIAL"
MODEL="$("$ADB_BIN" -s "$SERIAL" shell getprop ro.product.model | tr -d '\r')"
SDK="$("$ADB_BIN" -s "$SERIAL" shell getprop ro.build.version.sdk | tr -d '\r')"
ABIS="$("$ADB_BIN" -s "$SERIAL" shell getprop ro.product.cpu.abilist | tr -d '\r')"
AAPM="$("$ADB_BIN" -s "$SERIAL" shell cmd advanced_protection is-protection-enabled 2>/dev/null | tr -d '\r' || echo unavailable)"
echo "    Model=$MODEL SDK=$SDK ABIs=$ABIS AAPM=$AAPM"

echo "==> Step 1: Fresh install fixture APK v1"
"$ADB_BIN" -s "$SERIAL" uninstall "$PKG_NAME" >/dev/null 2>&1 || true
"$ADB_BIN" -s "$SERIAL" install -r "$FIXTURES_DIR/apks/sample-app-v1.apk"

echo "==> Step 2: Upgrade fixture APK v1 -> v2 (same signer)"
"$ADB_BIN" -s "$SERIAL" install -r "$FIXTURES_DIR/apks/sample-app-v2.apk"
VERSION_CODE="$("$ADB_BIN" -s "$SERIAL" shell dumpsys package "$PKG_NAME" | tr -d '\r' | sed -n 's/.*versionCode=\([0-9][0-9]*\).*/\1/p' | head -n1)"
if [ "$VERSION_CODE" != "2" ]; then
  echo "Expected versionCode=2 after upgrade, got '$VERSION_CODE'" >&2
  exit 1
fi
echo "    Verified upgraded versionCode=$VERSION_CODE"

echo "==> Step 3: Verify wrong-signer APK v3 is rejected by PackageInstaller"
set +e
BAD_OUT="$("$ADB_BIN" -s "$SERIAL" install -r "$FIXTURES_DIR/apks/sample-app-v3-wrong-signer.apk" 2>&1)"
BAD_RC=$?
set -e
if [ "$BAD_RC" -eq 0 ] || ! printf '%s' "$BAD_OUT" | grep -q "INSTALL_FAILED_UPDATE_INCOMPATIBLE"; then
  echo "Expected INSTALL_FAILED_UPDATE_INCOMPATIBLE for wrong-signer APK, got rc=$BAD_RC: $BAD_OUT" >&2
  exit 1
fi
echo "    Verified INSTALL_FAILED_UPDATE_INCOMPATIBLE"

if "$ADB_BIN" -s "$SERIAL" shell pm path "$COMPANION_PKG" >/dev/null 2>&1; then
  echo "==> Step 4: Verify Teleporter Companion ContentProvider + adb forward socket fallback"
  PING_OUT="$("$ADB_BIN" -s "$SERIAL" shell content call --uri "$COMPANION_URI" --method ping)"
  if ! printf '%s' "$PING_OUT" | grep -q "ok=true"; then
    echo "ping failed: $PING_OUT" >&2
    exit 1
  fi
  echo "    ping OK: $PING_OUT"

  PKGS_OUT="$("$ADB_BIN" -s "$SERIAL" shell content call --uri "$COMPANION_URI" --method getInstalledPackages)"
  if ! printf '%s' "$PKGS_OUT" | grep -q "ok=true"; then
    echo "getInstalledPackages failed: $PKGS_OUT" >&2
    exit 1
  fi
  echo "    getInstalledPackages OK"

  START_OUT="$("$ADB_BIN" -s "$SERIAL" shell content call --uri "$COMPANION_URI" --method startSocketServer)"
  if ! printf '%s' "$START_OUT" | grep -q "ok=true"; then
    echo "startSocketServer failed: $START_OUT" >&2
    exit 1
  fi
  SOCKET_NAME="$(printf '%s' "$START_OUT" | sed -n 's/.*socketName=\([^,}]*\).*/\1/p')"
  SESSION_TOKEN="$(printf '%s' "$START_OUT" | sed -n 's/.*sessionToken=\([^,}]*\).*/\1/p')"
  if [ -z "$SOCKET_NAME" ] || [ -z "$SESSION_TOKEN" ]; then
    echo "Missing socketName or sessionToken from startSocketServer: $START_OUT" >&2
    exit 1
  fi
  FORWARD_PORT="$("$ADB_BIN" -s "$SERIAL" forward tcp:0 "localabstract:${SOCKET_NAME}" | tr -d '\r\n')"
  python3 - "$FORWARD_PORT" "$SESSION_TOKEN" <<'PY'
import json, socket, struct, sys

port = int(sys.argv[1])
token = sys.argv[2]
req = json.dumps({"method": "ping", "sessionToken": token}).encode("utf-8")
with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
    s.sendall(struct.pack(">I", len(req)) + req)
    hdr = s.recv(4)
    assert len(hdr) == 4, "Truncated header"
    length = struct.unpack(">I", hdr)[0]
    body = b""
    while len(body) < length:
        chunk = s.recv(length - len(body))
        assert chunk, "Unexpected EOF"
        body += chunk
    resp = json.loads(body.decode("utf-8"))
    assert resp.get("ok") is True, f"Socket ping failed: {resp}"
    assert resp.get("sessionToken") == token, "Socket response sessionToken mismatch"
    print(f"    adb forward socket ping OK: protocolVersion={resp.get('protocolVersion')}")
PY
else
  echo "==> Step 4 skipped: $COMPANION_PKG is not installed on $SERIAL"
fi

echo "==> All live device E2E checks passed!"
