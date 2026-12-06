import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Native macOS Settings window (`⌘,`) for credentials, Companion release source, and ADB overrides.
struct PreferencesSettingsView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var device = state.device

        Form {
            Section("GitHub Personal Access Token") {
                GitHubTokenSettingsContent(
                    hasToken: state.hasGitHubToken,
                    onSaveToken: { state.saveGitHubToken($0) }
                )
            }

            Section("Teleporter Companion") {
                CompanionSourceSettingsContent(companionRepoSlug: $device.companionRepoSlug)
            }

            Section("ADB Binary") {
                ADBBinarySettingsContent(
                    resolvedADBPath: device.resolvedADBPath,
                    adbOverridePath: $device.adbOverridePath
                )
            }

            Section("About") {
                LabeledContent("Version", value: "v\(AppState.appVersion)")
                LabeledContent("Bundle ID") {
                    Text("studio.teleporter.app").font(.caption.monospaced())
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 380)
    }
}
