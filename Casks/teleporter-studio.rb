cask "teleporter-studio" do
  version "0.5.0"
  sha256 "4a22e3769fb92941ddc8aea94b194005df6197e9c48b25d504dfcb7a115ad7aa"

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
