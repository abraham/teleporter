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
                    Text("Phone processor: \(state.device.activeSupportedABIs.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Enter a github.com repository, as `owner/repo` or a URL.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            switch viewModel.previewState {
            case .initial:
                Text("Click Inspect Releases to see which APKs it offers.")
                    .font(.callout)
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
                        .font(.callout)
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
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            if preview.skippedIncompatibleCount > 0 {
                Text("\(preview.skippedIncompatibleCount) incompatible APK(s) hidden")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var detectedAssetsSection: some View {
        let eval = viewModel.rankedAssetsResult

        GroupBox("Matching APKs") {
            VStack(alignment: .leading, spacing: 6) {
                if let regexErr = eval.regexError {
                    Text("Invalid filter: \(regexErr)")
                        .font(.callout)
                        .foregroundStyle(.red)
                } else if eval.ranked.isEmpty {
                    Text("No matching APKs found for \(state.device.activeSupportedABIs.joined(separator: ", ")).")
                        .font(.callout)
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
                            Text("This release has several APKs.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Button("Use suggested filter: \(suggested)") {
                                viewModel.assetFilterRegex = suggested
                            }
                            .font(.callout.monospaced())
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
        GroupBox("Options") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Display Name (defaults to \(preview.reference.repo))", text: $viewModel.displayName)
                    .textFieldStyle(.roundedBorder)

                TextField("Only use APKs matching this regex (e.g. .*-arm64-v8a\\.apk$)", text: $viewModel.assetFilterRegex)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())

                VStack(alignment: .leading, spacing: 4) {
                    TextField("Expected signing certificate SHA-256 (optional)", text: $viewModel.expectedFingerprint)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                    Text("Leave blank to review the certificate when you first install the app.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(4)
        }
    }
}
