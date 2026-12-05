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

    public private(set) var preview: GitRepoPreview?
    public var selectedAssetId: String? {
        didSet {
            guard oldValue != selectedAssetId else { return }
            recomputeSuggestedRegex()
        }
    }
    public private(set) var isInspecting = false
    public var errorText: String?

    public private(set) var rankedAssetsResult = RankedAPKAssetsResult()
    public private(set) var suggestedRegex: String?

    private let gitRepos: GitReposStore
    private var supportedABIs: [String]

    public init(gitRepos: GitReposStore, supportedABIs: [String]) {
        self.gitRepos = gitRepos
        self.supportedABIs = supportedABIs
    }

    public var selectedAsset: GitReleaseAsset? {
        if let id = selectedAssetId,
           let match = rankedAssetsResult.ranked.first(where: { $0.asset.id == id }) {
            return match.asset
        }
        return rankedAssetsResult.ranked.first?.asset
    }

    public var canInspect: Bool {
        !repoInput.trimmingCharacters(in: .whitespaces).isEmpty && !isInspecting
    }

    public var canSave: Bool {
        preview != nil && rankedAssetsResult.regexError == nil
    }

    public func updateSupportedABIs(_ abis: [String]) {
        guard abis != supportedABIs else { return }
        supportedABIs = abis
        recomputeRankedAssets()
    }

    public func inspect() async {
        isInspecting = true
        errorText = nil
        defer { isInspecting = false }

        do {
            let trimmedRegex = assetFilterRegex.trimmingCharacters(in: .whitespaces)
            let result = try await gitRepos.previewRepo(
                input: repoInput,
                includePrereleases: includePrereleases,
                supportedABIs: supportedABIs,
                assetFilterRegex: trimmedRegex.isEmpty ? nil : trimmedRegex
            )
            preview = result
            if displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                displayName = result.reference.repo
            }
            selectedAssetId = result.recommendedAsset?.id
            recomputeRankedAssets()
        } catch let err as GitRepoOnboardingError {
            preview = nil
            rankedAssetsResult = RankedAPKAssetsResult()
            suggestedRegex = nil
            errorText = err.userFriendlyMessage
        } catch {
            preview = nil
            rankedAssetsResult = RankedAPKAssetsResult()
            suggestedRegex = nil
            errorText = "\(error)"
        }
    }

    @discardableResult
    public func save() -> GitReleaseAppConfig? {
        guard let preview else { return nil }
        errorText = nil
        do {
            return try gitRepos.commitRepo(
                from: preview,
                displayName: displayName,
                selectedAssetId: selectedAsset?.id,
                assetFilterRegex: assetFilterRegex,
                includePrereleases: includePrereleases,
                expectedCertFingerprint: expectedFingerprint
            )
        } catch let err as GitRepoOnboardingError {
            errorText = err.userFriendlyMessage
            return nil
        } catch {
            errorText = "\(error)"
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
