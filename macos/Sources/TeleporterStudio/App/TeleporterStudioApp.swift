import AppKit
import SwiftUI
import TeleporterCore
import TeleporterPresentation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState, appState.hasPendingWrites else { return .terminateNow }
        Task {
            await appState.finishPendingWrites()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.shutdown()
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
                    appDelegate.appState = appState
                }
        }
        .defaultSize(width: 1120, height: 720)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Git Repository…") {
                    appState.gitRepos.showingAddSheet = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandGroup(after: .sidebar) {
                Divider()
                ForEach(Array(SidebarSection.allCases.enumerated()), id: \.element.id) { index, section in
                    Button(section.rawValue) {
                        appState.selectedSection = section
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }

            CommandMenu("Device") {
                Button("Refresh All Sources & Device") {
                    Task { await appState.refreshAllSourcesAndDevice() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(appState.fdroid.isSyncing || appState.gitRepos.isRefreshing || appState.device.isLoadingDevice)

                Button("Sync with Teleporter Companion") {
                    Task { await appState.device.syncWithCompanion() }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(appState.device.selectedDevice?.state.isReady != true || appState.device.isSyncingCompanion)

                Divider()

                Button("USB Setup Guide…") {
                    appState.alerts.showingUSBOnboarding = true
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])

                Button("Restart ADB Server") {
                    Task { await appState.device.restartADBServer() }
                }
                .disabled(appState.device.resolvedADBPath == nil)
            }
        }

        Settings {
            PreferencesSettingsView(state: appState)
        }

        MenuBarExtra {
            MenuBarExtraContentView(state: appState)
        } label: {
            let updateCount = appState.updates.report.eligibleUpdates.count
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
        let readiness = state.device.usbReadiness
        let updateCount = state.updates.report.eligibleUpdates.count
        let isUpdating = state.updates.batchProgress?.isRunning == true

        Text(state.device.statusHeadline)
            .font(.headline)

        if case let .ready(_, props) = readiness, let props {
            Text("Android \(props.androidRelease)\(props.isAdvancedProtectionEnabled == true ? " • AAPM" : "")")
        }

        if state.device.selectedDevice?.state.isReady == true {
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
        .disabled(state.device.selectedDevice?.state.isReady != true || updateCount == 0 || isUpdating)

        Button("Refresh All Sources & Device") {
            Task { await state.refreshAllSourcesAndDevice() }
        }
        .disabled(state.fdroid.isSyncing || state.gitRepos.isRefreshing || state.device.isLoadingDevice)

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
