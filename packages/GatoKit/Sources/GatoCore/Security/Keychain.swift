import Foundation
import Security
import Synchronization

/// Keys of the secrets Gato keeps in the shared Keychain.
public enum SecretKey {
    /// App password, IMAP password or Outlook refresh token of an account.
    public static func account(_ id: String) -> String { "gato.account.\(id.lowercased())" }
    /// Relay pre-shared key, 32 raw bytes.
    public static let relayPSK = "gato.relay.psk"
    /// Relay base URL, UTF-8.
    public static let relayURL = "gato.relay.url"
}

public enum KeychainError: Error, Equatable {
    case status(OSStatus)
}

public protocol SecretStore: Sendable {
    func data(for key: String) throws -> Data?
    func set(_ data: Data, for key: String) throws
    func remove(_ key: String) throws
}

extension SecretStore {
    public func string(for key: String) throws -> String? {
        try data(for: key).flatMap { String(data: $0, encoding: .utf8) }
    }

    public func set(_ string: String, for key: String) throws {
        try set(Data(string.utf8), for: key)
    }

    /// The relay pairing, if both the URL and the PSK are stored.
    public func relayConfiguration() -> RelayConfiguration? {
        guard let urlString = try? string(for: SecretKey.relayURL), let url = URL(string: urlString),
              let psk = try? data(for: SecretKey.relayPSK), psk.count == 32 else { return nil }
        return RelayConfiguration(baseURL: url, psk: psk)
    }

    public func saveRelay(_ link: PairingLink) throws {
        try set(link.psk, for: SecretKey.relayPSK)
        try set(link.relayURL.absoluteString, for: SecretKey.relayURL)
    }

    public func forgetRelay() throws {
        try remove(SecretKey.relayPSK)
        try remove(SecretKey.relayURL)
    }
}

/// Generic-password items, accessible after first unlock (so the notification extension can
/// read them while the device is locked), shared through the Keychain access group.
///
/// With `synchronizable` (the default) items are written to iCloud Keychain, end-to-end
/// encrypted by Apple, so the iPhone and the Mac share account secrets and the relay pairing.
/// If iCloud Keychain is off they simply stay on the device. Reads and deletes match both
/// synchronizable and device-only items, so secrets saved before sync existed keep working
/// until `migrateToSynchronizable()` moves them.
public struct KeychainStore: SecretStore {
    public static let service = "dev.moscoso.gato"

    /// `<TeamID>.dev.moscoso.gato.shared`. Read from the `GatoKeychainAccessGroup` Info.plist key,
    /// which the build fills from `$(AppIdentifierPrefix)`. Nil in unsigned builds.
    public let accessGroup: String?
    public let synchronizable: Bool

    public init(accessGroup: String? = KeychainStore.defaultAccessGroup, synchronizable: Bool = true) {
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
    }

    public static var defaultAccessGroup: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "GatoKeychainAccessGroup") as? String,
              let prefix = value.split(separator: ".").first,
              // Signed builds resolve $(AppIdentifierPrefix) to "<10-char Team ID>."; unsigned ones to "".
              prefix.count == 10, prefix.allSatisfy({ $0.isUppercase || $0.isNumber }) else { return nil }
        return value
    }

    /// `sync`: true / false matches only that kind of item; nil matches both.
    private func baseQuery(_ key: String?, sync: Bool?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: sync.map { $0 as Any } ?? kSecAttrSynchronizableAny,
        ]
        if let key { q[kSecAttrAccount as String] = key }
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    private var accessibility: CFString {
        // Synchronizable items cannot be ThisDeviceOnly.
        synchronizable ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    public func data(for key: String) throws -> Data? {
        // Prefer the item of the kind this store writes, then any other.
        if let found = try copyData(baseQuery(key, sync: synchronizable)) { return found }
        return try copyData(baseQuery(key, sync: !synchronizable))
    }

    private func copyData(_ query: [String: Any]) throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        return out as? Data
    }

    public func set(_ data: Data, for key: String) throws {
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility,
        ]
        let query = baseQuery(key, sync: synchronizable)
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attrs) { $1 }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError.status(status)
        }
        // Drop a stale copy of the other kind so reads cannot return an old value.
        let stale = SecItemDelete(baseQuery(key, sync: !synchronizable) as CFDictionary)
        guard stale == errSecSuccess || stale == errSecItemNotFound else { throw KeychainError.status(stale) }
    }

    public func remove(_ key: String) throws {
        let status = SecItemDelete(baseQuery(key, sync: nil) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }

    /// Rewrites every device-only item of this service as synchronizable. Idempotent and cheap
    /// once done (the first query finds nothing). An item is deleted only after its synchronizable
    /// copy was written, so a failure leaves the secret where it was. Returns how many moved.
    @discardableResult
    public func migrateToSynchronizable() throws -> Int {
        guard synchronizable else { return 0 }
        var q = baseQuery(nil, sync: false)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        let keys = ((out as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        var moved = 0
        for key in keys {
            // If another device already synced a newer value, keep it and drop the local copy.
            let local = try copyData(baseQuery(key, sync: false))
            if try copyData(baseQuery(key, sync: true)) == nil, let local {
                try set(local, for: key) // writes the synchronizable copy, then deletes the local one
            } else {
                let s = SecItemDelete(baseQuery(key, sync: false) as CFDictionary)
                guard s == errSecSuccess || s == errSecItemNotFound else { throw KeychainError.status(s) }
            }
            moved += 1
        }
        return moved
    }
}

/// For tests and sample mode.
public final class InMemorySecretStore: SecretStore {
    private let storage = Mutex<[String: Data]>([:])
    public init() {}
    public func data(for key: String) throws -> Data? { storage.withLock { $0[key] } }
    public func set(_ data: Data, for key: String) throws { storage.withLock { $0[key] = data } }
    public func remove(_ key: String) throws { _ = storage.withLock { $0.removeValue(forKey: key) } }
}

/// The App Group container shared by the app and the notification extension.
public enum SharedContainer {
    public static let appGroup = "group.dev.moscoso.gato"

    /// Falls back to Application Support when the App Group is unavailable (unsigned builds).
    public static var directory: URL {
        let fm = FileManager.default
        let base = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Gato")
        let dir = base.appendingPathComponent("Database", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var databaseURL: URL { directory.appendingPathComponent("gato.sqlite") }

    public static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }
}
