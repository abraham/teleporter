import Foundation
import os
import Testing
@testable import TeleporterCore

private final class StubSyncTransport: CompanionSyncTransport, Sendable {
    private struct State {
        var remoteConfig: SyncConfig
        var pushedConfigs: [SyncConfig] = []
        var revision = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let duringPull: @Sendable () async throws -> Void
    private let duringPush: @Sendable () async throws -> Void

    init(
        remoteConfig: SyncConfig,
        duringPull: @escaping @Sendable () async throws -> Void = {},
        duringPush: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(remoteConfig: remoteConfig))
        self.duringPull = duringPull
        self.duringPush = duringPush
    }

    var pushedConfigs: [SyncConfig] {
        state.withLock { $0.pushedConfigs }
    }

    func ping(serial: String) async throws -> CompanionPingResult? {
        CompanionPingResult(protocolVersion: 1, companionVersionCode: 1, advancedProtectionEnabled: false)
    }

    func editOnPhone(_ edit: @Sendable (inout SyncConfig) -> Void) {
        state.withLock {
            edit(&$0.remoteConfig)
            $0.revision += 1
        }
    }

    func pullConfig(serial: String) async throws -> PulledSyncConfig {
        try await duringPull()
        return state.withLock { PulledSyncConfig(config: $0.remoteConfig, revision: "r\($0.revision)") }
    }

    func pushConfig(serial: String, config: SyncConfig, expectedRevision: String?) async throws -> String {
        try await duringPush()
        try state.withLock {
            guard expectedRevision == nil || expectedRevision == "r\($0.revision)" else {
                throw CompanionSyncError.configChangedOnCompanion
            }
            $0.revision += 1
            $0.remoteConfig = config
            $0.pushedConfigs.append(config)
        }
        return config.updatedAt
    }

    func getInstalledPackages(serial: String) async throws -> [InstalledPackageInfo] {
        []
    }
}

private final class InMemorySyncStateRepo: SyncStateRepositoryProtocol, Sendable {
    private struct State {
        var local: SyncConfig
        var baselines: [String: SyncConfig] = [:]
        var importCount = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(local: SyncConfig, baseline: [String: SyncConfig] = [:]) {
        self.state = OSAllocatedUnfairLock(initialState: State(local: local, baselines: baseline))
    }

    var localConfig: SyncConfig { state.withLock { $0.local } }
    var importCount: Int { state.withLock { $0.importCount } }
    func baseline(for serial: String) -> SyncConfig? { state.withLock { $0.baselines[serial] } }

    func configUpdatedAt() throws -> String? { state.withLock { $0.local.updatedAt } }
    func lastSyncedConfig(forDeviceSerial serial: String) throws -> SyncConfig? { state.withLock { $0.baselines[serial] } }
    func saveLastSyncedConfig(_ config: SyncConfig, forDeviceSerial serial: String) throws { state.withLock { $0.baselines[serial] = config } }
    func exportSyncConfig(updatedAt: Date?) throws -> SyncConfig { state.withLock { $0.local } }
    func updateSyncConfig<Result: Sendable>(
        _ update: @escaping @Sendable (SyncConfig) throws -> (config: SyncConfig?, result: Result)
    ) throws -> Result {
        try state.withLock {
            let (config, result) = try update($0.local)
            if let config {
                $0.local = config
                $0.importCount += 1
            }
            return result
        }
    }
}

@Suite("Step 3 Core Modularization & Repository Protocols")
struct CoreModularizationTests {
    @Test("CertificateFingerprint normalizes, validates, and formats SHA-256 digests")
    func certificateFingerprintUtilities() {
        let lower = String(repeating: "ab", count: 32)
        let spaced = "  ab:ab:" + Array(repeating: "ab", count: 30).joined(separator: " ") + "  "

        #expect(CertificateFingerprint.normalize(spaced) == lower.uppercased())
        #expect(CertificateFingerprint.isValidSHA256(spaced))
        #expect(!CertificateFingerprint.isValidSHA256("short"))
        #expect(!CertificateFingerprint.isValidSHA256(String(repeating: "z", count: 64)))

        let formatted = CertificateFingerprint.formatColonSeparated("aabbcc")
        #expect(formatted == "AA:BB:CC")
    }

