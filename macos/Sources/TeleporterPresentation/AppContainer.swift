import Foundation
import os
import TeleporterCore

/// Explicit Composition Root for Teleporter Studio.
/// Wires on-disk storage, caches, Keychain secrets, preferences, and Core services in production (`live`),
/// and accepts full dependency injection for deterministic unit testing.
public struct AppContainer: Sendable {
    private static let logger = Logger(subsystem: "studio.teleporter.app", category: "AppContainer")

    public let store: CatalogStore
    public let mutations = StoreMutationQueue()
    public let iconLoader: ImageLoader
    public let screenshotLoader: ImageLoader
    public let downloadManager: APKDownloadManager
    public let tokenStore: any TokenStore
    public let preferences: AppPreferences
    public let fdroidSyncService: FDroidSyncService
    public let gitReleaseProvider: any GitReleaseProvider
    public let gitRefreshService: GitReleaseRefreshService
    public let gitOnboardingService: GitRepoOnboardingService
    public let updateDiffEngine: UpdateDiffEngine
    public let checksumResolver: SiblingChecksumResolver
    public let databaseFallbackWarning: String?

    public let locateADB: @Sendable (String?) -> String?
    public let makeADBClient: @Sendable (String?) -> ADBClient
    public let makeCompanionSyncClient: @Sendable (String?) -> CompanionSyncClient

    public init(
        store: CatalogStore,
        iconCache: IconCache,
        screenshotCache: IconCache,
        downloadManager: APKDownloadManager,
        tokenStore: any TokenStore,
        preferences: AppPreferences,
        fdroidClient: FDroidRepoClient = FDroidRepoClient(),
        gitReleaseProvider: (any GitReleaseProvider)? = nil,
        checksumResolver: SiblingChecksumResolver = SiblingChecksumResolver(),
        databaseFallbackWarning: String? = nil,
        locateADB: @escaping @Sendable (String?) -> String? = { ADBLocator.locate(overridePath: $0) },
        makeADBClient: @escaping @Sendable (String?) -> ADBClient = { overridePath in
            ADBClient(executor: ADBProcessRunner(overrideADBPath: overridePath), overrideADBPath: overridePath)
        },
        makeCompanionSyncClient: @escaping @Sendable (String?) -> CompanionSyncClient = { overridePath in
            CompanionSyncClient(executor: ADBProcessRunner(overrideADBPath: overridePath))
        }
    ) {
        let resolvedGitProvider = gitReleaseProvider ?? GitHubReleaseProvider(tokenStore: tokenStore)
        self.store = store
        self.iconLoader = ImageLoader(source: iconCache, maxDecodedBytes: 32 * 1024 * 1024)
        self.screenshotLoader = ImageLoader(source: screenshotCache, maxDecodedBytes: 64 * 1024 * 1024)
        self.downloadManager = downloadManager
        self.tokenStore = tokenStore
        self.preferences = preferences
        self.fdroidSyncService = FDroidSyncService(store: store, client: fdroidClient)
        self.gitReleaseProvider = resolvedGitProvider
        self.gitRefreshService = GitReleaseRefreshService(store: store, provider: resolvedGitProvider)
        self.gitOnboardingService = GitRepoOnboardingService(githubProvider: resolvedGitProvider)
        self.updateDiffEngine = UpdateDiffEngine(catalogStore: store)
        self.checksumResolver = checksumResolver
        self.databaseFallbackWarning = databaseFallbackWarning
        self.locateADB = locateADB
        self.makeADBClient = makeADBClient
        self.makeCompanionSyncClient = makeCompanionSyncClient
    }

    public func makeInstallPipeline(overrideADBPath: String?) -> APKInstallPipeline {
        APKInstallPipeline(
            downloadManager: downloadManager,
            adbClient: makeADBClient(overrideADBPath),
            catalogStore: store,
            checksumResolver: checksumResolver
        )
    }

    public func makeInstallCoordinator(overrideADBPath: String?) -> APKInstallCoordinator {
        APKInstallCoordinator(pipeline: makeInstallPipeline(overrideADBPath: overrideADBPath))
    }

    public func makeBatchUpdateQueue(overrideADBPath: String?) -> BatchUpdateQueue {
        BatchUpdateQueue(pipeline: makeInstallPipeline(overrideADBPath: overrideADBPath))
    }

    public func makeCompanionInstallerService(
        repoSlug: String,
        overrideADBPath: String?
    ) -> CompanionInstallerService {
        CompanionInstallerService(
            source: CompanionReleaseSource.fromSlug(repoSlug),
            releaseProvider: gitReleaseProvider,
            installCoordinator: makeInstallCoordinator(overrideADBPath: overrideADBPath),
            catalogStore: store
        )
    }

    /// Creates the production dependency graph backed by Application Support SQLite, Caches, Keychain, and UserDefaults.
    public static func live(
        bundleIdentifier: String = "studio.teleporter.app",
        fileManager: FileManager = .default
    ) -> AppContainer {
        let baseAppSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let appSupport = baseAppSupport.appendingPathComponent(bundleIdentifier, isDirectory: true)
        let dbURL = appSupport.appendingPathComponent("catalog.sqlite")

        let baseCaches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let caches = baseCaches.appendingPathComponent(bundleIdentifier, isDirectory: true)

        let database: AppDatabase
        var dbFallbackWarning: String?
        do {
            database = try AppDatabase.open(at: dbURL)
        } catch {
            logger.error("Failed to open on-disk catalog database: \(error.localizedDescription, privacy: .public)")
            dbFallbackWarning = "Could not open catalog database on disk (\(error.localizedDescription)). Running in temporary in-memory mode; changes will not persist across relaunch."
            database = try! AppDatabase.inMemory()
        }

        let store = CatalogStore(database: database)
        let iconCache = IconCache(cacheDirectory: caches.appendingPathComponent("icons", isDirectory: true))
        let screenshotCache = IconCache(
            cacheDirectory: caches.appendingPathComponent("screenshots", isDirectory: true),
            maxIconBytes: 8 * 1024 * 1024,
            maxMemoryEntries: 64,
            maxDiskBytes: 128 * 1024 * 1024
        )
        let downloadManager = APKDownloadManager(cacheDirectory: caches.appendingPathComponent("apks", isDirectory: true))
        let tokenStore = KeychainTokenStore()
        let preferences = AppPreferences()

        return AppContainer(
            store: store,
            iconCache: iconCache,
            screenshotCache: screenshotCache,
            downloadManager: downloadManager,
            tokenStore: tokenStore,
            preferences: preferences,
            databaseFallbackWarning: dbFallbackWarning
        )
    }
}
