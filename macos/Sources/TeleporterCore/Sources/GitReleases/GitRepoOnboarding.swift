import Foundation

public enum GitRepoOnboardingError: Error, Equatable, Sendable {
    case invalidExpectedFingerprint(String)
    case unsupportedProvider(GitProviderKind)
    case unsupportedHost(String)

    public var userFriendlyMessage: String {
        switch self {
        case .invalidExpectedFingerprint:
            return "Expected signing certificate fingerprint must be a 64-character SHA-256 hex string."
        case .unsupportedProvider, .unsupportedHost:
            return "Only github.com repositories are supported in v1. GitLab, Gitea/Codeberg, and GitHub Enterprise are planned for a future release."
        }
    }
}

public enum TOFUVerificationError: Error, Equatable, Sendable {
    case missingAPKSigner
    case packageNameMismatch(expected: String, actual: String)
    case pinnedSignerMismatch(expected: String, actual: String)
    case installedSignerMismatch(installed: [String], actual: String)
    case versionNotNewer(installed: Int64, candidate: Int64)
}

public enum TOFUPinDecision: Equatable, Sendable {
    /// Signer already matches either a user-supplied expected fingerprint or the currently installed package.
    case verified(packageName: String, signerSha256: String)
    /// First-time install without a pre-entered expected fingerprint; UI should display fingerprint for TOFU approval.
    case requiresTOFUConfirmation(
        packageName: String,
        versionName: String,
        versionCode: Int64,
        signerSha256: String,
        signingSchemeVersion: Int
    )
}

public struct GitRepoPreview: Equatable, Sendable {
    public let reference: GitRepoReference
    public let latestRelease: GitRelease?
    public let recentReleases: [GitRelease]
    public let etag: String?
    public let rateLimit: GitRateLimitInfo?
    public let rankedAssets: [RankedAPKAsset]
    public let allAPKAssets: [GitReleaseAsset]
    public let skippedIncompatibleCount: Int

    public var recommendedAsset: GitReleaseAsset? {
        rankedAssets.first?.asset
    }
}

/// Validates and normalizes optional user-entered SHA-256 signing certificate fingerprints.
public enum FingerprintValidator {
    public static func validateOptional(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = JARVerifier.normalizeFingerprint(trimmed)
        guard normalized.count == 64, normalized.allSatisfy(\.isHexDigit) else {
            throw GitRepoOnboardingError.invalidExpectedFingerprint(trimmed)
        }
        return normalized
    }

    public static func formatColonSeparated(_ hex: String) -> String {
        let clean = JARVerifier.normalizeFingerprint(hex)
        return stride(from: 0, to: clean.count, by: 2)
            .map { offset -> String in
                let start = clean.index(clean.startIndex, offsetBy: offset)
                let end = clean.index(start, offsetBy: min(2, clean.distance(from: start, to: clean.endIndex)))
                return String(clean[start..<end])
            }
            .joined(separator: ":")
    }
}

/// Core domain service backing the "Add GitHub / Git Repo" onboarding flow:
/// parses repo input, auto-detects compatible APK assets for the connected device's ABI,
/// suggests version-agnostic asset regexes, and validates optional expected cert fingerprints.
public struct GitRepoOnboardingService: Sendable {
    private let githubProvider: any GitReleaseProvider

    public init(githubProvider: any GitReleaseProvider = GitHubReleaseProvider()) {
        self.githubProvider = githubProvider
    }

