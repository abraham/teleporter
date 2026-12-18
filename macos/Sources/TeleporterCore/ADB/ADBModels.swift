import Foundation

public enum ADBInstallErrorCode: Equatable, Sendable {
    case updateIncompatible
    case versionDowngrade
    case userRestricted
    case verificationFailure
    case insufficientStorage
    case abiIncompatible
    case olderSDK
    case alreadyExists
    case unknown(String)

    public var userFriendlyMessage: String {
        switch self {
        case .updateIncompatible:
            return "Signing certificate mismatch with the currently installed app. Uninstall the existing app first (this erases its data) to switch signers."
        case .versionDowngrade:
            return "The APK versionCode is lower than the version already installed on the device."
        case .userRestricted:
            return "Installation was restricted by device policy or lock state. Ensure the phone screen is unlocked and USB debugging is authorized."
        case .verificationFailure:
            return "Google Play Protect or package verification rejected or timed out during installation. Check your phone screen for prompts."
        case .insufficientStorage:
            return "Not enough free storage space on the Android device."
        case .abiIncompatible:
            return "APK native libraries are incompatible with this device's CPU architecture (e.g., 32-bit APK on a 64-bit-only device)."
        case .olderSDK:
            return "This APK requires a newer Android version than the connected device."
        case .alreadyExists:
            return "Package is already installed (retry with replace enabled)."
        case let .unknown(code):
            return "Android PackageInstaller returned error: \(code)"
        }
    }
}

public enum ADBError: Error, Equatable, Sendable {
    case adbNotFound
    case invalidPackageName(String)
    case invalidSerial(String)
    case processLaunchFailed(String)
    case timedOut(arguments: [String], seconds: Int)
    case commandFailed(arguments: [String], exitCode: Int32, stderr: String)
    case installFailed(code: ADBInstallErrorCode, rawOutput: String)
}

public enum ADBDeviceState: Equatable, Sendable {
    case device
    case unauthorized
    case offline
    case noPermissions
    case recovery
    case sideload
    case unknown(String)

    public init(rawToken: String) {
        switch rawToken {
        case "device": self = .device
        case "unauthorized": self = .unauthorized
        case "offline": self = .offline
        case "no permissions": self = .noPermissions
        case "recovery": self = .recovery
        case "sideload": self = .sideload
        default: self = .unknown(rawToken)
        }
    }

    public var isReady: Bool {
        self == .device
    }
}

public struct ADBDevice: Equatable, Identifiable, Sendable {
    public let serial: String
    public let state: ADBDeviceState
    public let usb: String?
    public let product: String?
    public let model: String?
    public let device: String?
    public let transportId: String?

    public var id: String { serial }

    public var displayName: String {
        if let model, !model.isEmpty {
            return model.replacingOccurrences(of: "_", with: " ")
        }
        return serial
    }

    public init(
        serial: String,
        state: ADBDeviceState,
        usb: String? = nil,
        product: String? = nil,
        model: String? = nil,
        device: String? = nil,
        transportId: String? = nil
    ) {
        self.serial = serial
        self.state = state
        self.usb = usb
        self.product = product
        self.model = model
        self.device = device
        self.transportId = transportId
    }
}

public struct AndroidDeviceProperties: Equatable, Sendable {
    public let manufacturer: String
    public let model: String
    public let device: String
    public let androidRelease: String
    public let sdkInt: Int
    public let sdkFull: String?
    public let securityPatch: String?
    public let supportedABIs: [String]
    public let supported32BitABIs: [String]
    public let isAdvancedProtectionEnabled: Bool?

    public var is64BitOnly: Bool {
        supported32BitABIs.isEmpty && !supportedABIs.isEmpty
    }

    public init(
        manufacturer: String,
        model: String,
        device: String,
        androidRelease: String,
        sdkInt: Int,
        sdkFull: String? = nil,
        securityPatch: String? = nil,
        supportedABIs: [String],
        supported32BitABIs: [String],
        isAdvancedProtectionEnabled: Bool? = nil
    ) {
        self.manufacturer = manufacturer
        self.model = model
        self.device = device
        self.androidRelease = androidRelease
        self.sdkInt = sdkInt
        self.sdkFull = sdkFull
        self.securityPatch = securityPatch
        self.supportedABIs = supportedABIs
        self.supported32BitABIs = supported32BitABIs
        self.isAdvancedProtectionEnabled = isAdvancedProtectionEnabled
    }
}

public struct InstalledPackageInfo: Equatable, Identifiable, Sendable {
    public let packageName: String
    public let versionCode: Int64
    public let versionName: String
    public let installerPackageName: String?
    public let initiatingPackageName: String?
    public let packageSource: Int?
    public let signingSchemeVersion: Int?
    /// Full uppercase 64-char hex SHA-256 signing certificate digests (directly populated on Android 16/17+ `dumpsys package` or via Companion).
    public let signerSha256s: [String]
    /// Full uppercase 64-char hex SHA-256 digests of rotated prior signers (`past signatures` in v3).
    public let pastSignerSha256s: [String]
    public let isSystemApp: Bool
    public let isUpdatedSystemApp: Bool
    public let isDisabled: Bool

    public var id: String { packageName }

    public var isADBSideloaded: Bool {
        initiatingPackageName == "com.android.shell"
    }

    public var isInstalledByGooglePlay: Bool {
        installerPackageName == "com.android.vending"
    }

    /// Installers that place an APK once without managing its updates (ADB and the system package installer).
    private static let nonStoreInstallers: Set<String> = [
        "com.android.shell",
        "com.android.packageinstaller",
        "com.google.android.packageinstaller",
    ]

    /// True when an app store (Google Play, an F-Droid client, Galaxy Store, Aurora, Obtainium, …) installed
    /// the package and keeps updating it, as opposed to ADB/Teleporter or a manual APK install.
    public var isInstalledByAppStore: Bool {
        guard let installer = installerPackageName, !installer.isEmpty else { return false }
        return !Self.nonStoreInstallers.contains(installer)
    }

    public func matchesSigner(_ expectedSha256: String) -> Bool {
        let normalized = CertificateFingerprint.normalize(expectedSha256)
        return signerSha256s.contains(normalized) || pastSignerSha256s.contains(normalized)
    }

    public init(
        packageName: String,
        versionCode: Int64,
        versionName: String,
        installerPackageName: String? = nil,
        initiatingPackageName: String? = nil,
        packageSource: Int? = nil,
        signingSchemeVersion: Int? = nil,
        signerSha256s: [String] = [],
        pastSignerSha256s: [String] = [],
        isSystemApp: Bool = false,
        isUpdatedSystemApp: Bool = false,
        isDisabled: Bool = false
    ) {
        self.packageName = packageName
        self.versionCode = versionCode
        self.versionName = versionName
        self.installerPackageName = installerPackageName
        self.initiatingPackageName = initiatingPackageName
        self.packageSource = packageSource
        self.signingSchemeVersion = signingSchemeVersion
        self.signerSha256s = signerSha256s
        self.pastSignerSha256s = pastSignerSha256s
        self.isSystemApp = isSystemApp
        self.isUpdatedSystemApp = isUpdatedSystemApp
        self.isDisabled = isDisabled
    }
}

public enum PackageNameValidator {
    private static let pattern = #"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$"#

    public static func isValid(_ packageName: String) -> Bool {
        packageName.range(of: pattern, options: .regularExpression) != nil
    }

    public static func validate(_ packageName: String) throws {
        guard isValid(packageName) else {
            throw ADBError.invalidPackageName(packageName)
        }
    }
}
