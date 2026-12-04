import Foundation

public enum USBReadinessState: Equatable, Sendable {
    case adbMissing
    case noDeviceConnected
    case unauthorized(ADBDevice)
    case offline(ADBDevice)
    case noPermissions(ADBDevice)
    case ready(ADBDevice, AndroidDeviceProperties?)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var headline: String {
        switch self {
        case .adbMissing:
            return "ADB Not Installed"
        case .noDeviceConnected:
            return "No Device Connected"
        case let .unauthorized(device):
            return "Authorize \(device.displayName)"
        case let .offline(device):
            return "\(device.displayName) Offline"
        case let .noPermissions(device):
            return "USB Permission Denied (\(device.displayName))"
        case let .ready(device, _):
            return device.displayName
        }
    }

    public var guidance: String {
        switch self {
        case .adbMissing:
            return "Install Android Platform Tools via Homebrew (`brew install --cask android-platform-tools`)."
        case .noDeviceConnected:
            return "Unlock your phone (required under Advanced Protection USB lock), enable USB debugging, and connect with a data-capable USB cable."
        case .unauthorized:
            return "Unlock your phone and tap \"Allow\" on the \"Allow USB debugging?\" prompt (check \"Always allow from this computer\")."
        case .offline:
            return "Disconnect and reconnect the USB cable while the phone screen is unlocked, or restart the ADB server."
        case .noPermissions:
            return "macOS or ADB cannot access the USB interface. Reconnect the cable or restart ADB."
        case let .ready(_, props):
            if let props {
                let aapm = (props.isAdvancedProtectionEnabled == true) ? " • Advanced Protection" : ""
                return "Android \(props.androidRelease) (\(props.supportedABIs.joined(separator: ", ")))\(aapm)"
            }
            return "Connected and authorized over USB."
        }
    }
}

public struct USBOnboardingStep: Equatable, Identifiable, Sendable {
    public let id: Int
    public let title: String
    public let detail: String
    public let isCompleted: Bool
    public let isCurrent: Bool
    public let commandToCopy: String?
}

public enum USBReadinessEvaluator {
    public static func evaluate(
        adbPath: String?,
        devices: [ADBDevice],
        selectedSerial: String?,
        properties: AndroidDeviceProperties?
    ) -> USBReadinessState {
        guard let adbPath, !adbPath.isEmpty else {
            return .adbMissing
        }
        let target = selectedSerial.flatMap { s in devices.first(where: { $0.serial == s }) } ?? devices.first
        guard let device = target else {
            return .noDeviceConnected
        }
        switch device.state {
        case .device:
            return .ready(device, properties)
        case .unauthorized:
            return .unauthorized(device)
        case .offline:
            return .offline(device)
        case .noPermissions:
            return .noPermissions(device)
        case .recovery, .sideload, .unknown:
            return .offline(device)
        }
    }

    /// Generates a live, step-by-step USB Debugging + Advanced Protection onboarding checklist.
    public static func onboardingSteps(for state: USBReadinessState) -> [USBOnboardingStep] {
        let adbReady: Bool
        let cableConnected: Bool
        let authorized: Bool

        switch state {
        case .adbMissing:
            adbReady = false; cableConnected = false; authorized = false
        case .noDeviceConnected:
            adbReady = true; cableConnected = false; authorized = false
        case .unauthorized, .offline, .noPermissions:
            adbReady = true; cableConnected = true; authorized = false
        case .ready:
            adbReady = true; cableConnected = true; authorized = true
        }

        return [
            USBOnboardingStep(
                id: 1,
                title: "Install Android Platform Tools (ADB)",
                detail: "Teleporter Studio uses Homebrew's `android-platform-tools` (`adb`) to install verified APKs over USB.",
                isCompleted: adbReady,
                isCurrent: !adbReady,
                commandToCopy: adbReady ? nil : "brew install --cask android-platform-tools"
            ),
            USBOnboardingStep(
                id: 2,
                title: "Enable USB Debugging on Your Phone",
                detail: "On Android: Settings → About phone → tap Build number 7 times → Settings → System → Developer options → enable USB debugging.",
                isCompleted: cableConnected,
                isCurrent: adbReady && !cableConnected,
                commandToCopy: nil
            ),
            USBOnboardingStep(
                id: 3,
                title: "Unlock Phone & Connect USB Data Cable",
                detail: "Under Android 16+/17 Advanced Protection Mode (DISALLOW_USB), USB data is blocked while locked. Unlock your phone first and plug it into your Mac.",
                isCompleted: cableConnected,
                isCurrent: adbReady && !cableConnected,
                commandToCopy: nil
            ),
            USBOnboardingStep(
                id: 4,
                title: "Authorize This Mac on Your Phone",
                detail: "When \"Allow USB debugging?\" appears on your phone, check \"Always allow from this computer\" and tap Allow.",
                isCompleted: authorized,
                isCurrent: cableConnected && !authorized,
                commandToCopy: nil
            ),
        ]
    }
}

