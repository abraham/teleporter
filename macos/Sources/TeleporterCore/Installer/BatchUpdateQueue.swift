import Foundation

public enum BatchUpdateItemState: Equatable, Sendable {
    case queued
    case downloading(APKDownloadProgress)
    case verifying
    case waitingToInstall
    case installing
    case done(versionName: String, versionCode: Int64)
    case failed(String)
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .done, .failed, .cancelled: return true
        case .queued, .downloading, .verifying, .waitingToInstall, .installing: return false
        }
    }

    public var isSuccess: Bool {
        if case .done = self { return true }
        return false
    }

    public var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    public var isCancelled: Bool {
        self == .cancelled
    }
}

public struct BatchUpdateItem: Equatable, Identifiable, Sendable {
    public let update: AvailableUpdate
    public let state: BatchUpdateItemState

    public var id: String { update.id }
}

public struct BatchUpdateProgress: Equatable, Sendable {
    public let items: [BatchUpdateItem]
    public let isRunning: Bool
    public let isCancelling: Bool

    public init(items: [BatchUpdateItem], isRunning: Bool, isCancelling: Bool) {
        self.items = items
        self.isRunning = isRunning
        self.isCancelling = isCancelling
    }

    public var totalCount: Int { items.count }
    public var completedCount: Int { items.filter(\.state.isTerminal).count }
    public var succeededCount: Int { items.filter(\.state.isSuccess).count }
    public var failedCount: Int { items.filter(\.state.isFailure).count }
    public var cancelledCount: Int { items.filter(\.state.isCancelled).count }

    public var overallFraction: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    public var failedUpdates: [AvailableUpdate] {
        items.filter(\.state.isFailure).map(\.update)
    }
}

public struct BatchUpdateSummary: Equatable, Sendable {
    public let items: [BatchUpdateItem]
    public let succeededCount: Int
    public let failedCount: Int
    public let cancelledCount: Int
    public let failedUpdates: [AvailableUpdate]

    public var totalCount: Int { items.count }
}

/// Cooperative cancellation handle for `BatchUpdateQueue`.
/// Allows an active `adb install -r` to finish cleanly while cancelling all queued/waiting items.
public final class BatchUpdateCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// FIFO async gate ensuring only one `adb install -r` runs at a time while downloads proceed concurrently.
private actor SerialInstallGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}

/// Coordinates the "Update All" batch pipeline:
/// - Bounded parallel APK downloads + pure-Swift manifest/signer verification (`maxConcurrentDownloads`, default 3)
/// - Strictly sequential `adb install -r` execution to avoid Android `PackageInstaller` contention
/// - Per-app progress reporting, partial failure isolation, cooperative cancellation, and retry-failed support.
public struct BatchUpdateQueue: Sendable {
    private let downloadManager: APKDownloadManager
    private let adbClient: ADBClient
    private let catalogStore: CatalogStore
    private let checksumResolver: SiblingChecksumResolver
    private let maxConcurrentDownloads: Int
    private let maxCacheBytes: Int64

    public init(
        downloadManager: APKDownloadManager,
        adbClient: ADBClient,
        catalogStore: CatalogStore,
        checksumResolver: SiblingChecksumResolver = SiblingChecksumResolver(),
        maxConcurrentDownloads: Int = 3,
        maxCacheBytes: Int64 = 512 * 1024 * 1024
    ) {
        self.downloadManager = downloadManager
        self.adbClient = adbClient
        self.catalogStore = catalogStore
        self.checksumResolver = checksumResolver
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.maxCacheBytes = maxCacheBytes
    }

    public func run(
        updates: [AvailableUpdate],
        serial: String,
        deviceProperties: AndroidDeviceProperties? = nil,
        installedPackages: [String: InstalledPackageInfo] = [:],
        cancellation: BatchUpdateCancellation = BatchUpdateCancellation(),
        onProgress: @escaping @Sendable (BatchUpdateProgress) -> Void = { _ in }
    ) async -> BatchUpdateSummary {
        guard !updates.isEmpty else {
            return BatchUpdateSummary(items: [], succeededCount: 0, failedCount: 0, cancelledCount: 0, failedUpdates: [])
        }

        let stateActor = BatchStateActor(updates: updates, onProgress: onProgress)
        await stateActor.emit(isRunning: true, isCancelling: cancellation.isCancelled)

        let installGate = SerialInstallGate()

        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < updates.count else { return }
                let idx = nextIndex
                let update = updates[idx]
                nextIndex += 1

                group.addTask {
                    await processItem(
                        index: idx,
                        update: update,
                        serial: serial,
                        deviceProperties: deviceProperties,
                        installed: installedPackages[update.packageName],
                        cancellation: cancellation,
                        installGate: installGate,
                        stateActor: stateActor
                    )
                }
            }

            let initialBatch = min(maxConcurrentDownloads, updates.count)
            for _ in 0..<initialBatch {
                enqueueNext()
            }

