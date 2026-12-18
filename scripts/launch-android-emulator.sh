#!/usr/bin/env bash
set -euo pipefail

# Builds Teleporter Companion (Debug), starts an Android Emulator if none is running,
# installs and launches the app on the emulator, and optionally forwards JDWP for VS Code debugging.
#
# Usage: ./scripts/launch-android-emulator.sh [--debug] [--avd <name>] [--port <jdwp_port>]
# Optional env:
#   ANDROID_HOME / ANDROID_SDK_ROOT   Android SDK path (defaults to ~/Library/Android/sdk)
#   ANDROID_AVD                       Preferred AVD name (defaults to first non-CI AVD)
#   ANDROID_JDWP_PORT                 Local TCP port forwarded to app JDWP (default: 8700)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_ID="studio.teleporter.companion"
ACTIVITY="${APP_ID}/.MainActivity"
APK_PATH="$ROOT_DIR/android/app/build/outputs/apk/debug/app-debug.apk"

ENABLE_DEBUG=0
AVD_OVERRIDE="${ANDROID_AVD:-}"
JDWP_PORT="${ANDROID_JDWP_PORT:-8700}"

while [ $# -gt 0 ]; do
  case "$1" in
    --debug)
      ENABLE_DEBUG=1
      shift
      ;;
    --avd)
      AVD_OVERRIDE="${2:-}"
      shift 2
      ;;
    --port)
      JDWP_PORT="${2:-8700}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# Resolve Android SDK
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
if [ ! -d "$SDK_DIR" ]; then
  echo "Android SDK not found at $SDK_DIR. Set ANDROID_HOME and retry." >&2
  exit 1
fi
export ANDROID_HOME="$SDK_DIR"

# Prefer adb on PATH (e.g. Homebrew platform-tools) so we share the same adb server
# version with Teleporter Studio and other local tools, falling back to ANDROID_HOME.
ADB_BIN="$(command -v adb || true)"
if [ -z "$ADB_BIN" ] || [ ! -x "$ADB_BIN" ]; then
  ADB_BIN="$SDK_DIR/platform-tools/adb"
fi
if [ ! -x "$ADB_BIN" ]; then
  echo "adb not found in PATH or $SDK_DIR/platform-tools." >&2
  exit 1
fi

EMULATOR_BIN="$SDK_DIR/emulator/emulator"
if [ ! -x "$EMULATOR_BIN" ]; then
  echo "Android emulator binary not found at $EMULATOR_BIN." >&2
  exit 1
fi

# Resolve JDK 17 for Gradle (CI builds with JDK 17; AGP 9.5 requires 17+, and the default Homebrew java may be newer).
resolve_java_home() {
  if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
    local ver
    ver="$("$JAVA_HOME/bin/java" -version 2>&1 | head -n 1 || true)"
    if echo "$ver" | grep -qE '"(17|21)\.'; then
      echo "$JAVA_HOME"
      return 0
    fi
  fi
  for candidate in \
    "/opt/homebrew/opt/openjdk@17" \
    "/usr/local/opt/openjdk@17" \
    "/opt/homebrew/opt/openjdk@21" \
    "/Applications/Android Studio.app/Contents/jbr/Contents/Home"; do
    if [ -x "$candidate/bin/java" ]; then
      echo "$candidate"
      return 0
    fi
  done
  local detected
  detected="$(/usr/libexec/java_home -v 17 2>/dev/null || /usr/libexec/java_home -v 21 2>/dev/null || true)"
  if [ -n "$detected" ] && [ -x "$detected/bin/java" ]; then
    echo "$detected"
    return 0
  fi
  return 1
}

if RESOLVED_JAVA_HOME="$(resolve_java_home)"; then
  export JAVA_HOME="$RESOLVED_JAVA_HOME"
else
  echo "JDK 17 or 21 not found. Install openjdk@17 (brew install openjdk@17) or set JAVA_HOME." >&2
  exit 1
fi

find_running_emulator() {
  "$ADB_BIN" devices | awk '$1 ~ /^emulator-/ && $2 == "device" { print $1; exit }'
}

pick_avd() {
  if [ -n "$AVD_OVERRIDE" ]; then
    echo "$AVD_OVERRIDE"
    return 0
  fi
  local avds
  avds="$("$EMULATOR_BIN" -list-avds)"
  if [ -z "$avds" ]; then
    echo "No Android Virtual Devices (AVDs) found. Create one in Android Studio Device Manager." >&2
    return 1
  fi
  # Prefer an interactive/non-CI AVD (skip names prefixed with "ci") if available.
  local preferred
  preferred="$(printf '%s\n' "$avds" | grep -viE '^ci' | head -n 1 || true)"
  if [ -n "$preferred" ]; then
    echo "$preferred"
  else
    printf '%s\n' "$avds" | head -n 1
  fi
}

SERIAL="$(find_running_emulator || true)"
STARTED_EMULATOR=0

