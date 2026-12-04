import CryptoKit
import Foundation
import Testing
@testable import TeleporterCore

private struct StubCompanionReleaseProvider: GitReleaseProvider {
    let kind: GitProviderKind = .github
    let release: GitRelease

    func fetchReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        .releases([release], etag: "\"companion-etag\"", rateLimit: nil)
    }
}

private final class StubCompanionDownloader: APKStreamingDownloader, @unchecked Sendable {
    private let data: Data

    init(data: Data) {
        self.data = data
    }

    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        try data.write(to: destinationURL, options: [.atomic])
        let total = Int64(data.count)
        onProgress(APKDownloadProgress(bytesWritten: total, totalBytes: total))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class StubCompanionADBExecutor: ADBExecuting, @unchecked Sendable {
    private(set) var commands: [[String]] = []

    func run(arguments: [String]) async throws -> ADBProcessResult {
        commands.append(arguments)
        return ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
    }
}

@Suite("Companion App GitHub Release Installer")
struct CompanionInstallerTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    @Test("CompanionInstallerService checks availability across notInstalled, updateAvailable, and upToDate")
    func checkAvailabilityStates() async throws {
        let apkURL = URL(string: "https://github.com/teleporter-studio/teleporter/releases/download/v0.2.0/teleporter-companion-v0.2.0.apk")!
        let dmgURL = URL(string: "https://github.com/teleporter-studio/teleporter/releases/download/v0.2.0/TeleporterStudio-0.2.0.dmg")!
        let release = GitRelease(
            id: "200",
            tagName: "v0.2.0",
            name: "Teleporter v0.2.0",
            body: "Release notes",
            isDraft: false,
            isPrerelease: false,
            publishedAt: "2026-12-04T12:00:00Z",
            htmlURL: nil,
            assets: [
                GitReleaseAsset(id: "dmg", name: "TeleporterStudio-0.2.0.dmg", size: 20_000_000, downloadURL: dmgURL),
                GitReleaseAsset(id: "apk", name: "teleporter-companion-v0.2.0.apk", size: 4_000_000, downloadURL: apkURL),
            ]
        )

        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-comp-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = CompanionInstallerService(
            releaseProvider: StubCompanionReleaseProvider(release: release),
            installCoordinator: APKInstallCoordinator(
                downloadManager: APKDownloadManager(cacheDirectory: cacheDir),
                adbClient: ADBClient(executor: StubCompanionADBExecutor()),
                catalogStore: store
            ),
            catalogStore: store
        )

        // 1. Not installed -> picks teleporter-companion APK (ignoring DMG).
        let notInstalled = try await service.checkAvailability(installed: nil, supportedABIs: ["arm64-v8a"])
        guard case let .notInstalled(foundRel, foundAsset) = notInstalled else {
            Issue.record("Expected .notInstalled")
            return
        }
        #expect(foundRel?.tagName == "v0.2.0")
        #expect(foundAsset?.name == "teleporter-companion-v0.2.0.apk")

        // 2. Installed v0.1.0 -> .updateAvailable
        let v01 = InstalledPackageInfo(packageName: "studio.teleporter.companion", versionCode: 1, versionName: "0.1.0")
        let updateAvail = try await service.checkAvailability(installed: v01, supportedABIs: ["arm64-v8a"])
        guard case let .updateAvailable(_, rel, asset) = updateAvail else {
            Issue.record("Expected .updateAvailable")
            return
        }
        #expect(rel.tagName == "v0.2.0")
        #expect(asset.name == "teleporter-companion-v0.2.0.apk")

        // 3. Installed v0.2.0 -> .upToDate
        let v02 = InstalledPackageInfo(packageName: "studio.teleporter.companion", versionCode: 2, versionName: "0.2.0")
        let upToDate = try await service.checkAvailability(installed: v02, supportedABIs: ["arm64-v8a"])
        #expect(upToDate == .upToDate(installed: v02, latestTag: "v0.2.0"))
    }

    @Test("CompanionInstallerService rejects APK whose packageName is not studio.teleporter.companion before invoking ADB")
    func enforcesCompanionPackageNameOnInstall() async throws {
        // sample-app-v1.apk has packageName "studio.teleporter.fixtureapp", NOT "studio.teleporter.companion".
        let fixtureAPK = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("apks/sample-app-v1.apk"))
        let info = try APKInspector.inspect(data: fixtureAPK)

        let release = GitRelease(
            id: "200",
            tagName: "v0.2.0",
            name: "Teleporter v0.2.0",
            body: "",
            isDraft: false,
            isPrerelease: false,
            publishedAt: nil,
            htmlURL: nil,
            assets: [
                GitReleaseAsset(
                    id: "apk",
                    name: "teleporter-companion-v0.2.0.apk",
                    size: info.fileSize,
                    downloadURL: URL(string: "https://example.com/teleporter-companion-v0.2.0.apk")!,
                    sha256Digest: info.fileSha256
                ),
            ]
        )

        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-comp-pkg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let adbExec = StubCompanionADBExecutor()
        let service = CompanionInstallerService(
            releaseProvider: StubCompanionReleaseProvider(release: release),
            installCoordinator: APKInstallCoordinator(
                downloadManager: APKDownloadManager(cacheDirectory: cacheDir, downloader: StubCompanionDownloader(data: fixtureAPK)),
                adbClient: ADBClient(executor: adbExec),
                catalogStore: store
            ),
            catalogStore: store
        )

        await #expect(throws: APKInstallError.packageNameMismatch(expected: "studio.teleporter.companion", actual: "studio.teleporter.fixtureapp")) {
            _ = try await service.installOrUpdate(
                serial: "PIXEL123",
                confirmTOFU: { _ in true }
            )
        }
        #expect(adbExec.commands.isEmpty)
    }
}