public enum ErrorRecoveryAction: Equatable, Sendable {
    case openUSBSetupGuide
    case copyCommand(label: String, command: String)
    case uninstallAndReinstall(packageName: String)
}

public struct ErrorDiagnostic: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let message: String
    public let recoverySteps: [String]
    public let recoveryAction: ErrorRecoveryAction?

    public init(
        title: String,
        message: String,
        recoverySteps: [String] = [],
        recoveryAction: ErrorRecoveryAction? = nil
    ) {
        self.title = title
        self.message = message
        self.recoverySteps = recoverySteps
        self.recoveryAction = recoveryAction
    }

    public static func == (lhs: ErrorDiagnostic, rhs: ErrorDiagnostic) -> Bool {
        lhs.title == rhs.title
            && lhs.message == rhs.message
            && lhs.recoverySteps == rhs.recoverySteps
            && lhs.recoveryAction == rhs.recoveryAction
    }
}

/// Maps low-level installer, ADB, APK, F-Droid, and GitHub errors into clear, actionable diagnostics.
public enum ErrorDiagnosticMapper {
    public static func map(_ error: Error, packageName: String? = nil) -> ErrorDiagnostic {
        if let installErr = error as? APKInstallError {
            return mapInstallError(installErr, packageName: packageName)
        }
        if let adbErr = error as? ADBError {
            return mapADBError(adbErr, packageName: packageName)
        }
        if let fdroidErr = error as? FDroidError {
            return mapFDroidError(fdroidErr)
        }
        if let gitErr = error as? GitReleaseError {
            return mapGitError(gitErr)
        }
        return ErrorDiagnostic(
            title: "Operation Failed",
            message: error.localizedDescription
        )
    }

    private static func mapInstallError(_ error: APKInstallError, packageName: String?) -> ErrorDiagnostic {
        switch error {
        case let .installedSignerMismatch(discoveredPkg, _, _):
            let resolvedPkg = discoveredPkg.isEmpty ? packageName : discoveredPkg
            return ErrorDiagnostic(
                title: "Signing Certificate Mismatch",
                message: error.userFriendlyMessage,
                recoverySteps: [
                    "Android refuses to update an app signed with a different key (for example, switching from Google Play to F-Droid or GitHub Releases).",
                    "Back up any app data first, then choose Uninstall & Reinstall below if you want to switch to this source.",
                ],
                recoveryAction: resolvedPkg.map { .uninstallAndReinstall(packageName: $0) }
            )
        case .signerMismatch:
            return ErrorDiagnostic(
                title: "APK Signature Does Not Match Pinned Key",
                message: error.userFriendlyMessage,
                recoverySteps: [
                    "Do not install unless the developer intentionally announced a signing key change.",
                    "Verify the developer's published SHA-256 fingerprint before trusting a new key.",
                ]
            )
        case .downloadFailed(.checksumMismatch):
            return ErrorDiagnostic(
                title: "Checksum Verification Failed",
                message: error.userFriendlyMessage,
                recoverySteps: [
                    "The downloaded APK did not match its signed SHA-256 checksum.",
                    "Retry the download or refresh the repository index.",
                ]
            )
        case .abiIncompatible:
            return ErrorDiagnostic(
                title: "Incompatible CPU Architecture",
                message: error.userFriendlyMessage,
                recoverySteps: [
                    "Modern 64-bit-only phones (such as Pixel 11 Pro XL) cannot run 32-bit armeabi-v7a APKs.",
                    "Choose an arm64-v8a or universal APK build instead.",
                ]
            )
        case .sdkIncompatible:
            return ErrorDiagnostic(
                title: "Incompatible Android Version",
                message: error.userFriendlyMessage
            )
        case let .adbError(adbErr):
            return mapADBError(adbErr, packageName: packageName)
        default:
            return ErrorDiagnostic(
                title: "Installation Failed",
                message: error.userFriendlyMessage
            )
        }
    }

