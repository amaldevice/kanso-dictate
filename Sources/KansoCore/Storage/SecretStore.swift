import Foundation
import Security

/// Failures from a `SecretStore` or the migration. Messages never include
/// the secret value itself.
public enum SecretStoreError: Error, Equatable, CustomStringConvertible {
    case keychain(OSStatus)
    case unreadableValue
    case readBackMismatch

    public var description: String {
        switch self {
        case .keychain(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "Keychain error: \(message)"
        case .unreadableValue:
            return "The stored value could not be read."
        case .readBackMismatch:
            return "The Keychain did not return the value that was written."
        }
    }
}

/// Stores provider secrets by account name. Writing an empty value deletes
/// the item, so `read` never returns an empty string.
public protocol SecretStore: Sendable {
    func read(account: String) throws -> String?
    func write(_ value: String, account: String) throws
    func delete(account: String) throws
}

/// The macOS login Keychain: one generic-password item per account under a
/// fixed service name.
public struct KeychainSecretStore: SecretStore {
    public static let service = "com.amaldevice.KansoDictate.secrets"

    public init() {}

    public func read(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.unreadableValue
        }
        return value.isEmpty ? nil : value
    }

    public func write(_ value: String, account: String) throws {
        guard !value.isEmpty else {
            try delete(account: account)
            return
        }
        let data = Data(value.utf8)
        let updateStatus = SecItemUpdate(
            baseQuery(account: account) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecItemNotFound {
            var item = baseQuery(account: account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw SecretStoreError.keychain(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw SecretStoreError.keychain(updateStatus)
        }
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychain(status)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// Process-memory store for tests and previews. Never touches the Keychain.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public func read(account: String) throws -> String? {
        lock.withLock { values[account] }
    }

    public func write(_ value: String, account: String) throws {
        lock.withLock {
            if value.isEmpty {
                values[account] = nil
            } else {
                values[account] = value
            }
        }
    }

    public func delete(account: String) throws {
        lock.withLock { values[account] = nil }
    }
}

/// Serves reads from memory and skips writes whose value is already stored,
/// so a Settings save on every keystroke and every engine rebuild does not
/// touch the Keychain. A failed write is not cached and is thrown.
///
/// A failed read is remembered: asking again would show the Keychain prompt
/// again on every Settings redraw. Until a value is written, such an account
/// also refuses an empty write, because Settings then shows an empty field
/// for a key that exists, and saving that field would delete it.
public final class CachedSecretStore: SecretStore, @unchecked Sendable {
    private let base: SecretStore
    private let lock = NSLock()
    /// `.some(nil)` records a known-absent account.
    private var cache: [String: String?] = [:]
    private var readFailures: [String: Error] = [:]

    public init(_ base: SecretStore) {
        self.base = base
    }

    public func read(account: String) throws -> String? {
        try lock.withLock {
            if let cached = cache[account] { return cached }
            if let failure = readFailures[account] { throw failure }
            do {
                let value = try base.read(account: account)
                cache[account] = .some(value)
                return value
            } catch {
                readFailures[account] = error
                throw error
            }
        }
    }

    public func write(_ value: String, account: String) throws {
        let stored: String? = value.isEmpty ? nil : value
        try lock.withLock {
            if cache[account] == .some(stored) { return }
            if stored == nil, let failure = readFailures[account] { throw failure }
            try base.write(value, account: account)
            cache[account] = .some(stored)
            readFailures[account] = nil
        }
    }

    public func delete(account: String) throws {
        try lock.withLock {
            try base.delete(account: account)
            cache[account] = .some(nil)
            readFailures[account] = nil
        }
    }
}

/// Moves provider secrets from UserDefaults into the secret store. Each
/// account is named after its legacy UserDefaults key.
public enum SecretMigration {
    public static let accounts = [
        "stt_api_key",
        "gemini_api_key",
        "deepgram_api_key",
        "cloudflare_api_token",
        "assemblyai_api_key",
        "speechmatics_api_key",
        "revai_api_key",
        "elevenlabs_api_key",
    ]

    /// Copies each legacy value into `secrets`, reads it back, and removes
    /// the UserDefaults copy only when the read-back matches. A value the
    /// store already holds wins over the legacy one. Safe to run repeatedly.
    /// Returns the failures by account; their UserDefaults values stay in use.
    @discardableResult
    public static func run(defaults: UserDefaults, secrets: SecretStore) -> [String: Error] {
        var failures: [String: Error] = [:]
        for account in accounts {
            guard let legacy = defaults.string(forKey: account) else { continue }
            if legacy.isEmpty {
                defaults.removeObject(forKey: account)
                continue
            }
            do {
                if let stored = try secrets.read(account: account), !stored.isEmpty {
                    defaults.removeObject(forKey: account)
                    continue
                }
                try secrets.write(legacy, account: account)
                guard try secrets.read(account: account) == legacy else {
                    throw SecretStoreError.readBackMismatch
                }
                defaults.removeObject(forKey: account)
            } catch {
                failures[account] = error
            }
        }
        return failures
    }
}
