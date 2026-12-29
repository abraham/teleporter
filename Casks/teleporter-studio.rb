cask "teleporter-studio" do
  version "0.3.0"
  sha256 "0fb627f340320b98aaa2a11a3578a9442f5c3fe6b4e11c5a4cb5527a77b74cb6"

  url "https://github.com/abraham/teleporter/releases/download/v#{version}/TeleporterStudio-#{version}.dmg"
  name "Teleporter Studio"
  desc "Sideload and update Android apps on devices with Google Advanced Protection"
  homepage "https://teleporter.studio"

  depends_on arch: :arm64
  depends_on cask: "android-platform-tools"
  depends_on macos: :sonoma

  app "Teleporter Studio.app"

  zap trash: [
    "~/Library/Application Support/studio.teleporter.app",
    "~/Library/Caches/studio.teleporter.app",
    "~/Library/Preferences/studio.teleporter.app.plist",
  ]
end