    @Test("CompanionSyncService reconciles purely through CompanionSyncTransport and SyncStateRepositoryProtocol")
    func companionSyncServiceProtocolSeams() async throws {
        let fp = String(repeating: "A", count: 64)
        let repoA = FDroidRepoConfig(id: "a", name: "Repo A", url: "https://a.example/repo", fingerprintSha256: fp)
        let repoB = FDroidRepoConfig(id: "b", name: "Repo B", url: "https://b.example/repo", fingerprintSha256: fp)

        // 1. Identical content skips push & local import, saving baseline with latest timestamp.
        let sameLocal = SyncConfig(updatedAt: "2026-12-04T10:00:00Z", fdroidRepos: [repoA])
        let sameRemote = SyncConfig(updatedAt: "2026-12-04T11:00:00Z", fdroidRepos: [repoA])
        let sameTransport = StubSyncTransport(remoteConfig: sameRemote)
        let sameRepo = InMemorySyncStateRepo(local: sameLocal)

        let noOpService = CompanionSyncService(transport: sameTransport, syncState: sameRepo)
        let noOpResult = try await noOpService.reconcileAndSync(serial: "SER1")
        #expect(!noOpResult.didChangeLocal)
        #expect(!noOpResult.didPushRemote)
        #expect(noOpResult.appliedUpdatedAt == "2026-12-04T11:00:00Z")
        #expect(sameTransport.pushedConfigs.isEmpty)
        #expect(sameRepo.importCount == 0)
        #expect(sameRepo.baseline(for: "SER1")?.updatedAt == "2026-12-04T11:00:00Z")

        // 2. Divergent local + remote merges both repos, imports locally, pushes remotely, and saves baseline.
        let localOnly = SyncConfig(updatedAt: "2026-12-04T12:00:00Z", fdroidRepos: [repoA], ignoredPackages: ["com.local"])
        let remoteOnly = SyncConfig(updatedAt: "2026-12-04T12:05:00Z", fdroidRepos: [repoB], ignoredPackages: ["com.remote"])
        let mergeTransport = StubSyncTransport(remoteConfig: remoteOnly)
        let mergeRepo = InMemorySyncStateRepo(local: localOnly)

        let mergeService = CompanionSyncService(transport: mergeTransport, syncState: mergeRepo)
        let mergedResult = try await mergeService.reconcileAndSync(serial: "SER2")
        #expect(mergedResult.didChangeLocal)
        #expect(mergedResult.didPushRemote)
        #expect(Set(mergedResult.mergedConfig.fdroidRepos.map(\.id)) == ["a", "b"])
        #expect(mergedResult.mergedConfig.ignoredPackages == ["com.local", "com.remote"])
        #expect(mergeTransport.pushedConfigs.count == 1)
        #expect(mergeRepo.importCount == 1)
        #expect(mergeRepo.baseline(for: "SER2") == mergedResult.mergedConfig)
    }

    @Test("Edits made while a sync is talking to the phone are kept and reach the phone")
    func editsDuringSyncAreKept() async throws {
        let store = CatalogStore(database: try AppDatabase.inMemory())
        let signer = String(repeating: "C", count: 64)
        let app = GitReleaseAppConfig(id: "gh", provider: .github, displayName: "App", repoUrl: "https://github.com/o/r", owner: "o", repo: "r")
        try await store.upsertGitReleaseApp(app)
        try await store.setIgnored(true, packageName: "com.resumed")
        let baseline = try await store.exportSyncConfig()
        try await store.saveLastSyncedConfig(baseline, forDeviceSerial: "SER")

        var remote = baseline
        remote.ignoredPackages.append("com.from.phone")
        let transport = StubSyncTransport(
            remoteConfig: remote,
            duringPull: {
                try await store.setIgnored(true, packageName: "com.during.pull")
                try await store.setIgnored(false, packageName: "com.resumed")
                try await store.updateGitInstallPin(
                    id: "gh", packageName: "org.example.app", signerSha256: signer,
                    tag: "v1", releaseId: "1", versionCode: 1
                )
            },
            duringPush: { try await store.setIgnored(true, packageName: "com.during.push") }
        )
        let service = CompanionSyncService(transport: transport, store: store)

        _ = try await service.reconcileAndSync(serial: "SER")
        #expect(Set(try await store.listIgnoredPackages()) == ["com.from.phone", "com.during.pull", "com.during.push"])
        #expect(try await store.gitReleaseApp(id: "gh")?.config.pinnedSignerSha256 == signer)
        #expect(Set(transport.pushedConfigs.last?.ignoredPackages ?? []) == ["com.from.phone", "com.during.pull"])

        // The edit made during the push is newer than the saved baseline, so the next sync sends it.
        _ = try await service.reconcileAndSync(serial: "SER")
        #expect(transport.pushedConfigs.last?.ignoredPackages.contains("com.during.push") == true)
        #expect(transport.pushedConfigs.last?.gitReleaseApps.first?.pinnedSignerSha256 == signer)
    }

