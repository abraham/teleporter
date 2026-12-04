cask "teleporter-studio" do
  version "0.1.1"
  sha256 "8589b4773ebc7b9cbaa7f766f9cbe1c9aef91591788a1bc28a5ca16ff0e77bf3"

  url "https://github.com/abraham/teleporter/releases/download/v#{version}/TeleporterStudio-#{version}.dmg"
  name "Teleporter Studio"
  desc "Sideload and update Android apps on devices with Google Advanced Protection"
  homepage "https://teleporter.studio"

  depends_on macos: :sonoma
  depends_on cask: "android-platform-tools"

  app "Teleporter Studio.app"

  zap trash: [
    "~/Library/Application Support/studio.teleporter.app",
    "~/Library/Caches/studio.teleporter.app",
    "~/Library/Preferences/studio.teleporter.app.plist",
  ]
end