    private static func mapADBError(_ error: ADBError, packageName: String?) -> ErrorDiagnostic {
        switch error {
        case .adbNotFound:
            return ErrorDiagnostic(
                title: "ADB Not Found",
                message: "Teleporter Studio needs Android Platform Tools (`adb`) installed via Homebrew.",
                recoverySteps: [
                    "Run `brew install --cask android-platform-tools` in Terminal.",
                    "Click Re-check ADB in the sidebar or USB Setup Guide.",
                ],
                recoveryAction: .copyCommand(
                    label: "Copy Homebrew Install Command",
                    command: "brew install --cask android-platform-tools"
                )
            )
        case let .installFailed(code, _):
            switch code {
            case .updateIncompatible:
                return ErrorDiagnostic(
                    title: "Signature Mismatch With Installed App",
                    message: code.userFriendlyMessage,
                    recoverySteps: [
                        "The existing app on your phone was signed with a different certificate.",
                        "Uninstall the existing app (this erases its data) before installing from this source.",
                    ],
                    recoveryAction: packageName.map { .uninstallAndReinstall(packageName: $0) }
                )
            case .userRestricted, .verificationFailure:
                return ErrorDiagnostic(
                    title: "Install Blocked or Verification Required",
                    message: code.userFriendlyMessage,
                    recoverySteps: [
                        "Ensure your phone screen is unlocked (Android 16+/17 Advanced Protection locks USB data while locked).",
                        "Check the phone screen for any Play Protect or USB Debugging authorization prompts.",
                    ],
                    recoveryAction: .openUSBSetupGuide
                )
            case .insufficientStorage:
                return ErrorDiagnostic(
                    title: "Insufficient Storage on Phone",
                    message: code.userFriendlyMessage,
                    recoverySteps: ["Free up storage space on your Android device and try again."]
                )
            default:
                return ErrorDiagnostic(title: "ADB Install Error", message: code.userFriendlyMessage)
            }
        default:
            return ErrorDiagnostic(
                title: "ADB Communication Error",
                message: "\(error)",
                recoverySteps: [
                    "Verify the phone is unlocked and connected via a data-capable USB cable.",
                    "Open the USB Setup Guide if authorization needs to be re-confirmed.",
                ],
                recoveryAction: .openUSBSetupGuide
            )
        }
    }

    private static func mapFDroidError(_ error: FDroidError) -> ErrorDiagnostic {
        switch error {
        case .timestampRollback:
            return ErrorDiagnostic(
                title: "Repository Rollback Blocked",
                message: "The F-Droid repository returned an index older than the previously verified index. Teleporter blocked it to protect against downgrade attacks."
            )
        case let .jarVerificationFailed(jarErr):
            return ErrorDiagnostic(
                title: "Repository Signature Verification Failed",
                message: "Could not verify the signed F-Droid index JAR (\(jarErr)). Check the repository's pinned SHA-256 fingerprint."
            )
        default:
            return ErrorDiagnostic(title: "F-Droid Sync Failed", message: "\(error)")
        }
    }

    private static func mapGitError(_ error: GitReleaseError) -> ErrorDiagnostic {
        switch error {
        case let .rateLimited(resetAt, _):
            let resetNote = resetAt.map { " Resets at \(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short))." } ?? ""
            return ErrorDiagnostic(
                title: "GitHub API Rate Limit Reached",
                message: "Unauthenticated GitHub requests are limited to 60/hour.\(resetNote)",
                recoverySteps: [
                    "Add an optional GitHub Personal Access Token in Sources & Settings to increase the limit to 5,000 requests/hour.",
                ]
            )
        case .unauthorized:
            return ErrorDiagnostic(
                title: "GitHub Token Rejected",
                message: "Your saved GitHub Personal Access Token returned HTTP 401 Unauthorized.",
                recoverySteps: ["Update or remove the token in Sources & Settings."]
            )
        default:
            return ErrorDiagnostic(title: "Git Repository Error", message: "\(error)")
        }
    }
}
