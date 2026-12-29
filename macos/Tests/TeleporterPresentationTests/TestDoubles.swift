import CryptoKit
import Foundation
import os
import TeleporterCore
import TeleporterPresentation

final class MockTokenStore: TokenStore, Sendable {
    private struct State {
        var tokens: [String: String] = [:]
        var shouldThrowOnSave = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(initial: [String: String] = [:], shouldThrowOnSave: Bool = false) {
        self.state = OSAllocatedUnfairLock(initialState: State(tokens: initial, shouldThrowOnSave: shouldThrowOnSave))
    }

    func setShouldThrowOnSave(_ flag: Bool) {
        state.withLock { $0.shouldThrowOnSave = flag }
    }

    func hasToken(for account: String) -> Bool {
        state.withLock { ($0.tokens[account]?.isEmpty == false) }
    }

    func readToken(for account: String) throws -> String? {
        state.withLock { $0.tokens[account] }
    }

    func saveToken(_ token: String, for account: String) throws {
        try state.withLock { s in
            if s.shouldThrowOnSave {
                throw TokenStoreError.keychainFailure(-25291)
            }
            s.tokens[account] = token
        }
    }

    func deleteToken(for account: String) throws {
        try state.withLock { s in
            if s.shouldThrowOnSave {
                throw TokenStoreError.keychainFailure(-25291)
            }
            s.tokens.removeValue(forKey: account)
        }
    }
}

final class MockPresentationADBExecutor: ADBExecuting, Sendable {
    private let commandsLock = OSAllocatedUnfairLock<[[String]]>(initialState: [])
    private let handler: @Sendable ([String]) throws -> ADBProcessResult

    var commands: [[String]] {
        commandsLock.withLock { $0 }
    }

    init(handler: @escaping @Sendable ([String]) throws -> ADBProcessResult = { _ in
        ADBProcessResult(exitCode: 0, stdout: "Success\n")
    }) {
        self.handler = handler
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        commandsLock.withLock { $0.append(arguments) }
        return try handler(arguments)
    }
}

struct MockPresentationDeviceTracker: ADBDeviceTracking {
    let snapshots: [[ADBDevice]]
    let error: (any Error)?

    init(snapshots: [[ADBDevice]] = [], error: (any Error)? = nil) {
        self.snapshots = snapshots
        self.error = error
    }

    func trackDevices() -> AsyncThrowingStream<[ADBDevice], Error> {
        let snapshots = self.snapshots
        let error = self.error
        return AsyncThrowingStream { continuation in
            for snapshot in snapshots {
                continuation.yield(snapshot)
            }
            if let error {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
    }
}

struct MockPresentationHTTPTransport: HTTPTransport {
    let responses: [URL: HTTPResponse]

    func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        responses[url] ?? HTTPResponse(statusCode: 404)
    }
}

final class MockPresentationGitProvider: GitReleaseProvider, @unchecked Sendable {
    let kind: GitProviderKind = .github
    private let handler: @Sendable (String, String, Bool, Int, String?) throws -> GitReleaseFetchResult

    init(handler: @escaping @Sendable (String, String, Bool, Int, String?) throws -> GitReleaseFetchResult = { _, _, _, _, _ in
        .releases([], etag: nil, rateLimit: nil)
    }) {
        self.handler = handler
    }

    func fetchReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        try handler(owner, repo, includePrereleases, 10, etag)
    }

    func fetchRecentReleases(
        owner: String,
        repo: String,
        includePrereleases: Bool,
        limit: Int,
        etag: String?
    ) async throws -> GitReleaseFetchResult {
        try handler(owner, repo, includePrereleases, limit, etag)
    }
}

final class MockPresentationAPKDownloader: APKStreamingDownloader, @unchecked Sendable {
    private let files: [URL: Data]

    init(files: [URL: Data] = [:]) {
        self.files = files
    }

    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        guard let data = files[url] else {
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: 404)
        }
        try data.write(to: destinationURL, options: [.atomic])
        let size = Int64(data.count)
        onProgress(APKDownloadProgress(bytesWritten: size, totalBytes: size))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum PresentationTestFixtures {
    static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    static func loadAPK(_ name: String) throws -> (Data, APKInspectionResult) {
        let data = try Data(contentsOf: fixturesDir.appendingPathComponent("apks/\(name)"))
        return (data, try APKInspector.inspect(data: data))
    }

    static func makeContainer(
        tempDir: URL,
        database: AppDatabase? = nil,
        tokenStore: any TokenStore = MockTokenStore(),
        preferences: AppPreferences = AppPreferences(store: InMemoryPreferencesStore()),
        fdroidTransport: any HTTPTransport = MockPresentationHTTPTransport(responses: [:]),
        gitProvider: any GitReleaseProvider = MockPresentationGitProvider(),
        apkDownloader: any APKStreamingDownloader = MockPresentationAPKDownloader(),
        adbExecutor: any ADBExecuting = MockPresentationADBExecutor(),
        deviceTracker: any ADBDeviceTracking = MockPresentationDeviceTracker(),
        adbPath: String? = "/opt/homebrew/bin/adb",
        databaseFallbackWarning: String? = nil
    ) throws -> AppContainer {
        let db = try database ?? AppDatabase.inMemory()
        let store = CatalogStore(database: db)
        let iconCache = IconCache(cacheDirectory: tempDir.appendingPathComponent("icons", isDirectory: true), transport: fdroidTransport)
        let screenshotCache = IconCache(cacheDirectory: tempDir.appendingPathComponent("screenshots", isDirectory: true), transport: fdroidTransport)
        let downloadManager = APKDownloadManager(cacheDirectory: tempDir.appendingPathComponent("apks", isDirectory: true), downloader: apkDownloader)

        return AppContainer(
            store: store,
            iconCache: iconCache,
            screenshotCache: screenshotCache,
            downloadManager: downloadManager,
            tokenStore: tokenStore,
            preferences: preferences,
            fdroidClient: FDroidRepoClient(transport: fdroidTransport),
            gitReleaseProvider: gitProvider,
            checksumResolver: SiblingChecksumResolver(transport: fdroidTransport),
            databaseFallbackWarning: databaseFallbackWarning,
            locateADB: { override in
                if let override, !override.isEmpty { return override }
                return adbPath
            },
            makeADBClient: { _ in
                ADBClient(executor: adbExecutor, deviceTracker: deviceTracker)
            },
            makeCompanionSyncClient: { _ in
                CompanionSyncClient(executor: adbExecutor)
            }
        )
    }

    @MainActor
    static func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(5),
        _ condition: () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() && clock.now < deadline {
            try? await Task.sleep(for: pollInterval)
        }
    }
}
