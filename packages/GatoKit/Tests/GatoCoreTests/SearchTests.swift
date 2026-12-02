import Foundation
import Testing
@testable import GatoCore

@Suite("Búsqueda")
struct SearchTests {
    let now = ISO8601DateFormatter().date(from: "2026-12-02T18:00:00Z")!
    var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Mexico_City")!
        return c
    }

    @Test func parsesOperatorsInSpanishAndEnglish() {
        let q = SearchQuery.parse(#"contrato de:marco para:"Ana Pérez" asunto:revisión tiene:adjunto es:noleido es:destacado despues:2026-11-01 before:1/12/2026 cuenta:Trabajo "cláusula 7""#,
                                  now: now, calendar: cal)
        #expect(q.terms == ["contrato", "cláusula 7"])
        #expect(q.from == ["marco"])
        #expect(q.to == ["Ana Pérez"])
        #expect(q.subject == ["revisión"])
        #expect(q.hasAttachment)
        #expect(q.isUnread == true)
        #expect(q.isStarred)
        #expect(q.after == cal.date(from: DateComponents(year: 2026, month: 11, day: 1)))
        #expect(q.before == cal.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        #expect(q.account == "Trabajo")
        #expect(SearchQuery.parse("FROM:x IS:UNREAD has:attachment").from == ["x"])
        #expect(SearchQuery.parse("Después:hoy", now: now, calendar: cal).after == cal.startOfDay(for: now))
    }

    @Test func nonOperatorsStayText() {
        #expect(SearchQuery.parse("re: hola").terms == ["re:", "hola"])
        #expect(SearchQuery.parse("https://x.com/a").terms == ["https://x.com/a"])
        #expect(SearchQuery.parse("antes:mañana").terms == ["antes:mañana"])
        #expect(SearchQuery.parse("   ").isEmpty)
        #expect(!SearchQuery.parse("es:noleido").hasServerCriteria)
    }

    func seeded() throws -> (MailStore, Account, Account) {
        let store = try MailStore.inMemory()
        let personal = Account.make(kind: .gmail, label: "Personal", email: "yo@gmail.com", colorHex: "#0284C7")
        let trabajo = Account.make(kind: .outlook, label: "Trabajo", email: "yo@empresa.com", colorHex: "#EA580C")
        try store.save(personal)
        try store.save(trabajo)
        func inbox(_ a: Account) throws -> Folder {
            try store.upsertFolders(accountID: a.id, [Folder(accountID: a.id, path: "INBOX", role: .inbox),
                                                      Folder(accountID: a.id, path: "Trash", role: .trash)]).first { $0.role == .inbox }!
        }
        let d = { (day: Int) in self.cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: 10))! }
        try store.upsertHeaders([
            IncomingHeader(uid: 1, message: MailMessage(accountID: trabajo.id, messageIDHeader: "1@x", subject: "Revisión del contrato Q1",
                                                        from: MailAddress(name: "Marco Díaz", address: "marco@empresa.com"),
                                                        to: [MailAddress(name: "Yo", address: "yo@empresa.com")],
                                                        cc: [MailAddress(name: "Ana Pérez", address: "ana@empresa.com")],
                                                        date: d(28), preview: "Cláusula 7 y penalización", hasAttachments: true),
                           references: []),
            IncomingHeader(uid: 2, message: MailMessage(accountID: trabajo.id, messageIDHeader: "2@x", subject: "Vacaciones 50% off",
                                                        from: MailAddress(name: "Laura", address: "laura@empresa.com"),
                                                        date: d(10), preview: "del 22 al 3", flags: [.seen, .flagged]),
                           references: []),
        ], in: try inbox(trabajo))
        try store.upsertHeaders([
            IncomingHeader(uid: 1, message: MailMessage(accountID: personal.id, messageIDHeader: "3@x", subject: "Contrato de renta",
                                                        from: MailAddress(name: "Inmobiliaria", address: "renta@casa.mx"),
                                                        date: d(20), preview: "Firma el contrato"), references: []),
        ], in: try inbox(personal))
        return (store, personal, trabajo)
    }

    @Test func localSearchCombinesTextAndOperators() throws {
        let (store, personal, trabajo) = try seeded()
        func subjects(_ s: String) throws -> [String] { try store.search(s).map(\.message.subject) }
        #expect(try subjects("contrato") == ["Revisión del contrato Q1", "Contrato de renta"])
        #expect(try subjects("contrato de:marco") == ["Revisión del contrato Q1"])
        #expect(try subjects("de:díaz") == ["Revisión del contrato Q1"])
        #expect(try subjects("para:ana@empresa") == ["Revisión del contrato Q1"])
        #expect(try subjects("asunto:contrato tiene:adjunto") == ["Revisión del contrato Q1"])
        #expect(try subjects("asunto:clausula").isEmpty) // only in the preview, not the subject
        #expect(try subjects("clausula") == ["Revisión del contrato Q1"])
        #expect(try subjects("es:destacado") == ["Vacaciones 50% off"])
        #expect(try subjects("es:noleido cuenta:trabajo") == ["Revisión del contrato Q1"])
        #expect(try subjects("contrato cuenta:gmail") == ["Contrato de renta"])
        #expect(try subjects("despues:2026-11-15 antes:2026-11-25") == ["Contrato de renta"])
        #expect(try subjects("de:%").isEmpty) // LIKE wildcards are literal
        #expect(try subjects("50%") == ["Vacaciones 50% off"])
        #expect(try store.search("contrato", accountID: personal.id).count == 1)
        #expect(try store.search("\"; DROP TABLE messages; --").isEmpty)
        let hit = try #require(try store.search("contrato de:marco").first)
        #expect(hit.folderPath == "INBOX" && hit.uid == 1 && hit.account.id == trabajo.id)
        #expect(try store.summaries(ids: [hit.id]).map(\.id) == [hit.id])
    }
}
