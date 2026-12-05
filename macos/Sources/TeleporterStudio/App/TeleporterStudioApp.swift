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

        MenuBarExtra {
            MenuBarExtraContentView(state: appState)
        } label: {
            let updateCount = appState.updateReport.eligibleUpdates.count
            if updateCount > 0 {
                Label("\(updateCount)", systemImage: "arrow.down.circle.fill")
            } else {
                Image(systemName: "arrow.triangle.2.circlepath.circle")
            }
        }
    }
}

private struct MenuBarExtraContentView: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let readiness = state.usbReadiness
        let updateCount = state.updateReport.eligibleUpdates.count
        let isUpdating = state.batchProgress?.isRunning == true

        Text(readiness.headline)
            .font(.headline)

        if case let .ready(_, props) = readiness, let props {
            Text("Android \(props.androidRelease)\(props.isAdvancedProtectionEnabled == true ? " • AAPM" : "")")
        }

        if state.selectedDevice?.state.isReady == true {
            if updateCount > 0 {
                Text("\(updateCount) app update(s) available")
            } else {
                Text("All managed apps up to date")
            }
        }

        Divider()

        Button(isUpdating ? "Updating…" : "Update All (\(updateCount))") {
            openMainWindow()
            state.selectedSection = .updates
            Task { await state.updateAllEligible() }
        }
        .disabled(state.selectedDevice?.state.isReady != true || updateCount == 0 || isUpdating)

        Button("Refresh All Sources & Device") {
            Task { await state.refreshAllSourcesAndDevice() }
        }
        .disabled(state.isSyncingFDroid || state.isRefreshingGitRepos || state.isLoadingDevice)

        Divider()

        Button("Open Teleporter Studio") {
            openMainWindow()
        }

        Button("Quit Teleporter Studio") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
