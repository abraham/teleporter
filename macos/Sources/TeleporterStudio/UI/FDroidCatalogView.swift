import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct FDroidCatalogListView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var fdroid = state.fdroid

        VStack(spacing: 0) {
            filterBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider()

            catalogContent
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
                .help("Sync enabled F-Droid repositories")
            }
        }
    }

    @ViewBuilder
    private var catalogContent: some View {
        @Bindable var fdroid = state.fdroid

        switch fdroid.catalogState {
        case .initial:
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

        case .loading(previous: nil):
            AsyncLoadingView(
                title: fdroid.isSyncing ? "Syncing F-Droid Repositories…" : "Loading F-Droid Catalog…",
                subtitle: fdroid.isSyncing ? "Verifying signed index and updating local catalog." : nil
            )

        case let .error(message, previous: nil):
            ContentUnavailableView {
                Label("Could Not Load F-Droid Catalog", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") {
                    Task { await fdroid.syncRepos() }
                }
                .buttonStyle(.borderedProminent)
            }

        case .loading(previous: .some), .error(_, previous: .some), .success:
            VStack(spacing: 0) {
                if let errorMessage = fdroid.catalogState.errorMessage {
                    AsyncErrorBanner(message: errorMessage) {
                        Task { await fdroid.syncRepos() }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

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
                            iconCache: state.iconCache,
                            installed: state.device.installedPackages[app.packageName]
                        )
                        .tag(app.id)
                    }
                    .listStyle(.inset)
                }
            }
        }
    }

    private var filterBar: some View {
        @Bindable var fdroid = state.fdroid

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

            Spacer()

            Text("\(fdroid.catalogApps.count) apps")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct FDroidAppRowView: View {
    let app: StoredFDroidApp
    let iconURL: URL?
    let iconCache: IconCache
    let installed: InstalledPackageInfo?

    var body: some View {
        HStack(spacing: 10) {
            RemoteIconView(url: iconURL, cache: iconCache, fallbackSymbol: "app.dashed", size: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.headline)
                        .lineLimit(1)
                    if installed != nil {
                        Text("Installed")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.14), in: Capsule())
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
    @Bindable var state: AppState
    let app: StoredFDroidApp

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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection

                Divider()

                if !app.summary.isEmpty {
                    Text(app.summary)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                versionPickerSection

                screenshotsSection

                if let whatsNew = selectedVersion?.whatsNew, !whatsNew.isEmpty {
                    GroupBox("What's New") {
                        MarkdownNotesView(markdown: whatsNew)
                            .padding(6)
                    }
                }

                if !app.description.isEmpty {
                    GroupBox("Description") {
                        MarkdownNotesView(markdown: app.description)
                            .padding(6)
                    }
                }

                permissionsSection

                metadataSection
            }
            .padding(20)
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteIconView(url: state.fdroid.iconURL(for: app), cache: state.iconCache, fallbackSymbol: "app.dashed", size: 64)

            VStack(alignment: .leading, spacing: 4) {
                Text(app.name)
                    .font(.title.bold())
                Text(app.packageName)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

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
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    if installed != nil {
                        Button("Uninstall", role: .destructive) {
                            state.alerts.pendingUninstallPackage = app.packageName
                        }
                        .disabled(state.device.selectedDevice?.state.isReady != true || state.alerts.activeInstallStages[app.id] != nil)
                    }

                    Button(installed == nil ? "Install via USB" : "Update via USB") {
                        if let version = selectedVersion {
                            Task { await state.installFDroidApp(app: app, version: version) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        state.device.selectedDevice?.state.isReady != true
                            || selectedVersion == nil
                            || state.alerts.activeInstallStages[app.id] != nil
                    )
                }

                if let stage = state.alerts.activeInstallStages[app.id] {
                    InstallStageProgressView(stage: stage)
                } else if state.device.selectedDevice?.state.isReady != true {
                    Button("Connect device to install…") {
                        state.alerts.showingUSBOnboarding = true
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }
            }
        }
    }

    private var versionPickerSection: some View {
        @Bindable var fdroid = state.fdroid

        return GroupBox("APK Version") {
            VStack(alignment: .leading, spacing: 10) {
                switch fdroid.versionsState {
                case .initial:
                    Text("Waiting to load APK versions…")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                case .loading(previous: nil):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading APK versions…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                case let .error(message, previous: nil):
                    AsyncErrorBanner(message: message) {
                        Task { await fdroid.reloadSelectedVersions() }
                    }

                case .loading(previous: .some), .error(_, previous: .some), .success:
                    if let errorMessage = fdroid.versionsState.errorMessage {
                        AsyncErrorBanner(message: errorMessage) {
                            Task { await fdroid.reloadSelectedVersions() }
                        }
                    }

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
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var screenshotsSection: some View {
        let urls = state.fdroid.screenshotURLs(for: app)
        if !urls.isEmpty {
            GroupBox("Screenshots (\(urls.count))") {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 12) {
                        ForEach(urls, id: \.self) { url in
                            RemoteScreenshotView(url: url, cache: state.screenshotCache, height: 260)
                        }
                    }
                    .padding(6)
                }
            }
        }
    }

    @ViewBuilder
    private var permissionsSection: some View {
        if let v = selectedVersion {
            GroupBox("Permissions (\(v.permissions.count))") {
                VStack(alignment: .leading, spacing: 6) {
                    if v.permissions.isEmpty {
                        Text("No Android permissions requested by this version.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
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
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private static func shortPermissionName(_ fullName: String) -> String {
        let raw = fullName.split(separator: ".").last.map(String.init) ?? fullName
        return raw.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private var metadataSection: some View {
        GroupBox("Metadata") {
            VStack(alignment: .leading, spacing: 6) {
                if !app.categories.isEmpty {
                    HStack {
                        Text("Categories:")
                            .font(.caption.weight(.semibold))
                        Text(app.categories.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let source = app.sourceCode, let url = URL(string: source) {
                    HStack {
                        Text("Source Code:")
                            .font(.caption.weight(.semibold))
                        Link(source, destination: url)
                            .font(.caption)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
