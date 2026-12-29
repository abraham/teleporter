import Foundation
import GRDB
import Testing
@testable import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("Off-main store mutations")
struct StoreMutationTests {
    private let fingerprint = String(repeating: "A", count: 64)

    @Test("Edits show immediately while a long write holds the database, survive a reload, and persist in order", .timeLimit(.minutes(1)))
    func editsDoNotWaitForLongWrite() async throws {
        let (container, database, tempDir) = try makeOnDiskContainer()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await seedSources(container.store)

        let alerts = InstallAlertsStore()
        let updates = UpdatesStore(container: container, alerts: alerts)
        let fdroid = FDroidCatalogStore(container: container, alerts: alerts)
        let gitRepos = GitReposStore(container: container, alerts: alerts)
        await fdroid.reload()
        await gitRepos.reload()

        let writerIsHeld = DispatchSemaphore(value: 0)
        let releaseWriter = DispatchSemaphore(value: 0)
        let longWrite = Task.detached {
            try await database.write { _ in
                writerIsHeld.signal()
                releaseWriter.wait()
            }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                writerIsHeld.wait()
                continuation.resume()
            }
        }

        updates.setIgnored(true, for: "com.toggled")
        updates.setIgnored(false, for: "com.toggled")
        updates.setIgnored(true, for: "com.ignored")
        fdroid.toggleRepo(id: "keep", enabled: false)
        fdroid.deleteRepo(id: "remove")
        gitRepos.updateSettings(id: "gh", assetFilterRegex: "arm64", includePrereleases: true)

        func expectEditsVisible() {
            #expect(updates.ignoredPackages == ["com.ignored"])
            #expect(fdroid.repos.map(\.id) == ["keep"])
            #expect(fdroid.repos.first?.config.enabled == false)
            #expect(gitRepos.apps.first?.config.assetFilterRegex == "arm64")
        }
        expectEditsVisible()

        await updates.reloadIgnoredPackages()
        await fdroid.reload()
        await gitRepos.reload()
        expectEditsVisible()
        #expect(try await container.store.listIgnoredPackages().isEmpty)
        #expect(!container.mutations.isIdle)

        releaseWriter.signal()
        try await longWrite.value
        await container.mutations.waitUntilIdle()

        #expect(try await container.store.listIgnoredPackages() == ["com.ignored"])
        let storedRepos = try await container.store.listFDroidRepos()
        #expect(storedRepos.map(\.id) == ["keep"])
        #expect(storedRepos.first?.config.enabled == false)
        #expect(try await container.store.gitReleaseApp(id: "gh")?.config.includePrereleases == true)
        expectEditsVisible()
    }

    @Test("Failed writes revert the optimistic edit and report the error")
    func failedWritesRevert() async throws {
        let (container, database, tempDir) = try makeOnDiskContainer()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await seedSources(container.store)
        try await database.write { db in
            for (table, event) in [
                ("ignored_packages", "INSERT"),
                ("fdroid_repos", "UPDATE"),
                ("git_release_apps", "DELETE"),
            ] {
                try db.execute(sql: """
                    CREATE TRIGGER fail_\(table) BEFORE \(event) ON \(table)
                    BEGIN SELECT RAISE(ABORT, 'disk failure'); END
                    """)
            }
        }

        let alerts = InstallAlertsStore()
        let updates = UpdatesStore(container: container, alerts: alerts)
        let fdroid = FDroidCatalogStore(container: container, alerts: alerts)
        let gitRepos = GitReposStore(container: container, alerts: alerts)
        await fdroid.reload()
        await gitRepos.reload()

        await updates.setIgnored(true, for: "com.app").value
        #expect(updates.ignoredPackages.isEmpty)
        #expect(alerts.errorMessage?.contains("Failed to update ignore state") == true)

        await fdroid.toggleRepo(id: "keep", enabled: false).value
        #expect(fdroid.repos.first(where: { $0.id == "keep" })?.config.enabled == true)
        #expect(alerts.errorMessage?.contains("Failed to update F-Droid repository") == true)

        gitRepos.selectedAppId = "gh"
        await gitRepos.deleteRepo(id: "gh").value
        #expect(gitRepos.selectedApp?.id == "gh")
        #expect(alerts.errorMessage?.contains("Failed to delete repository") == true)
    }

    private func makeOnDiskContainer() throws -> (AppContainer, AppDatabase, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-mutations-\(UUID().uuidString)")
        let database = try AppDatabase.open(at: tempDir.appendingPathComponent("catalog.sqlite"))
        return (try PresentationTestFixtures.makeContainer(tempDir: tempDir, database: database), database, tempDir)
    }

    private func seedSources(_ store: CatalogStore) async throws {
        for (priority, id) in ["keep", "remove"].enumerated() {
            try await store.upsertFDroidRepo(FDroidRepoConfig(
                id: id, name: id, url: "https://\(id).example/repo",
                fingerprintSha256: fingerprint, enabled: true, priority: priority
            ))
        }
        try await store.upsertGitReleaseApp(GitReleaseAppConfig(
            id: "gh", provider: .github, displayName: "App",
            repoUrl: "https://github.com/o/r", owner: "o", repo: "r"
        ))
    }
}
