import Foundation
import Synchronization
import TeleporterCore

/// Minimal persistence seam for user preferences (implemented by `UserDefaults` in production
/// and `InMemoryPreferencesStore` in unit tests).
public protocol PreferencesStoring: Sendable {
    func string(forKey key: String) -> String?
    func set(_ value: String?, forKey key: String)
}

/// `UserDefaults`-backed `PreferencesStoring` implementation.
public final class UserDefaultsPreferencesStore: PreferencesStoring, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func string(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    public func set(_ value: String?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Thread-safe in-memory `PreferencesStoring` for unit tests and SwiftUI previews.
public final class InMemoryPreferencesStore: PreferencesStoring, Sendable {
    private let storage: Mutex<[String: String]>

    public init(initial: [String: String] = [:]) {
        self.storage = Mutex(initial)
    }

    public func string(forKey key: String) -> String? {
        storage.withLock { $0[key] }
    }

    public func set(_ value: String?, forKey key: String) {
        storage.withLock { dict in
            dict[key] = value
        }
    }
}

/// Typed wrapper over `PreferencesStoring` for Teleporter Studio user settings.
public struct AppPreferences: Sendable {
    public enum Keys {
        public static let adbOverridePath = "adbOverridePath"
        public static let companionRepoSlug = "companionRepoSlug"
        public static let selectedSection = "selectedSection"
        public static let showsMenuBarIcon = "showsMenuBarIcon"
    }

    public static let defaultCompanionRepoSlug =
        "\(CompanionReleaseSource.defaultOwner)/\(CompanionReleaseSource.defaultRepo)"

    private let store: any PreferencesStoring

    public init(store: any PreferencesStoring = UserDefaultsPreferencesStore()) {
        self.store = store
    }

    public var adbOverridePath: String {
        get { store.string(forKey: Keys.adbOverridePath) ?? "" }
        nonmutating set { store.set(newValue, forKey: Keys.adbOverridePath) }
    }

    public var companionRepoSlug: String {
        get { store.string(forKey: Keys.companionRepoSlug) ?? Self.defaultCompanionRepoSlug }
        nonmutating set { store.set(newValue, forKey: Keys.companionRepoSlug) }
    }

    public var selectedSection: SidebarSection {
        get { store.string(forKey: Keys.selectedSection).flatMap(SidebarSection.init) ?? .fdroidCatalog }
        nonmutating set { store.set(newValue.rawValue, forKey: Keys.selectedSection) }
    }

    public var showsMenuBarIcon: Bool {
        get { store.string(forKey: Keys.showsMenuBarIcon).flatMap(Bool.init) ?? true }
        nonmutating set { store.set(String(newValue), forKey: Keys.showsMenuBarIcon) }
    }
}