    @Test("Phone edits made between the pull and the push are merged by a retry instead of overwritten")
    func phoneEditsDuringSyncAreMerged() async throws {
        let store = CatalogStore(database: try AppDatabase.inMemory())
        try await store.setIgnored(true, packageName: "com.readded")
        try await store.saveLastSyncedConfig(try await store.exportSyncConfig(), forDeviceSerial: "SER")
        try await store.setIgnored(true, packageName: "com.from.mac")

        // The phone had resumed com.readded before the sync, and ignores it again while the sync is running.
        let phone = OSAllocatedUnfairLock<StubSyncTransport?>(initialState: nil)
        let transport = StubSyncTransport(
            remoteConfig: SyncConfig(updatedAt: "2026-12-04T10:00:00Z"),
            duringPush: {
                let edited = phone.withLock { stub in
                    defer { stub = nil }
                    return stub
                }
                edited?.editOnPhone { $0.ignoredPackages = ["com.readded", "com.from.phone"] }
            }
        )
        phone.withLock { $0 = transport }

        let result = try await CompanionSyncService(transport: transport, store: store).reconcileAndSync(serial: "SER")

        let expected: Set = ["com.readded", "com.from.phone", "com.from.mac"]
        #expect(result.didChangeLocal)
        #expect(transport.pushedConfigs.count == 1)
        #expect(Set(transport.pushedConfigs.last?.ignoredPackages ?? []) == expected)
        #expect(Set(try await store.listIgnoredPackages()) == expected)
        #expect(try await store.lastSyncedConfig(forDeviceSerial: "SER") == result.mergedConfig)
    }

    @Test("A phone that keeps changing stops the sync after a few attempts without being overwritten")
    func constantlyChangingPhoneIsNotOverwritten() async throws {
        let store = CatalogStore(database: try AppDatabase.inMemory())
        try await store.setIgnored(true, packageName: "com.from.mac")
        let phone = OSAllocatedUnfairLock<StubSyncTransport?>(initialState: nil)
        let edits = OSAllocatedUnfairLock(initialState: 0)
        let transport = StubSyncTransport(
            remoteConfig: SyncConfig(updatedAt: "2026-12-04T10:00:00Z"),
            duringPush: {
                let count = edits.withLock { $0 += 1; return $0 }
                phone.withLock { $0 }?.editOnPhone { $0.ignoredPackages.append("com.phone.edit\(count)") }
            }
        )
        phone.withLock { $0 = transport }
        defer { phone.withLock { $0 = nil } }

        await #expect(throws: CompanionSyncError.configChangedOnCompanion) {
            _ = try await CompanionSyncService(transport: transport, store: store).reconcileAndSync(serial: "SER")
        }
        #expect(edits.withLock { $0 } == 3)
        #expect(transport.pushedConfigs.isEmpty)
        #expect(try await store.listIgnoredPackages().contains("com.from.mac"))
    }

