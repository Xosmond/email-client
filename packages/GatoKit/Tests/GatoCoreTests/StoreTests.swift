import Foundation
import GRDB
import Testing
@testable import GatoCore

@Suite("Store")
struct StoreTests {
    static func header(uid: Int64, subject: String, gm: Int64? = nil, mid: String? = nil, flags: MessageFlags = [],
                       refs: [String] = [], date: Date = Date()) -> IncomingHeader {
        IncomingHeader(uid: uid, message: MailMessage(accountID: "", gmMsgid: gm, messageIDHeader: mid,
                                                      inReplyTo: refs.last, subject: subject,
                                                      from: MailAddress(name: "Ana Ruiz", address: "ana@x.com"),
                                                      date: date, preview: "Reservé en el lugar", flags: flags),
                       references: refs)
    }

    static func setup(kind: AccountKind = .gmail) throws -> (MailStore, Account, Folder, Folder) {
        let store = try MailStore.inMemory()
        var account = Account.make(kind: kind, label: "Personal", email: "yo@gmail.com", colorHex: "#0284C7")
        account.createdAt = Date(timeIntervalSince1970: 1_796_170_000) // whole seconds survive the round trip
        try store.save(account)
        let folders = try store.upsertFolders(accountID: account.id, [
            Folder(accountID: account.id, path: "INBOX", role: .inbox),
            Folder(accountID: account.id, path: "[Gmail]/All Mail", role: .all),
            Folder(accountID: account.id, path: "[Gmail]/Trash", role: .trash),
        ])
        let inbox = folders.first { $0.role == .inbox }!
        let all = folders.first { $0.role == .all }!
        return (store, account, inbox, all)
    }

    @Test func snakeCaseColumnsRoundTrip() throws {
        let (store, account, inbox, _) = try Self.setup()
        #expect(try store.accounts() == [account])
        try store.updateCheckpoint(folderID: inbox.id!, uidValidity: 7, uidNext: 100, highestModseq: 55, lastSeenUID: 99)
        let f = try #require(try store.folder(accountID: account.id, role: .inbox))
        #expect(f.uidValidity == 7 && f.highestModseq == 55 && f.lastSeenUID == 99)
    }

    @Test func gmailDedupeAcrossLabels() throws {
        let (store, _, inbox, all) = try Self.setup()
        try store.upsertHeaders([Self.header(uid: 10, subject: "Cena del sábado", gm: 777)], in: inbox)
        try store.upsertHeaders([Self.header(uid: 5000, subject: "Cena del sábado", gm: 777, flags: [.seen])], in: all)
        let count = try store.writer.read { db in try MailMessage.fetchCount(db) }
        #expect(count == 1)
        let locs = try store.writer.read { db in try MessageLocation.fetchAll(db) }
        #expect(Set(locs.map(\.uid)) == [10, 5000])
        let inboxList = try store.summaries(mailbox: .inbox)
        #expect(inboxList.count == 1)
        #expect(inboxList[0].message.isRead) // flags from the latest fetch
        #expect(inboxList[0].uid == 10)
    }

    @Test func filtersAndSearch() throws {
        let (store, _, inbox, _) = try Self.setup()
        let now = Date()
        try store.upsertHeaders([
            Self.header(uid: 1, subject: "Revisión del contrato Q1", mid: "a@x", date: now),
            Self.header(uid: 2, subject: "Vacaciones de diciembre", mid: "b@x", flags: [.seen, .flagged],
                        date: now.addingTimeInterval(-3 * 86400)),
        ], in: inbox)
        #expect(try store.summaries(filter: .unread).map(\.message.subject) == ["Revisión del contrato Q1"])
        #expect(try store.summaries(filter: .starred).map(\.message.subject) == ["Vacaciones de diciembre"])
        #expect(try store.summaries(filter: .today, now: now).count == 1)
        #expect(try store.summaries(filter: .all).count == 2)
        #expect(try store.unreadCount() == 1)
        // FTS with diacritics folded and prefix matching.
        #expect(try store.search("revision contr").map(\.message.subject) == ["Revisión del contrato Q1"])
        #expect(try store.search("ana").count == 2)
        #expect(try store.search("\"; DROP TABLE messages; --").isEmpty)
    }

    @Test func threadingAcrossMessages() throws {
        let (store, _, inbox, _) = try Self.setup(kind: .imap)
        try store.upsertHeaders([Self.header(uid: 1, subject: "Hola", mid: "root@x")], in: inbox)
        try store.upsertHeaders([Self.header(uid: 2, subject: "Re: Hola", mid: "r1@x", refs: ["root@x"])], in: inbox)
        let threads = try store.summaries(filter: .all).map(\.message.threadID)
        #expect(Set(threads) == ["mid:root@x"])
    }