    public func preview(
        input: String,
        includePrereleases: Bool,
        supportedABIs: [String],
        assetFilterRegex: String? = nil
    ) async throws -> GitRepoPreview {
        let ref = try GitRepoReference.parse(input)
        guard ref.provider == .github else {
            throw GitRepoOnboardingError.unsupportedProvider(ref.provider)
        }
        guard ref.host == "github.com" else {
            throw GitRepoOnboardingError.unsupportedHost(ref.host)
        }

        // Validate regex syntax up front before making network calls.
        let cleanRegex = assetFilterRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanRegex, !cleanRegex.isEmpty {
            _ = try APKAssetResolver.rankedCandidates(from: [], supportedABIs: supportedABIs, assetFilterRegex: cleanRegex)
        }

        let fetched = try await githubProvider.fetchReleases(
            owner: ref.owner,
            repo: ref.repo,
            includePrereleases: includePrereleases,
            etag: nil
        )

        let releases: [GitRelease]
        let etag: String?
        let rateLimit: GitRateLimitInfo?
        switch fetched {
        case let .releases(items, returnedEtag, limit):
            releases = items
            etag = returnedEtag
            rateLimit = limit
        case let .notModified(returnedEtag, limit):
            releases = []
            etag = returnedEtag
            rateLimit = limit
        }

        let selectedRelease = releases.first(where: { !$0.apkAssets.isEmpty }) ?? releases.first
        let allAPKs = selectedRelease?.apkAssets ?? []
        let ranked = try APKAssetResolver.rankedCandidates(
            from: selectedRelease?.assets ?? [],
            supportedABIs: supportedABIs,
            assetFilterRegex: (cleanRegex?.isEmpty == false) ? cleanRegex : nil
        )

        return GitRepoPreview(
            reference: ref,
            latestRelease: selectedRelease,
            recentReleases: Array(releases.prefix(10)),
            etag: etag,
            rateLimit: rateLimit,
            rankedAssets: ranked,
            allAPKAssets: allAPKs,
            skippedIncompatibleCount: max(0, allAPKs.count - ranked.count)
        )
    }

    /// Builds a validated `GitReleaseAppConfig` ready to persist in `CatalogStore`.
    public func buildConfig(
        from preview: GitRepoPreview,
        displayName: String? = nil,
        assetFilterRegex: String? = nil,
        includePrereleases: Bool,
        expectedCertFingerprint: String? = nil
    ) throws -> GitReleaseAppConfig {
        let normalizedCert = try FingerprintValidator.validateOptional(expectedCertFingerprint)

        let cleanRegex = assetFilterRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanRegex, !cleanRegex.isEmpty {
            _ = try APKAssetResolver.rankedCandidates(from: [], supportedABIs: [], assetFilterRegex: cleanRegex)
        }

        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = preview.reference
        let id = "\(ref.provider.rawValue)-\(ref.owner.lowercased())-\(ref.repo.lowercased())"

        return GitReleaseAppConfig(
            id: id,
            provider: ref.provider,
            displayName: (trimmedName?.isEmpty == false) ? trimmedName! : ref.repo,
            repoUrl: ref.canonicalURL.absoluteString,
            owner: ref.owner,
            repo: ref.repo,
            assetFilterRegex: (cleanRegex?.isEmpty == false) ? cleanRegex : nil,
            includePrereleases: includePrereleases,
            pinnedPackageName: nil,
            pinnedSignerSha256: normalizedCert,
            lastInstalledTag: nil,
            lastInstalledReleaseId: nil,
            lastInstalledVersionCode: nil,
            enabled: true
        )
    }

    /// Derives a stable, version-agnostic regex from a chosen multi-APK filename
    /// (e.g. `app-v1.2.3-foss-arm64-v8a.apk` -> `.*-arm64-v8a\.apk$`) so future updates stay unambiguous.
    public static func suggestedRegex(for asset: GitReleaseAsset, among allAPKAssets: [GitReleaseAsset]) -> String? {
        guard allAPKAssets.count > 1 else { return nil }
        let name = asset.name
        let detectedABI = APKAssetResolver.detectABI(in: name)

        // Check for flavor + ABI suffix (e.g. -foss-arm64-v8a.apk) or plain ABI suffix.
        let escapedSuffixCandidates: [String] = {
            var candidates: [String] = []
            let lower = name.lowercased()
            let flavorTokens = ["foss", "libre", "fdroid", "github", "standard", "play", "release"]
            let matchedFlavor = flavorTokens.first { lower.contains("-\($0)") || lower.contains("_\($0)") }

            if detectedABI != .universal {
                if let flavor = matchedFlavor {
                    candidates.append(".*\(flavor).*\(NSRegularExpression.escapedPattern(for: detectedABI.rawValue)).*\\.apk$")
                }
                candidates.append(".*\(NSRegularExpression.escapedPattern(for: detectedABI.rawValue))\\.apk$")
            } else if lower.contains("universal") {
                if let flavor = matchedFlavor {
                    candidates.append(".*\(flavor).*universal.*\\.apk$")
                }
                candidates.append(".*universal\\.apk$")
            } else if let flavor = matchedFlavor {
                candidates.append(".*\(flavor).*\\.apk$")
            }
            return candidates
        }()

        // Pick the first candidate regex that uniquely selects `asset` among `allAPKAssets`.
        for pattern in escapedSuffixCandidates {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let matches = allAPKAssets.filter { item in
                    let range = NSRange(item.name.startIndex..<item.name.endIndex, in: item.name)
                    return regex.firstMatch(in: item.name, range: range) != nil
                }
                if matches.count == 1, matches[0].id == asset.id {
                    return pattern
                }
            }
        }

