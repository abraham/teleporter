import Foundation
import Security

public enum TokenStoreError: Error, Equatable, Sendable {
    case encodingFailed
    case keychainFailure(OSStatus)
}

/// Abstract secret storage for optional Git provider Personal Access Tokens (PATs).
/// Async because Keychain calls block until the user answers when macOS shows an unlock or access prompt.
public protocol TokenStore: Sendable {
    func hasToken(for account: String) async -> Bool
    func readToken(for account: String) async throws -> String?
    func saveToken(_ token: String, for account: String) async throws
    func deleteToken(for account: String) async throws
}

public extension TokenStore {
    func hasToken(for account: String) async -> Bool {
        ((try? await readToken(for: account)) ?? nil)?.isEmpty == false
    }
}

/// macOS Keychain-backed storage for optional GitHub/GitLab/Gitea Personal Access Tokens.
public struct KeychainTokenStore: TokenStore {
    /// Keychain calls run here, in order, so a pending prompt blocks neither the main thread nor Swift's
    /// limited pool of concurrency threads.
    private static let queue = DispatchQueue(label: "studio.teleporter.app.keychain", qos: .userInitiated)

    public let service: String

    public init(service: String = "studio.teleporter.app.tokens") {
        self.service = service
    }

    public func hasToken(for account: String) async -> Bool {
        await withCheckedContinuation { continuation in
            Self.queue.async { continuation.resume(returning: tokenExists(for: account)) }
        }
    }

    public func readToken(for account: String) async throws -> String? {
        try await perform { try read(account: account) }
    }

    public func saveToken(_ token: String, for account: String) async throws {
        try await perform { try save(token, account: account) }
    }

    public func deleteToken(for account: String) async throws {
        try await perform { try delete(account: account) }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    /// Checks token existence via Keychain attributes only (without `kSecReturnData`)
    /// so app launch does not trigger a macOS Keychain unlock prompt.
    private func tokenExists(for account: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return status == errSecSuccess
    }

    private func read(account: String) throws -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw TokenStoreError.keychainFailure(status)
        }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw TokenStoreError.encodingFailed
        }
        return token
    }

    private func save(_ token: String, account: String) throws {
        guard let data = token.data(using: .utf8) else {
            throw TokenStoreError.encodingFailed
        }

        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]

        let updateAttrs: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw TokenStoreError.keychainFailure(updateStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw TokenStoreError.keychainFailure(addStatus)
        }
    }

    private func delete(account: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TokenStoreError.keychainFailure(status)
        }
    }
}
