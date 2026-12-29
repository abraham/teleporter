import Foundation
import Observation
import Synchronization
import TeleporterCore

public enum SidebarSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case updates = "Updates"
    case fdroidCatalog = "F-Droid Catalog"
    case gitRepos = "GitHub / Git Repos"
    case installed = "Installed"
    case sourcesSettings = "Sources"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .updates: return "arrow.down.circle"
        case .fdroidCatalog: return "square.grid.2x2"
        case .gitRepos: return "shippingbox"
        case .installed: return "smartphone"
        case .sourcesSettings: return "books.vertical"
        }
    }
}

private final class OneShotContinuation<T: Sendable>: Sendable {
    private let storage: Mutex<CheckedContinuation<T, Never>?>
    private let fallbackValue: T

    init(_ continuation: CheckedContinuation<T, Never>, fallbackValue: T) {
        self.storage = Mutex(continuation)
        self.fallbackValue = fallbackValue
    }

    @discardableResult
    func resume(returning value: T) -> Bool {
        let continuation = storage.withLock { stored -> CheckedContinuation<T, Never>? in
            let current = stored
            stored = nil
            return current
        }
        guard let continuation else { return false }
        continuation.resume(returning: value)
        return true
    }

    deinit {
        resume(returning: fallbackValue)
    }
}

@MainActor
public final class PendingTOFURequest: Identifiable {
    public let id: UUID
    public let displayName: String
    public let packageName: String
    public let versionName: String
    public let versionCode: Int64
    public let signerSha256: String
    public let signingSchemeVersion: Int

    private let continuationBox: OneShotContinuation<Bool>
    private var onComplete: (@MainActor (UUID) -> Void)?

    init(
        id: UUID,
        displayName: String,
        packageName: String,
        versionName: String,
        versionCode: Int64,
        signerSha256: String,
        signingSchemeVersion: Int,
        continuation: CheckedContinuation<Bool, Never>,
        onComplete: @escaping @MainActor (UUID) -> Void
    ) {
        self.id = id
        self.displayName = displayName
        self.packageName = packageName
        self.versionName = versionName
        self.versionCode = versionCode
        self.signerSha256 = signerSha256
        self.signingSchemeVersion = signingSchemeVersion
        self.continuationBox = OneShotContinuation(continuation, fallbackValue: false)
        self.onComplete = onComplete
    }

    public func resolve(_ approved: Bool) {
        guard continuationBox.resume(returning: approved) else { return }
        let complete = onComplete
        onComplete = nil
        complete?(id)
    }
}

/// An uninstall waiting for confirmation, tied to the phone it was requested for.
public struct PendingUninstall: Equatable, Sendable {
    public let packageName: String
    public let deviceSerial: String
    public let deviceName: String

    public init(packageName: String, deviceSerial: String, deviceName: String) {
        self.packageName = packageName
        self.deviceSerial = deviceSerial
        self.deviceName = deviceName
    }
}

/// A repository waiting for confirmation before it is removed.
public enum PendingSourceRemoval: Equatable, Sendable {
    case fdroidRepo(id: String, name: String)
    case gitRepo(id: String, name: String)

    public var name: String {
        switch self {
        case let .fdroidRepo(_, name), let .gitRepo(_, name): name
        }
    }
}

/// How to recover from an install that needs the existing app removed, tied to the phone it failed on.
public struct PendingReinstall {
    public let deviceSerial: String
    public let action: (@MainActor () async -> Void)?
}

/// Manages user-facing feedback banners, structured error diagnostics,
/// uninstall confirmation prompts, and the FIFO TOFU signing-certificate approval queue.
@MainActor
@Observable
public final class InstallAlertsStore {
    public var statusMessage: String?
    public var errorMessage: String?
    public var activeDiagnostic: ErrorDiagnostic?
    /// The phone `activeDiagnostic` is about.
    public private(set) var diagnosticDeviceName: String?
    public var showingUSBOnboarding = false
    public var pendingUninstall: PendingUninstall?
    public var pendingSourceRemoval: PendingSourceRemoval?