    @Test("Split GRDB repositories support consistent sync and async operations across all four domains")
    func splitRepositoriesAsyncCoverage() async throws {
        let db = try AppDatabase.inMemory()
        let fdroidRepo = FDroidCatalogRepository(database: db)
        let gitRepo = GitReleaseRepository(database: db)
        let prefsRepo = PackagePreferencesRepository(database: db)
        let syncRepo = SyncStateRepository(database: db)
        let store = CatalogStore(database: db)

        let fp = String(repeating: "B", count: 64)
        let repoCfg = FDroidRepoConfig(id: "fd-1", name: "Repo 1", url: "https://fd.example/repo", fingerprintSha256: fp)
        try await fdroidRepo.seedFDroidRepoIfEmpty(repoCfg)
        #expect(try await fdroidRepo.listFDroidRepos().count == 1)

        let ver = FDroidPackageVersion(
            packageName: "org.example.one", versionCode: 1, versionName: "1.0",
            apkPath: "/one.apk", sha256: String(repeating: "1", count: 64), size: 512,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [fp], nativeCode: [], added: nil, whatsNew: nil
        )
        let index = FDroidRepositoryIndex(
            format: .v2, name: "Repo 1", description: "", address: repoCfg.url, timestamp: 123,
            apps: ["org.example.one": FDroidApp(packageName: "org.example.one", name: "One", summary: "S", description: "D", versions: [ver])]
        )
        try await fdroidRepo.saveFDroidIndex(index, for: "fd-1", rawIndexV2Data: Data("{}".utf8))
        #expect(try await fdroidRepo.fdroidSyncState(for: "fd-1")?.timestamp == 123)
        #expect(try await fdroidRepo.versions(forPackage: "org.example.one").count == 1)
        #expect(try await fdroidRepo.fdroidMatches(forPackages: ["org.example.one"]).count == 1)

        // GitReleaseRepository async methods
        let gitCfg = GitReleaseAppConfig(id: "gh-1", provider: .github, displayName: "Git One", repoUrl: "https://github.com/o/one", owner: "o", repo: "one")
        try await gitRepo.upsertGitReleaseApp(gitCfg)
        let rel = GitRelease(id: "1", tagName: "v1.0.0", name: "v1.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        try await gitRepo.updateGitReleaseCache(id: "gh-1", etag: "\"e1\"", releases: [rel])
        #expect(try await gitRepo.listGitReleaseApps().count == 1)
        #expect(try await gitRepo.gitReleaseApp(id: "gh-1")?.etag == "\"e1\"")

        // PackagePreferencesRepository async methods
        try await prefsRepo.setIgnored(true, packageName: "org.ignored")
        try await prefsRepo.pinSource("fd-1", forPackage: "org.example.one")
        #expect(try await prefsRepo.listIgnoredPackages() == ["org.ignored"])
        #expect(try await prefsRepo.listPinnedPackageSources() == ["org.example.one": "fd-1"])

        // SyncStateRepository async methods + CatalogStore facade consistency
        let exported = try await syncRepo.exportSyncConfig()
        #expect(exported.fdroidRepos.count == 1)
        #expect(exported.gitReleaseApps.count == 1)
        #expect(exported.ignoredPackages == ["org.ignored"])
        #expect(exported.pinnedPackageSources == ["org.example.one": "fd-1"])

        try await syncRepo.saveLastSyncedConfig(exported, forDeviceSerial: "DEV1")
        #expect(try await syncRepo.lastSyncedConfig(forDeviceSerial: "DEV1") == exported)

        let updatedConfig = SyncConfig(
            updatedAt: "2026-12-04T21:00:00Z",
            fdroidRepos: [repoCfg],
            gitReleaseApps: [gitCfg],
            ignoredPackages: ["org.ignored.two"],
            pinnedPackageSources: [:]
        )
        try await syncRepo.importSyncConfig(updatedConfig)
        #expect(try await store.listIgnoredPackages() == ["org.ignored.two"])
        #expect(try await store.listPinnedPackageSources().isEmpty)

        // Narrow protocol initializers on FDroidSyncService & GitReleaseRefreshService
        let fdroidSvc = FDroidSyncService(repository: fdroidRepo)
        let gitSvc = GitReleaseRefreshService(repository: gitRepo)
        _ = (fdroidSvc, gitSvc)
    }

    @Test("ErrorDiagnosticMapper maps F-Droid, GitHub, APK, and generic errors cleanly")
    func errorDiagnosticMapperCoverage() {
        let signerA = String(repeating: "A", count: 64)
        let signerB = String(repeating: "B", count: 64)

        #expect(ErrorDiagnosticMapper.map(APKInstallError.signerMismatch(expected: signerA, actual: signerB)).title.contains("Trusted Signer"))
        #expect(ErrorDiagnosticMapper.map(APKInstallError.downloadFailed(.checksumMismatch(expected: signerA, actual: signerB))).title.contains("Checksum"))
        #expect(ErrorDiagnosticMapper.map(APKInstallError.abiIncompatible(deviceABIs: ["arm64-v8a"], apkABIs: ["armeabi-v7a"])).title.contains("Architecture"))
        #expect(ErrorDiagnosticMapper.map(APKInstallError.sdkIncompatible(deviceSDK: 28, minSDK: 34)).title.contains("Android Version"))

        #expect(ErrorDiagnosticMapper.map(FDroidError.jarVerificationFailed(.missingSignatureFiles)).title.contains("Signature"))
        #expect(ErrorDiagnosticMapper.map(FDroidError.indexNotAvailable).title == "F-Droid Sync Failed")

        #expect(ErrorDiagnosticMapper.map(GitReleaseError.unauthorized).title.contains("Token Rejected"))
        #expect(ErrorDiagnosticMapper.map(GitReleaseError.rateLimited(resetAt: Date(timeIntervalSince1970: 1_800_000_000), message: nil)).message.contains("Resets at"))
        #expect(ErrorDiagnosticMapper.map(GitReleaseError.invalidRepositoryReference("bad")).title == "Git Repository Error")

        struct DummyError: Error {}
        #expect(ErrorDiagnosticMapper.map(DummyError()).title == "Operation Failed")
    }
}
