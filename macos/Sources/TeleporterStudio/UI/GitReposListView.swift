import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct GitReposListView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var gitRepos = state.gitRepos

        Group {
            switch gitRepos.reposState {
            case .initial:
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

            case .loading(previous: nil):
                AsyncLoadingView(title: "Loading Tracked Repositories…")

            case let .error(message, previous: nil):
                ContentUnavailableView {
                    Label("Could Not Load Repositories", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Retry") {
                        Task { await gitRepos.reload() }
                    }
                    .buttonStyle(.borderedProminent)
                }

            case .loading(previous: .some), .error(_, previous: .some), .success:
                VStack(spacing: 0) {
                    if let errorMessage = gitRepos.reposState.errorMessage {
                        AsyncErrorBanner(message: errorMessage) {
                            Task { await gitRepos.reload() }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                    }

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
                                Button("Remove Repository", role: .destructive) {
                                    gitRepos.deleteRepo(id: app.id)
                                }
                            }
                        }
                        .listStyle(.inset)
                    }
                }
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

                Button {
                    gitRepos.showingAddSheet = true
                } label: {
                    Label("Add Git Repo", systemImage: "plus")
                }
            }
        }
    }
}

private struct GitRepoRowView: View {
    let app: StoredGitReleaseApp
    let installed: InstalledPackageInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(app.config.displayName)
                    .font(.headline)
                    .lineLimit(1)
                if let tag = app.latestRelease?.tagName {
                    Text(tag)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                if app.latestRelease?.isPrerelease == true {
                    Text("Pre-release")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 6) {
                Text("\(app.config.owner)/\(app.config.repo)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if installed != nil {
                    Text("• Installed")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
