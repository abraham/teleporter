import Foundation
import Observation
import TeleporterCore

/// Owns the computed update diff report, ignored-package preferences, and the Update All batch queue.
@MainActor
@Observable
public final class UpdatesStore {
    public var report = UpdateDiffReport()
    public private(set) var reportState: AsyncLoadState<UpdateDiffReport> = .initial
    public var selectedUpdateId: String?
    public private(set) var ignoredPackages: Set<String> = []
    public private(set) var ignoredPackagesState: AsyncLoadState<Set<String>> = .initial
    public var batchProgress: BatchUpdateProgress?
    /// The device the current or most recent batch ran on.
    public private(set) var batchDeviceSerial: String?

    public var onIgnoredPackagesChanged: (@MainActor () async -> Void)?

    private let container: AppContainer
    private let alerts: InstallAlertsStore
    private var reportGeneration = 0
    private var batchCancellation: BatchUpdateCancellation?
    private var persistedIgnoredPackages: Set<String> = []
    private var pendingIgnoreEdits = PendingEdits<Bool>()

    public init(container: AppContainer, alerts: InstallAlertsStore) {
        self.container = container
        self.alerts = alerts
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

    public func recomputeReport(
        installedPackages: [String: InstalledPackageInfo],
        deviceProperties: AndroidDeviceProperties?
    ) async {
        reportGeneration += 1
        let generation = reportGeneration
        guard !installedPackages.isEmpty else {
            report = UpdateDiffReport()
            if deviceProperties != nil {
                reportState.succeed(report)
            } else {
                reportState.reset()
            }
            return
        }
        reportState.beginLoading()
        do {
            let computed = try await container.updateDiffEngine.computeReport(
                installedPackages: installedPackages,
                deviceProperties: deviceProperties
            )
            guard generation == reportGeneration else { return }
            report = computed
            reportState.succeed(computed)
        } catch is CancellationError {
            return
        } catch {
            guard generation == reportGeneration else { return }
            let message = "Failed to compute updates: \(error.localizedDescription)"
            reportState.fail(message)
            alerts.errorMessage = message
        }
    }

    /// Forgets the previous device's updates. Its finished batch stays available for retrying after a reconnect,
    /// until a different device takes its place.
    public func selectedDeviceChanged(to serial: String?) {
        reportGeneration += 1
        report = UpdateDiffReport()
        reportState.reset()
        discardFinishedBatch(unlessFor: serial)
    }

    /// Drops a finished batch once a different device is selected.
    func discardFinishedBatch(unlessFor serial: String?) {
        if let serial, serial != batchDeviceSerial, batchProgress?.isRunning != true {
            batchProgress = nil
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

    public func cancelBatchUpdate() {
        batchCancellation?.cancel()
        if let current = batchProgress {
            batchProgress = BatchUpdateProgress(
                items: current.items,
                isRunning: current.isRunning,
                isCancelling: true
            )
        }
    }

    public func runBatchUpdates(
        _ updates: [AvailableUpdate],
        device: ADBDevice?,
        deviceProperties: AndroidDeviceProperties?,
        installedPackages: [String: InstalledPackageInfo],
        overrideADBPath: String?,
        onCompleted: (@MainActor () async -> Void)? = nil
    ) async {
        guard !updates.isEmpty else { return }
        guard let device, device.state.isReady else {
            alerts.showingUSBOnboarding = true
            return
        }
        guard batchProgress?.isRunning != true else { return }

        alerts.errorMessage = nil
        alerts.statusMessage = "Updating \(updates.count) app(s)…"

        let queue = container.makeBatchUpdateQueue(overrideADBPath: overrideADBPath)
        let cancellation = BatchUpdateCancellation()
        batchCancellation = cancellation
        batchDeviceSerial = device.serial

        let summary = await queue.run(
            updates: updates,
            serial: device.serial,
            deviceProperties: deviceProperties,
            installedPackages: installedPackages,
            cancellation: cancellation,
            onProgress: { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.batchProgress = progress
                }
            }
        )

        batchCancellation = nil
        await onCompleted?()

        if summary.failedCount > 0 {
            alerts.errorMessage = "Batch update finished: \(summary.succeededCount) succeeded, \(summary.failedCount) failed."
            alerts.statusMessage = nil
        } else if summary.cancelledCount > 0 {
            alerts.statusMessage = "Batch update cancelled: \(summary.succeededCount) updated, \(summary.cancelledCount) cancelled."
        } else {
            alerts.statusMessage = "Updated \(summary.succeededCount) app(s) successfully."
        }
    }

    public func shutdown() {
        batchCancellation?.cancel()
        batchCancellation = nil
    }
}
