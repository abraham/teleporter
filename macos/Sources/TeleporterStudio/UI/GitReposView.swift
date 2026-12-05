import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct GitReposListView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var gitRepos = state.gitRepos

        Group {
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

struct GitAppDetailView: View {
    @Bindable var state: AppState
    let app: StoredGitReleaseApp

    @LocalState private var regexDraft: String = ""
    @LocalState private var includePrereleasesDraft: Bool = false

    private var installed: InstalledPackageInfo? {
        app.config.pinnedPackageName.flatMap { state.device.installedPackages[$0] }
    }

    private var displayedRelease: GitRelease? {
        if let chosenId = state.gitRepos.selectedReleaseIdByApp[app.id],
           let match = app.recentReleases.first(where: { $0.id == chosenId }) {
            return match
        }
        return app.recentReleases.first ?? app.latestRelease
    }

    private var rankedAssetsResult: (ranked: [RankedAPKAsset], regexError: String?) {
        guard let release = displayedRelease else { return ([], nil) }
        do {
            let ranked = try APKAssetResolver.rankedCandidates(
                from: release.assets,
                supportedABIs: state.device.activeSupportedABIs,
                assetFilterRegex: regexDraft.isEmpty ? nil : regexDraft
            )
            return (ranked, nil)
        } catch let error as GitReleaseError {
            return ([], "\(error)")
        } catch {
            return ([], error.localizedDescription)
        }
    }

    private var selectedAsset: GitReleaseAsset? {
        let ranked = rankedAssetsResult.ranked
        if let chosenId = state.gitRepos.selectedAssetIdByApp[app.id],
           let match = ranked.first(where: { $0.asset.id == chosenId }) {
            return match.asset
        }
        return ranked.first?.asset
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
        .onAppear { syncDraftsFromApp() }
        .onChange(of: app.id) { _, _ in syncDraftsFromApp() }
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

    private func syncDraftsFromApp() {
        regexDraft = app.config.assetFilterRegex ?? ""
        includePrereleasesDraft = app.config.includePrereleases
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
                    Button("Check Releases") {
                        Task { await state.gitRepos.refreshRepo(id: app.id) }
                    }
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

                if let regexError = evaluation.regexError {
                    Text("Invalid regex: \(regexError)")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if app.latestRelease == nil {
                    Text("No release fetched yet. Click \"Check Release\" to load APK assets.")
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
                        Text(FingerprintValidator.formatColonSeparated(signer))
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

struct AddGitRepoSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss

    @LocalState private var repoInput = ""
    @LocalState private var displayName = ""
    @LocalState private var assetFilterRegex = ""
    @LocalState private var expectedFingerprint = ""
    @LocalState private var includePrereleases = false

    @LocalState private var preview: GitRepoPreview?
    @LocalState private var selectedAssetId: String?
    @LocalState private var isInspecting = false
    @LocalState private var errorText: String?

    private var filteredCandidates: (ranked: [RankedAPKAsset], regexError: String?) {
        guard let release = preview?.latestRelease else { return ([], nil) }
        do {
            let ranked = try APKAssetResolver.rankedCandidates(
                from: release.assets,
                supportedABIs: state.device.activeSupportedABIs,
                assetFilterRegex: assetFilterRegex.trimmingCharacters(in: .whitespaces).isEmpty ? nil : assetFilterRegex
            )
            return (ranked, nil)
        } catch let err as GitReleaseError {
            return ([], "\(err)")
        } catch {
            return ([], error.localizedDescription)
        }
    }

    private var selectedAsset: GitReleaseAsset? {
        let ranked = filteredCandidates.ranked
        if let id = selectedAssetId, let match = ranked.first(where: { $0.asset.id == id }) {
            return match.asset
        }
        return ranked.first?.asset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add GitHub Repository")
                .font(.title3.bold())

            // Step 1: Repository input + live Inspect button
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("owner/repo or https://github.com/owner/repo", text: $repoInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await inspectRepo() } }

                    Button {
                        Task { await inspectRepo() }
                    } label: {
                        if isInspecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Inspect Releases")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(repoInput.trimmingCharacters(in: .whitespaces).isEmpty || isInspecting)
                }

                HStack {
                    Toggle("Include Pre-releases", isOn: $includePrereleases)
                        .toggleStyle(.checkbox)
                    Spacer()
                    Text("Target ABIs: \(state.device.activeSupportedABIs.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("v1 supports github.com repositories (GitLab, Gitea/Codeberg, and GitHub Enterprise are planned for a future release).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            // Step 2: Detected APK assets + optional regex & expected cert fingerprint
            if let preview {
                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        previewHeader(preview)
                        detectedAssetsSection(preview)
                        advancedOptionsSection(preview)
                    }
                }
                .frame(maxHeight: 340)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("Add Repository") {
                    saveRepository()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(preview == nil || filteredCandidates.regexError != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    @ViewBuilder
    private func previewHeader(_ preview: GitRepoPreview) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(preview.reference.owner)/\(preview.reference.repo)")
                    .font(.headline.monospaced())
                if let release = preview.latestRelease {
                    HStack(spacing: 6) {
                        Text("Latest release: \(release.tagName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if release.isPrerelease {
                            Text("Pre-release")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                } else {
                    Text("No releases found yet.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            if preview.skippedIncompatibleCount > 0 {
                Text("\(preview.skippedIncompatibleCount) incompatible ABI asset(s) hidden")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func detectedAssetsSection(_ preview: GitRepoPreview) -> some View {
        let eval = filteredCandidates

        GroupBox("Auto-Detected APK Assets") {
            VStack(alignment: .leading, spacing: 6) {
                if let regexErr = eval.regexError {
                    Text("Invalid regex: \(regexErr)")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if eval.ranked.isEmpty {
                    Text("No compatible .apk assets found for \(state.device.activeSupportedABIs.joined(separator: ", ")).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    ForEach(eval.ranked, id: \.asset.id) { candidate in
                        let isChosen = selectedAsset?.id == candidate.asset.id
                        Button {
                            selectedAssetId = candidate.asset.id
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isChosen ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(candidate.asset.name)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.primary)
                                    HStack(spacing: 8) {
                                        Text(candidate.detectedABI.rawValue)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                        Text(ByteCountFormatter.string(fromByteCount: candidate.asset.size, countStyle: .file))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        if candidate.asset.sha256Digest != nil {
                                            Label("SHA-256", systemImage: "checkmark.seal")
                                                .font(.caption2)
                                                .foregroundStyle(.green)
                                        }
                                    }
                                }
                                Spacer()
                            }
                            .padding(6)
                            .background(
                                isChosen ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if let chosen = selectedAsset,
                       let suggested = GitRepoOnboardingService.suggestedRegex(for: chosen, among: preview.allAPKAssets),
                       assetFilterRegex != suggested {
                        HStack {
                            Text("Multi-APK release detected.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Button("Use suggested regex: \(suggested)") {
                                assetFilterRegex = suggested
                            }
                            .font(.caption2.monospaced())
                            .buttonStyle(.link)
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func advancedOptionsSection(_ preview: GitRepoPreview) -> some View {
        GroupBox("Options & Certificate Pinning") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Display Name (defaults to \(preview.reference.repo))", text: $displayName)
                    .textFieldStyle(.roundedBorder)

                TextField("Optional APK Asset Regex (e.g. .*-arm64-v8a\\.apk$)", text: $assetFilterRegex)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())

                VStack(alignment: .leading, spacing: 4) {
                    TextField("Optional Expected Signing Cert SHA-256 (64 hex chars)", text: $expectedFingerprint)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                    Text("Leave blank to inspect and pin the APK's signing certificate on first install (TOFU).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(4)
        }
    }

    private func inspectRepo() async {
        isInspecting = true
        errorText = nil
        defer { isInspecting = false }

        do {
            let result = try await state.gitRepos.previewRepo(
                input: repoInput,
                includePrereleases: includePrereleases,
                supportedABIs: state.device.activeSupportedABIs,
                assetFilterRegex: assetFilterRegex.isEmpty ? nil : assetFilterRegex
            )
            preview = result
            if displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                displayName = result.reference.repo
            }
            selectedAssetId = result.recommendedAsset?.id
        } catch let err as GitRepoOnboardingError {
            preview = nil
            errorText = err.userFriendlyMessage
        } catch {
            preview = nil
            errorText = "\(error)"
        }
    }

    private func saveRepository() {
        guard let preview else { return }
        errorText = nil
        do {
            try state.gitRepos.commitRepo(
                from: preview,
                displayName: displayName,
                selectedAssetId: selectedAsset?.id,
                assetFilterRegex: assetFilterRegex,
                includePrereleases: includePrereleases,
                expectedCertFingerprint: expectedFingerprint
            )
            state.selectedSection = .gitRepos
            dismiss()
        } catch let err as GitRepoOnboardingError {
            errorText = err.userFriendlyMessage
        } catch {
            errorText = "\(error)"
        }
    }
}

/// Displayed before first-time installation of an unpinned GitHub release APK so the user can
/// verify and approve the inspected package ID & signing certificate SHA-256 (TOFU).
struct TOFUConfirmationSheet: View {
    let displayName: String
    let packageName: String
    let versionName: String
    let versionCode: Int64
    let signerSha256: String
    let signingSchemeVersion: Int
    let onApprove: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Verify & Pin APK Signing Certificate", systemImage: "checkmark.shield")
                .font(.title3.bold())

            Text("First-time install of \(displayName). Teleporter inspected the downloaded APK locally (Scheme v\(signingSchemeVersion)) and will pin this signing key for all future updates:")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Package ID") {
                        Text(packageName).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    LabeledContent("Version") {
                        Text("v\(versionName) (code \(versionCode))").font(.caption.monospaced())
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Signing Certificate SHA-256:")
                            .font(.caption.weight(.semibold))
                        Text(FingerprintValidator.formatColonSeparated(signerSha256))
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Trust, Pin & Install", action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
