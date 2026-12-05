cask "teleporter-studio" do
  version "0.2.0"
  sha256 "eaa05b592ead43070ed8bd512635999ae4327ed61571ed424d48c26595409f4c"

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
