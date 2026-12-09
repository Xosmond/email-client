import Foundation

// Syncs the account list (no secrets) and the preferences between the user's devices through
// iCloud's key-value store. Secrets travel separately, through iCloud Keychain (KeychainStore).
// Mail state needs neither: it lives on the IMAP server.
//
// Layout of the store (1 MB / 1024 keys max; a few KB used):
//   account.<id>   JSON of the Account: added or changed on some device
//   deleted.<id>   seconds since 1970 when it was removed: a tombstone, so a device that was
//                  offline removes it too instead of uploading it again
//   setting.<name> a preference (string)
//
// Removals are only ever applied from tombstones, never from a missing key: if the store comes
// back empty (another iCloud account, a reset) local accounts are uploaded, not deleted.

/// The subset of NSUbiquitousKeyValueStore that CloudSync uses (an in-memory one in tests).
public protocol CloudKeyValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    func string(forKey key: String) -> String?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
    var dictionaryRepresentation: [String: Any] { get }
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: CloudKeyValueStore {}

public final class InMemoryCloudStore: CloudKeyValueStore {
    public private(set) var values: [String: Any] = [:]
    public init() {}
    public func data(forKey key: String) -> Data? { values[key] as? Data }
    public func string(forKey key: String) -> String? { values[key] as? String }
    public func set(_ value: Any?, forKey key: String) { values[key] = value }
    public func removeObject(forKey key: String) { values[key] = nil }
    public var dictionaryRepresentation: [String: Any] { values }
    public func synchronize() -> Bool { true }
}

/// Preferences shared between devices.
public enum CloudSetting: String, CaseIterable, Sendable {
    case previewMode, senderName
    /// "1" / "0": load remote images automatically (except in spam).
    case remoteImages
    var key: String { "setting.\(rawValue)" }
}

/// What to do so that local accounts and the cloud agree.
public struct CloudAccountPlan: Equatable, Sendable {
    /// Local accounts the cloud does not know yet.
    public var upload: [Account] = []
    /// Accounts added or changed on another device.
    public var save: [Account] = []
    /// Accounts removed on another device.
    public var remove: [String] = []
    public var isEmpty: Bool { upload.isEmpty && save.isEmpty && remove.isEmpty }
}

public enum CloudAccounts {
    static let accountPrefix = "account."
    static let tombstonePrefix = "deleted."

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = .sortedKeys
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    /// createdAt in whole seconds: SQLite and JSON round it differently, and only ordering uses it.
    static func normalized(_ a: Account) -> Account {
        var a = a
        a.createdAt = Date(timeIntervalSince1970: a.createdAt.timeIntervalSince1970.rounded(.down))
        return a
    }

    public static func encode(_ a: Account) -> Data? { try? encoder.encode(normalized(a)) }

    /// Accounts and tombstones currently in the store. Undecodable entries (a newer app version's
    /// format) are skipped, not deleted.
    public static func read(_ values: [String: Any]) -> (accounts: [String: Account], removed: Set<String>) {
        var accounts: [String: Account] = [:]
        var removed = Set<String>()
        for (key, value) in values {
            if key.hasPrefix(accountPrefix), let data = value as? Data,
               let a = try? decoder.decode(Account.self, from: data), a.id == String(key.dropFirst(accountPrefix.count)) {
                accounts[a.id] = a
            } else if key.hasPrefix(tombstonePrefix) {
                removed.insert(String(key.dropFirst(tombstonePrefix.count)))
            }
        }
        return (accounts, removed)
    }

