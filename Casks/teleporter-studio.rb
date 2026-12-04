cask "teleporter-studio" do
  version "0.1.0"
  sha256 :no_check # Updated automatically on tagged release

  url "https://github.com/teleporter-studio/teleporter/releases/download/v#{version}/TeleporterStudio-#{version}.dmg"
  name "Teleporter Studio"
  desc "Sideload and update Android apps on devices with Google Advanced Protection"
  homepage "https://teleporter.studio"

  depends_on macos: ">= :sonoma"
  depends_on cask: "android-platform-tools"

  app "Teleporter Studio.app"

  zap trash: [
    "~/Library/Application Support/studio.teleporter.app",
    "~/Library/Caches/studio.teleporter.app",
    "~/Library/Preferences/studio.teleporter.app.plist",
  ]
end
