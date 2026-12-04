import SwiftUI
import TeleporterCore

struct ContentView: View {
    private let adbPath = ADBLocator.locate()

    var body: some View {
        NavigationSplitView {
            List {
                Label("Updates", systemImage: "arrow.down.circle")
                Label("F-Droid Catalog", systemImage: "square.grid.2x2")
                Label("GitHub / Git Repos", systemImage: "shippingbox")
                Label("Installed", systemImage: "iphone")
                Label("Sources & Settings", systemImage: "gearshape")
            }
            .navigationTitle("Teleporter Studio")
        } detail: {
            VStack(spacing: 12) {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 40))
                Text("Teleporter Studio")
                    .font(.title2.bold())
                if let adbPath {
                    Text("ADB detected: \(adbPath)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("ADB not found. Install via: brew install --cask android-platform-tools")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding()
        }
        .frame(minWidth: 720, minHeight: 480)
    }
}
