import SwiftUI
import TeleporterCore

struct FDroidCatalogListView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            filterBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider()

            if state.catalogApps.isEmpty {
                ContentUnavailableView {
                    Label(
                        state.searchQuery.isEmpty ? "No Apps Indexed Yet" : "No Matching Apps",
                        systemImage: state.searchQuery.isEmpty ? "arrow.triangle.2.circlepath" : "magnifyingglass"
                    )
                } description: {
                    if state.searchQuery.isEmpty {
                        Text("Sync the F-Droid repository index to browse and search open-source Android apps.")
                    } else {
                        Text("No apps matched \"\(state.searchQuery)\".")
                    }
                } actions: {
                    if state.searchQuery.isEmpty {
                        Button("Sync F-Droid Now") {
                            Task { await state.syncFDroidRepos() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.isSyncingFDroid)
                    }
                }
            } else {
                List(state.catalogApps, selection: $state.selectedFDroidAppId) { app in
                    FDroidAppRowView(
                        app: app,
                        iconURL: state.iconURL(for: app),
                        iconCache: state.iconCache,
                        installed: state.installedPackages[app.packageName]
                    )
                    .tag(app.id)
                }
                .listStyle(.inset)
            }
        }
        .searchable(text: $state.searchQuery, prompt: "Search F-Droid apps…")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await state.syncFDroidRepos() }
                } label: {
                    if state.isSyncingFDroid {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Sync F-Droid", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(state.isSyncingFDroid)
                .help("Sync enabled F-Droid repositories")
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Picker("Category", selection: $state.selectedCategory) {
                Text("All Categories").tag(Optional<String>.none)
                ForEach(state.categories, id: \.self) { category in
                    Text(category).tag(Optional(category))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 160)

            if state.fdroidRepos.count > 1 {
                Picker("Repository", selection: $state.selectedFDroidRepoId) {
                    Text("All Repos").tag(Optional<String>.none)
                    ForEach(state.fdroidRepos) { repo in
                        Text(repo.config.name).tag(Optional(repo.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 150)
            }

            Spacer()

            Text("\(state.catalogApps.count) apps")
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
        state.installedPackages[app.packageName]
    }

    private var selectedVersion: FDroidPackageVersion? {
        if let sha = state.selectedFDroidVersionSha256,
           let match = state.selectedFDroidAppVersions.first(where: { $0.sha256 == sha }) {
            return match
        }
        return state.selectedFDroidAppVersions.first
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
            RemoteIconView(url: state.iconURL(for: app), cache: state.iconCache, fallbackSymbol: "app.dashed", size: 64)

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
                            state.pendingUninstallPackage = app.packageName
                        }
                        .disabled(state.selectedDevice?.state.isReady != true || state.activeInstallStages[app.id] != nil)
                    }

                    Button(installed == nil ? "Install via USB" : "Update via USB") {
                        if let version = selectedVersion {
                            Task { await state.installFDroidApp(app: app, version: version) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        state.selectedDevice?.state.isReady != true
                            || selectedVersion == nil
                            || state.activeInstallStages[app.id] != nil
                    )
                }

                if let stage = state.activeInstallStages[app.id] {
                    InstallStageProgressView(stage: stage)
                } else if state.selectedDevice?.state.isReady != true {
                    Button("Connect device to install…") {
                        state.showingUSBOnboarding = true
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }
            }
        }
    }

    private var versionPickerSection: some View {
        GroupBox("APK Version") {
            VStack(alignment: .leading, spacing: 10) {
                if state.selectedFDroidAppVersions.isEmpty {
                    Text("No compatible APK versions listed in this repository.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Version", selection: $state.selectedFDroidVersionSha256) {
                        ForEach(state.selectedFDroidAppVersions, id: \.sha256) { version in
                            let abiText = version.nativeCode.isEmpty ? "universal" : version.nativeCode.joined(separator: ", ")
                            let sizeText = ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file)
                            let compat = FDroidVersionSelector.evaluate(version, for: state.deviceProperties)
                            let suffix = compat.isCompatible ? "" : " [Incompatible]"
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
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var screenshotsSection: some View {
        let urls = state.screenshotURLs(for: app)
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
