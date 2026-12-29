# Teleporter

Install and update Android apps from F-Droid and GitHub Releases on phones with Google Advanced Protection enabled.

Google Advanced Protection blocks installing apps directly on your phone, but still allows installing apps from a computer over USB. Teleporter makes that simple with two apps that work together without any cloud account:

- Teleporter Studio (macOS) — Browse F-Droid and custom GitHub/Git repositories, install apps in one click, and update everything at once over USB.
- Teleporter Companion (Android) — Watches your installed apps, checks daily for new versions, and sends a notification when updates are ready to install from your Mac.

## Install (macOS)

Requires a Mac with Apple silicon and macOS 26 or later. Homebrew is the only tool required — installing the cask automatically installs `android-platform-tools` (`adb`):

```bash
brew tap abraham/teleporter https://github.com/abraham/teleporter
brew install --cask teleporter-studio
```

Because builds are not yet Apple-notarized, allow macOS Gatekeeper once before first launch:

```bash
xattr -dr com.apple.quarantine "/Applications/Teleporter Studio.app"
```

### Installing Teleporter Companion (Android)

1. On your Android phone, enable USB debugging in Developer Options and unlock your screen.
2. Connect your phone to your Mac with a data-capable USB cable and accept the "Allow USB debugging?" prompt.
3. In Teleporter Studio, click your phone's name in the toolbar, then click Install Companion (fetches the signed `teleporter-companion` APK from GitHub Releases and syncs your repositories).

## Repository Layout

- `macos/` — Teleporter Studio (`Swift 6` / `SwiftUI` / `GRDB` SQLite + FTS5)
- `android/` — Teleporter Companion (`Kotlin` / `Jetpack Compose` / `Room` / `WorkManager`)
- `shared/` — Sync config JSON schema, local ADB sync protocol spec, and signed test fixtures
- `Casks/` — Homebrew Cask (`teleporter-studio.rb`)
- `scripts/` — Packaging, cask update, and fixture generation scripts
- `site/` — [teleporter.studio](https://teleporter.studio) website (plain HTML, CSS, and JavaScript)

## Development

```bash
# macOS build & tests
swift build --package-path macos
swift test --package-path macos

# Regenerate macos/Packaging/AppIcon.icns (keep in sync with the Android launcher vectors)
swift scripts/generate-macos-icon.swift

# Package macOS DMG locally (requires the macOS 26 SDK or later)
./scripts/package-macos-dmg.sh 0.5.0 dist/macos

# Android build & tests (JDK 17)
./android/gradlew -p android :core:test testDebugUnitTest assembleDebug

# Serve the website at http://localhost:8080
npm start

# Validate shared protocol schema & signed fixtures
python3 scripts/validate-fixtures.py
```

## License

MIT — see [LICENSE](./LICENSE).
