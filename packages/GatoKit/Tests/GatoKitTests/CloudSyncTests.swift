import Foundation
import Testing
@testable import GatoKit

@Suite("Cloud sync")
@MainActor
struct CloudSyncTests {
    static func account(_ label: String, order: Int = 0) -> Account {
        var a = Account.make(kind: .gmail, label: label, email: "\(label.lowercased())@gmail.com", colorHex: "#0284C7")
        a.sortOrder = order
        a.createdAt = Date(timeIntervalSince1970: 1_796_170_000.75)
        return a
    }

    /// One device: its store, its CloudSync, and what the callbacks received.
    final class Device {
        let store: MailStore
        var sync: CloudSync!
        var removed: [String] = []
        var settings: [CloudSetting: String] = [:]
        var addedCalls = 0

        @MainActor init(cloud: any CloudKeyValueStore) throws {
            store = try MailStore.inMemory()
            sync = CloudSync(cloud: cloud, store: store,
                             removeAccount: { [unowned self] id in
                                 removed.append(id)
                                 try? store.deleteAccount(id: id)
                             },
                             applySetting: { [unowned self] setting, value in settings[setting] = value },
                             onAccountsAdded: { [unowned self] in addedCalls += 1 })
        }

        var accountIDs: Set<String> { Set(((try? store.accounts()) ?? []).map(\.id)) }
    }

    @Test func reconcileUploadsLocalOnlyAndSavesRemoteOnly() throws {
        let mine = Self.account("Personal")
        let theirs = Self.account("Trabajo", order: 1)
        let plan = CloudAccounts.reconcile(local: [mine], cloud: ["account.\(theirs.id)": CloudAccounts.encode(theirs)!])
        #expect(plan.upload == [mine])
        #expect(plan.save.map(\.id) == [theirs.id])
        #expect(plan.remove.isEmpty)
    }

    @Test func reconcileIgnoresSubSecondCreatedAtDifferences() {
        let a = Self.account("Personal")
        let plan = CloudAccounts.reconcile(local: [a], cloud: ["account.\(a.id)": CloudAccounts.encode(a)!])
        #expect(plan.isEmpty)
    }

    @Test func reconcileAppliesRemoteEditsAndTombstones() {
        let a = Self.account("Personal")
        var edited = a
        edited.colorHex = "#DB2777"
        let b = Self.account("Viejo")
        let plan = CloudAccounts.reconcile(local: [a, b], cloud: [
            "account.\(a.id)": CloudAccounts.encode(edited)!,
            "deleted.\(b.id)": 1_796_170_100.0,
        ])
        #expect(plan.save.map(\.colorHex) == ["#DB2777"])
        #expect(plan.remove == [b.id])
        #expect(plan.upload.isEmpty)
    }

    @Test func emptyCloudNeverDeletesLocalAccounts() {
        let a = Self.account("Personal")
        let plan = CloudAccounts.reconcile(local: [a], cloud: [:])
        #expect(plan.remove.isEmpty)
        #expect(plan.upload == [a])
    }

    @Test func undecodableEntriesAreSkipped() {
        let plan = CloudAccounts.reconcile(local: [], cloud: ["account.x": Data("{}".utf8), "account.y": "nope"])
        #expect(plan.isEmpty)
    }

    @Test func accountsAndRemovalsTravelBetweenDevices() async throws {
        let cloud = InMemoryCloudStore()
        let iphone = try Device(cloud: cloud)
        let mac = try Device(cloud: cloud)

        // The iPhone already had an account before sync existed: start() uploads it.
        let a = Self.account("Personal")
        try iphone.store.save(a)
        await iphone.sync.start(local: [:])

        // The Mac starts empty and receives it.
        await mac.sync.start(local: [:])
        #expect(mac.accountIDs == [a.id])
        #expect(mac.addedCalls == 1)

        // Added on the Mac, it reaches the iPhone.
        let b = Self.account("Trabajo", order: 1)
        try mac.store.save(b)
        mac.sync.didSave(b)
        await iphone.sync.pull()
        #expect(iphone.accountIDs == [a.id, b.id])

        // Removed on the iPhone, the Mac drops it; a second pull does nothing more.
        try iphone.store.deleteAccount(id: a.id)
        iphone.sync.didRemove(accountID: a.id)
        await mac.sync.pull()
        await mac.sync.pull()
        #expect(mac.removed == [a.id])
        #expect(mac.accountIDs == [b.id])
    }

    @Test func settingsUploadOnceThenFollowTheCloud() async throws {
        let cloud = InMemoryCloudStore()
        let iphone = try Device(cloud: cloud)
        await iphone.sync.start(local: [.senderName: "Jordano", .previewMode: "full"])

        let mac = try Device(cloud: cloud)
        await mac.sync.start(local: [.previewMode: "minimal"]) // the cloud's value wins
        #expect(mac.settings[.senderName] == "Jordano")
        #expect(mac.settings[.previewMode] == "full")

        mac.sync.didChange(.senderName, to: "J. Moscoso")
        await iphone.sync.pull()
        #expect(iphone.settings[.senderName] == "J. Moscoso")
    }
}
