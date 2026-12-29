import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Native macOS Settings window (`⌘,`) for credentials, Companion release source, and ADB overrides.
struct PreferencesSettingsView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var device = state.device

        Form {
            Section("Menu Bar") {
                Toggle("Show Teleporter Studio in the menu bar", isOn: $state.showsMenuBarIcon)
            }

            Section("GitHub Personal Access Token") {
                GitHubTokenSettingsContent(
                    tokenState: state.gitHubTokenState,
                    onSaveToken: { await state.saveGitHubToken($0) }
                )
            }

            Section("Teleporter Companion") {
                CompanionSourceSettingsContent(companionRepoSlug: $device.companionRepoSlug)
            }

            Section("ADB Binary") {
                ADBBinarySettingsContent(
                    resolvedADBPath: device.resolvedADBPath,
                    adbOverridePath: $device.adbOverridePath,
                    onRecheckADB: {
                        device.refreshADBPath()
                        device.startMonitoringDevices()
                    },
                    onRestartADB: {
                        Task { await device.restartADBServer() }
                    }
                )
            }

            Section("About") {
                LabeledContent("Version", value: "v\(AppState.appVersion)")
                LabeledContent("Bundle ID") {
                    HStack(spacing: 6) {
                        Text("studio.teleporter.app").font(.caption.monospaced()).textSelection(.enabled)
                        CopyButton(text: "studio.teleporter.app", label: "bundle ID", iconOnly: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 380)
    }
}
