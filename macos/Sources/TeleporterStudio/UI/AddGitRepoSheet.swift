import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct AddGitRepoSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss

    @LocalState private var viewModel: AddGitRepoViewModel

    init(state: AppState) {
        self.state = state
        _viewModel = LocalState(initialValue: AddGitRepoViewModel(
            gitRepos: state.gitRepos,
            supportedABIs: state.device.activeSupportedABIs
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add GitHub Repository")
                .font(.title3.bold())

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("owner/repo or https://github.com/owner/repo", text: $viewModel.repoInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await viewModel.inspect() } }

                    Button {
                        Task { await viewModel.inspect() }
                    } label: {
                        if viewModel.isInspecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Inspect Releases")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canInspect)
                }

                HStack {
                    Toggle("Include Pre-releases", isOn: $viewModel.includePrereleases)
                        .toggleStyle(.checkbox)
                    Spacer()
                    Text("Target ABIs: \(state.device.activeSupportedABIs.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Enter a github.com repository (`owner/repo` or URL) to inspect release APK assets.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            switch viewModel.previewState {
            case .initial:
                Text("Enter a GitHub repository above and click Inspect Releases to preview available APK assets.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)

            case .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Inspecting GitHub releases…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)

            case let .error(message, _):
                AsyncErrorBanner(message: message) {
                    Task { await viewModel.inspect() }
                }

            case let .success(preview):
                if let errorText = viewModel.errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        previewHeader(preview)
                        detectedAssetsSection
                        advancedOptionsSection(preview)
                    }
                }
                .frame(maxHeight: 340)
            }

            Divider()

            HStack {
                Spacer()
                if viewModel.isSaving {
                    ProgressView().controlSize(.small)
                }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(viewModel.isSaving)

                Button("Add Repository") {
                    Task {
                        if await viewModel.save() != nil {
                            state.selectedSection = .gitRepos
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!viewModel.canSave)
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(viewModel.isSaving)
        .onChange(of: state.device.activeSupportedABIs) { _, newABIs in
            viewModel.updateSupportedABIs(newABIs)
        }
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
    private var detectedAssetsSection: some View {
        let eval = viewModel.rankedAssetsResult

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
                        APKAssetRowView(
                            candidate: candidate,
                            isSelected: viewModel.selectedAsset?.id == candidate.asset.id,
                            compact: true,
                            onSelect: { viewModel.selectedAssetId = candidate.asset.id }
                        )
                    }

                    if let suggested = viewModel.suggestedRegex,
                       viewModel.assetFilterRegex != suggested {
                        HStack {
                            Text("Multi-APK release detected.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Button("Use suggested regex: \(suggested)") {
                                viewModel.assetFilterRegex = suggested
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
                TextField("Display Name (defaults to \(preview.reference.repo))", text: $viewModel.displayName)
                    .textFieldStyle(.roundedBorder)

                TextField("Optional APK Asset Regex (e.g. .*-arm64-v8a\\.apk$)", text: $viewModel.assetFilterRegex)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())

                VStack(alignment: .leading, spacing: 4) {
                    TextField("Optional Expected Signing Cert SHA-256 (64 hex chars)", text: $viewModel.expectedFingerprint)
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
}
