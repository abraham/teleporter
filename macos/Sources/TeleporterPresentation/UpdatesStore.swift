import Foundation
import Observation
import TeleporterCore

/// What is known about the selected phone's updates.
public enum UpdateCheckStatus: Equatable, Sendable {
    case notChecked
    case checking
    case failed
    case upToDate
    case available(Int)
}

/// Computes each phone's available updates, runs its Update All batch, and owns ignored-package preferences.
/// `report` and `batchProgress` describe the selected phone.
@MainActor
@Observable
public final class UpdatesStore {
    public var selectedUpdateId: String?
    public private(set) var ignoredPackages: Set<String> = []
    public private(set) var ignoredPackagesState: AsyncLoadState<Set<String>> = .initial

    public var activeSessionProvider: (@MainActor () -> DeviceSession?)?
    public var onIgnoredPackagesChanged: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore
    /// Batches in progress, by device serial number.
    private var runningBatches: [String: BatchUpdateCancellation] = [:]
    private var persistedIgnoredPackages: Set<String> = []
    private var pendingIgnoreEdits = PendingEdits<Bool>()

    public init(container: AppContainer, alerts: InstallAlertsStore) {
        self.container = container
        self.alerts = alerts
    }

    private var activeSession: DeviceSession? { activeSessionProvider?() }
    public var report: UpdateDiffReport { activeSession?.report ?? UpdateDiffReport() }
    public var reportState: AsyncLoadState<UpdateDiffReport> { activeSession?.reportState ?? .initial }
    public var batchProgress: BatchUpdateProgress? { activeSession?.batchProgress }

    /// Whether the selected phone has a batch in progress. Another one can't start until it ends.
    public var isBatchRunning: Bool {
        activeSession.map { runningBatches[$0.serial] != nil } ?? false
    }

    /// Nil when no phone is ready. An empty `report` alone doesn't mean up to date: it is also empty
    /// before the first check and after a failed one.
    public var checkStatus: UpdateCheckStatus? {
        guard let session = activeSession else { return nil }
        let count = session.report.eligibleUpdates.count
        if count > 0 { return .available(count) }
        // The report is computed from the inspected apps, so the inspection is considered first.
        return Self.unfinishedStatus(of: session.inspectionState)
            ?? Self.unfinishedStatus(of: session.reportState)
            ?? .upToDate
    }

    private static func unfinishedStatus<Value>(of state: AsyncLoadState<Value>) -> UpdateCheckStatus? {
        switch state {
        case .initial: return .notChecked
        case .loading: return .checking
        case .error: return .failed
        case .success: return nil
        }
    }

    public var selectedUpdate: AvailableUpdate? {
        guard let id = selectedUpdateId else { return nil }
        if let match = report.eligibleUpdates.first(where: { $0.id == id }) {
            return match
        }
        if let match = report.disabledAppUpdates.first(where: { $0.id == id }) {
            return match
        }
        return batchProgress?.items.first(where: { $0.update.id == id })?.update
    }

    public func reloadIgnoredPackages() async {
        ignoredPackagesState.beginLoading()
        do {
            var revision: Int
            repeat {
                revision = container.mutations.revision
                persistedIgnoredPackages = Set(try await container.store.listIgnoredPackages())
            } while revision != container.mutations.revision
            publishIgnoredPackages()
            ignoredPackagesState.succeed(ignoredPackages)
        } catch is CancellationError {
            return
        } catch {
            let message = "Database error: \(error.localizedDescription)"
            ignoredPackagesState.fail(message)
            alerts.errorMessage = message
        }
    }

    public func recomputeReport(for session: DeviceSession) async {
        session.reportGeneration += 1
        let generation = session.reportGeneration
        guard !session.installedPackages.isEmpty else {
            session.report = UpdateDiffReport()
            if session.deviceProperties != nil {
                session.reportState.succeed(session.report)
            } else {
                session.reportState.reset()
            }
            return
        }
        session.reportState.beginLoading()
        do {
            let computed = try await container.updateDiffEngine.computeReport(
                installedPackages: session.installedPackages,
                deviceProperties: session.deviceProperties
            )
            guard generation == session.reportGeneration else { return }
            session.report = computed
            session.reportState.succeed(computed)
        } catch is CancellationError {
            return
        } catch {
            guard generation == session.reportGeneration else { return }
            let message = "Failed to compute updates: \(error.localizedDescription)"
            session.reportState.fail(message)
            alerts.errorMessage = message
        }
    }

