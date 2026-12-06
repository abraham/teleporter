import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct GitAppDetailView: View {
    @Bindable var state: AppState
    let app: StoredGitReleaseApp

    @LocalState private var regexDraft: String = ""
    @LocalState private var includePrereleasesDraft: Bool = false

    private var installed: InstalledPackageInfo? {
        app.config.pinnedPackageName.flatMap { state.device.installedPackages[$0] }
    }

    private var displayedRelease: GitRelease? {
        state.gitRepos.displayedRelease(for: app)
    }

    private var rankedAssetsResult: RankedAPKAssetsResult {
        state.gitRepos.rankedAssets(for: app.id)
    }

    private var selectedAsset: GitReleaseAsset? {
        state.gitRepos.selectedAsset(for: app.id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection

                Divider()

                if app.recentReleases.count > 1 {
                    recentReleasesSection
                }

                apkAssetPickerSection

                pinnedIdentitySection

                releaseNotesSection
            }
            .padding(20)
        }
        .onAppear { syncDraftsAndRankings() }
        .onChange(of: app.id) { _, _ in syncDraftsAndRankings() }
        .onChange(of: displayedRelease?.id) { _, _ in refreshRankings() }
        .onChange(of: regexDraft) { _, _ in refreshRankings() }
        .onChange(of: state.device.activeSupportedABIs) { _, _ in refreshRankings() }
    }

    private func syncDraftsAndRankings() {
        regexDraft = app.config.assetFilterRegex ?? ""
        includePrereleasesDraft = app.config.includePrereleases
        refreshRankings()
    }

    private func refreshRankings() {
        state.gitRepos.updateRankedAssets(
            for: app,
            supportedABIs: state.device.activeSupportedABIs,
            regexDraft: regexDraft
        )
    }

    @ViewBuilder
    private var recentReleasesSection: some View {
        GroupBox("Releases (\(app.recentReleases.count) recent)") {
            HStack(spacing: 12) {
                Picker(
                    "Release",
                    selection: Binding(
                        get: { displayedRelease?.id ?? "" },
                        set: { newId in
                            state.gitRepos.selectedReleaseIdByApp[app.id] = newId
                            state.gitRepos.selectedAssetIdByApp.removeValue(forKey: app.id)
                        }
                    )
                ) {
                    ForEach(Array(app.recentReleases.enumerated()), id: \.element.id) { idx, release in
                        let latestTag = idx == 0 ? " [Latest]" : ""
                        let preTag = release.isPrerelease ? " [Pre-release]" : ""
                        let dateSuffix = release.publishedAt.map { " • \($0.prefix(10))" } ?? ""
                        Text("\(release.tagName)\(latestTag)\(preTag)\(dateSuffix)")
                            .tag(release.id)
                    }
                }
                .pickerStyle(.menu)

                Spacer()

                if let release = displayedRelease, release.id != app.latestRelease?.id {
                    Button("Jump to Latest") {
                        state.gitRepos.selectedReleaseIdByApp.removeValue(forKey: app.id)
                        state.gitRepos.selectedAssetIdByApp.removeValue(forKey: app.id)
                    }
                    .controlSize(.small)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var releaseState: AsyncLoadState<GitRelease?> {
        state.gitRepos.releaseState(for: app)
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 60, height: 60)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(app.config.displayName)
                        .font(.title.bold())
                    if let tag = displayedRelease?.tagName {
                        StatusBadge.tag(tag, size: .regular)
                    }
                    if displayedRelease?.isPrerelease == true {
                        StatusBadge.prerelease(size: .regular)
                    }
                }

                HStack(spacing: 8) {
                    if let url = URL(string: app.config.repoUrl) {
                        Link("\(app.config.owner)/\(app.config.repo)", destination: url)
                            .font(.caption.monospaced())
                    }
                    if let releaseURL = displayedRelease?.htmlURL {
                        Link("Release Page", destination: releaseURL)
                            .font(.caption)
                    }
                }

                if let installed {
                    Text("Installed on device: v\(installed.versionName) (code \(installed.versionCode))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                }
            }

            Spacer()

            AppInstallActionBar(
                primaryTitle: installed == nil ? "Install APK" : "Update APK",
                isDeviceReady: state.device.selectedDevice?.state.isReady == true,
                canInstall: selectedAsset != nil,
                canUninstall: app.config.pinnedPackageName != nil && installed != nil,
                activeStage: state.alerts.activeInstallStages[app.id],
                onInstall: {
                    if let release = displayedRelease, let asset = selectedAsset {
                        Task { await state.installGitReleaseApp(app: app, release: release, asset: asset) }
                    }
                },
                onUninstall: {
                    if let pkg = app.config.pinnedPackageName {
                        state.alerts.pendingUninstallPackage = pkg
                    }
                },
                onOpenUSBGuide: {
                    state.alerts.showingUSBOnboarding = true
                }
            ) {
                Button {
                    Task { await state.gitRepos.refreshRepo(id: app.id) }
                } label: {
                    if releaseState.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Check Releases")
                    }
                }
                .disabled(releaseState.isLoading)
            }
        }
    }

    private var apkAssetPickerSection: some View {
        let evaluation = rankedAssetsResult

        return GroupBox("APK Asset Picker (\(state.device.activeSupportedABIs.joined(separator: ", ")))") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    TextField("Optional asset regex (e.g. .*-arm64-v8a\\.apk$)", text: $regexDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                    Toggle("Pre-releases", isOn: $includePrereleasesDraft)
                        .toggleStyle(.checkbox)
                    Button("Save Filter") {
                        state.gitRepos.updateSettings(
                            id: app.id,
                            assetFilterRegex: regexDraft,
                            includePrereleases: includePrereleasesDraft
                        )
                    }
                    .controlSize(.small)
                }

                if let errorMessage = releaseState.errorMessage {
                    AsyncErrorBanner(message: errorMessage) {
                        Task { await state.gitRepos.refreshRepo(id: app.id) }
                    }
                } else if releaseState.isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking GitHub releases…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let regexError = evaluation.regexError {
                    Text("Invalid regex: \(regexError)")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if releaseState.isInitial && displayedRelease == nil {
                    Text("No release fetched yet. Click \"Check Releases\" to load APK assets.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if releaseState.isLoading && displayedRelease == nil {
                    EmptyView()
                } else if releaseState.isError && displayedRelease == nil {
                    EmptyView()
                } else if displayedRelease == nil {
                    Text("No releases found for this repository yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if evaluation.ranked.isEmpty {
                    Text("No compatible .apk assets matched this device's ABIs (\(state.device.activeSupportedABIs.joined(separator: ", "))).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(evaluation.ranked, id: \.asset.id) { candidate in
                            APKAssetRowView(
                                candidate: candidate,
                                isSelected: selectedAsset?.id == candidate.asset.id,
                                onSelect: { state.gitRepos.selectedAssetIdByApp[app.id] = candidate.asset.id }
                            )
                        }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var pinnedIdentitySection: some View {
        GroupBox("Verified APK Identity (TOFU Pinning)") {
            VStack(alignment: .leading, spacing: 6) {
                if let pkg = app.config.pinnedPackageName {
                    LabeledContent("Package Name") {
                        HStack(spacing: 6) {
                            Text(pkg).font(.caption.monospaced()).textSelection(.enabled)
                            CopyButton(text: pkg, label: "package ID", iconOnly: true)
                        }
                    }
                }
                if let signer = app.config.pinnedSignerSha256 {
                    let formattedSigner = CertificateFingerprint.formatColonSeparated(signer)
                    LabeledContent("Pinned Signer SHA-256") {
                        HStack(spacing: 6) {
                            Text(formattedSigner)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                            CopyButton(text: formattedSigner, label: "fingerprint", iconOnly: true)
                        }
                    }
                }
                if let tag = app.config.lastInstalledTag {
                    LabeledContent("Last Installed Tag") {
                        Text(tag).font(.caption.monospaced())
                    }
                }
                if app.config.pinnedPackageName == nil && app.config.pinnedSignerSha256 == nil {
                    Text("Package ID and APK signing certificate SHA-256 will be inspected and pinned automatically on first install.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var releaseNotesSection: some View {
        GroupBox("Release Notes\(displayedRelease.map { " (\($0.tagName))" } ?? "")") {
            if let body = displayedRelease?.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownNotesView(markdown: body)
                    .padding(6)
            } else {
                Text("No release notes available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
