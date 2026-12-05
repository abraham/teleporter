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