            while await group.next() != nil {
                enqueueNext()
            }
        }

        try? await downloadManager.pruneCache(maxBytes: maxCacheBytes)

        let finalItems = await stateActor.finish(isCancelling: cancellation.isCancelled)
        let succeeded = finalItems.filter(\.state.isSuccess).count
        let failedItems = finalItems.filter(\.state.isFailure)
        let cancelledCount = finalItems.filter(\.state.isCancelled).count

        return BatchUpdateSummary(
            items: finalItems,
            succeededCount: succeeded,
            failedCount: failedItems.count,
            cancelledCount: cancelledCount,
            failedUpdates: failedItems.map(\.update)
        )
    }

    private func processItem(
        index: Int,
        update: AvailableUpdate,
        serial: String,
        deviceProperties: AndroidDeviceProperties?,
        installed: InstalledPackageInfo?,
        cancellation: BatchUpdateCancellation,
        installGate: SerialInstallGate,
        stateActor: BatchStateActor
    ) async {
        if cancellation.isCancelled {
            await stateActor.update(index: index, state: .cancelled, isCancelling: true)
            return
        }

        do {
            // 1. Resolve download URL & expected SHA-256.
            let downloadURL: URL
            let expectedSha256: String?
            switch update.source {
            case let .fdroid(repo, _, version):
                let cleanBase = repo.url.hasSuffix("/") ? String(repo.url.dropLast()) : repo.url
                let cleanPath = version.apkPath.hasPrefix("/") ? version.apkPath : "/\(version.apkPath)"
                guard let resolved = URL(string: cleanBase + cleanPath) else {
                    throw APKInstallError.invalidDownloadURL(cleanBase + cleanPath)
                }
                downloadURL = resolved
                expectedSha256 = version.sha256
            case let .gitRelease(_, release, asset):
                downloadURL = asset.downloadURL
                expectedSha256 = await checksumResolver.resolveExpectedSHA256(for: asset, in: release)
            }

            // 2. Parallel download with per-app progress.
            await stateActor.update(
                index: index,
                state: .downloading(APKDownloadProgress(bytesWritten: 0, totalBytes: nil)),
                isCancelling: cancellation.isCancelled
            )

            let localAPK: URL
            do {
                localAPK = try await downloadManager.downloadAPK(
                    from: downloadURL,
                    expectedSha256: expectedSha256,
                    onProgress: { progress in
                        Task {
                            await stateActor.update(
                                index: index,
                                state: .downloading(progress),
                                isCancelling: cancellation.isCancelled
                            )
                        }
                    }
                )
            } catch let err as APKDownloadError {
                throw APKInstallError.downloadFailed(err)
            }

            if cancellation.isCancelled {
                await stateActor.update(index: index, state: .cancelled, isCancelling: true)
                return
            }

            // 3. Pre-install local APK manifest + cryptographic signer verification.
            await stateActor.update(index: index, state: .verifying, isCancelling: cancellation.isCancelled)
            let inspection: APKInspectionResult
            do {
                inspection = try APKInspector.inspect(url: localAPK)
            } catch let err as APKInspectionError {
                throw APKInstallError.inspectionFailed(err)
            }

            try verifyPreInstall(
                inspection: inspection,
                update: update,
                deviceProperties: deviceProperties,
                installed: installed
            )

            if cancellation.isCancelled {
                await stateActor.update(index: index, state: .cancelled, isCancelling: true)
                return
            }

            // 4. Acquire sequential ADB install slot.
            await stateActor.update(index: index, state: .waitingToInstall, isCancelling: cancellation.isCancelled)
            await installGate.acquire()
            defer { Task { await installGate.release() } }

            // Re-check cancellation after acquiring gate so queued installs stop cleanly.
            if cancellation.isCancelled {
                await stateActor.update(index: index, state: .cancelled, isCancelling: true)
                return
            }

            await stateActor.update(index: index, state: .installing, isCancelling: cancellation.isCancelled)
            do {
                try await adbClient.installAPK(serial: serial, apkURL: localAPK, replaceExisting: true)
            } catch let adbErr as ADBError {
                throw APKInstallError.adbError(adbErr)
            }

            // 5. Persist updated pin metadata for GitHub/Git release apps.
            if case let .gitRelease(cfg, release, _) = update.source,
               let signer = inspection.primarySignerSha256 {
                try? catalogStore.updateGitInstallPin(
                    id: cfg.id,
                    packageName: inspection.manifest.packageName,
                    signerSha256: signer,
                    tag: release.tagName,
                    releaseId: release.id,
                    versionCode: Int(inspection.manifest.versionCode)
                )
            }

            await stateActor.update(
                index: index,
                state: .done(
                    versionName: inspection.manifest.versionName ?? update.availableVersionLabel,
                    versionCode: inspection.manifest.versionCode
                ),
                isCancelling: cancellation.isCancelled
            )
        } catch {
            let diagnostic = ErrorDiagnosticMapper.map(error, packageName: update.packageName)
            await stateActor.update(index: index, state: .failed(diagnostic.message), isCancelling: cancellation.isCancelled)
        }
    }

    private func verifyPreInstall(
        inspection: APKInspectionResult,
        update: AvailableUpdate,
        deviceProperties: AndroidDeviceProperties?,
        installed: InstalledPackageInfo?
    ) throws {
        if let device = deviceProperties {
            if let minSDK = inspection.manifest.minSdkVersion, device.sdkInt > 0, minSDK > device.sdkInt {
                throw APKInstallError.sdkIncompatible(deviceSDK: device.sdkInt, minSDK: minSDK)
            }
            if !inspection.nativeABIs.isEmpty && !device.supportedABIs.isEmpty {
                let supported = Set(device.supportedABIs.map { $0.lowercased() })
                if !inspection.nativeABIs.contains(where: { supported.contains($0.lowercased()) }) {
                    throw APKInstallError.abiIncompatible(deviceABIs: device.supportedABIs, apkABIs: inspection.nativeABIs)
                }
            }
        }

        switch update.source {
        case let .fdroid(_, _, version):
            guard inspection.manifest.packageName == version.packageName else {
                throw APKInstallError.packageNameMismatch(expected: version.packageName, actual: inspection.manifest.packageName)
            }
            if let expectedSigner = version.signerSha256s.first, !inspection.matchesSigner(expectedSigner) {
                throw APKInstallError.signerMismatch(expected: expectedSigner, actual: inspection.primarySignerSha256 ?? "none")
            }
            if let installed, !installed.signerSha256s.isEmpty {
                let matches = installed.signerSha256s.contains(where: { inspection.matchesSigner($0) })
                    || installed.pastSignerSha256s.contains(where: { inspection.matchesSigner($0) })
                guard matches else {
                    throw APKInstallError.installedSignerMismatch(
                        packageName: inspection.manifest.packageName,
                        installed: installed.signerSha256s,
                        actual: inspection.primarySignerSha256 ?? "none"
                    )
                }
            }
        case let .gitRelease(cfg, _, _):
            do {
                let decision = try TOFUVerifier.evaluateBeforeInstall(
                    apk: inspection,
                    trackedApp: cfg,
                    installedPackage: installed,
                    requireHigherVersionWhenInstalled: installed != nil
                )
                // Batch updates never blindly approve unpinned TOFU apps.
                if case .requiresTOFUConfirmation = decision {
                    throw APKInstallError.tofuRejected
                }
            } catch let tofuErr as TOFUVerificationError {
                switch tofuErr {
                case .missingAPKSigner:
                    throw APKInstallError.inspectionFailed(.signatureError(.noSigners))
                case let .packageNameMismatch(expected, actual):
                    throw APKInstallError.packageNameMismatch(expected: expected, actual: actual)
                case let .pinnedSignerMismatch(expected, actual):
                    throw APKInstallError.signerMismatch(expected: expected, actual: actual)
                case let .installedSignerMismatch(installedSigners, actual):
                    throw APKInstallError.installedSignerMismatch(
                        packageName: inspection.manifest.packageName,
                        installed: installedSigners,
                        actual: actual
                    )
                case .versionNotNewer:
                    throw APKInstallError.adbError(.installFailed(code: .versionDowngrade, rawOutput: "Candidate versionCode is not newer"))
                }
            }
        }
    }
}

