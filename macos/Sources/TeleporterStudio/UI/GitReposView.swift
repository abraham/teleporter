import SwiftUI
import TeleporterCore

struct GitReposListView: View {
    @Bindable var state: AppState

    var body: some View {
        Group {
            if state.gitApps.isEmpty {
                ContentUnavailableView {
                    Label("No Git Repositories Tracked", systemImage: "shippingbox")
                } description: {
                    Text("Add a GitHub repository (e.g. owner/repo or URL) to browse its releases, pick a compatible APK asset, and install via USB.")
                } actions: {
                    Button("Add Git Repo…") {
                        state.showingAddGitRepoSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List(state.gitApps, selection: $state.selectedGitAppId) { app in
                    GitRepoRowView(
                        app: app,
                        installed: app.config.pinnedPackageName.flatMap { state.installedPackages[$0] }
                    )
                    .tag(app.id)
                    .contextMenu {
                        Button("Check for Release") {
                            Task { await state.refreshGitRepo(id: app.id) }
                        }
                        Divider()
                        Button("Remove Repository", role: .destructive) {
                            state.deleteGitRepo(id: app.id)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await state.refreshGitRepos() }
                } label: {
                    if state.isRefreshingGitRepos {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh Releases", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(state.isRefreshingGitRepos || state.gitApps.isEmpty)

                Button {
                    state.showingAddGitRepoSheet = true
                } label: {
                    Label("Add Git Repo", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $state.showingAddGitRepoSheet) {
            AddGitRepoSheet(state: state)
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
        app.config.pinnedPackageName.flatMap { state.installedPackages[$0] }
    }

    private var rankedAssetsResult: (ranked: [RankedAPKAsset], regexError: String?) {
        guard let release = app.latestRelease else { return ([], nil) }
        do {
            let ranked = try APKAssetResolver.rankedCandidates(
                from: release.assets,
                supportedABIs: state.activeSupportedABIs,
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
        if let chosenId = state.selectedGitAssetIdByApp[app.id],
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

                apkAssetPickerSection

                pinnedIdentitySection

                releaseNotesSection
            }
            .padding(20)
        }
        .onAppear { syncDraftsFromApp() }
        .onChange(of: app.id) { _, _ in syncDraftsFromApp() }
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
                    if let tag = app.latestRelease?.tagName {
                        Text(tag)
                            .font(.subheadline.monospaced())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    if app.latestRelease?.isPrerelease == true {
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
                    if let releaseURL = app.latestRelease?.htmlURL {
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
                    Button("Check Release") {
                        Task { await state.refreshGitRepo(id: app.id) }
                    }
                    Button(installed == nil ? "Install APK" : "Update APK") {
                        state.statusMessage = "Install pipeline will be wired next in Phase 2."
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.selectedDevice?.state.isReady != true || selectedAsset == nil)
                }

                if state.selectedDevice?.state.isReady != true {
                    Text("Connect device to install")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var apkAssetPickerSection: some View {
        let evaluation = rankedAssetsResult

        return GroupBox("APK Asset Picker (\(state.activeSupportedABIs.joined(separator: ", ")))") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    TextField("Optional asset regex (e.g. .*-arm64-v8a\\.apk$)", text: $regexDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                    Toggle("Pre-releases", isOn: $includePrereleasesDraft)
                        .toggleStyle(.checkbox)
                    Button("Save Filter") {
                        state.updateGitRepoSettings(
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
                    Text("No compatible .apk assets matched this device's ABIs (\(state.activeSupportedABIs.joined(separator: ", "))).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(evaluation.ranked, id: \.asset.id) { candidate in
                            let isSelected = selectedAsset?.id == candidate.asset.id
                            Button {
                                state.selectedGitAssetIdByApp[app.id] = candidate.asset.id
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
                        Text(signer).font(.caption2.monospaced()).textSelection(.enabled)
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
        GroupBox("Release Notes") {
            if let body = app.latestRelease?.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
    @LocalState private var includePrereleases = false
    @LocalState private var validationError: String?
    @LocalState private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add GitHub / Git Repository")
                .font(.title3.bold())

            Form {
                TextField("Repository (owner/repo or https://github.com/…)", text: $repoInput)
                TextField("Display Name (optional)", text: $displayName)
                TextField("APK Asset Filter Regex (optional)", text: $assetFilterRegex)
                Toggle("Include Pre-releases", isOn: $includePrereleases)
            }
            .formStyle(.grouped)

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add & Fetch Release") {
                    Task {
                        isSubmitting = true
                        validationError = nil
                        do {
                            try await state.addGitRepo(
                                input: repoInput,
                                displayName: displayName,
                                assetFilterRegex: assetFilterRegex,
                                includePrereleases: includePrereleases
                            )
                            dismiss()
                        } catch {
                            validationError = "\(error)"
                        }
                        isSubmitting = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(repoInput.trimmingCharacters(in: .whitespaces).isEmpty || isSubmitting)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
