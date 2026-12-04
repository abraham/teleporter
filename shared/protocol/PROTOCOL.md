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

| Method                 | Direction     | `--arg`                                    | Return Bundle Keys                                                                                                                                                                                               |
| ---------------------- | ------------- | ------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ping`                 | Mac → Android | _(none)_                                   | `ok` (bool), `protocolVersion` (int), `companionVersionCode` (long), `advancedProtectionEnabled` (bool)                                                                                                          |
| `pullConfig`           | Android → Mac | _(none)_                                   | `ok` (bool), `configBase64` (string — JSON matching `sync-config.schema.json`)                                                                                                                                   |
| `pushConfig`           | Mac → Android | base64url JSON (`sync-config.schema.json`) | `ok` (bool), `appliedUpdatedAt` (string), `error` (string, optional)                                                                                                                                             |
| `getInstalledPackages` | Android → Mac | _(none)_                                   | `ok` (bool), `packagesBase64` (string — JSON array of installed packages with `packageName`, `versionCode`, `versionName`, `installerPackageName`, `initiatingPackageName`, `signerSha256`, `pastSignersSha256`) |

### Size Limit Note

Android Binder transactions have a 1 MB buffer ceiling. Because `sync-config.json` and `getInstalledPackages` are typically <50 KB, `content call` is fast and sufficient. If a payload ever exceeds 256 KB, Teleporter falls back to `adb forward tcp:<ephemeral> localabstract:teleporter_sync`.

## 3. Conflict Resolution

- Each `sync-config.json` carries a top-level `updatedAt` (ISO-8601 UTC).
- When Teleporter Studio connects to a device, it calls `pullConfig`:
  - If only one side changed since the last synced timestamp, the newer side wins automatically.
  - If both sides changed while disconnected, Teleporter Studio merges non-overlapping source additions and prompts the user only on conflicting edits to the same source ID.
- **Secrets exclusion:** Optional GitHub Personal Access Tokens (PATs) are **never** included in `sync-config.json` or QR exports; each device stores its own optional token in macOS Keychain or Android Keystore-backed encrypted preferences.

## 4. Offline QR / JSON Fallback

Both apps can export and import `sync-config.json` directly (file or chunked QR code) for environments where ADB sync is unavailable.