    public var pendingTOFURequest: PendingTOFURequest? {
        didSet {
            if let previous = oldValue, previous.id != pendingTOFURequest?.id {
                previous.resolve(false)
            }
        }
    }

    private var tofuRequestQueue: [PendingTOFURequest] = []
    private var pendingReinstall: PendingReinstall?

    public init() {}

    public func dismissBanner() {
        errorMessage = nil
        statusMessage = nil
    }

    public func clearDiagnostic() {
        activeDiagnostic = nil
    }

    public func presentError(
        _ error: any Error,
        packageName: String? = nil,
        on session: DeviceSession,
        reinstallAction: (@MainActor () async -> Void)? = nil
    ) {
        let diagnostic = ErrorDiagnosticMapper.map(error, packageName: packageName)
        activeDiagnostic = diagnostic
        diagnosticDeviceName = session.displayName
        errorMessage = diagnostic.message
        statusMessage = nil
        if case .uninstallAndReinstall = diagnostic.recoveryAction {
            pendingReinstall = PendingReinstall(deviceSerial: session.serial, action: reinstallAction)
        } else {
            pendingReinstall = nil
        }
    }

    public func takePendingReinstall() -> PendingReinstall? {
        let pending = pendingReinstall
        pendingReinstall = nil
        return pending
    }

    /// Withdraws prompts that would remove an app from a phone that can no longer be reached.
    public func cancelUninstallPrompts(unlessReady isReady: (String) -> Bool) {
        if let pending = pendingUninstall, !isReady(pending.deviceSerial) {
            pendingUninstall = nil
            statusMessage = "Uninstall cancelled because \(pending.deviceName) was disconnected."
        }
        if let pending = pendingReinstall, !isReady(pending.deviceSerial) {
            pendingReinstall = nil
            if case .uninstallAndReinstall = activeDiagnostic?.recoveryAction {
                activeDiagnostic = nil
            }
        }
    }

    public func requestTOFUApproval(displayName: String, decision: TOFUPinDecision) async -> Bool {
        guard case let .requiresTOFUConfirmation(pkg, vName, vCode, signer, scheme) = decision else {
            return true
        }
        guard !Task.isCancelled else { return false }

        let requestID = UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let request = PendingTOFURequest(
                    id: requestID,
                    displayName: displayName,
                    packageName: pkg,
                    versionName: vName,
                    versionCode: vCode,
                    signerSha256: signer,
                    signingSchemeVersion: scheme,
                    continuation: continuation,
                    onComplete: { [weak self] completedID in
                        self?.completeTOFURequest(id: completedID)
                    }
                )

                if Task.isCancelled {
                    request.resolve(false)
                    return
                }

                if pendingTOFURequest == nil {
                    pendingTOFURequest = request
                } else {
                    tofuRequestQueue.append(request)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelTOFURequest(id: requestID)
            }
        }
    }

    public func promoteNextTOFURequestIfNeeded() {
        guard pendingTOFURequest == nil, !tofuRequestQueue.isEmpty else { return }
        pendingTOFURequest = tofuRequestQueue.removeFirst()
    }

    public func cancelAllPendingRequests() {
        pendingTOFURequest?.resolve(false)
        let queued = tofuRequestQueue
        tofuRequestQueue.removeAll()
        for request in queued {
            request.resolve(false)
        }
    }

    private func completeTOFURequest(id: UUID) {
        tofuRequestQueue.removeAll { $0.id == id }
        if pendingTOFURequest?.id == id {
            pendingTOFURequest = nil
        }
    }

    private func cancelTOFURequest(id: UUID) {
        if let active = pendingTOFURequest, active.id == id {
            active.resolve(false)
            return
        }
        if let index = tofuRequestQueue.firstIndex(where: { $0.id == id }) {
            let queued = tofuRequestQueue.remove(at: index)
            queued.resolve(false)
        }
    }
}
