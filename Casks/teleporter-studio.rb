cask "teleporter-studio" do
  version "0.4.0"
  sha256 "eda3a81ac36459114bc9fe5e69323e7b329fee13eeebabbe7728f7ef2bb96cfe"

  url "https://github.com/abraham/teleporter/releases/download/v#{version}/TeleporterStudio-#{version}.dmg"
  name "Teleporter Studio"
  desc "Sideload and update Android apps on devices with Google Advanced Protection"
  homepage "https://teleporter.studio"

  depends_on arch: :arm64
  depends_on cask: "android-platform-tools"
  depends_on macos: :tahoe

  app "Teleporter Studio.app"

  zap trash: [
    "~/Library/Application Support/studio.teleporter.app",
    "~/Library/Caches/studio.teleporter.app",
    "~/Library/Preferences/studio.teleporter.app.plist",
  ]
end
