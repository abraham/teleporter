import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct SourcesSettingsView: View {
    @Bindable var state: AppState
    @LocalState private var githubTokenInput = ""
    @LocalState private var showingAddFDroidRepo = false

    var body: some View {
        @Bindable var device = state.device

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                GroupBox("F-Droid Repositories") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(state.fdroid.repos) { repo in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Toggle(
                                        repo.config.name,
                                        isOn: Binding(
                                            get: { repo.config.enabled },
                                            set: { state.fdroid.toggleRepo(id: repo.id, enabled: $0) }
                                        )
                                    )
                                    .font(.headline)

                                    Spacer()

                                    if let synced = repo.lastSyncedAt {
                                        Text("Synced \(synced)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }

                                    if repo.id != AppState.officialFDroidRepo.id {
                                        Button("Remove", role: .destructive) {
                                            state.fdroid.deleteRepo(id: repo.id)
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                Text(repo.config.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text("Pinned SHA-256: \(FingerprintValidator.formatColonSeparated(repo.config.fingerprintSha256))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 4)
                            Divider()
                        }

                        HStack {
                            Button("Sync All F-Droid Repositories") {
                                Task { await state.fdroid.syncRepos() }
                            }
                            .disabled(state.fdroid.isSyncing)

                            Button("Add F-Droid Repo…") {
                                showingAddFDroidRepo = true
                            }
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .sheet(isPresented: $showingAddFDroidRepo) {
                    AddFDroidRepoSheet(fdroid: state.fdroid)
                }

                GroupBox("Ignored Packages (\(state.updates.ignoredPackages.count))") {
                    VStack(alignment: .leading, spacing: 8) {
                        if state.updates.ignoredPackages.isEmpty {
                            Text("No apps are currently ignored from update checks.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(state.updates.ignoredPackages.sorted(), id: \.self) { pkg in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(state.displayName(forPackage: pkg))
                                            .font(.subheadline.weight(.medium))
                                        if state.displayName(forPackage: pkg) != pkg {
                                            Text(pkg)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Button("Resume Updates") {
                                        state.updates.setIgnored(false, for: pkg)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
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

                GroupBox("Teleporter Companion Release Source") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Teleporter Studio fetches and updates Teleporter Companion APKs directly from GitHub Releases.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("owner/repo (e.g. abraham/teleporter)", text: $device.companionRepoSlug)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                    }
                    .padding(6)
                }

                GroupBox("About Teleporter Studio") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Teleporter Studio v\(AppState.appVersion)")
                            .font(.headline)
                        Text("Bundle ID: studio.teleporter.app • teleporter.studio")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("ADB Binary (Homebrew)") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Resolved Path") {
                            Text(device.resolvedADBPath ?? "Not found")
                                .font(.caption.monospaced())
                                .foregroundStyle(device.resolvedADBPath == nil ? .orange : .secondary)
                        }
                        TextField("Optional custom adb path override", text: $device.adbOverridePath)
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

/// Native macOS Settings window (`⌘,`) for credentials, Companion release source, and ADB overrides.
struct PreferencesSettingsView: View {
    @Bindable var state: AppState
    @LocalState private var githubTokenInput = ""

    var body: some View {
        @Bindable var device = state.device

        Form {
            Section("GitHub Personal Access Token") {
                Text("Stored securely in macOS Keychain. Raises GitHub API quota from 60 to 5,000 requests/hour and enables private repositories.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    SecureField(
                        state.hasGitHubToken ? "Token saved in Keychain (enter new to replace)" : "ghp_…",
                        text: $githubTokenInput
                    )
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

            Section("Teleporter Companion") {
                TextField("GitHub Repo (owner/repo)", text: $device.companionRepoSlug)
                    .font(.body.monospaced())
                Text("Teleporter Studio fetches and updates Teleporter Companion APKs directly from GitHub Releases.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("ADB Binary") {
                LabeledContent("Resolved Path") {
                    Text(device.resolvedADBPath ?? "Not found")
                        .font(.caption.monospaced())
                        .foregroundStyle(device.resolvedADBPath == nil ? .orange : .secondary)
                }
                TextField("Custom adb path override", text: $device.adbOverridePath)
                    .font(.body.monospaced())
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

private struct AddFDroidRepoSheet: View {
    @Bindable var fdroid: FDroidCatalogStore
    @Environment(\.dismiss) private var dismiss

    @LocalState private var name = ""
    @LocalState private var url = ""
    @LocalState private var fingerprint = ""
    @LocalState private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add F-Droid Repository")
                .font(.title3.bold())

            Form {
                TextField("Name (e.g. IzzyOnDroid)", text: $name)
                TextField("HTTPS Repository URL", text: $url)
                TextField("Pinned Signing Certificate SHA-256 (64 hex chars)", text: $fingerprint)
            }
            .formStyle(.grouped)

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Repository") {
                    do {
                        try fdroid.addRepo(name: name, url: url, fingerprint: fingerprint)
                        dismiss()
                    } catch {
                        errorText = "\(error)"
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || fingerprint.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
