import Foundation
import Synchronization
import Testing
@testable import GatoKit

/// Opening a message fast: fewer round trips, and bodies prefetched in the background.
@Suite("Body loading and prefetch")
struct BodyLoadingTests {
    /// Lets a test turn prefetch on and off (Low Data Mode) after the engine exists.
    final class Switch: Sendable {
        let on = Mutex(true)
        var isOn: Bool { on.withLock { $0 } }
        func set(_ value: Bool) { on.withLock { $0 = value } }
    }

    static func make(_ configure: (inout SyncTuning) -> Void = { _ in }) throws -> (MailStore, FakeTransport, AccountSyncEngine) {
        let store = try MailStore.inMemory()
        let account = Account.make(kind: .imap, label: "Dominio", email: "yo@midominio.mx", colorHex: "#16A34A",
                                   imapHost: "mail.midominio.mx")
        try store.save(account)
        let t = FakeTransport()
        var tuning = SyncTuning()
        configure(&tuning)
        return (store, t, AccountSyncEngine(account: account, store: store, transport: t, tuning: tuning))
    }

    /// Fake headers are dated late November 2026; "now" a day later keeps them recent.
    static let now = Date(timeIntervalSince1970: 1_796_000_000 + 86_400)

    static func bodies(_ store: MailStore) throws -> Int {
        try store.summaries(filter: .all).filter { try store.body(messageID: $0.id) != nil }.count
    }

    @Test func openingUsesTheSizeFromTheHeaderSync() async throws {
        let (store, t, engine) = try Self.make()
        _ = await t.add("Hola")
        try await engine.syncAll()
        let summary = try #require(try store.summaries().first)
        #expect(summary.message.size > 0)
        try await engine.loadBody(messageID: summary.id)
        let fetch = try #require(await t.rawFetches.last)
        #expect(fetch.knownSize == Int(summary.message.size))
        #expect(try store.body(messageID: summary.id)?.html?.contains("Cuerpo de Hola") == true)
    }

    @Test func inboxSyncPrefetchesBodiesWithoutMarkingRead() async throws {
        let (store, t, engine) = try Self.make { $0.prefetchCount = 50; $0.prefetchDays = 100_000 }
        for s in ["Uno", "Dos", "Tres"] { _ = await t.add(s) }
        try await engine.syncAll()
        // The prefetch runs in the background after the inbox sync.
        for _ in 0..<200 where try Self.bodies(store) < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try Self.bodies(store) == 3)
        #expect(await t.bulkFetches.count == 1)              // one UID FETCH for the batch
        #expect(await t.log.allSatisfy { !$0.hasPrefix("STORE") })
        #expect(try store.unreadCount() == 3)                 // BODY.PEEK: still unread
    }

    @Test func prefetchHonoursLimitsAndBatches() async throws {
        let allowed = Switch()
        allowed.set(false)
        // A 1-day window: the background run that syncAll schedules (dated today) finds nothing,
        // so only the calls below, dated `now`, download.
        let (store, t, engine) = try Self.make {
            $0.prefetchCount = 4
            $0.prefetchDays = 1
            $0.prefetchBatchCount = 2
            $0.prefetchAllowed = { allowed.isOn }
        }
        for i in 1...5 { _ = await t.add("Correo \(i)") }
        try await engine.syncAll()

        #expect(await engine.prefetchBodies(now: Self.now) == 0)   // Low Data Mode
        allowed.set(true)
        #expect(await engine.prefetchBodies(now: Self.now.addingTimeInterval(400 * 86_400)) == 0) // too old

        #expect(await engine.prefetchBodies(now: Self.now) == 4)   // the newest 4, in 2 batches
        #expect(await t.bulkFetches.map(\.count) == [2, 2])
        #expect(await t.bulkFetches.flatMap { $0 }.sorted() == [2, 3, 4, 5])
        #expect(await engine.prefetchBodies(now: Self.now) == 1)   // only the one left
        #expect(await engine.prefetchBodies(now: Self.now) == 0)
        #expect(try Self.bodies(store) == 5)
    }

    @Test func prefetchSkipsLargeMessages() async throws {
        let (store, t, engine) = try Self.make { $0.prefetchCount = 10; $0.prefetchMaxMessageBytes = 10 }
        _ = await t.add("Grande")
        try await engine.syncInbox()
        #expect(await engine.prefetchBodies(now: Self.now) == 0)
        #expect(try Self.bodies(store) == 0)
        let id = try #require(try store.summaries().first?.id)
        try await engine.loadBody(messageID: id)              // still opens on demand
        #expect(try store.body(messageID: id) != nil)
    }
}
