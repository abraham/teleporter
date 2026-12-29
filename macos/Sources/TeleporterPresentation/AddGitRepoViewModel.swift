import Foundation
import Observation
import TeleporterCore

/// View model backing `AddGitRepoSheet` so regex/ABI asset ranking and onboarding validation
/// are cached outside SwiftUI `body` evaluation and directly unit-testable.
@MainActor
@Observable
public final class AddGitRepoViewModel {
    public var repoInput = ""
    public var displayName = ""
    public var assetFilterRegex = "" {
        didSet {
            guard oldValue != assetFilterRegex else { return }
            recomputeRankedAssets()
        }
    }
    public var expectedFingerprint = ""
    public var includePrereleases = false

    public private(set) var previewState: AsyncLoadState<GitRepoPreview> = .initial
    public var selectedAssetId: String? {
        didSet {
            guard oldValue != selectedAssetId else { return }
            recomputeSuggestedRegex()
        }
    }
    public private(set) var saveState: AsyncLoadState<GitReleaseAppConfig> = .initial

    public private(set) var rankedAssetsResult = RankedAPKAssetsResult()
    public private(set) var suggestedRegex: String?

    private let gitRepos: GitReposStore
    private var supportedABIs: [String]

    public init(gitRepos: GitReposStore, supportedABIs: [String]) {
        self.gitRepos = gitRepos
        self.supportedABIs = supportedABIs
    }

    public var preview: GitRepoPreview? {
        previewState.value
    }

    public var isInspecting: Bool {
        previewState.isLoading
    }

    public var selectedAsset: GitReleaseAsset? {
        if let id = selectedAssetId,
           let match = rankedAssetsResult.ranked.first(where: { $0.asset.id == id }) {
            return match.asset
        }
        return rankedAssetsResult.ranked.first?.asset
    }

    public var isSaving: Bool {
        saveState.isLoading
    }

    public var errorText: String? {
        saveState.errorMessage ?? previewState.errorMessage
    }

    public var canInspect: Bool {
        !repoInput.trimmingCharacters(in: .whitespaces).isEmpty && !isInspecting && !isSaving
    }

    public var canSave: Bool {
        preview != nil && !isInspecting && !isSaving && rankedAssetsResult.regexError == nil
    }

    public func updateSupportedABIs(_ abis: [String]) {
        guard abis != supportedABIs else { return }
        supportedABIs = abis
        recomputeRankedAssets()
    }

    public func inspect() async {
        previewState = .loading(previous: nil)
        saveState.reset()
        rankedAssetsResult = RankedAPKAssetsResult()
        suggestedRegex = nil

        do {
            let trimmedRegex = assetFilterRegex.trimmingCharacters(in: .whitespaces)
            let result = try await gitRepos.previewRepo(
                input: repoInput,
                includePrereleases: includePrereleases,
                supportedABIs: supportedABIs,
                assetFilterRegex: trimmedRegex.isEmpty ? nil : trimmedRegex
            )
            previewState = .success(result)
            if displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                displayName = result.reference.repo
            }
            selectedAssetId = result.recommendedAsset?.id
            recomputeRankedAssets()
        } catch let err as GitRepoOnboardingError {
            previewState = .error(err.userFriendlyMessage, previous: nil)
            rankedAssetsResult = RankedAPKAssetsResult()
            suggestedRegex = nil
        } catch {
            previewState = .error("\(error)", previous: nil)
            rankedAssetsResult = RankedAPKAssetsResult()
            suggestedRegex = nil
        }
    }

    @discardableResult
    public func save() async -> GitReleaseAppConfig? {
        guard let preview, !isSaving else { return nil }
        saveState = .loading(previous: nil)
        do {
            let config = try await gitRepos.commitRepo(
                from: preview,
                displayName: displayName,
                selectedAssetId: selectedAsset?.id,
                assetFilterRegex: assetFilterRegex,
                includePrereleases: includePrereleases,
                expectedCertFingerprint: expectedFingerprint
            )
            saveState.succeed(config)
            return config
        } catch let err as GitRepoOnboardingError {
            saveState.fail(err.userFriendlyMessage)
            return nil
        } catch {
            saveState.fail("\(error)")
            return nil
        }
    }

    private func recomputeRankedAssets() {
        guard let release = preview?.latestRelease else {
            rankedAssetsResult = RankedAPKAssetsResult()
            suggestedRegex = nil
            return
        }
        let trimmed = assetFilterRegex.trimmingCharacters(in: .whitespaces)
        rankedAssetsResult = RankedAPKAssetsResult.evaluate(
            assets: release.assets,
            supportedABIs: supportedABIs,
            assetFilterRegex: trimmed.isEmpty ? nil : trimmed
        )
        recomputeSuggestedRegex()
    }

    private func recomputeSuggestedRegex() {
        guard let preview, let chosen = selectedAsset else {
            suggestedRegex = nil
            return
        }
        suggestedRegex = GitRepoOnboardingService.suggestedRegex(for: chosen, among: preview.allAPKAssets)
    }
}
