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

| Method                 | Direction     | `--arg`                                                                                           | Return Bundle Keys                                                                                                                                                                                                                                                                                             |
| ---------------------- | ------------- | ------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ping`                 | Mac → Android | _(none)_                                                                                          | `ok` (bool), `protocolVersion` (int), `companionVersionCode` (long), `advancedProtectionEnabled` (bool)                                                                                                                                                                                                        |
| `pullConfig`           | Android → Mac | _(none)_                                                                                          | `ok` (bool), `configBase64` (string — JSON matching `sync-config.schema.json`), `configRevision` (string, opaque — see [Conflict Resolution](#3-conflict-resolution))                                                                                                                                          |
| `pushConfig`           | Mac → Android | base64url JSON (`sync-config.schema.json`), plus optional `--extra expectedRevision:s:<revision>` | `ok` (bool), `appliedUpdatedAt` (string), `error` (string, optional), `errorCode` (string, optional — `configChanged` when `expectedRevision` is outdated). Also reconciles pending updates & notifications against newly ignored apps / synced Git pins.                                                      |
| `getInstalledPackages` | Android → Mac | _(none)_                                                                                          | `ok` (bool), `packagesBase64` (string — JSON array of installed packages with `packageName`, `versionCode`, `versionName`, `installerPackageName`, `initiatingPackageName`, `signerSha256`, `pastSignersSha256`). Also reconciles pending updates & clears notifications for apps updated/uninstalled via ADB. |
| `startSocketServer`    | Mac → Android | _(none)_                                                                                          | `ok` (bool), `socketName` (string, `teleporter_sync_<random_hex>`), `sessionToken` (64-hex random bearer token). Starts a single-use authenticated `localabstract:<socketName>` listener before Mac opens an `adb forward` tunnel for >256 KB pushes.                                                          |

### Provider Ownership Verification

Before invoking any `content call` RPC, Teleporter Studio verifies via `adb shell dumpsys package providers` that `studio.teleporter.companion.sync` resolves to `studio.teleporter.companion` (and checks any pinned Companion signing certificate SHA-256), preventing a rogue third-party app from squatting on the authority when Companion is not installed.

### Large Payload Fallback (`>256 KB`)

Android Binder transactions have a 1 MB buffer ceiling. Because `sync-config.json` and `getInstalledPackages` are typically <50 KB, `content call` is fast and sufficient. When a payload exceeds **256 KB**:

1. **Android → Mac (`pullConfig`, `getInstalledPackages`):** `SyncContentProvider` starts a single-use `LocalServerSocket` with a fresh random name `teleporter_sync_<24_hex>` and 256-bit `sessionToken`, returning `ok=true, useSocketFallback=true, socketName=<name>, sessionToken=<token>`.
2. **Mac → Android (`pushConfig`):** Teleporter Studio calls `startSocketServer` via `content call`, verifies `socketName` matches `^teleporter_sync_[0-9a-f]{16,64}$`, then opens `adb -s <serial> forward tcp:0 localabstract:<socketName>`.
3. **Framing, Mutual Authentication & Cleanup:** Requests (`{"method": "...", "arg": "...", "sessionToken": "...", "expectedRevision": "..."}`) and responses (`{"ok": true, "sessionToken": "...", ...}`) use 4-byte big-endian length-prefixed UTF-8 JSON (32 MiB cap). `SyncSocketServer` enforces both `SO_PEERCRED` UID == `Process.SHELL_UID` (`2000`) or self UID and constant-time `sessionToken` verification, echoes `sessionToken` back so macOS mutually authenticates the peer, and closes the listener after one authenticated exchange (or a 30s idle timeout). Teleporter Studio always removes the forward via a detached cleanup task (`adb -s <serial> forward --remove tcp:<port>`) even on task cancellation.

## 3. Conflict Resolution

- Each `sync-config.json` carries a top-level `updatedAt` (ISO-8601 UTC) reflecting the last local configuration modification (or synced timestamp), never fabricated at export time.
- Teleporter Studio stores a per-device baseline snapshot of the last successful sync and performs a deletion-safe 3-way merge when connecting, changing config, or completing installs/updates:
  - Additions, edits, and deletions (such as removing a repo or un-ignoring a package) made on only one side apply cleanly without resurrecting deleted items.
  - Concurrent conflicting edits to the same entry resolve via parsed `updatedAt` timestamps (preserving the higher `lastInstalledVersionCode` / non-nil signing pins on tracked Git apps).
- Neither side overwrites edits made while a sync is running:
  - **Mac:** the merge reads and saves local settings in one database transaction, after `pullConfig` returns.
  - **Android:** `pullConfig` returns `configRevision`, a hash of the settings content (excluding `updatedAt`) that Teleporter Studio treats as opaque and echoes as `expectedRevision` in `pushConfig`. Companion compares it with its current settings in the same transaction that applies the push. On a mismatch it writes nothing and returns `errorCode=configChanged`; Teleporter Studio then pulls and merges again, up to 3 attempts per sync, using the previously pulled settings as the merge baseline.
  - Both fields are optional, so `protocolVersion` stays `1`. If either app is too old to support them, the push is applied unconditionally.
- **Several phones:** `lastInstalledTag`, `lastInstalledReleaseId`, and `lastInstalledVersionCode` record the latest install on _any_ synced phone. Before treating an app as up to date because of them, each side checks that the phone's installed `versionCode` is at least `lastInstalledVersionCode`.
- **Secrets exclusion:** Optional GitHub Personal Access Tokens (PATs) are **never** included in `sync-config.json` or QR exports; each device stores its own optional token in macOS Keychain or Android Keystore-backed encrypted preferences.

## 4. Offline QR / JSON Fallback (Post-v1)

Planned for post-v1: exporting and importing `sync-config.json` directly (file or chunked QR code) on both apps for environments where USB ADB sync is unavailable.
