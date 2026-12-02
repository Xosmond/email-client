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
public struct KeychainStore: SecretStore {
    public static let service = "dev.moscoso.gato"

    /// `<TeamID>.dev.moscoso.gato.shared`. Read from the `GatoKeychainAccessGroup` Info.plist key,
    /// which the build fills from `$(AppIdentifierPrefix)`. Nil in unsigned builds.
    public let accessGroup: String?

    public init(accessGroup: String? = KeychainStore.defaultAccessGroup) {
        self.accessGroup = accessGroup
    }

    public static var defaultAccessGroup: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "GatoKeychainAccessGroup") as? String,
              let prefix = value.split(separator: ".").first,
              // Signed builds resolve $(AppIdentifierPrefix) to "<10-char Team ID>."; unsigned ones to "".
              prefix.count == 10, prefix.allSatisfy({ $0.isUppercase || $0.isNumber }) else { return nil }
        return value
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    public func data(for key: String) throws -> Data? {
        var q = baseQuery(key)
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
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery(key) as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(key)
            add.merge(attrs) { $1 }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError.status(status)
        }
    }

    public func remove(_ key: String) throws {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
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
