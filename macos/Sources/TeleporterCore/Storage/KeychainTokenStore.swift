import Foundation
import Security

public enum TokenStoreError: Error, Equatable, Sendable {
    case encodingFailed
    case keychainFailure(OSStatus)
}

/// Abstract secret storage for optional Git provider Personal Access Tokens (PATs).
public protocol TokenStore: Sendable {
    func hasToken(for account: String) -> Bool
    func readToken(for account: String) throws -> String?
    func saveToken(_ token: String, for account: String) throws
    func deleteToken(for account: String) throws
}

public extension TokenStore {
    func hasToken(for account: String) -> Bool {
        ((try? readToken(for: account)) ?? nil)?.isEmpty == false
    }
}

/// macOS Keychain-backed storage for optional GitHub/GitLab/Gitea Personal Access Tokens.
public struct KeychainTokenStore: TokenStore {
    public let service: String

    public init(service: String = "studio.teleporter.app.tokens") {
        self.service = service
    }

    /// Checks token existence via Keychain attributes only (without `kSecReturnData`)
    /// so app launch does not trigger a macOS Keychain unlock prompt.
    public func hasToken(for account: String) -> Bool {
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

    public func readToken(for account: String) throws -> String? {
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

    public func saveToken(_ token: String, for account: String) throws {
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

    public func deleteToken(for account: String) throws {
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
