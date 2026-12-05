import Foundation

/// Identifies the provenance / management source of an installed third-party Android package.
public enum InstalledAppSource: Equatable, Sendable {
    case gitHub(StoredGitReleaseApp)
    case fdroid(InstalledFDroidMatch)
    case adbSideloaded
    case googlePlay
    case sideloaded

    public var isManaged: Bool {
        switch self {
        case .gitHub, .fdroid: return true
        case .adbSideloaded, .googlePlay, .sideloaded: return false
        }
    }

    public var badgeLabel: String {
        switch self {
        case let .gitHub(app): return "GitHub (\(app.config.owner)/\(app.config.repo))"
        case let .fdroid(match): return match.repo.name
        case .adbSideloaded: return "ADB Sideloaded"
        case .googlePlay: return "Google Play"
        case .sideloaded: return "Sideloaded"
        }
    }
}

/// Pure domain resolver attributing installed Android packages to tracked Git repos,
/// signer-compatible F-Droid catalogs, ADB sideloading, Google Play, or unmanaged sideloads.
public enum InstalledAppSourceResolver {
    public static func resolve(
        package pkg: InstalledPackageInfo,
        gitApps: [StoredGitReleaseApp],
        fdroidMatches: [String: InstalledFDroidMatch]
    ) -> InstalledAppSource {
        if let git = gitApps.first(where: { $0.config.pinnedPackageName == pkg.packageName }) {
            return .gitHub(git)
        }
        if let match = fdroidMatches[pkg.packageName] {
            let signerCompatible = pkg.signerSha256s.isEmpty
                || match.signerSha256s.isEmpty
                || match.signerSha256s.contains(where: { pkg.matchesSigner($0) })
            if signerCompatible {
                return .fdroid(match)
            }
        }
        if pkg.isADBSideloaded {
            return .adbSideloaded
        }
        if pkg.installerPackageName == "com.android.vending" {
            return .googlePlay
        }
        return .sideloaded
    }

    public static func displayName(
        forPackage packageName: String,
        gitApps: [StoredGitReleaseApp],
        fdroidMatches: [String: InstalledFDroidMatch]
    ) -> String {
        if let git = gitApps.first(where: { $0.config.pinnedPackageName == packageName }) {
            return git.config.displayName
        }
        if let match = fdroidMatches[packageName] {
            return match.app.name
        }
        return packageName
    }
}
