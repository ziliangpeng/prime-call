import Foundation

#if canImport(Security)
import Security
#endif

// MARK: - Protocol

/// Storage for secrets that must never touch `UserDefaults` or plain files
/// (issue #17 Part 1). The API key lives here and only here.
public protocol KeychainSecretStore: Sendable {
    /// Stores `secret` under `account`, replacing any previous value.
    func save(_ secret: String, forAccount account: String) throws
    /// Reads the secret stored under `account`; `nil` when none is stored.
    func read(account: String) throws -> String?
    /// Removes the secret stored under `account`. A missing secret is not an error.
    func delete(account: String) throws
}

/// A `KeychainSecretStore` failure.
public enum KeychainStoreError: Error, Equatable, Sendable {
    /// A Security.framework call returned an unexpected status.
    case unexpectedStatus(OSStatus)
    /// The stored value is not valid UTF-8 text.
    case notUTF8
}

// MARK: - Production store (Security.framework)

/// Production store backed by the macOS Keychain via Security.framework.
/// Secrets never reach disk outside the Keychain's own encrypted storage.
public struct SecurityFrameworkKeychainStore: KeychainSecretStore {
    /// The Keychain service all Prime Call secrets live under.
    public let service: String

    public init(service: String = "com.ziliangpeng.prime-call") {
        self.service = service
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func save(_ secret: String, forAccount account: String) throws {
        // Replace semantics: remove any previous value first (a missing one is fine).
        try delete(account: account)
        var addQuery = baseQuery(account: account)
        addQuery[kSecValueData as String] = Data(secret.utf8)
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
    }

    public func read(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let secret = String(data: data, encoding: .utf8) else {
            throw KeychainStoreError.notUTF8
        }
        return secret
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
    }
}

// MARK: - Test store

/// In-memory stand-in for tests and previews. Same semantics as the production
/// store, none of the persistence.
public final class InMemoryKeychainStore: KeychainSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init() {}

    public func save(_ secret: String, forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[account] = secret
    }

    public func read(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func delete(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[account] = nil
    }

    /// A copy of the stored secrets, for assertions.
    public var snapshot: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
