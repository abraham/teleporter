import CryptoKit
import Foundation
import os
import Testing
@testable import TeleporterCore

private final class BatchMockDownloader: APKStreamingDownloader, @unchecked Sendable {
    private let dataByURL: [URL: Data]
    private let delayNanos: UInt64
    private let progressSteps: Int

    init(dataByURL: [URL: Data], delayNanos: UInt64 = 0, progressSteps: Int = 0) {
        self.dataByURL = dataByURL
        self.delayNanos = delayNanos
        self.progressSteps = progressSteps
    }

    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        if delayNanos > 0 {
            try? await Task.sleep(nanoseconds: delayNanos)
        }
        guard let data = dataByURL[url] else {
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: 404)
        }
        try data.write(to: destinationURL, options: [.atomic])
        let total = Int64(data.count)
        for step in 0..<progressSteps {
            onProgress(APKDownloadProgress(bytesWritten: total * Int64(step) / Int64(progressSteps), totalBytes: total))
            await Task.yield()
        }
        onProgress(APKDownloadProgress(bytesWritten: total, totalBytes: total))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private actor ConcurrencyTracker {
    private var activeInstalls = 0
    private(set) var maxConcurrentInstalls = 0
    private(set) var installCount = 0

    func enterInstall() {
        activeInstalls += 1
        installCount += 1
        if activeInstalls > maxConcurrentInstalls {
            maxConcurrentInstalls = activeInstalls
        }
    }

    func leaveInstall() {
        activeInstalls -= 1
    }
}

private final class SerialTrackingADBExecutor: ADBExecuting, @unchecked Sendable {
    let tracker = ConcurrencyTracker()
    private let installDelayNanos: UInt64
    private let onFirstInstallStarted: (@Sendable () -> Void)?

    init(installDelayNanos: UInt64 = 25_000_000, onFirstInstallStarted: (@Sendable () -> Void)? = nil) {
        self.installDelayNanos = installDelayNanos
        self.onFirstInstallStarted = onFirstInstallStarted
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        await tracker.enterInstall()
        if await tracker.installCount == 1 {
            onFirstInstallStarted?()
        }
        if installDelayNanos > 0 {
            try? await Task.sleep(nanoseconds: installDelayNanos)
        }
        await tracker.leaveInstall()
        return ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
    }
}

