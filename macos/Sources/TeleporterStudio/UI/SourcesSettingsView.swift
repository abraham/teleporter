import SwiftUI
import TeleporterCore

struct SourcesSettingsView: View {
    @Bindable var state: AppState
    @LocalState private var githubTokenInput = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                GroupBox("F-Droid Repositories") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(state.fdroidRepos) { repo in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(repo.config.name)
                                        .font(.headline)
                                    Spacer()
                                    if let synced = repo.lastSyncedAt {
                                        Text("Synced \(synced)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(repo.config.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text("Pinned SHA-256: \(repo.config.fingerprintSha256)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 4)
                            Divider()
                        }

                        Button("Sync All F-Droid Repositories") {
                            Task { await state.syncFDroidRepos() }
                        }
                        .disabled(state.isSyncingFDroid)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("GitHub Personal Access Token (Optional)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Stored securely in macOS Keychain. Raises GitHub API quota from 60 to 5,000 requests/hour and enables private repositories.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            SecureField(
                                state.hasGitHubToken ? "Token saved in Keychain (enter new to replace)" : "ghp_…",
                                text: $githubTokenInput
                            )
                            .textFieldStyle(.roundedBorder)
                            Button("Save") {
                                state.saveGitHubToken(githubTokenInput)
                                githubTokenInput = ""
                            }
                            .disabled(githubTokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
                            if state.hasGitHubToken {
                                Button("Remove", role: .destructive) {
                                    state.saveGitHubToken("")
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("ADB Binary (Homebrew)") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Resolved Path") {
                            Text(state.resolvedADBPath ?? "Not found")
                                .font(.caption.monospaced())
                                .foregroundStyle(state.resolvedADBPath == nil ? .orange : .secondary)
                        }
                        TextField("Optional custom adb path override", text: $state.adbOverridePath)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                    }
                    .padding(6)
                }
            }
            .padding(20)
        }
    }
}
