import Foundation
import DBKit
import Security

public enum KeychainError: Error, Sendable, Equatable {
    case unexpectedStatus(OSStatus)
    /// The user denied (or cancelled) the Keychain access prompt, or access is not
    /// currently allowed. Retrying re-triggers the system prompt.
    case accessDenied(OSStatus)
    /// The item is there but isn't what Tessera stores. Never to be taken for "nothing
    /// stored": the next write would replace it.
    case unreadable
}

/// Where secrets are kept: the Keychain, or memory in tests and throwaway dev runs.
public protocol SecretStorage: Sendable {
    func set(_ secret: String, account: String) throws
    func get(account: String) throws -> String?
    func delete(account: String) throws
    func allAccounts() throws -> [String]
}

/// Forgets everything when the process ends.
public final class InMemorySecretStorage: SecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]

    public init() {}

    public func set(_ secret: String, account: String) { lock.withLock { items[account] = secret } }
    public func get(account: String) -> String? { lock.withLock { items[account] } }
    public func delete(account: String) { lock.withLock { items[account] = nil } }
    public func allAccounts() -> [String] { lock.withLock { Array(items.keys) } }
}

/// Thin wrapper over the macOS Keychain for generic-password secrets. Stores only
/// secrets (DB passwords, SSH passphrases); everything else lives in the profile
/// JSON. Keyed by `service` (bundle ID) + `account`.
public struct KeychainStore: SecretStorage {
    public let service: String

    public init(service: String = StorageIdentity.current) {
        self.service = service
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// Stores (or replaces) the secret for `account`.
    public func set(_ secret: String, account: String) throws {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
        var query = baseQuery(account: account)
        query[kSecValueData as String] = Data(secret.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    /// Reads the secret for `account`, or `nil` if there is none.
    public func get(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        // User clicked Deny / Cancel on the access prompt, or access isn't allowed.
        if status == errSecUserCanceled || status == errSecAuthFailed || status == errSecInteractionNotAllowed {
            throw KeychainError.accessDenied(status)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        guard let data = item as? Data, let secret = String(data: data, encoding: .utf8)
        else { throw KeychainError.unreadable }
        return secret
    }

    /// Removes the secret for `account` (no-op if absent).
    public func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Every account this service stores. Returns attributes only, not the secret
    /// data, so it never triggers an access prompt — safe to call at launch.
    public func allAccounts() throws -> [String] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        query[kSecReturnData as String] = false
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        let items = result as? [[String: Any]] ?? []
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}