@Suite("Update All Batch Queue")
struct BatchUpdateQueueTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    private func loadAPK(_ name: String) throws -> (Data, APKInspectionResult) {
        let url = Self.fixturesDir.appendingPathComponent("apks/\(name)")
        let data = try Data(contentsOf: url)
        let info = try APKInspector.inspect(data: data)
        return (data, info)
    }

    @Test("BatchUpdateQueue runs ADB installs strictly sequentially, isolates partial failures, and supports Retry Failed")
    func sequentialInstallsPartialFailuresAndRetry() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-batch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v2Data, v2Info) = try loadAPK("sample-app-v2.apk")
        let (v3WrongData, v3WrongInfo) = try loadAPK("sample-app-v3-wrong-signer.apk")
        let signerA = try #require(v2Info.primarySignerSha256)

        let urlFDroid = URL(string: "https://fixtures.teleporter.studio/fdroid/repo/v2.apk")!
        let urlGitOK = URL(string: "https://github.com/o/ok/releases/download/v1.1.0/app.apk")!
        let urlGitCompromised = URL(string: "https://github.com/o/bad/releases/download/v2.0.0/app.apk")!
        let urlMissing = URL(string: "https://github.com/o/missing/releases/download/v1.1.0/missing.apk")!

        let downloader = BatchMockDownloader(dataByURL: [
            urlFDroid: v2Data,
            urlGitOK: v2Data,
            urlGitCompromised: v3WrongData,
        ])
        let downloadManager = APKDownloadManager(cacheDirectory: cacheDir, downloader: downloader)
        let adbExec = SerialTrackingADBExecutor(installDelayNanos: 20_000_000)
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let fdroidRepo = FDroidRepoConfig(
            id: "fdroid", name: "F-Droid", url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: String(repeating: "1", count: 64)
        )
        let fdroidApp = StoredFDroidApp(
            repoId: "fdroid", packageName: "studio.teleporter.fixtureapp", name: "FDroid Fixture",
            summary: "", description: "", license: nil, categories: [], sourceCode: nil, iconPath: nil, added: nil, lastUpdated: nil
        )
        let fdroidVer = FDroidPackageVersion(
            packageName: "studio.teleporter.fixtureapp", versionCode: 2, versionName: "1.1.0",
            apkPath: "/v2.apk", sha256: v2Info.fileSha256, size: v2Info.fileSize,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerA], nativeCode: [], added: nil, whatsNew: nil
        )

        let gitOKCfg = GitReleaseAppConfig(
            id: "gh-ok", provider: .github, displayName: "Git OK",
            repoUrl: "https://github.com/o/ok", owner: "o", repo: "ok",
            pinnedPackageName: "studio.teleporter.fixtureapp", pinnedSignerSha256: signerA
        )
        let gitBadCfg = GitReleaseAppConfig(
            id: "gh-bad", provider: .github, displayName: "Git Compromised",
            repoUrl: "https://github.com/o/bad", owner: "o", repo: "bad",
            pinnedPackageName: "studio.teleporter.fixtureapp", pinnedSignerSha256: signerA
        )
        let gitMissingCfg = GitReleaseAppConfig(
            id: "gh-missing", provider: .github, displayName: "Git Flaky 404",
            repoUrl: "https://github.com/o/missing", owner: "o", repo: "missing",
            pinnedPackageName: "studio.teleporter.fixtureapp", pinnedSignerSha256: signerA
        )
        try await store.upsertGitReleaseApp(gitOKCfg)
        try await store.upsertGitReleaseApp(gitBadCfg)
        try await store.upsertGitReleaseApp(gitMissingCfg)

        let relOK = GitRelease(id: "2", tagName: "v1.1.0", name: "v1.1.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let relBad = GitRelease(id: "3", tagName: "v2.0.0", name: "v2.0.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])

        let updates: [AvailableUpdate] = [
            AvailableUpdate(
                packageName: "studio.teleporter.fixtureapp", displayName: "FDroid Fixture",
                installedVersionName: "1.0.0", installedVersionCode: 1,
                availableVersionLabel: "1.1.0", availableVersionCode: 2, releaseNotes: nil,
                source: .fdroid(repo: fdroidRepo, app: fdroidApp, version: fdroidVer)
            ),
            AvailableUpdate(
                packageName: "studio.teleporter.fixtureapp", displayName: "Git OK",
                installedVersionName: "1.0.0", installedVersionCode: 1,
                availableVersionLabel: "v1.1.0", availableVersionCode: nil, releaseNotes: nil,
                source: .gitRelease(app: gitOKCfg, release: relOK, asset: GitReleaseAsset(id: "1", name: "ok.apk", size: v2Info.fileSize, downloadURL: urlGitOK, sha256Digest: v2Info.fileSha256))
            ),
            AvailableUpdate(
                packageName: "studio.teleporter.fixtureapp", displayName: "Git Compromised",
                installedVersionName: "1.0.0", installedVersionCode: 1,
                availableVersionLabel: "v2.0.0", availableVersionCode: nil, releaseNotes: nil,
                source: .gitRelease(app: gitBadCfg, release: relBad, asset: GitReleaseAsset(id: "2", name: "bad.apk", size: v3WrongInfo.fileSize, downloadURL: urlGitCompromised, sha256Digest: v3WrongInfo.fileSha256))
            ),
            AvailableUpdate(
                packageName: "studio.teleporter.fixtureapp", displayName: "Git Flaky 404",
                installedVersionName: "1.0.0", installedVersionCode: 1,
                availableVersionLabel: "v1.1.0", availableVersionCode: nil, releaseNotes: nil,
                source: .gitRelease(app: gitMissingCfg, release: relOK, asset: GitReleaseAsset(id: "3", name: "missing.apk", size: 10, downloadURL: urlMissing))
            ),
        ]

        let installed = [
            "studio.teleporter.fixtureapp": InstalledPackageInfo(
                packageName: "studio.teleporter.fixtureapp", versionCode: 1, versionName: "1.0.0", signerSha256s: [signerA]
            ),
        ]

        let queue = BatchUpdateQueue(
            downloadManager: downloadManager,
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store,
            maxConcurrentDownloads: 3
        )

        let summary = await queue.run(updates: updates, serial: "PIXEL123", installedPackages: installed)

        #expect(summary.totalCount == 4)
        #expect(summary.succeededCount == 2)
        #expect(summary.failedCount == 2)
        #expect(summary.cancelledCount == 0)
        // Strictly sequential ADB installs even with maxConcurrentDownloads == 3!
        #expect(await adbExec.tracker.maxConcurrentInstalls == 1)
        #expect(await adbExec.tracker.installCount == 2)

        // Verify SQLite pin updated for gh-ok, untouched for gh-bad.
        #expect(try await store.gitReleaseApp(id: "gh-ok")?.config.lastInstalledVersionCode == 2)
        #expect(try await store.gitReleaseApp(id: "gh-bad")?.config.lastInstalledVersionCode == nil)

        // Retry Failed: fix the flaky download URL and retry only summary.failedUpdates.
        let retryDownloader = BatchMockDownloader(dataByURL: [urlMissing: v2Data, urlGitCompromised: v3WrongData])
        let retryQueue = BatchUpdateQueue(
            downloadManager: APKDownloadManager(cacheDirectory: cacheDir, downloader: retryDownloader),
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store
        )
        let retrySummary = await retryQueue.run(updates: summary.failedUpdates, serial: "PIXEL123", installedPackages: installed)
        #expect(retrySummary.totalCount == 2)
        #expect(retrySummary.succeededCount == 1) // gh-missing now succeeds
        #expect(retrySummary.failedCount == 1)    // gh-bad still blocked by signer mismatch!
    }

    @Test("BatchUpdateQueue cancellation finishes active install cleanly and cancels remaining queued items")
    func cooperativeCancellation() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-batch-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v2Data, v2Info) = try loadAPK("sample-app-v2.apk")
        let signerA = try #require(v2Info.primarySignerSha256)

        let urls = (1...3).map { URL(string: "https://fixtures.teleporter.studio/app\($0).apk")! }
        let dataMap = Dictionary(uniqueKeysWithValues: urls.map { ($0, v2Data) })

        let cancellation = BatchUpdateCancellation()
        let adbExec = SerialTrackingADBExecutor(installDelayNanos: 40_000_000) {
            // Cancel as soon as the first ADB install begins -> #1 finishes cleanly, #2 and #3 cancel.
            cancellation.cancel()
        }

        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)

        let updates: [AvailableUpdate] = urls.enumerated().map { idx, url in
            let cfg = GitReleaseAppConfig(
                id: "gh-\(idx)", provider: .github, displayName: "App \(idx)",
                repoUrl: "https://github.com/o/a\(idx)", owner: "o", repo: "a\(idx)",
                pinnedPackageName: "studio.teleporter.fixtureapp", pinnedSignerSha256: signerA
            )
            let rel = GitRelease(id: "\(idx)", tagName: "v1.1.0", name: "v1.1.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
            return AvailableUpdate(
                packageName: "studio.teleporter.fixtureapp", displayName: "App \(idx)",
                installedVersionName: "1.0.0", installedVersionCode: 1,
                availableVersionLabel: "v1.1.0", availableVersionCode: nil, releaseNotes: nil,
                source: .gitRelease(app: cfg, release: rel, asset: GitReleaseAsset(id: "\(idx)", name: "a.apk", size: v2Info.fileSize, downloadURL: url, sha256Digest: v2Info.fileSha256))
            )
        }

        let queue = BatchUpdateQueue(
            downloadManager: APKDownloadManager(cacheDirectory: cacheDir, downloader: BatchMockDownloader(dataByURL: dataMap)),
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store,
            maxConcurrentDownloads: 3
        )
        let installed = [
            "studio.teleporter.fixtureapp": InstalledPackageInfo(
                packageName: "studio.teleporter.fixtureapp", versionCode: 1, versionName: "1.0.0", signerSha256s: [signerA]
            ),
        ]

        let summary = await queue.run(updates: updates, serial: "PIXEL123", installedPackages: installed, cancellation: cancellation)
        #expect(summary.succeededCount == 1)
        #expect(summary.cancelledCount == 2)
        #expect(summary.failedCount == 0)
        #expect(await adbExec.tracker.installCount == 1)
    }

    @Test("BatchUpdateQueue limits byte-count updates across parallel downloads but publishes every stage change")
    func progressIsThrottledAcrossDownloads() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-batch-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (data, info) = try loadAPK("sample-app-v2.apk")
        let signer = try #require(info.primarySignerSha256)
        let updates = (1...3).map { id in
            AvailableUpdate(
                packageName: "studio.teleporter.fixtureapp",
                displayName: "App \(id)",
                installedVersionName: "1.0.0",
                installedVersionCode: 1,
                availableVersionLabel: "v1.1.0",
                availableVersionCode: nil,
                releaseNotes: nil,
                source: .gitRelease(
                    app: GitReleaseAppConfig(
                        id: "gh-\(id)", provider: .github, displayName: "App \(id)",
                        repoUrl: "https://github.com/o/r\(id)", owner: "o", repo: "r\(id)",
                        pinnedPackageName: "studio.teleporter.fixtureapp", pinnedSignerSha256: signer
                    ),
                    release: GitRelease(id: "2", tagName: "v1.1.0", name: "", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: []),
                    asset: GitReleaseAsset(
                        id: "a", name: "app.apk", size: info.fileSize,
                        downloadURL: URL(string: "https://github.com/o/r\(id)/releases/download/v1.1.0/app.apk")!
                    )
                )
            )
        }
        let dataByURL = Dictionary(uniqueKeysWithValues: (1...3).map {
            (URL(string: "https://github.com/o/r\($0)/releases/download/v1.1.0/app.apk")!, data)
        })
        let queue = BatchUpdateQueue(pipeline: APKInstallPipeline(
            downloadManager: APKDownloadManager(
                cacheDirectory: cacheDir,
                downloader: BatchMockDownloader(dataByURL: dataByURL, progressSteps: 2_000)
            ),
            adbClient: ADBClient(executor: SerialTrackingADBExecutor(installDelayNanos: 0)),
            catalogStore: CatalogStore(database: try AppDatabase.inMemory())
        ))

        let published = OSAllocatedUnfairLock<[BatchUpdateProgress]>(initialState: [])
        let start = ContinuousClock.now
        let summary = await queue.run(updates: updates, serial: "PIXEL123") { progress in
            published.withLock { $0.append(progress) }
        }
        let elapsed = ContinuousClock.now - start
        #expect(summary.succeededCount == 3)

        let snapshots = published.withLock { $0 }
        func stage(_ item: BatchUpdateItem) -> String {
            switch item.state {
            case .queued: "queued"
            case .downloading: "downloading"
            case .verifying: "verifying"
            case .waitingToInstall: "waiting"
            case .installing: "installing"
            case .done: "done"
            case .failed: "failed"
            case .cancelled: "cancelled"
            }
        }
        for index in updates.indices {
            let stages = snapshots.map { stage($0.items[index]) }.reduce(into: [String]()) { result, next in
                if result.last != next { result.append(next) }
            }
            #expect(stages == ["queued", "downloading", "verifying", "waiting", "installing", "done"])
        }
        let byteCountUpdates = zip(snapshots, snapshots.dropFirst())
            .filter { previous, next in previous.isRunning == next.isRunning && previous.items.map(stage) == next.items.map(stage) }
            .count
        #expect(byteCountUpdates <= Int(elapsed / ProgressThrottle.interval) + 1)
        #expect(snapshots.last?.isRunning == false)
    }

    @Test("BatchUpdateQueue rejects unpinned Git TOFU updates, handles empty input, and honors pre-cancellation")
    func batchRejectsUnpinnedTOFUAndHandlesEmptyAndPreCancelledRuns() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-batch-edge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let (v2Data, v2Info) = try loadAPK("sample-app-v2.apk")
        let apkURL = URL(string: "https://github.com/o/unpinned/releases/download/v1.1.0/app.apk")!

        let adbExec = SerialTrackingADBExecutor(installDelayNanos: 0)
        let db = try AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let pipeline = APKInstallPipeline(
            downloadManager: APKDownloadManager(cacheDirectory: cacheDir, downloader: BatchMockDownloader(dataByURL: [apkURL: v2Data])),
            adbClient: ADBClient(executor: adbExec),
            catalogStore: store
        )
        let queue = BatchUpdateQueue(pipeline: pipeline, maxConcurrentDownloads: 2)

        // 1. Empty input returns immediately without touching ADB.
        let emptySummary = await queue.run(updates: [], serial: "PIXEL123")
        #expect(emptySummary.totalCount == 0)
        #expect(await adbExec.tracker.installCount == 0)

        let unpinnedCfg = GitReleaseAppConfig(
            id: "gh-unpinned",
            provider: .github,
            displayName: "Unpinned Git App",
            repoUrl: "https://github.com/o/unpinned",
            owner: "o",
            repo: "unpinned",
            pinnedPackageName: "studio.teleporter.fixtureapp",
            pinnedSignerSha256: nil
        )
        let rel = GitRelease(id: "2", tagName: "v1.1.0", name: "v1.1.0", body: "", isDraft: false, isPrerelease: false, publishedAt: nil, htmlURL: nil, assets: [])
        let update = AvailableUpdate(
            packageName: "studio.teleporter.fixtureapp",
            displayName: "Unpinned Git App",
            installedVersionName: "1.0.0",
            installedVersionCode: 1,
            availableVersionLabel: "v1.1.0",
            availableVersionCode: nil,
            releaseNotes: nil,
            source: .gitRelease(app: unpinnedCfg, release: rel, asset: GitReleaseAsset(id: "a1", name: "app.apk", size: v2Info.fileSize, downloadURL: apkURL, sha256Digest: v2Info.fileSha256))
        )

        // 2. Pre-cancelled queue cancels immediately without downloading or installing.
        let preCancelled = BatchUpdateCancellation()
        preCancelled.cancel()
        let cancelledSummary = await queue.run(updates: [update], serial: "PIXEL123", cancellation: preCancelled)
        #expect(cancelledSummary.cancelledCount == 1)
        #expect(cancelledSummary.failedCount == 0)
        #expect(await adbExec.tracker.installCount == 0)

        // 3. Unpinned Git app with no installed signer requires TOFU -> batch queue MUST block it before ADB.
        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var snapshots: [BatchUpdateProgress] = []
            func append(_ p: BatchUpdateProgress) { lock.lock(); snapshots.append(p); lock.unlock() }
            var last: BatchUpdateProgress? { lock.lock(); defer { lock.unlock() }; return snapshots.last }
        }
        let progressBox = ProgressBox()

        let tofuSummary = await queue.run(
            updates: [update],
            serial: "PIXEL123",
            installedPackages: [:],
            onProgress: { progressBox.append($0) }
        )
        #expect(tofuSummary.failedCount == 1)
        #expect(tofuSummary.succeededCount == 0)
        #expect(await adbExec.tracker.installCount == 0)

        let finalProgress = try #require(progressBox.last)
        #expect(finalProgress.totalCount == 1)
        #expect(finalProgress.completedCount == 1)
        #expect(finalProgress.failedCount == 1)
        #expect(finalProgress.succeededCount == 0)
        #expect(finalProgress.cancelledCount == 0)
        #expect(finalProgress.overallFraction == 1.0)
        #expect(finalProgress.failedUpdates.map(\.id) == [update.id])
    }
}
