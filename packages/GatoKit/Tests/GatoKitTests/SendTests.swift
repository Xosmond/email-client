import Foundation
import Testing
@testable import GatoKit

@Suite("Envío")
struct SendTests {
    static func make(kind: AccountKind = .imap) throws -> (MailStore, Account, FakeTransport, FakeSubmitter, MailEngine) {
        let store = try MailStore.inMemory()
        let account = Account.make(kind: kind, label: "Dominio", email: "yo@midominio.mx", colorHex: "#16A34A",
                                   imapHost: "mail.midominio.mx")
        try store.save(account)
        let secrets = InMemorySecretStore()
        try secrets.set("pw", for: SecretKey.account(account.id))
        let t = FakeTransport()
        let s = FakeSubmitter()
        let engine = MailEngine(store: store, secrets: secrets, factory: FakeTransportFactory(transport: t), submitters: s,
                                credentials: CredentialProvider(secrets: secrets, outlook: nil))
        return (store, account, t, s, engine)
    }

    static func waitFor(_ cond: @Sendable () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await cond() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out")
    }

    @Test func replySendsMarksAnsweredAndFilesCopy() async throws {
        let (store, account, t, s, engine) = try Self.make()
        _ = await t.add("Contrato")
        try await engine.engine(for: account).syncAll()
        let original = try #require(try store.summaries().first?.message)

        let seed = ReplyComposer.seed(.reply, original: original, body: nil, ownAddresses: [account.email])
        let m = OutgoingMessage(from: MailAddress(name: "Yo", address: account.email), to: seed.to,
                                bcc: [MailAddress(name: nil, address: "oculto@z.com")],
                                subject: seed.subject, text: "Va.\n" + seed.body,
                                inReplyTo: seed.inReplyTo, references: seed.references)
        try await engine.send(m, accountID: account.id, originalMessageID: original.id, sentCopyDelay: .zero)

        let sent = try #require(await s.sent.first)
        #expect(sent.from == "yo@midominio.mx")
        #expect(sent.to == ["ana@x.com", "oculto@z.com"])
        let rawText = String(decoding: sent.raw, as: UTF8.self)
        #expect(!rawText.contains("oculto@z.com"))
        #expect(rawText.contains("In-Reply-To: <contrato@x>"))

        try await Self.waitFor { await !t.appended.isEmpty }
        let copy = try #require(await t.appended.first)
        #expect(copy.path == "Sent")
        #expect(copy.flags == .seen)
        #expect(String(decoding: copy.raw, as: UTF8.self).contains("Bcc: oculto@z.com"))
        #expect(try store.message(id: original.id!)?.isAnswered == true)
        #expect(await t.log.contains { $0.hasPrefix("STORE +4") })
    }

    @Test func noDuplicateWhenServerFiledIt() async throws {
        let (_, account, t, _, engine) = try Self.make()
        let m = OutgoingMessage(from: MailAddress(name: nil, address: account.email),
                                to: [MailAddress(name: nil, address: "a@x.com")], subject: "s", text: "t")
        await t.fileOnServer(m.messageID)
        try await engine.send(m, accountID: account.id, sentCopyDelay: .zero)
        try await Self.waitFor { await t.log.contains("SEARCH Sent") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await t.appended.isEmpty)
    }

    @Test func gmailNeverAppends() async throws {
        let (_, account, t, s, engine) = try Self.make(kind: .gmail)
        let m = OutgoingMessage(from: MailAddress(name: nil, address: account.email),
                                to: [MailAddress(name: nil, address: "a@x.com")], subject: "s", text: "t")
        try await engine.send(m, accountID: account.id, sentCopyDelay: .zero)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await s.sent.count == 1)
        #expect(await t.appended.isEmpty)
        #expect(await !t.log.contains { $0.hasPrefix("SEARCH") })
    }

    @Test func failuresSurfaceAndNothingIsFiled() async throws {
        let (_, account, t, s, engine) = try Self.make()
        await s.setFailure(.server("550 rechazado"))
        let m = OutgoingMessage(from: MailAddress(name: nil, address: account.email),
                                to: [MailAddress(name: nil, address: "a@x.com")], subject: "s", text: "t")
        await #expect(throws: TransportError.server("550 rechazado")) {
            try await engine.send(m, accountID: account.id, sentCopyDelay: .zero)
        }
        await #expect(throws: ComposeError.noRecipients) {
            try await engine.send(OutgoingMessage(from: MailAddress(name: nil, address: account.email), to: [], subject: "", text: ""),
                                  accountID: account.id)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await t.appended.isEmpty)
    }
}

@Suite("Búsqueda en el servidor")
struct ServerSearchTests {
    @Test func hitsOutsideTheSyncWindowBecomeLocalMessages() async throws {
        let (store, account, t, _, engine) = try SendTests.make()
        for i in 1...30 { _ = await t.add(i == 3 ? "Factura antigua" : "Correo \(i)") }
        _ = await t.add("Factura archivada", to: "Archive")
        // Only the newest 5 are synced; the old invoice is not in the store yet.
        let e = try await engine.engine(for: account)
        _ = try await e.syncFolders()
        let inbox = try #require(try store.folder(accountID: account.id, role: .inbox))
        try await e.sync(folder: inbox, window: 5)
        #expect(try store.search("factura").isEmpty)

        let (ids, errors) = await engine.searchServer(SearchQuery.parse("factura"))
        #expect(errors.isEmpty)
        let found = try store.summaries(ids: ids)
        #expect(Set(found.map(\.message.subject)) == ["Factura antigua", "Factura archivada"])
        #expect(Set(found.compactMap(\.folderPath)) == ["INBOX", "Archive"])
        // Now they are ordinary local messages: local search and bodies work.
        #expect(try store.search("factura").count == 2)
        let old = try #require(found.first { $0.message.subject == "Factura antigua" })
        try await engine.loadBody(messageID: old.id)
        #expect(try store.body(messageID: old.id)?.html?.contains("Factura antigua") == true)
    }

    @Test func flagOnlyQueriesStayLocal() async throws {
        let (_, _, t, _, engine) = try SendTests.make()
        let (ids, _) = await engine.searchServer(SearchQuery.parse("es:noleido"))
        #expect(ids.isEmpty)
        #expect(await !t.log.contains { $0.hasPrefix("SEARCH-Q") })
    }
}
