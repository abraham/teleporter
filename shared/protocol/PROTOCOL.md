# Teleporter Local ADB Sync Protocol

Local, offline-first synchronization between **Teleporter Studio** (macOS, `studio.teleporter.app`) and **Teleporter Companion** (Android, `studio.teleporter.companion`) over USB ADB. No cloud backend, external server, or Google account is used.

## 1. Transport

Teleporter Companion exposes an exported `ContentProvider` at:

```text
content://studio.teleporter.companion.sync/config
```

### Caller Access Control (Mandatory)

Every `call()` and `query()` entry point in `SyncContentProvider` **must** verify:

```kotlin
val callingUid = Binder.getCallingUid()
require(callingUid == Process.SHELL_UID || callingUid == Process.myUid()) {
    "Access denied for UID $callingUid"
}
```

This restricts access strictly to USB ADB (`uid=2000`, `shell`) and Teleporter Companion itself—no other installed Android app can read or modify sync state.

## 2. Commands (`adb shell content call`)

All JSON payloads are UTF-8 encoded and base64url-encoded (without padding) when passed via `--arg` to avoid shell-escaping hazards.

| Method                 | Direction     | `--arg`                                    | Return Bundle Keys                                                                                                                                                                                                                                                                                             |
| ---------------------- | ------------- | ------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ping`                 | Mac → Android | _(none)_                                   | `ok` (bool), `protocolVersion` (int), `companionVersionCode` (long), `advancedProtectionEnabled` (bool)                                                                                                                                                                                                        |
| `pullConfig`           | Android → Mac | _(none)_                                   | `ok` (bool), `configBase64` (string — JSON matching `sync-config.schema.json`)                                                                                                                                                                                                                                 |
| `pushConfig`           | Mac → Android | base64url JSON (`sync-config.schema.json`) | `ok` (bool), `appliedUpdatedAt` (string), `error` (string, optional). Also reconciles pending updates & notifications against newly ignored apps / synced Git pins.                                                                                                                                            |
| `getInstalledPackages` | Android → Mac | _(none)_                                   | `ok` (bool), `packagesBase64` (string — JSON array of installed packages with `packageName`, `versionCode`, `versionName`, `installerPackageName`, `initiatingPackageName`, `signerSha256`, `pastSignersSha256`). Also reconciles pending updates & clears notifications for apps updated/uninstalled via ADB. |
| `startSocketServer`    | Mac → Android | _(none)_                                   | `ok` (bool), `socketName` (string, `"teleporter_sync"`). Ensures `localabstract:teleporter_sync` is listening before Mac opens an `adb forward` tunnel for >256 KB pushes.                                                                                                                                     |

### Large Payload Fallback (`>256 KB`)

Android Binder transactions have a 1 MB buffer ceiling. Because `sync-config.json` and `getInstalledPackages` are typically <50 KB, `content call` is fast and sufficient. When a payload exceeds **256 KB**:

1. **Android → Mac (`pullConfig`, `getInstalledPackages`):** `SyncContentProvider` starts `LocalServerSocket("teleporter_sync")` and returns `ok=true, useSocketFallback=true, socketName=teleporter_sync`.
2. **Mac → Android (`pushConfig`):** Teleporter Studio calls `startSocketServer` via `content call`, then opens `adb -s <serial> forward tcp:0 localabstract:teleporter_sync`.
3. **Framing & Access Control:** Requests (`{"method": "...", "arg": "..."}`) and responses (`{"ok": true, ...}`) use 4-byte big-endian length-prefixed UTF-8 JSON (32 MiB cap). `SyncSocketServer` enforces `LocalSocket.peerCredentials.uid` (`SO_PEERCRED`) == `Process.SHELL_UID` (`2000`) or self UID on every connection, and Teleporter Studio always removes the forward via `adb -s <serial> forward --remove tcp:<port>`.

## 3. Conflict Resolution

- Each `sync-config.json` carries a top-level `updatedAt` (ISO-8601 UTC) reflecting the last local configuration modification (or synced timestamp), never fabricated at export time.
- Teleporter Studio stores a per-device baseline snapshot of the last successful sync and performs a deletion-safe 3-way merge when connecting, changing config, or completing installs/updates:
  - Additions, edits, and deletions (such as removing a repo or un-ignoring a package) made on only one side apply cleanly without resurrecting deleted items.
  - Concurrent conflicting edits to the same entry resolve via parsed `updatedAt` timestamps (preserving the higher `lastInstalledVersionCode` / non-nil signing pins on tracked Git apps).
- **Secrets exclusion:** Optional GitHub Personal Access Tokens (PATs) are **never** included in `sync-config.json` or QR exports; each device stores its own optional token in macOS Keychain or Android Keystore-backed encrypted preferences.

## 4. Offline QR / JSON Fallback (Post-v1)

Planned for post-v1: exporting and importing `sync-config.json` directly (file or chunked QR code) on both apps for environments where USB ADB sync is unavailable.
