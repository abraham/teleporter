import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct GitReposListView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var gitRepos = state.gitRepos

        AsyncStateView(
            state: gitRepos.reposState,
            loadingTitle: "Loading Tracked Repositories…",
            errorTitle: "Could Not Load Repositories",
            onRetry: { Task { await gitRepos.reload() } },
            initialContent: {
                ContentUnavailableView {
                    Label("GitHub / Git Repositories", systemImage: "shippingbox")
                } description: {
                    Text("Load tracked repositories or add a GitHub repo to track APK releases.")
                } actions: {
                    Button("Add Git Repo…") {
                        gitRepos.showingAddSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        ) { _ in
            if gitRepos.apps.isEmpty {
                ContentUnavailableView {
                    Label("No Git Repositories Tracked", systemImage: "shippingbox")
                } description: {
                    Text("Add a GitHub repository (e.g. owner/repo or URL) to browse its releases, pick a compatible APK asset, and install via USB.")
                } actions: {
                    Button("Add Git Repo…") {
                        gitRepos.showingAddSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List(gitRepos.apps, selection: $gitRepos.selectedAppId) { app in
                    GitRepoRowView(
                        app: app,
                        installed: app.config.pinnedPackageName.flatMap { state.device.installedPackages[$0] }
                    )
                    .tag(app.id)
                    .contextMenu {
                        Button("Check for Release") {
                            Task { await gitRepos.refreshRepo(id: app.id) }
                        }
                        Divider()
                        Button("Remove Repository…", role: .destructive) {
                            state.alerts.pendingSourceRemoval = .gitRepo(id: app.id, name: app.config.displayName)
                        }
                    }
                }
                .listStyle(.inset)
                .onDeleteCommand(perform: state.selectedRemovableSource == nil ? nil : { state.requestRemoveSelectedSource() })
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await gitRepos.refreshAll() }
                } label: {
                    if gitRepos.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh Releases", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(gitRepos.isRefreshing || gitRepos.apps.isEmpty)
                .accessibilityLabel(gitRepos.isRefreshing ? "Refreshing Releases" : "Refresh Releases")
                .help("Check all tracked repositories for new releases")

                Button {
                    gitRepos.showingAddSheet = true
                } label: {
                    Label("Add Git Repo", systemImage: "plus")
                }
                .help("Track a new GitHub repository")
            }
        }
    }
}

private struct GitRepoRowView: View {
    let app: StoredGitReleaseApp
    let installed: InstalledPackageInfo?

    var body: some View {
        HStack(spacing: 10) {
            SourceGlyphIcon(systemImage: "shippingbox.fill", tint: .accentColor, size: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.config.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    if let tag = app.latestRelease?.tagName {
                        StatusBadge.tag(tag)
                    }
                    if app.latestRelease?.isPrerelease == true {
                        StatusBadge.prerelease()
                    }
                }

                HStack(spacing: 6) {
                    Text("\(app.config.owner)/\(app.config.repo)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if installed != nil {
                        StatusBadge.installed()
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}
