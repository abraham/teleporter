import Foundation

public enum UpdateSource: Equatable, Sendable {
    case fdroid(repo: FDroidRepoConfig, app: StoredFDroidApp, version: FDroidPackageVersion)
    case gitRelease(app: GitReleaseAppConfig, release: GitRelease, asset: GitReleaseAsset)

    public var sourceLabel: String {
        switch self {
        case let .fdroid(repo, _, _): return repo.name
        case let .gitRelease(app, _, _): return "\(app.provider.rawValue.capitalized) (\(app.owner)/\(app.repo))"
        }
    }

    public var sourceId: String {
        switch self {
        case let .fdroid(repo, _, _): return repo.id
        case let .gitRelease(app, _, _): return app.id
        }
    }
}

public struct AvailableUpdate: Equatable, Identifiable, Sendable {
    public let packageName: String
    public let displayName: String
    public let installedVersionName: String
    public let installedVersionCode: Int64
    public let availableVersionLabel: String
    public let availableVersionCode: Int64?
    public let releaseNotes: String?
    public let source: UpdateSource
    public let isDisabled: Bool

    public var id: String { "\(source.sourceId)::\(packageName)" }

    public init(
        packageName: String,
        displayName: String,
        installedVersionName: String,
        installedVersionCode: Int64,
        availableVersionLabel: String,
        availableVersionCode: Int64?,
        releaseNotes: String?,
        source: UpdateSource,
        isDisabled: Bool = false
    ) {
        self.packageName = packageName
        self.displayName = displayName
        self.installedVersionName = installedVersionName
        self.installedVersionCode = installedVersionCode
        self.availableVersionLabel = availableVersionLabel
        self.availableVersionCode = availableVersionCode
        self.releaseNotes = releaseNotes
        self.source = source
        self.isDisabled = isDisabled
    }
}

public struct SignatureMismatchWarning: Equatable, Identifiable, Sendable {
    public let packageName: String
    public let displayName: String
    public let sourceLabel: String
    public let installedVersionName: String
    public let availableVersionLabel: String
    public let installedSigners: [String]
    public let candidateSigners: [String]

    public var id: String { "\(sourceLabel)::\(packageName)" }
}

public struct UpdateDiffReport: Equatable, Sendable {
    public let eligibleUpdates: [AvailableUpdate]
    /// Updates for installed apps that are currently disabled on Android (excluded from Update All by default,
    /// surfaced with an explicit manual Update option).
    public let disabledAppUpdates: [AvailableUpdate]
    public let signatureMismatches: [SignatureMismatchWarning]
    public let upToDateCount: Int
    public let ignoredCount: Int

    public init(
        eligibleUpdates: [AvailableUpdate] = [],
        disabledAppUpdates: [AvailableUpdate] = [],
        signatureMismatches: [SignatureMismatchWarning] = [],
        upToDateCount: Int = 0,
        ignoredCount: Int = 0
    ) {
        self.eligibleUpdates = eligibleUpdates
        self.disabledAppUpdates = disabledAppUpdates
        self.signatureMismatches = signatureMismatches
        self.upToDateCount = upToDateCount
        self.ignoredCount = ignoredCount
    }
}

/// Compares human-readable app versions and Git release tags (`v1.10.0 > v1.2.0`, `1.2.0 > 1.2.0-beta.1`).
public enum VersionComparator {
    public struct ParsedVersion: Equatable, Comparable, Sendable {
        public let components: [Int]
        public let prerelease: String?

        public static func < (lhs: ParsedVersion, rhs: ParsedVersion) -> Bool {
            let maxCount = max(lhs.components.count, rhs.components.count)
            for i in 0..<maxCount {
                let l = i < lhs.components.count ? lhs.components[i] : 0
                let r = i < rhs.components.count ? rhs.components[i] : 0
                if l != r { return l < r }
            }
            // Equal numeric core: prerelease is older than stable release (1.2.0-beta.1 < 1.2.0).
            switch (lhs.prerelease, rhs.prerelease) {
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return false
            case let (.some(lp), .some(rp)):
                return lp.compare(rp, options: [.numeric, .caseInsensitive]) == .orderedAscending
            }
        }
    }