    @Test func uidValidityResetAndExpunge() throws {
        let (store, _, inbox, _) = try Self.setup()
        try store.upsertHeaders([Self.header(uid: 1, subject: "a"), Self.header(uid: 2, subject: "b")], in: inbox)
        try store.removeUIDs([2], in: inbox)
        #expect(try store.summaries(filter: .all).map(\.message.subject) == ["a"])
        try store.resetFolder(folderID: inbox.id!, newUIDValidity: 99)
        #expect(try store.summaries(filter: .all).isEmpty)
        #expect(try store.folder(accountID: inbox.accountID, role: .inbox)?.uidValidity == 99)
    }

    @Test func archiveAppliesLocallyAndQueues() throws {
        let (store, account, inbox, _) = try Self.setup()
        try store.updateCheckpoint(folderID: inbox.id!, uidValidity: 3, uidNext: nil, highestModseq: nil, lastSeenUID: nil)
        let inboxNow = try #require(try store.folder(accountID: account.id, role: .inbox))
        try store.upsertHeaders([Self.header(uid: 41, subject: "Minuta", gm: 1)], in: inboxNow)
        let id = try #require(try store.summaries().first?.message.id)

        let queued = try store.apply(.archive, messageIDs: [id])
        #expect(try store.summaries(mailbox: .inbox).isEmpty)        // gone from the inbox instantly
        #expect(try store.summaries(mailbox: .archive).count == 1)   // now in All Mail (uid pending)
        #expect(queued.count == 1)
        #expect(queued[0].sourceFolderPath == "INBOX")
        #expect(queued[0].targetFolderPath == "[Gmail]/All Mail")
        #expect(queued[0].uids == [41])
        #expect(queued[0].uidValidity == 3)

        // A sync before the queue drains must not resurrect it in the inbox.
        try store.upsertHeaders([Self.header(uid: 41, subject: "Minuta", gm: 1)], in: inboxNow)
        #expect(try store.summaries(mailbox: .inbox).isEmpty)

        // Retry bookkeeping.
        let actionID = try #require(queued[0].id)
        try store.failAction(id: actionID, error: "timeout", now: Date())
        #expect(try store.dueActions(now: Date()).isEmpty)
        #expect(try store.dueActions(now: Date().addingTimeInterval(60)).count == 1)
        try store.completeAction(id: actionID)
        #expect(try store.pendingActionCount() == 0)
    }

    @Test func markReadIsNotRevertedByStaleSync() throws {
        let (store, _, inbox, _) = try Self.setup()
        try store.upsertHeaders([Self.header(uid: 7, subject: "x")], in: inbox)
        let id = try #require(try store.summaries().first?.message.id)
        try store.apply(.markRead, messageIDs: [id])
        try store.applyFlags([7: []], in: inbox) // server still says unread
        #expect(try store.message(id: id)?.isRead == true)
    }

    @Test func routeLookupAndBodies() throws {
        let (store, account, inbox, _) = try Self.setup()
        try store.updateCheckpoint(folderID: inbox.id!, uidValidity: 1, uidNext: nil, highestModseq: nil, lastSeenUID: nil)
        try store.upsertHeaders([Self.header(uid: 48213, subject: "Factura de noviembre")], in: inbox)
        let route = NotificationRoute(accountID: account.id, mailbox: "INBOX", uid: 48213, uidValidity: 1)
        let summary = try #require(try store.message(for: route))
        #expect(summary.message.subject == "Factura de noviembre")
        #expect(try store.message(for: NotificationRoute(accountID: account.id, mailbox: "INBOX", uid: 48213, uidValidity: 2)) == nil)

        let url = try #require(Bundle.module.url(forResource: "Fixtures/multipart-alternative-inline-attachment.eml", withExtension: nil))
        let parsed = try MIMEParser.parse(Data(contentsOf: url))
        try store.saveBody(messageID: summary.id, parsed: parsed, rawSize: 1918)
        #expect(try store.body(messageID: summary.id)?.html?.contains("cid:logo@gato") == true)
        #expect(try store.inlinePart(messageID: summary.id, contentID: "<LOGO@gato>")?.mimeType == "image/png")
        #expect(try store.inlinePart(messageID: summary.id + 1, contentID: "logo@gato") == nil)
        #expect(try store.attachments(messageID: summary.id).count == 2)
        #expect(try store.search("clausula").count == 1) // body indexed
    }

    @Test func senderPrefs() throws {
        let store = try MailStore.inMemory()
        #expect(try store.allowsRemoteImages(from: "News@x.com") == false)
        try store.setAllowsRemoteImages(true, from: "News@x.com")
        #expect(try store.allowsRemoteImages(from: "news@x.com"))
    }

    @Test func secretStore() throws {
        let s = InMemorySecretStore()
        #expect(s.relayConfiguration() == nil)
        let link = try PairingLink(parsing: "gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        try s.saveRelay(link)
        #expect(s.relayConfiguration() == RelayConfiguration(link: link))
        #expect(SecretKey.account("ABC") == "gato.account.abc")
    }
}
