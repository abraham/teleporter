import Foundation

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
                    "Modern 64-bit-only phones cannot run 32-bit armeabi-v7a APKs.",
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
