import SwiftUI
import TeleporterCore
import TeleporterPresentation

enum SourceSelection: Hashable {
    case fdroidRepo(String)
    case ignoredApps
}

struct SourcesListView: View {
    @Bindable var state: AppState
    @Binding var selection: SourceSelection?
    @LocalState private var showingAddFDroidRepo = false

    var body: some View {
        AsyncStateView(
            state: state.fdroid.reposState,
            loadingTitle: "Loading F-Droid Repositories…",
            errorTitle: "Could Not Load F-Droid Repositories",
            onRetry: { Task { await state.fdroid.reload() } },
            initialContent: {
                ContentUnavailableView {
                    Label("F-Droid Repositories", systemImage: "books.vertical")
                } description: {
                    Text("Load configured F-Droid repositories or add a custom signed repository.")
                } actions: {
                    Button("Reload Sources") {
                        Task { await state.fdroid.reload() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        ) { _ in
            List(selection: $selection) {
                Section("F-Droid Repositories (\(state.fdroid.repos.count))") {
                    ForEach(state.fdroid.repos) { repo in
                        FDroidRepoRowView(repo: repo)
                            .tag(SourceSelection.fdroidRepo(repo.id))
                            .contextMenu {
                                Button(repo.config.enabled ? "Disable Repository" : "Enable Repository") {
                                    state.fdroid.toggleRepo(id: repo.id, enabled: !repo.config.enabled)
                                }
                                Button("Sync All F-Droid Repositories") {
                                    Task { await state.fdroid.syncRepos() }
                                }
                                .disabled(state.fdroid.isSyncing)
                                if repo.id != AppState.officialFDroidRepo.id {
                                    Divider()
                                    Button("Remove Repository", role: .destructive) {
                                        if selection == .fdroidRepo(repo.id) {
                                            selection = .fdroidRepo(AppState.officialFDroidRepo.id)
                                        }
                                        state.fdroid.deleteRepo(id: repo.id)
                                    }
                                }
                            }
                    }
                }

                Section("Update Rules") {
                    Label("Ignored Apps", systemImage: "eye.slash")
                        .badge(state.updates.ignoredPackages.count)
                        .tag(SourceSelection.ignoredApps)
                }
            }
            .listStyle(.inset)
        }
        .sheet(isPresented: $showingAddFDroidRepo) {
            AddFDroidRepoSheet(fdroid: state.fdroid)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await state.fdroid.syncRepos() }
                } label: {
                    if state.fdroid.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Sync F-Droid", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(state.fdroid.isSyncing)
                .accessibilityLabel(state.fdroid.isSyncing ? "Syncing F-Droid" : "Sync F-Droid")
                .help("Sync all enabled F-Droid repositories")

                Button {
                    showingAddFDroidRepo = true
                } label: {
                    Label("Add F-Droid Repo", systemImage: "plus")
                }
                .help("Add a custom F-Droid repository")
            }
        }
    }
}

private struct FDroidRepoRowView: View {
    let repo: StoredFDroidRepo

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(repo.config.enabled ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(repo.config.name)
                        .font(.headline)
                        .lineLimit(1)
                    if !repo.config.enabled {
                        StatusBadge.disabled()
                    }
                }
                if let synced = repo.lastSyncedAt {
                    RelativeSyncDateText(isoTimestamp: synced)
                } else {
                    Text("Not synced yet")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct SourceDetailView: View {
    @Bindable var state: AppState
    @Binding var selection: SourceSelection?

    var body: some View {
        switch selection {
        case let .fdroidRepo(repoID):
            if let repo = state.fdroid.repos.first(where: { $0.id == repoID }) {
                FDroidRepoDetailView(state: state, repo: repo) {
                    selection = state.fdroid.repos.first(where: { $0.id != repoID }).map { .fdroidRepo($0.id) }
                }
            } else {
                ContentUnavailableView(
                    "Select a Source",
                    systemImage: "books.vertical",
                    description: Text("Choose an F-Droid repository or update rule from the list to inspect its configuration.")
                )
            }
        case .ignoredApps:
            IgnoredAppsDetailView(state: state)
        case nil:
            ContentUnavailableView(
                "Select a Source",
                systemImage: "books.vertical",
                description: Text("Choose an F-Droid repository or Ignored Apps to manage update sources and pinned fingerprints.")
            )
        }
    }
}

private struct FDroidRepoDetailView: View {
    @Bindable var state: AppState
    let repo: StoredFDroidRepo
    let onRemoved: () -> Void

    private var isOfficial: Bool {
        repo.id == AppState.officialFDroidRepo.id
    }

    var body: some View {
        let formattedFingerprint = CertificateFingerprint.formatColonSeparated(repo.config.fingerprintSha256)

        DetailPageContainer {
            HStack(alignment: .top, spacing: 14) {
                SourceGlyphIcon(systemImage: "books.vertical.fill", tint: .green, size: 56)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(repo.config.name)
                            .font(.title.bold())
                        if isOfficial {
                            StatusBadge(text: "Official", tint: .green, size: .regular)
                        }
                        if !repo.config.enabled {
                            StatusBadge.disabled("Disabled", size: .regular)
                        }
                    }
                    if let synced = repo.lastSyncedAt {
                        RelativeSyncDateText(isoTimestamp: synced)
                    } else {
                        Text("Never synced")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    Button("Browse Catalog") {
                        state.fdroid.selectedRepoId = repo.id
                        state.selectedSection = .fdroidCatalog
                    }

                    if !isOfficial {
                        Button("Remove", role: .destructive) {
                            state.fdroid.deleteRepo(id: repo.id)
                            onRemoved()
                        }
                    }

                    Button(state.fdroid.isSyncing ? "Syncing…" : "Sync Now") {
                        Task { await state.fdroid.syncRepos() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.fdroid.isSyncing || !repo.config.enabled)
                }
            }

            Divider()

            DetailSection("Status") {
                Toggle(
                    "Enable repository during catalog sync and update checks",
                    isOn: Binding(
                        get: { repo.config.enabled },
                        set: { state.fdroid.toggleRepo(id: repo.id, enabled: $0) }
                    )
                )
            }

            DetailSection("Repository Details & Cryptographic Pinning", boxed: true) {
                LabeledContent("Repository URL") {
                    HStack(spacing: 6) {
                        Text(repo.config.url)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        CopyButton(text: repo.config.url, label: "URL", iconOnly: true)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Pinned Index Signing Certificate (SHA-256)")
                            .font(.caption.weight(.semibold))
                        CopyButton(text: formattedFingerprint, label: "fingerprint", iconOnly: true)
                    }
                    Text(formattedFingerprint)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

private struct IgnoredAppsDetailView: View {
    @Bindable var state: AppState

    var body: some View {
        DetailPageContainer {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ignored Apps")
                    .font(.title.bold())
                Text("Apps listed here are excluded from update checks and Update All until resumed.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Divider()

            InlineAsyncStateView(
                state: state.updates.ignoredPackagesState,
                initialMessage: "Ignored packages have not been loaded yet.",
                loadingMessage: "Loading ignored packages…",
                onRetry: { Task { await state.updates.reloadIgnoredPackages() } }
            ) { _ in
                if state.updates.ignoredPackages.isEmpty {
                    ContentUnavailableView(
                        "No Ignored Apps",
                        systemImage: "checkmark.circle",
                        description: Text("All managed apps on your connected phone are currently included in update checks.")
                    )
                    .frame(minHeight: 240)
                } else {
                    let sortedIgnored = state.updates.ignoredPackages.sorted()
                    DetailSection("Excluded Packages (\(sortedIgnored.count))", boxed: true) {
                        ForEach(sortedIgnored, id: \.self) { pkg in
                            IgnoredPackageRowView(
                                packageName: pkg,
                                displayName: state.displayName(forPackage: pkg),
                                onResume: { state.updates.setIgnored(false, for: pkg) }
                            )
                            if pkg != sortedIgnored.last {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
    }
}
