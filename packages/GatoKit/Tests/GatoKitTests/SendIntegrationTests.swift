import Foundation
import SwiftMail
import Testing
@testable import GatoKit

/// Real servers from infra/test: Mailpit (SMTP 127.0.0.1:51025, API :58025) and Dovecot (IMAPS :59993).
///
///     docker compose -f infra/test/docker-compose.yml up -d --build --wait dovecot mailpit
///     GATO_IMAP_IT=1 swift test --filter SendIntegration
@Suite("Send integration", .enabled(if: ProcessInfo.processInfo.environment["GATO_IMAP_IT"] == "1"))
struct SendIntegrationTests {
    struct MailpitList: Decodable {
        struct Item: Decodable {
            struct Addr: Decodable { let Address: String }
            let ID: String
            let MessageID: String
            let Subject: String
            let To: [Addr]
            let Bcc: [Addr]
            let Attachments: Int
        }
        let messages: [Item]
    }

    @Test func smtpSubmissionReachesMailpit() async throws {
        let m = OutgoingMessage(from: MailAddress(name: "César Prueba", address: "yo@test.local"),
                                to: [MailAddress(name: "Ana Pérez", address: "ana@test.local")],
                                bcc: [MailAddress(name: nil, address: "oculto@test.local")],
                                subject: "Reenvío — prueba \(UUID().uuidString.prefix(6))",
                                text: "Hola Ana,\n\nAdjunto el PDF.\n\n> cita",
                                attachments: [OutgoingAttachment(filename: "contrato año.pdf", mimeType: "application/pdf",
                                                                 data: Data("%PDF-1.4\n".utf8))])
        let submitter = SwiftMailSubmitter(host: "127.0.0.1", port: 51025, credential: .password(username: "yo", password: "x"),
                                           plaintextOnLoopback: true)
        try await submitter.submit(MessageBuilder.build(m), envelopeFrom: "yo@test.local", recipients: m.envelopeRecipients)

        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:58025/api/v1/messages?limit=50")!)
        let list = try JSONDecoder().decode(MailpitList.self, from: data)
        let got = try #require(list.messages.first { $0.MessageID == m.messageID })
        #expect(got.Subject == m.subject)
        #expect(got.To.map(\.Address) == ["ana@test.local"])
        #expect(got.Bcc.map(\.Address) == ["oculto@test.local"]) // envelope-only recipient
        #expect(got.Attachments == 1)

        let (raw, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:58025/api/v1/message/\(got.ID)/raw")!)
        let parsed = try MIMEParser.parse(raw)
        // Mailpit prepends its own "Bcc:" trace line above Received:; what we sent starts at Date:.
        let ours = try #require(String(decoding: raw, as: UTF8.self).components(separatedBy: "\r\nDate: ").last)
        #expect(!ours.contains("oculto@test.local"))
        #expect(parsed.attachments.first?.filename == "contrato año.pdf")
        #expect(parsed.text?.contains("Adjunto el PDF.") == true)
    }

    @Test func sentCopyAppendAndSearchOnDovecot() async throws {
        let user = "send-\(UUID().uuidString.prefix(8).lowercased())@test.local"
        let account = Account(kind: .imap, label: "Test", email: user, imapHost: "127.0.0.1", imapPort: 59993,
                              auth: .password, colorHex: "#16A34A")
        let t = SwiftMailTransport(account: account, credential: .password(username: user, password: DovecotIntegrationTests.password),
                                   trustSelfSignedOnLoopback: true)
        try await t.connect()
        let m = OutgoingMessage(from: MailAddress(name: nil, address: user), to: [MailAddress(name: nil, address: "a@test.local")],
                                subject: "Copia", text: "t")
        #expect(try await t.containsMessage(messageID: m.messageID, in: "INBOX") == false)
        try await t.append(MessageBuilder.build(m, includeBcc: true), to: "INBOX", flags: .seen)
        #expect(try await t.containsMessage(messageID: m.messageID, in: "INBOX") == true)
        let status = try await t.select("INBOX")
        let headers = try await t.fetchLatestHeaders(count: 5, exists: status.exists)
        #expect(headers.first?.messageID == m.messageID)
        #expect(headers.first?.flags.contains(.seen) == true)
        await t.disconnect()
    }

    @Test func imapSearchOnDovecot() async throws {
        let user = "search-\(UUID().uuidString.prefix(8).lowercased())@test.local"
        try await DovecotIntegrationTests.seed(user: user, [
            DovecotIntegrationTests.message("Primero", id: "s1"),
            DovecotIntegrationTests.message("Revisión del contrato", id: "s2", html: true),
        ])
        let account = Account(kind: .imap, label: "Test", email: user, imapHost: "127.0.0.1", imapPort: 59993,
                              auth: .password, colorHex: "#16A34A")
        let t = SwiftMailTransport(account: account, credential: .password(username: user, password: DovecotIntegrationTests.password),
                                   trustSelfSignedOnLoopback: true)
        try await t.connect()
        _ = try await t.select("INBOX")
        // Non-ASCII needs CHARSET UTF-8; body text and header operators both work.
        #expect(try await t.search(SearchQuery.parse("revisión")).count == 1)
        #expect(try await t.search(SearchQuery.parse("Dovecot")).count == 1)       // body of "Primero"
        #expect(try await t.search(SearchQuery.parse("de:marco")).count == 1)
        #expect(try await t.search(SearchQuery.parse("de:ana asunto:primero")).count == 1)
        #expect(try await t.search(SearchQuery.parse("nada-coincide-xyz")).isEmpty)
        let uids = try await t.search(SearchQuery.parse("contrato"))
        let headers = try await t.fetchHeaders(uids: uids)
        #expect(headers.map(\.subject) == ["Revisión del contrato"])
        #expect(headers.first?.hasAttachments == true)
        await t.disconnect()
    }
}
