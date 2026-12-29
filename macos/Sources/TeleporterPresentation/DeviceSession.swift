import Foundation
import Observation
import TeleporterCore

/// Everything known about one phone: its apps, available updates, installs in progress, and Companion sync.
///
/// A session outlives a disconnect, so reconnecting the phone shows its apps right away while they are refreshed,
/// and an interrupted batch of updates can still be retried.
@MainActor
@Observable
public final class DeviceSession: Identifiable {
    public nonisolated let serial: String
    public nonisolated var id: String { serial }

    public internal(set) var device: ADBDevice
    /// The device name, with part of the serial number when another connected phone has the same name.
    public internal(set) var displayName: String
    public internal(set) var isConnected = true

    public var deviceProperties: AndroidDeviceProperties?
    public var installedPackages: [String: InstalledPackageInfo] = [:]
    public var installedFDroidMatches: [String: InstalledFDroidMatch] = [:]
    public internal(set) var isLoading = false
    public internal(set) var inspectionState: AsyncLoadState<AndroidDeviceProperties> = .initial

    public internal(set) var companionPing: CompanionPingResult?
    public internal(set) var companionAvailabilityState: AsyncLoadState<CompanionAvailability> = .initial
    public internal(set) var companionSyncState: AsyncLoadState<SyncReconcileResult> = .initial
    public internal(set) var isSyncingCompanion = false
    public internal(set) var isInstallingCompanion = false

    public var report = UpdateDiffReport()
    public internal(set) var reportState: AsyncLoadState<UpdateDiffReport> = .initial
    public internal(set) var batchProgress: BatchUpdateProgress?
    /// Progress of single-app installs, by app ID.
    public internal(set) var installStages: [String: APKInstallStage] = [:]

    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var autoSyncTask: Task<Void, Never>?
    @ObservationIgnored var needsFollowUpSync = false
    @ObservationIgnored var refreshGeneration = 0
    @ObservationIgnored var reportGeneration = 0

    public init(device: ADBDevice) {
        self.serial = device.serial
        self.device = device
        self.displayName = device.displayName
    }

    /// Connected, authorized, and able to run commands.
    public var isReady: Bool { isConnected && device.state.isReady }

    public var supportedABIs: [String] {
        if let abis = deviceProperties?.supportedABIs, !abis.isEmpty {
            return abis
        }
        return ["arm64-v8a"]
    }

    /// Serial numbers of emulators and wireless connections are reused, so a matching one can be a different phone.
    func canDescribe(_ other: ADBDevice) -> Bool {
        func matches(_ lhs: String?, _ rhs: String?) -> Bool { lhs == nil || rhs == nil || lhs == rhs }
        return serial == other.serial && matches(device.model, other.model)
            && matches(device.product, other.product) && matches(device.device, other.device)
    }

    /// Stops work that needs the phone. What is known about it is kept for when it comes back.
    func suspend() {
        cancelTasks()
        refreshGeneration += 1
        isLoading = false
    }

    func cancelTasks() {
        refreshTask?.cancel()
        refreshTask = nil
        autoSyncTask?.cancel()
        autoSyncTask = nil
        needsFollowUpSync = false
    }
}