    /// Extracts a numeric SemVer-like version from tags/strings like `v1.2.3`, `release-2.0.1-beta.2`, or `3.1.4`.
    public static func parse(_ raw: String) -> ParsedVersion? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip common leading prefixes (`v`, `V`, `ver`, `release-`, `app-v`).
        if let range = trimmed.range(of: #"\d+(\.\d+)*"#, options: .regularExpression) {
            // Only accept if prefix before the first digit has no digits and looks like a tag prefix.
            let prefix = String(trimmed[..<range.lowerBound])
            let validPrefix = prefix.isEmpty
                || prefix.range(of: #"^[A-Za-z._-]*$"#, options: .regularExpression) != nil
            guard validPrefix else { return nil }
            trimmed = String(trimmed[range.lowerBound...])
        } else {
            return nil
        }

        // Split off build metadata (`+...`) and prerelease (`-...`).
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1).first.map(String.init) ?? trimmed
        let hyphenParts = withoutBuild.split(separator: "-", maxSplits: 1).map(String.init)
        let coreStr = hyphenParts[0]
        let prerelease: String? = hyphenParts.count > 1 ? hyphenParts[1] : nil

        let parts = coreStr.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty, parts.count == coreStr.split(separator: ".").count else {
            return nil
        }
        return ParsedVersion(components: parts, prerelease: prerelease)
    }

    public static func normalizeTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("v") && trimmed.dropFirst().first?.isNumber == true {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }
}

/// Unified Installed-vs-Source diff engine evaluating both F-Droid repositories and tracked
/// GitHub/Git release apps against a connected Android device.
public struct UpdateDiffEngine: Sendable {
    private let catalogStore: CatalogStore

    public init(catalogStore: CatalogStore) {
        self.catalogStore = catalogStore
    }

    /// Computes the update diff report off the caller's actor. Runs detached so a cancelled device refresh
    /// still produces a complete report.
    public func computeReport(
        installedPackages: [String: InstalledPackageInfo],
        deviceProperties: AndroidDeviceProperties?
    ) async throws -> UpdateDiffReport {
        try await Task.detached(priority: .userInitiated) {
            try await self.buildReport(
                installedPackages: installedPackages,
                deviceProperties: deviceProperties
            )
        }.value
    }

    private func buildReport(
        installedPackages: [String: InstalledPackageInfo],
        deviceProperties: AndroidDeviceProperties?
    ) async throws -> UpdateDiffReport {
        let fdroidRepos = try await catalogStore.listFDroidRepos().filter(\.config.enabled)
        let fdroidRepoById = Dictionary(uniqueKeysWithValues: fdroidRepos.map { ($0.id, $0.config) })
        let gitApps = try await catalogStore.listGitReleaseApps().filter(\.config.enabled)
        let ignored = Set(try await catalogStore.listIgnoredPackages())
        let pinnedSources = try await catalogStore.listPinnedPackageSources()

        let supportedABIs: [String] = {
            if let abis = deviceProperties?.supportedABIs, !abis.isEmpty {
                return abis
            }
            return ["arm64-v8a"]
        }()

        var gitAppsByPackage: [String: [StoredGitReleaseApp]] = [:]
        for gitApp in gitApps {
            if let pkg = gitApp.config.pinnedPackageName {
                gitAppsByPackage[pkg, default: []].append(gitApp)
            }
        }

        var eligibleUpdates: [AvailableUpdate] = []
        var disabledAppUpdates: [AvailableUpdate] = []
        var signatureMismatches: [SignatureMismatchWarning] = []
        var upToDateCount = 0
        var ignoredCount = 0

        for packageName in installedPackages.keys.sorted() {
            guard let installed = installedPackages[packageName] else { continue }

            if ignored.contains(packageName) {
                ignoredCount += 1
                continue
            }

            let pinnedSourceId = pinnedSources[packageName]

            // 1. Check tracked Git release source(s) if pinned to a Git source OR matched by pinnedPackageName (unless pinned to an F-Droid repo).
            let candidateGitApps: [StoredGitReleaseApp] = {
                if let pinnedSourceId {
                    if let exact = gitApps.first(where: { $0.id == pinnedSourceId }) {
                        return [exact]
                    }
                    // Pinned to an F-Droid repo -> skip Git evaluation.
                    return []
                }
                return gitAppsByPackage[packageName] ?? []
            }()

            if !candidateGitApps.isEmpty {
                var handledByGit = false
                for gitApp in candidateGitApps {
                    switch evaluateGitApp(
                        gitApp,
                        installed: installed,
                        supportedABIs: supportedABIs
                    ) {
                    case let .updateAvailable(update):
                        if installed.isDisabled {
                            disabledAppUpdates.append(update)
                        } else {
                            eligibleUpdates.append(update)
                        }
                        handledByGit = true
                    case let .signatureMismatch(warning):
                        signatureMismatches.append(warning)
                        handledByGit = true
                    case .upToDate:
                        upToDateCount += 1
                        handledByGit = true
                    case .noCompatibleAsset:
                        break
                    }
                    if handledByGit { break }
                }
                if handledByGit || pinnedSourceId != nil {
                    continue
                }
            }

            // 2. Evaluate F-Droid repositories (either pinned repo or all enabled repos in priority order).
            let allowedRepoIds: [String]
            if let pinnedSourceId {
                allowedRepoIds = fdroidRepoById[pinnedSourceId] != nil ? [pinnedSourceId] : []
            } else {
                allowedRepoIds = fdroidRepos.map(\.id)
            }
            guard !allowedRepoIds.isEmpty else { continue }

            let fdroidOutcome = try await evaluateFDroidPackage(
                packageName: packageName,
                installed: installed,
                allowedRepoIds: allowedRepoIds,
                repoById: fdroidRepoById,
                deviceProperties: deviceProperties,
                // Store-installed apps stay on that store's signing key, so an F-Droid build with a different
                // signer isn't an update for them unless the user explicitly pinned this package to F-Droid.
                reportSignerMismatch: pinnedSourceId != nil || !installed.isInstalledByAppStore
            )
            switch fdroidOutcome {
            case let .updateAvailable(update):
                if installed.isDisabled {
                    disabledAppUpdates.append(update)
                } else {
                    eligibleUpdates.append(update)
                }
            case let .signatureMismatch(warning):
                signatureMismatches.append(warning)
            case .upToDate:
                upToDateCount += 1
            case .notFoundOrIncompatible:
                break
            }
        }

        eligibleUpdates.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        disabledAppUpdates.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        signatureMismatches.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        return UpdateDiffReport(
            eligibleUpdates: eligibleUpdates,
            disabledAppUpdates: disabledAppUpdates,
            signatureMismatches: signatureMismatches,
            upToDateCount: upToDateCount,
            ignoredCount: ignoredCount
        )
    }

