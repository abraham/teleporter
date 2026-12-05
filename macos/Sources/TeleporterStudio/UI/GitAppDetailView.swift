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
                        Text(tag)
                            .font(.subheadline.monospaced())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    if displayedRelease?.isPrerelease == true {
                        Text("Pre-release")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: Capsule())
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

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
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
                    if let pkg = app.config.pinnedPackageName, installed != nil {
                        Button("Uninstall", role: .destructive) {
                            state.alerts.pendingUninstallPackage = pkg
                        }
                        .disabled(state.device.selectedDevice?.state.isReady != true || state.alerts.activeInstallStages[app.id] != nil)
                    }
                    Button(installed == nil ? "Install APK" : "Update APK") {
                        if let release = displayedRelease, let asset = selectedAsset {
                            Task { await state.installGitReleaseApp(app: app, release: release, asset: asset) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        state.device.selectedDevice?.state.isReady != true
                            || selectedAsset == nil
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
                            let isSelected = selectedAsset?.id == candidate.asset.id
                            Button {
                                state.gitRepos.selectedAssetIdByApp[app.id] = candidate.asset.id
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(candidate.asset.name)
                                            .font(.callout.monospaced())
                                            .foregroundStyle(.primary)
                                        HStack(spacing: 8) {
                                            Text(candidate.detectedABI.rawValue)
                                                .font(.caption2.monospaced())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                                            Text(ByteCountFormatter.string(fromByteCount: candidate.asset.size, countStyle: .file))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            if let digest = candidate.asset.sha256Digest {
                                                Text("SHA-256: \(digest.prefix(12))…")
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(.secondary)
                                            }
                                            if candidate.isDebugBuild {
                                                Text("Debug")
                                                    .font(.caption2)
                                                    .foregroundStyle(.orange)
                                            }
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                            }
                            .buttonStyle(.plain)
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
                        Text(pkg).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                if let signer = app.config.pinnedSignerSha256 {
                    LabeledContent("Pinned Signer SHA-256") {
                        Text(CertificateFingerprint.formatColonSeparated(signer))
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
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