    public static func reconcile(local: [Account], cloud values: [String: Any]) -> CloudAccountPlan {
        let (cloud, removed) = read(values)
        var plan = CloudAccountPlan()
        let localIDs = Set(local.map(\.id))
        for a in local {
            if removed.contains(a.id) {
                plan.remove.append(a.id)
            } else if let remote = cloud[a.id] {
                if remote != normalized(a) { plan.save.append(remote) }
            } else {
                plan.upload.append(a)
            }
        }
        for (id, remote) in cloud where !localIDs.contains(id) && !removed.contains(id) {
            plan.save.append(remote)
        }
        plan.save.sort { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
        return plan
    }
}

/// Keeps accounts and preferences in step with iCloud. Call `start()` once at launch (live mode),
/// and the `did…` methods when the user changes something on this device.
@MainActor
public final class CloudSync {
    public typealias RemoveAccount = @MainActor (String) async -> Void
    public typealias ApplySetting = @MainActor (CloudSetting, String) -> Void

    private let cloud: any CloudKeyValueStore
    private let store: MailStore
    private let removeAccount: RemoveAccount
    private let applySetting: ApplySetting
    private let onAccountsAdded: @MainActor () -> Void
    private var observer: (any NSObjectProtocol)?

    /// - Parameters:
    ///   - removeAccount: drop an account removed on another device (stop its engine, delete the
    ///     cache). Its Keychain secret was already removed by that device through iCloud Keychain.
    ///   - applySetting: the cloud's value of a preference; called on every pull, so it should
    ///     ignore values equal to the current one.
    ///   - onAccountsAdded: accounts arrived from another device (start syncing them).
    public init(cloud: any CloudKeyValueStore = NSUbiquitousKeyValueStore.default, store: MailStore,
                removeAccount: @escaping RemoveAccount, applySetting: @escaping ApplySetting,
                onAccountsAdded: @escaping @MainActor () -> Void) {
        self.cloud = cloud
        self.store = store
        self.removeAccount = removeAccount
        self.applySetting = applySetting
        self.onAccountsAdded = onAccountsAdded
    }

    /// Pulls what the cloud has, pushes what it lacks, and listens for other devices.
    /// `local` gives this device's current preferences, uploaded when the cloud has none.
    public func start(local settings: [CloudSetting: String]) async {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: cloud as? NSUbiquitousKeyValueStore, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.pull() }
                }
            }
        }
        cloud.synchronize()
        for setting in CloudSetting.allCases where cloud.string(forKey: setting.key) == nil {
            if let value = settings[setting] { cloud.set(value, forKey: setting.key) }
        }
        await pull()
    }

    /// Applies the cloud's accounts and preferences locally and uploads local-only accounts.
    public func pull() async {
        let local = (try? store.accounts()) ?? []
        let plan = CloudAccounts.reconcile(local: local, cloud: cloud.dictionaryRepresentation)
        for a in plan.upload { write(a) }
        for id in plan.remove { await removeAccount(id) }
        var added = false
        for a in plan.save {
            added = added || !local.contains { $0.id == a.id }
            try? store.save(a)
        }
        if added { onAccountsAdded() }
        for setting in CloudSetting.allCases {
            if let remote = cloud.string(forKey: setting.key) { applySetting(setting, remote) }
        }
    }

    /// An account was added (or edited) on this device.
    public func didSave(_ account: Account) {
        write(account)
    }

    /// An account was removed on this device.
    public func didRemove(accountID: String) {
        cloud.removeObject(forKey: CloudAccounts.accountPrefix + accountID)
        cloud.set(Date().timeIntervalSince1970, forKey: CloudAccounts.tombstonePrefix + accountID)
    }

    /// A preference changed on this device. Writes only real changes, so two devices applying
    /// each other's value do not bounce it back and forth.
    public func didChange(_ setting: CloudSetting, to value: String) {
        guard cloud.string(forKey: setting.key) != value else { return }
        cloud.set(value, forKey: setting.key)
    }

    private func write(_ account: Account) {
        guard let data = CloudAccounts.encode(account) else { return }
        let key = CloudAccounts.accountPrefix + account.id
        if cloud.data(forKey: key) != data { cloud.set(data, forKey: key) }
        cloud.removeObject(forKey: CloudAccounts.tombstonePrefix + account.id)
    }
}