    private enum GitEvaluationOutcome {
        case updateAvailable(AvailableUpdate)
        case signatureMismatch(SignatureMismatchWarning)
        case upToDate
        case noCompatibleAsset
    }

    private func evaluateGitApp(
        _ stored: StoredGitReleaseApp,
        installed: InstalledPackageInfo,
        supportedABIs: [String]
    ) -> GitEvaluationOutcome {
        guard let release = stored.latestRelease, !release.isDraft else {
            return .noCompatibleAsset
        }
        if !stored.config.includePrereleases && release.isPrerelease {
            return .noCompatibleAsset
        }

        guard let bestAsset = try? APKAssetResolver.selectBest(
            from: release.assets,
            supportedABIs: supportedABIs,
            assetFilterRegex: stored.config.assetFilterRegex
        ) else {
            return .noCompatibleAsset
        }

        // Check signer compatibility when both pinned signer and installed device signer are known.
        if let pinnedSigner = stored.config.pinnedSignerSha256,
           !installed.signerSha256s.isEmpty,
           !installed.matchesSigner(pinnedSigner) {
            return .signatureMismatch(
                SignatureMismatchWarning(
                    packageName: installed.packageName,
                    displayName: stored.config.displayName,
                    sourceLabel: "\(stored.config.provider.rawValue.capitalized) (\(stored.config.owner)/\(stored.config.repo))",
                    installedVersionName: installed.versionName,
                    availableVersionLabel: release.tagName,
                    installedSigners: installed.signerSha256s,
                    candidateSigners: [pinnedSigner]
                )
            )
        }

        let lastInstallApplies = stored.config.lastInstallApplies(to: installed)
        let lastInstalledTag = lastInstallApplies ? stored.config.lastInstalledTag : nil

        // Exact release ID or normalized tag match -> already up to date.
        if lastInstallApplies, let lastId = stored.config.lastInstalledReleaseId, lastId == release.id {
            return .upToDate
        }
        if let lastTag = lastInstalledTag,
           VersionComparator.normalizeTag(lastTag) == VersionComparator.normalizeTag(release.tagName) {
            return .upToDate
        }

        // SemVer comparison guard against installed versionName (and lastInstalledTag).
        if let candidateSemVer = VersionComparator.parse(release.tagName) {
            if let installedSemVer = VersionComparator.parse(installed.versionName),
               candidateSemVer <= installedSemVer {
                return .upToDate
            }
            if let lastTag = lastInstalledTag,
               let lastSemVer = VersionComparator.parse(lastTag),
               candidateSemVer <= lastSemVer {
                return .upToDate
            }
        }

        let update = AvailableUpdate(
            packageName: installed.packageName,
            displayName: stored.config.displayName,
            installedVersionName: installed.versionName,
            installedVersionCode: installed.versionCode,
            availableVersionLabel: release.tagName,
            availableVersionCode: nil,
            releaseNotes: release.body.isEmpty ? nil : release.body,
            source: .gitRelease(app: stored.config, release: release, asset: bestAsset),
            isDisabled: installed.isDisabled
        )
        return .updateAvailable(update)
    }

