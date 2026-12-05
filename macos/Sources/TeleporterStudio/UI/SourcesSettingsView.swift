import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct SourcesSettingsView: View {
    @Bindable var state: AppState
    @LocalState private var showingAddFDroidRepo = false

    var body: some View {
        @Bindable var device = state.device

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                GroupBox("F-Droid Repositories") {
                    VStack(alignment: .leading, spacing: 10) {
                        switch state.fdroid.reposState {
                        case .initial:
                            Text("F-Droid repositories have not been loaded yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        case .loading(previous: nil):
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Loading F-Droid repositories…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        case let .error(message, previous: nil):
                            AsyncErrorBanner(message: message) {
                                Task { await state.fdroid.reload() }
                            }
                        case .loading(previous: .some), .error(_, previous: .some), .success:
                            if let errorMessage = state.fdroid.reposState.errorMessage {
                                AsyncErrorBanner(message: errorMessage) {
                                    Task { await state.fdroid.reload() }
                                }
                            }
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
                                    Text("Pinned SHA-256: \(CertificateFingerprint.formatColonSeparated(repo.config.fingerprintSha256))")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                .padding(.vertical, 4)
                                Divider()
                            }
                        }

                        HStack {
                            Button(state.fdroid.isSyncing ? "Syncing…" : "Sync All F-Droid Repositories") {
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
                        switch state.updates.ignoredPackagesState {
                        case .initial:
                            Text("Ignored packages have not been loaded yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        case .loading(previous: nil):
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Loading ignored packages…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        case let .error(message, previous: nil):
                            AsyncErrorBanner(message: message) {
                                Task { await state.updates.reloadIgnoredPackages() }
                            }
                        case .loading(previous: .some), .error(_, previous: .some), .success:
                            if let errorMessage = state.updates.ignoredPackagesState.errorMessage {
                                AsyncErrorBanner(message: errorMessage) {
                                    Task { await state.updates.reloadIgnoredPackages() }
                                }
                            }
                            if state.updates.ignoredPackages.isEmpty {
                                Text("No apps are currently ignored from update checks.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(state.updates.ignoredPackages.sorted(), id: \.self) { pkg in
                                    IgnoredPackageRowView(
                                        packageName: pkg,
                                        displayName: state.displayName(forPackage: pkg),
                                        onResume: { state.updates.setIgnored(false, for: pkg) }
                                    )
                                }
                            }
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("GitHub Personal Access Token (Optional)") {
                    VStack(alignment: .leading, spacing: 8) {
                        GitHubTokenSettingsContent(
                            hasToken: state.hasGitHubToken,
                            onSaveToken: { state.saveGitHubToken($0) },
                            roundedBorder: true
                        )
                    }
                    .padding(6)
                }

                GroupBox("Teleporter Companion Release Source") {
                    VStack(alignment: .leading, spacing: 8) {
                        CompanionSourceSettingsContent(
                            companionRepoSlug: $device.companionRepoSlug,
                            roundedBorder: true
                        )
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
                        ADBBinarySettingsContent(
                            resolvedADBPath: device.resolvedADBPath,
                            adbOverridePath: $device.adbOverridePath,
                            roundedBorder: true
                        )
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
