import SwiftUI
import TeleporterCore

@main
struct TeleporterStudioApp: App {
    private let appState = AppState()

    var body: some Scene {
        WindowGroup("Teleporter Studio") {
            ContentView(state: appState)
        }
        .defaultSize(width: 1120, height: 720)
    }
}