private actor BatchStateActor {
    private var items: [BatchUpdateItem]
    private let onProgress: @Sendable (BatchUpdateProgress) -> Void

    init(updates: [AvailableUpdate], onProgress: @escaping @Sendable (BatchUpdateProgress) -> Void) {
        self.items = updates.map { BatchUpdateItem(update: $0, state: .queued) }
        self.onProgress = onProgress
    }

    func emit(isRunning: Bool, isCancelling: Bool) {
        onProgress(BatchUpdateProgress(items: items, isRunning: isRunning, isCancelling: isCancelling))
    }

    func update(index: Int, state: BatchUpdateItemState, isCancelling: Bool) {
        guard index >= 0, index < items.count else { return }
        let current = items[index].state
        // Prevent late unstructured download progress tasks from overwriting terminal or later stages.
        if current.isTerminal {
            return
        }
        if Self.stageOrder(state) < Self.stageOrder(current) {
            return
        }
        items[index] = BatchUpdateItem(update: items[index].update, state: state)
        onProgress(BatchUpdateProgress(items: items, isRunning: true, isCancelling: isCancelling))
    }

    private static func stageOrder(_ state: BatchUpdateItemState) -> Int {
        switch state {
        case .queued: return 0
        case .downloading: return 1
        case .verifying: return 2
        case .waitingToInstall: return 3
        case .installing: return 4
        case .done, .failed, .cancelled: return 5
        }
    }

    func finish(isCancelling: Bool) -> [BatchUpdateItem] {
        onProgress(BatchUpdateProgress(items: items, isRunning: false, isCancelling: isCancelling))
        return items
    }
}