    /// Shows the change immediately, then persists it off the main actor and reverts it if the write fails.
    /// The returned task finishes once the write has settled and dependents have refreshed.
    @discardableResult
    public func setIgnored(_ ignored: Bool, for packageName: String) -> Task<Void, Never> {
        let token = pendingIgnoreEdits.begin(ignored, for: packageName)
        publishIgnoredPackages()

        let store = container.store
        let write = container.mutations.enqueue {
            try await store.setIgnored(ignored, packageName: packageName)
        }
        return Task {
            let result = await write.result
            pendingIgnoreEdits.finish(token, for: packageName)
            switch result {
            case .success:
                if ignored {
                    persistedIgnoredPackages.insert(packageName)
                } else {
                    persistedIgnoredPackages.remove(packageName)
                }
                publishIgnoredPackages()
                alerts.statusMessage = ignored
                    ? "Ignored updates for \(packageName)."
                    : "Resumed updates for \(packageName)."
                await onIgnoredPackagesChanged?()
            case let .failure(error):
                publishIgnoredPackages()
                alerts.errorMessage = "Failed to update ignore state for \(packageName): \(error.localizedDescription)"
            }
        }
    }

    @discardableResult
    public func ignoreUpdates(for packageName: String) -> Task<Void, Never> {
        setIgnored(true, for: packageName)
    }

    private func publishIgnoredPackages() {
        var updated = persistedIgnoredPackages
        for (packageName, ignored) in pendingIgnoreEdits.all {
            if ignored {
                updated.insert(packageName)
            } else {
                updated.remove(packageName)
            }
        }
        if updated != ignoredPackages {
            ignoredPackages = updated
        }
    }

    /// Cancels the selected phone's batch.
    public func cancelBatchUpdate() {
        guard let session = activeSession else { return }
        runningBatches[session.serial]?.cancel()
        if let current = session.batchProgress {
            session.batchProgress = BatchUpdateProgress(
                items: current.items,
                isRunning: current.isRunning,
                isCancelling: true
            )
        }
    }

    /// Hides the selected phone's finished batch.
    public func clearBatchProgress() {
        activeSession?.batchProgress = nil
    }

    /// Runs a batch on one phone. Different phones can run theirs at the same time.
    public func runBatchUpdates(
        _ updates: [AvailableUpdate],
        on session: DeviceSession?,
        overrideADBPath: String?,
        onCompleted: (@MainActor () async -> Void)? = nil
    ) async {
        guard !updates.isEmpty else { return }
        guard let session, session.isReady else {
            alerts.showingUSBOnboarding = true
            return
        }
        guard runningBatches[session.serial] == nil else { return }

        let name = session.displayName
        alerts.errorMessage = nil
        alerts.statusMessage = "Updating \(updates.count) app(s) on \(name)…"

        let queue = container.makeBatchUpdateQueue(overrideADBPath: overrideADBPath)
        let cancellation = BatchUpdateCancellation()
        runningBatches[session.serial] = cancellation

        let summary = await queue.run(
            updates: updates,
            serial: session.serial,
            deviceProperties: session.deviceProperties,
            installedPackages: session.installedPackages,
            cancellation: cancellation,
            onProgress: { [weak session] progress in
                Task { @MainActor [weak session] in
                    session?.batchProgress = progress
                }
            }
        )

        runningBatches[session.serial] = nil
        await onCompleted?()

        if summary.failedCount > 0 {
            alerts.errorMessage = "Batch update on \(name) finished: \(summary.succeededCount) succeeded, \(summary.failedCount) failed."
            alerts.statusMessage = nil
        } else if summary.cancelledCount > 0 {
            alerts.statusMessage = "Batch update on \(name) cancelled: \(summary.succeededCount) updated, \(summary.cancelledCount) cancelled."
        } else {
            alerts.statusMessage = "Updated \(summary.succeededCount) app(s) on \(name)."
        }
    }

    public func shutdown() {
        runningBatches.values.forEach { $0.cancel() }
        runningBatches = [:]
    }
}