    private enum FDroidEvaluationOutcome {
        case updateAvailable(AvailableUpdate)
        case signatureMismatch(SignatureMismatchWarning)
        case upToDate
        case notFoundOrIncompatible
    }

    private func evaluateFDroidPackage(
        packageName: String,
        installed: InstalledPackageInfo,
        allowedRepoIds: [String],
        repoById: [String: FDroidRepoConfig],
        deviceProperties: AndroidDeviceProperties?,
        reportSignerMismatch: Bool
    ) async throws -> FDroidEvaluationOutcome {
        var bestMatchingUpdate: AvailableUpdate?
        var bestMismatchWarning: SignatureMismatchWarning?
        var foundSameOrOlderMatched = false

        for repoId in allowedRepoIds {
            guard let repoConfig = repoById[repoId] else { continue }
            let versions = try await catalogStore.versions(forPackage: packageName, repoId: repoId)
            guard !versions.isEmpty else { continue }

            let appMeta = try await catalogStore.fdroidApp(packageName: packageName, repoId: repoId)
                ?? StoredFDroidApp(
                    repoId: repoId,
                    packageName: packageName,
                    name: packageName,
                    summary: "",
                    description: "",
                    license: nil,
                    categories: [],
                    sourceCode: nil,
                    iconPath: nil,
                    added: nil,
                    lastUpdated: nil
                )

            // 1. Prefer highest compatible version matching installed signing cert (or any compatible if installed cert unknown).
            if let matchedBest = FDroidVersionSelector.bestCompatible(
                from: versions,
                for: deviceProperties,
                matchingInstalled: installed
            ) {
                if matchedBest.versionCode > installed.versionCode {
                    let candidate = AvailableUpdate(
                        packageName: packageName,
                        displayName: appMeta.name,
                        installedVersionName: installed.versionName,
                        installedVersionCode: installed.versionCode,
                        availableVersionLabel: matchedBest.versionName,
                        availableVersionCode: matchedBest.versionCode,
                        releaseNotes: matchedBest.whatsNew,
                        source: .fdroid(repo: repoConfig, app: appMeta, version: matchedBest),
                        isDisabled: installed.isDisabled
                    )
                    if bestMatchingUpdate == nil || (candidate.availableVersionCode ?? 0) > (bestMatchingUpdate?.availableVersionCode ?? 0) {
                        bestMatchingUpdate = candidate
                    }
                } else {
                    foundSameOrOlderMatched = true
                }
                continue
            }

            // 2. No signer-matched version in this repo: check if a newer compatible version exists with a *different* signer.
            if reportSignerMismatch,
               !installed.signerSha256s.isEmpty,
               let anyCompatible = FDroidVersionSelector.bestCompatible(from: versions, for: deviceProperties),
               anyCompatible.versionCode > installed.versionCode,
               !anyCompatible.signerSha256s.isEmpty {
                let warning = SignatureMismatchWarning(
                    packageName: packageName,
                    displayName: appMeta.name,
                    sourceLabel: repoConfig.name,
                    installedVersionName: installed.versionName,
                    availableVersionLabel: anyCompatible.versionName,
                    installedSigners: installed.signerSha256s,
                    candidateSigners: anyCompatible.signerSha256s
                )
                if bestMismatchWarning == nil {
                    bestMismatchWarning = warning
                }
            }
        }

        if let bestMatchingUpdate {
            return .updateAvailable(bestMatchingUpdate)
        }
        if foundSameOrOlderMatched {
            return .upToDate
        }
        if let bestMismatchWarning {
            return .signatureMismatch(bestMismatchWarning)
        }
        return .notFoundOrIncompatible
    }
}