        // Fallback: replace version numbers (`v1.2.3`, `1.2.3-beta.1`) with `.*`, preserving flavor suffixes like `-lite`.
        let stem = name.hasSuffix(".apk") ? String(name.dropLast(4)) : name
        let generalized = stem.replacingOccurrences(
            of: #"v?\d+(\.\d+)+(-(alpha|beta|rc|dev|pre)[A-Za-z0-9.]*)?"#,
            with: "VERSION_PLACEHOLDER",
            options: [.regularExpression, .caseInsensitive]
        )
        let escaped = NSRegularExpression.escapedPattern(for: generalized)
            .replacingOccurrences(of: "VERSION_PLACEHOLDER", with: ".*")
        return "^\(escaped)\\.apk$"
    }
}

/// Enforces Trust-On-First-Use (TOFU) and pre-pinned signing certificate checks before installing
/// a GitHub/Git release APK via ADB.
public enum TOFUVerifier {
    public static func evaluateBeforeInstall(
        apk: APKInspectionResult,
        trackedApp: GitReleaseAppConfig,
        installedPackage: InstalledPackageInfo? = nil,
        requireHigherVersionWhenInstalled: Bool = false
    ) throws -> TOFUPinDecision {
        guard let primarySigner = apk.primarySignerSha256 else {
            throw TOFUVerificationError.missingAPKSigner
        }

        if let pinnedPkg = trackedApp.pinnedPackageName,
           apk.manifest.packageName != pinnedPkg {
            throw TOFUVerificationError.packageNameMismatch(expected: pinnedPkg, actual: apk.manifest.packageName)
        }

        var alreadyVerifiedSigner = false

        if let pinnedSigner = trackedApp.pinnedSignerSha256 {
            guard apk.matchesSigner(pinnedSigner) else {
                throw TOFUVerificationError.pinnedSignerMismatch(expected: pinnedSigner, actual: primarySigner)
            }
            alreadyVerifiedSigner = true
        }

        if let installed = installedPackage {
            if requireHigherVersionWhenInstalled && apk.manifest.versionCode <= installed.versionCode {
                throw TOFUVerificationError.versionNotNewer(
                    installed: installed.versionCode,
                    candidate: apk.manifest.versionCode
                )
            }
            if !installed.signerSha256s.isEmpty {
                let signerMatchesInstalled = installed.signerSha256s.contains(where: { apk.matchesSigner($0) })
                    || installed.pastSignerSha256s.contains(where: { apk.matchesSigner($0) })
                guard signerMatchesInstalled else {
                    throw TOFUVerificationError.installedSignerMismatch(
                        installed: installed.signerSha256s,
                        actual: primarySigner
                    )
                }
                alreadyVerifiedSigner = true
            }
        }

        if alreadyVerifiedSigner {
            return .verified(packageName: apk.manifest.packageName, signerSha256: primarySigner)
        }

        return .requiresTOFUConfirmation(
            packageName: apk.manifest.packageName,
            versionName: apk.manifest.versionName ?? "",
            versionCode: apk.manifest.versionCode,
            signerSha256: primarySigner,
            signingSchemeVersion: apk.signingSchemeVersion
        )
    }
}
