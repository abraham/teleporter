import Foundation
import Observation
import os
import TeleporterCore

public enum SidebarSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case updates = "Updates"
    case fdroidCatalog = "F-Droid Catalog"
    case gitRepos = "GitHub / Git Repos"
    case installed = "Installed"
    case sourcesSettings = "Sources & Settings"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .updates: return "arrow.down.circle"
        case .fdroidCatalog: return "square.grid.2x2"
        case .gitRepos: return "shippingbox"
        case .installed: return "iphone"
        case .sourcesSettings: return "gearshape"
        }
    }
}

private final class OneShotContinuation<T: Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<CheckedContinuation<T, Never>?>
    private let fallbackValue: T

    init(_ continuation: CheckedContinuation<T, Never>, fallbackValue: T) {
        self.storage = OSAllocatedUnfairLock(initialState: continuation)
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
    public let id = UUID()
    public let displayName: String
    public let packageName: String
    public let versionName: String
    public let versionCode: Int64
    public let signerSha256: String
    public let signingSchemeVersion: Int

    private let continuationBox: OneShotContinuation<Bool>
    private var onComplete: (@MainActor (UUID) -> Void)?

    init(
        displayName: String,
        packageName: String,
        versionName: String,
        versionCode: Int64,
        signerSha256: String,
        signingSchemeVersion: Int,
        continuation: CheckedContinuation<Bool, Never>,
        onComplete: @escaping @MainActor (UUID) -> Void
    ) {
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

/// Manages user-facing feedback banners, structured error diagnostics, active per-app install stages,
/// uninstall confirmation prompts, and the FIFO TOFU signing-certificate approval queue.
@MainActor
@Observable
public final class InstallAlertsStore {
    public var statusMessage: String?
    public var errorMessage: String?
    public var activeDiagnostic: ErrorDiagnostic?
    public var showingUSBOnboarding = false
    public var pendingUninstallPackage: String?
    public var activeInstallStages: [String: APKInstallStage] = [:]

    public var pendingTOFURequest: PendingTOFURequest? {
        didSet {
            if let previous = oldValue, previous.id != pendingTOFURequest?.id {
                previous.resolve(false)
            }
        }
    }

    private var tofuRequestQueue: [PendingTOFURequest] = []
    private var pendingReinstallAction: (() async -> Void)?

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
        reinstallAction: (() async -> Void)? = nil
    ) {
        let diagnostic = ErrorDiagnosticMapper.map(error, packageName: packageName)
        activeDiagnostic = diagnostic
        errorMessage = diagnostic.message
        statusMessage = nil
        if case .uninstallAndReinstall = diagnostic.recoveryAction, let reinstallAction {
            pendingReinstallAction = reinstallAction
        }
    }

    public func takePendingReinstallAction() -> (() async -> Void)? {
        let action = pendingReinstallAction
        pendingReinstallAction = nil
        return action
    }

    public func requestTOFUApproval(displayName: String, decision: TOFUPinDecision) async -> Bool {
        guard case let .requiresTOFUConfirmation(pkg, vName, vCode, signer, scheme) = decision else {
            return true
        }
        guard !Task.isCancelled else { return false }

        let requestIDBox = OSAllocatedUnfairLock<UUID?>(initialState: nil)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let request = PendingTOFURequest(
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
                requestIDBox.withLock { $0 = request.id }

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
                guard let self, let id = requestIDBox.withLock({ $0 }) else { return }
                self.cancelTOFURequest(id: id)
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
