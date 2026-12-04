import AppKit
import SwiftUI
import TeleporterCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (@MainActor () -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
struct TeleporterStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @LocalState private var appState = AppState()

    var body: some Scene {
        Window("Teleporter Studio", id: "main") {
            ContentView(state: appState)
                .onAppear {
                    let state = appState
                    appDelegate.onTerminate = { [weak state] in
                        state?.shutdown()
                    }
                }
        }
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Git Repository…") {
                    appState.showingAddGitRepoSheet = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandMenu("Device") {
                Button("Refresh All Sources & Device") {
                    Task { await appState.refreshAllSourcesAndDevice() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(appState.isSyncingFDroid || appState.isRefreshingGitRepos || appState.isLoadingDevice)

                Button("Sync with Teleporter Companion") {
                    Task { await appState.syncWithCompanion() }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(appState.selectedDevice?.state.isReady != true || appState.isSyncingCompanion)

                Divider()

                Button("USB Setup Guide…") {
                    appState.showingUSBOnboarding = true
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])

                Button("Restart ADB Server") {
                    Task { await appState.restartADBServer() }
                }
                .disabled(appState.resolvedADBPath == nil)
            }
        }

        Settings {
            PreferencesSettingsView(state: appState)
        }
    }
}
