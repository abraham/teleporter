import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("InstalledAppsStore")
struct InstalledAppsStoreTests {
    @Test("InstalledAppsStore resolves, sorts, groups, and filters installed apps without recomputing attribution")
    func groupingSortingAndFiltering() {
        let signerA = String(repeating: "A", count: 64)

        let gitApp = StoredGitReleaseApp(
            config: GitReleaseAppConfig(
                id: "gh-z",
                provider: .github,
                displayName: "Alpha Tool",
                repoUrl: "https://github.com/octo/alpha",
                owner: "octo",
                repo: "alpha",
                pinnedPackageName: "com.zeta.alpha"
            )
        )
        let fdroidMatch = InstalledFDroidMatch(
            repo: FDroidRepoConfig(id: "fd", name: "F-Droid", url: "https://f-droid.org/repo", fingerprintSha256: signerA),
            app: StoredFDroidApp(repoId: "fd", packageName: "org.libre.beta", name: "Beta Notes", summary: "", description: ""),
            signerSha256s: [signerA]
        )

        let packages: [String: InstalledPackageInfo] = [
            "com.zeta.alpha": InstalledPackageInfo(packageName: "com.zeta.alpha", versionCode: 2, versionName: "2.0", signerSha256s: [signerA]),
            "org.libre.beta": InstalledPackageInfo(packageName: "org.libre.beta", versionCode: 1, versionName: "1.0", signerSha256s: [signerA]),
            "com.adb.local": InstalledPackageInfo(packageName: "com.adb.local", versionCode: 1, versionName: "1.0", installerPackageName: nil, initiatingPackageName: "com.android.shell"),
            "com.play.maps": InstalledPackageInfo(packageName: "com.play.maps", versionCode: 5, versionName: "5.0", installerPackageName: "com.android.vending"),
        ]

        let store = InstalledAppsStore()
        #expect(store.grouped.isEmpty)

        store.rebuild(
            installedPackages: packages,
            gitApps: [gitApp],
            fdroidMatches: ["org.libre.beta": fdroidMatch]
        )

        #expect(store.allItems.count == 4)
        #expect(store.grouped.totalCount == 4)
        #expect(!store.grouped.isEmpty)
        #expect(store.grouped.managed.map(\.displayName) == ["Alpha Tool", "Beta Notes"])
        #expect(store.grouped.unmanagedSideloaded.map(\.id) == ["com.adb.local"])
        #expect(store.grouped.playStore.map(\.id) == ["com.play.maps"])

        // Filter by display name
        store.filterText = "beta"
        #expect(store.grouped.totalCount == 1)
        #expect(store.grouped.managed.map(\.id) == ["org.libre.beta"])
        #expect(store.grouped.unmanagedSideloaded.isEmpty)
        #expect(store.grouped.playStore.isEmpty)

        // Filter by source badge label ("Google Play")
        store.filterText = "  google play  "
        #expect(store.grouped.totalCount == 1)
        #expect(store.grouped.playStore.map(\.id) == ["com.play.maps"])

        // Filter by package name
        store.filterText = "com.adb"
        #expect(store.grouped.unmanagedSideloaded.map(\.id) == ["com.adb.local"])

        // Clearing filter restores all 4 items
        store.filterText = ""
        #expect(store.grouped.totalCount == 4)
    }
}
