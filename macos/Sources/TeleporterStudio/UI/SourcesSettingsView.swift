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
                        InlineAsyncStateView(
                            state: state.fdroid.reposState,
                            initialMessage: "F-Droid repositories have not been loaded yet.",
                            loadingMessage: "Loading F-Droid repositories…",
                            onRetry: { Task { await state.fdroid.reload() } }
                        ) { _ in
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
                                            RelativeSyncDateText(isoTimestamp: synced)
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
                                    let formattedFingerprint = CertificateFingerprint.formatColonSeparated(repo.config.fingerprintSha256)
                                    HStack(spacing: 6) {
                                        Text("Pinned SHA-256: \(formattedFingerprint)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                        CopyButton(text: formattedFingerprint, label: "fingerprint", iconOnly: true)
                                    }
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
                        InlineAsyncStateView(
                            state: state.updates.ignoredPackagesState,
                            initialMessage: "Ignored packages have not been loaded yet.",
                            loadingMessage: "Loading ignored packages…",
                            onRetry: { Task { await state.updates.reloadIgnoredPackages() } }
                        ) { _ in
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