if [ -z "$SERIAL" ]; then
  AVD_NAME="$(pick_avd)"
  echo "Starting Android Emulator ($AVD_NAME)..."
  # Double-fork into a new session (reparented to PID 1 / launchd with /dev/null stdio)
  # so VS Code's preLaunchTask process-tree cleanup does not terminate the emulator on exit.
  python3 - "$EMULATOR_BIN" "$AVD_NAME" "${ANDROID_EMULATOR_ARGS:-}" <<'PY'
import os, shlex, sys

emulator_bin, avd_name, extra_args = sys.argv[1:4]
args = [emulator_bin, "-avd", avd_name, "-no-boot-anim"] + shlex.split(extra_args)
pid = os.fork()
if pid > 0:
    os.waitpid(pid, 0)
    sys.exit(0)

os.setsid()
pid2 = os.fork()
if pid2 > 0:
    os._exit(0)

devnull = os.open(os.devnull, os.O_RDWR)
os.dup2(devnull, 0)
os.dup2(devnull, 1)
os.dup2(devnull, 2)
if devnull > 2:
    os.close(devnull)

os.execv(emulator_bin, args)
PY
  STARTED_EMULATOR=1
else
  echo "Using running Android Emulator: $SERIAL"
fi

echo "Building Teleporter Companion debug APK (JAVA_HOME=$JAVA_HOME)..."
"$ROOT_DIR/android/gradlew" -p "$ROOT_DIR/android" assembleDebug

if [ ! -f "$APK_PATH" ]; then
  echo "Expected debug APK not found at $APK_PATH" >&2
  exit 1
fi

# Wait for the emulator to appear and finish booting.
if [ -z "$SERIAL" ]; then
  echo "Waiting for emulator to come online..."
  for _ in $(seq 1 90); do
    SERIAL="$(find_running_emulator || true)"
    if [ -n "$SERIAL" ]; then
      break
    fi
    sleep 1
  done
fi

if [ -z "$SERIAL" ]; then
  echo "Timed out waiting for Android Emulator to connect via adb." >&2
  exit 1
fi

echo "Waiting for emulator ($SERIAL) to finish booting..."
for _ in $(seq 1 120); do
  BOOT_COMPLETED="$("$ADB_BIN" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  if [ "$BOOT_COMPLETED" = "1" ] && "$ADB_BIN" -s "$SERIAL" shell pm path android >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if [ "$STARTED_EMULATOR" -eq 1 ]; then
  "$ADB_BIN" -s "$SERIAL" shell wm dismiss-keyguard >/dev/null 2>&1 || true
fi

echo "Installing $APK_PATH on $SERIAL..."
"$ADB_BIN" -s "$SERIAL" install -r "$APK_PATH"

if [ "$ENABLE_DEBUG" -eq 1 ]; then
  # Ensure a clean single PID so JDWP forwarding never targets a stale/exiting process.
  "$ADB_BIN" -s "$SERIAL" shell am force-stop "$APP_ID" >/dev/null 2>&1 || true
fi

echo "Launching $ACTIVITY on $SERIAL..."
"$ADB_BIN" -s "$SERIAL" shell am start -W -n "$ACTIVITY"

if [ "$ENABLE_DEBUG" -eq 1 ]; then
  APP_PID=""
  for _ in $(seq 1 30); do
    APP_PID="$("$ADB_BIN" -s "$SERIAL" shell pidof "$APP_ID" 2>/dev/null | tr -d '\r' | awk '{print $1}' || true)"
    if [ -n "$APP_PID" ]; then
      break
    fi
    sleep 0.5
  done

  if [ -z "$APP_PID" ]; then
    echo "Could not determine PID for $APP_ID on $SERIAL to attach JDWP debugger." >&2
    exit 1
  fi

  # Wait until adbd actually registers APP_PID as a JDWP-debuggable process so the
  # debug adapter does not connect before the ART JDWP agent is ready.
  if ! python3 - "$ADB_BIN" "$SERIAL" "$APP_PID" <<'PY'
import os, select, subprocess, sys, time

adb_bin, serial, target_pid = sys.argv[1:4]
proc = subprocess.Popen(
    [adb_bin, "-s", serial, "jdwp"],
    stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,
    bufsize=0,
)
fd = proc.stdout.fileno()
deadline = time.monotonic() + 15.0
buf = b""
found = False
try:
    while time.monotonic() < deadline and not found:
        remaining = max(0.05, deadline - time.monotonic())
        rlist, _, _ = select.select([fd], [], [], min(0.25, remaining))
        if not rlist:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            if line.decode("utf-8", errors="ignore").strip() == target_pid:
                found = True
                break
finally:
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()

sys.exit(0 if found else 1)
PY
  then
    echo "Timed out waiting for PID $APP_PID ($APP_ID) to register with JDWP on $SERIAL." >&2
    exit 1
  fi

  "$ADB_BIN" forward --remove "tcp:${JDWP_PORT}" >/dev/null 2>&1 || true
  "$ADB_BIN" -s "$SERIAL" forward "tcp:${JDWP_PORT}" "jdwp:${APP_PID}" >/dev/null
  echo "JDWP debugger forwarded: 127.0.0.1:${JDWP_PORT} -> ${SERIAL} pid ${APP_PID}"
fi
