import Foundation
import Observation
import TeleporterCore

/// Pre-resolved display entry for an installed third-party package so SwiftUI rows do not
/// re-run source attribution or sorting during `body` evaluation.
public struct InstalledAppItem: Equatable, Identifiable, Sendable {
    public let package: InstalledPackageInfo
    public let displayName: String
    public let source: InstalledAppSource

    public var id: String { package.packageName }

    public init(package: InstalledPackageInfo, displayName: String, source: InstalledAppSource) {
        self.package = package
        self.displayName = displayName
        self.source = source
    }
}

public struct GroupedInstalledApps: Equatable, Sendable {
    public let managed: [InstalledAppItem]
    public let unmanagedSideloaded: [InstalledAppItem]
    public let playStore: [InstalledAppItem]

    public var totalCount: Int {
        managed.count + unmanagedSideloaded.count + playStore.count
    }

    public var isEmpty: Bool {
        totalCount == 0
    }

    public init(
        managed: [InstalledAppItem] = [],
        unmanagedSideloaded: [InstalledAppItem] = [],
        playStore: [InstalledAppItem] = []
    ) {
        self.managed = managed
        self.unmanagedSideloaded = unmanagedSideloaded
        self.playStore = playStore
    }
}

/// Caches sorted, attributed, and filtered installed Android apps so `InstalledAppsView`
/// renders directly from precomputed sections without doing work inside `body`.
@MainActor
@Observable
public final class InstalledAppsStore {
    public var filterText: String = "" {
        didSet {
            guard oldValue != filterText else { return }
            applyFilter()
        }
    }

    public private(set) var allItems: [InstalledAppItem] = []
    public private(set) var grouped = GroupedInstalledApps()

    public init() {}

    public func rebuild(
        installedPackages: [String: InstalledPackageInfo],
        gitApps: [StoredGitReleaseApp],
        fdroidMatches: [String: InstalledFDroidMatch]
    ) {
        allItems = installedPackages.values
            .map { pkg in
                InstalledAppItem(
                    package: pkg,
                    displayName: InstalledAppSourceResolver.displayName(
                        forPackage: pkg.packageName,
                        gitApps: gitApps,
                        fdroidMatches: fdroidMatches
                    ),
                    source: InstalledAppSourceResolver.resolve(
                        package: pkg,
                        gitApps: gitApps,
                        fdroidMatches: fdroidMatches
                    )
                )
            }
            .sorted { lhs, rhs in
                lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
        applyFilter()
    }

    private func applyFilter() {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [InstalledAppItem]
        if query.isEmpty {
            filtered = allItems
        } else {
            filtered = allItems.filter { item in
                item.package.packageName.lowercased().contains(query)
                    || item.displayName.lowercased().contains(query)
                    || item.source.badgeLabel.lowercased().contains(query)
            }
        }

        var managed: [InstalledAppItem] = []
        var unmanagedSideloaded: [InstalledAppItem] = []
        var playStore: [InstalledAppItem] = []

        for item in filtered {
            if item.source.isManaged {
                managed.append(item)
            } else if item.source == .googlePlay {
                playStore.append(item)
            } else {
                unmanagedSideloaded.append(item)
            }
        }

        grouped = GroupedInstalledApps(
            managed: managed,
            unmanagedSideloaded: unmanagedSideloaded,
            playStore: playStore
        )
    }
}
