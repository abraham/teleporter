import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct FDroidCatalogListView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var fdroid = state.fdroid

        catalogContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaBar(edge: .top, spacing: 0) {
                filterBar
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .searchable(text: $fdroid.searchQuery, prompt: "Search F-Droid apps…")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await fdroid.syncRepos() }
                    } label: {
                        if fdroid.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Sync F-Droid", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(fdroid.isSyncing)
                    .accessibilityLabel(fdroid.isSyncing ? "Syncing F-Droid" : "Sync F-Droid")
                    .help("Sync enabled F-Droid repositories")
                }
            }
    }

    @ViewBuilder
    private var catalogContent: some View {
        @Bindable var fdroid = state.fdroid

        AsyncStateView(
            state: fdroid.catalogState,
            loadingTitle: fdroid.isSyncing ? "Syncing F-Droid Repositories…" : "Loading F-Droid Catalog…",
            loadingSubtitle: fdroid.isSyncing ? "Verifying signed index and updating local catalog." : nil,
            errorTitle: "Could Not Load F-Droid Catalog",
            onRetry: { Task { await fdroid.syncRepos() } },
            initialContent: {
                ContentUnavailableView {
                    Label("F-Droid Catalog Ready", systemImage: "square.grid.2x2")
                } description: {
                    Text("Load the local catalog or sync enabled F-Droid repositories to browse apps.")
                } actions: {
                    Button("Sync F-Droid Now") {
                        Task { await fdroid.syncRepos() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        ) { _ in
            if fdroid.catalogApps.isEmpty {
                if fdroid.catalogState.isLoading {
                    AsyncLoadingView(
                        title: fdroid.isSyncing ? "Syncing F-Droid Repositories…" : "Searching Catalog…"
                    )
                } else {
                    ContentUnavailableView {
                        Label(
                            fdroid.searchQuery.isEmpty ? "No Apps Indexed Yet" : "No Matching Apps",
                            systemImage: fdroid.searchQuery.isEmpty ? "arrow.triangle.2.circlepath" : "magnifyingglass"
                        )
                    } description: {
                        if fdroid.searchQuery.isEmpty {
                            Text("Sync the F-Droid repository index to browse and search open-source Android apps.")
                        } else {
                            Text("No apps matched \"\(fdroid.searchQuery)\".")
                        }
                    } actions: {
                        if fdroid.searchQuery.isEmpty {
                            Button("Sync F-Droid Now") {
                                Task { await fdroid.syncRepos() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(fdroid.isSyncing)
                        }
                    }
                }
            } else {
                List(fdroid.catalogApps, selection: $fdroid.selectedAppId) { app in
                    FDroidAppRowView(
                        app: app,
                        iconURL: fdroid.iconURL(for: app),
                        iconLoader: state.iconLoader,
                        installed: state.device.installedPackages[app.packageName]
                    )
                    .tag(app.id)
                }
                .listStyle(.inset)
            }
        }
    }

    private var filterBar: some View {
        @Bindable var fdroid = state.fdroid
        let hasActiveFilter = fdroid.selectedCategory != nil || fdroid.selectedRepoId != nil

        return HStack(spacing: 8) {
            Picker("Category", selection: $fdroid.selectedCategory) {
                Text("All Categories").tag(Optional<String>.none)
                ForEach(fdroid.categories, id: \.self) { category in
                    Text(category).tag(Optional(category))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 160)

            if fdroid.repos.count > 1 {
                Picker("Repository", selection: $fdroid.selectedRepoId) {
                    Text("All Repos").tag(Optional<String>.none)
                    ForEach(fdroid.repos) { repo in
                        Text(repo.config.name).tag(Optional(repo.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 150)
            }

            if hasActiveFilter {
                Button("Clear") {
                    fdroid.selectedCategory = nil
                    fdroid.selectedRepoId = nil
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(Color.accentColor)
                .help("Reset category and repository filters")
            }

            Spacer()

            Text("\(fdroid.catalogApps.count) apps")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct FDroidAppRowView: View {
    let app: StoredFDroidApp
    let iconURL: URL?
    let iconLoader: ImageLoader
    let installed: InstalledPackageInfo?

    var body: some View {
        HStack(spacing: 10) {
            RemoteIconView(url: iconURL, loader: iconLoader, fallbackSymbol: "app.dashed", size: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.headline)
                        .lineLimit(1)
                    if installed != nil {
                        StatusBadge.installed()
                    }
                }
                Text(app.summary.isEmpty ? app.packageName : app.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

struct FDroidAppDetailView: View {
    private struct ScreenshotLightboxSelection: Identifiable {
        let index: Int
        var id: Int { index }
    }

    @Bindable var state: AppState
    let app: StoredFDroidApp

    @LocalState private var permissionsExpanded = false
    @LocalState private var lightboxSelection: ScreenshotLightboxSelection?

    private var installed: InstalledPackageInfo? {
        state.device.installedPackages[app.packageName]
    }

    private var selectedVersion: FDroidPackageVersion? {
        if let sha = state.fdroid.selectedVersionSha256,
           let match = state.fdroid.selectedAppVersions.first(where: { $0.sha256 == sha }) {
            return match
        }
        return state.fdroid.selectedAppVersions.first
    }

    private var installAction: InstallAction {
        guard let selectedVersion else { return installed == nil ? .install : .reinstall }
        return InstallAction(version: selectedVersion, installed: installed)
    }

    var body: some View {
        let screenshotURLs = state.fdroid.screenshotURLs(for: app)

        DetailPageContainer {
            headerSection

            Divider()

            if !app.summary.isEmpty {
                Text(app.summary)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            versionPickerSection

            if !screenshotURLs.isEmpty {
                screenshotsSection(urls: screenshotURLs)
            }

            if let whatsNew = selectedVersion?.whatsNew, !whatsNew.isEmpty {
                DetailSection("What's New") {
                    MarkdownNotesView(markdown: whatsNew)
                }
            }

            if !app.description.isEmpty {
                DetailSection("Description") {
                    MarkdownNotesView(markdown: app.description)
                }
            }

            permissionsSection

            metadataSection
        }
        .onChange(of: app.id) { _, _ in
            permissionsExpanded = false
            lightboxSelection = nil
        }
        .sheet(item: $lightboxSelection) { selection in
            ScreenshotLightboxSheet(
                urls: screenshotURLs,
                initialIndex: selection.index,
                loader: state.screenshotLoader
            )
        }
    }

    private var headerSection: some View {
        DetailHeader {
            RemoteIconView(url: state.fdroid.iconURL(for: app), loader: state.iconLoader, fallbackSymbol: "app.dashed", size: 64)
        } info: {
            Text(app.name)
                .font(.title.bold())
            HStack(spacing: 6) {
                Text(app.packageName)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                CopyButton(text: app.packageName, label: "package ID", iconOnly: true)
            }

            HStack(spacing: 8) {
                if let license = app.license, !license.isEmpty {
                    Label(license, systemImage: "doc.text")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let installed {
                    Text("Installed: v\(installed.versionName) (\(installed.versionCode))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                }
            }
        } actions: { alignment in
            AppInstallActionBar(
                alignment: alignment,
                primaryTitle: installAction.title("via USB"),
                isDeviceReady: state.device.selectedDevice?.state.isReady == true,
                canInstall: selectedVersion != nil,
                canUninstall: installed != nil,
                activeStage: state.device.activeInstallStages[app.id],
                onInstall: {
                    if let version = selectedVersion {
                        Task { await state.installFDroidApp(app: app, version: version) }
                    }
                },
                onUninstall: {
                    state.requestUninstall(app.packageName)
                },
                onOpenUSBGuide: {
                    state.alerts.showingUSBOnboarding = true
                }
            )
        }
    }

    private var versionPickerSection: some View {
        @Bindable var fdroid = state.fdroid

        return DetailSection("APK Version", boxed: true) {
            InlineAsyncStateView(
                state: fdroid.versionsState,
                initialMessage: "Waiting to load APK versions…",
                loadingMessage: "Loading APK versions…",
                onRetry: { Task { await fdroid.reloadSelectedVersions() } }
            ) { _ in
                if fdroid.selectedAppVersionOptions.isEmpty {
                    Text("No compatible APK versions listed in this repository.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Version", selection: $fdroid.selectedVersionSha256) {
                        ForEach(fdroid.selectedAppVersionOptions) { option in
                            let version = option.version
                            let abiText = version.nativeCode.isEmpty ? "universal" : version.nativeCode.joined(separator: ", ")
                            let sizeText = ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file)
                            let suffix = option.isCompatible ? "" : " [Incompatible]"
                            Text("v\(version.versionName) (code \(version.versionCode)) • \(abiText) • \(sizeText)\(suffix)")
                                .tag(Optional(version.sha256))
                        }
                    }
                    .pickerStyle(.menu)

                    if let v = selectedVersion {
                        HStack(spacing: 12) {
                            if let minSdk = v.minSdkVersion {
                                Text("minSdk \(minSdk)")
                                    .font(.caption.monospaced())
                            }
                            Text("SHA-256: \(v.sha256.prefix(16))…")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            if let signer = v.signerSha256s.first {
                                Text("Signer: \(signer.prefix(12))…")
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func screenshotsSection(urls: [URL]) -> some View {
        DetailSection("Screenshots (\(urls.count))") {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 12) {
                    ForEach(Array(urls.enumerated()), id: \.element) { index, url in
                        Button {
                            lightboxSelection = ScreenshotLightboxSelection(index: index)
                        } label: {
                            RemoteScreenshotView(url: url, loader: state.screenshotLoader, height: 260)
                        }
                        .buttonStyle(.plain)
                        .help("Click to view screenshot full-size")
                        .accessibilityLabel("View screenshot \(index + 1) of \(urls.count)")
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private var permissionsSection: some View {
        if let v = selectedVersion {
            DetailSection("Permissions", boxed: true) {
                if v.permissions.isEmpty {
                    Text("No Android permissions requested by this version.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    DisclosureGroup(
                        "View \(v.permissions.count) Android permission\(v.permissions.count == 1 ? "" : "s")",
                        isExpanded: $permissionsExpanded
                    ) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(v.permissions, id: \.self) { permission in
                                HStack(spacing: 8) {
                                    Image(systemName: "lock.shield")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(Self.shortPermissionName(permission))
                                            .font(.caption.weight(.medium))
                                        Text(permission)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                        .padding(.top, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private static func shortPermissionName(_ fullName: String) -> String {
        let raw = fullName.split(separator: ".").last.map(String.init) ?? fullName
        return raw.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private var metadataSection: some View {
        DetailSection("Metadata") {
            VStack(alignment: .leading, spacing: 6) {
                if !app.categories.isEmpty {
                    LabeledContent("Categories") {
                        Text(app.categories.joined(separator: ", "))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if let source = app.sourceCode, let url = URL(string: source) {
                    LabeledContent("Source Code") {
                        Link(source, destination: url)
                            .font(.callout)
                    }
                }
            }
        }
    }
}
