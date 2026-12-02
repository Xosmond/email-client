import Foundation
import SwiftMail
import Testing
@testable import GatoKit

/// End-to-end against the local Dovecot of infra/test (IMAPS 127.0.0.1:59993, self-signed,
/// any username, password `gato-test-password`). Opt-in:
///
///     docker compose -f infra/test/docker-compose.yml up -d --build --wait dovecot
///     GATO_IMAP_IT=1 swift test --filter DovecotIntegration
@Suite("Dovecot integration", .enabled(if: ProcessInfo.processInfo.environment["GATO_IMAP_IT"] == "1"))
struct DovecotIntegrationTests {
    static let password = "gato-test-password"

    static func message(_ subject: String, id: String, html: Bool = false) -> String {
        if !html {
            return "From: Ana Ruiz <ana@example.com>\r\nTo: yo@test.local\r\nSubject: \(subject)\r\nMessage-ID: <\(id)@test.local>\r\nDate: Wed, 2 Dec 2026 09:41:00 -0600\r\n\r\nHola desde Dovecot\r\n"
        }
        return """
        From: =?UTF-8?Q?Marco_D=C3=ADaz?= <marco@example.com>\r
        To: yo@test.local\r
        Subject: \(subject)\r
        Message-ID: <\(id)@test.local>\r
        In-Reply-To: <first@test.local>\r
        References: <first@test.local>\r
        Date: Wed, 2 Dec 2026 09:42:00 -0600\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="b"\r
        \r
        --b\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Revisión <script>alert(1)</script></p>\r
        --b\r
        Content-Type: application/pdf; name="c.pdf"\r
        Content-Disposition: attachment; filename="c.pdf"\r
        Content-Transfer-Encoding: base64\r
        \r
        JVBERi0xLjQK\r
        --b--\r

        """
    }

    /// Writes test mail with SwiftMail directly (the app never APPENDs in this phase).
    static func seed(user: String, _ messages: [String], createArchive: Bool = false) async throws {
        let server = IMAPServer(host: "127.0.0.1", port: 59993, transportSecurity: .implicitTLS,
                                certificateVerificationPolicy: .noVerification)
        try await server.connect()
        try await server.login(username: user, password: password)
        if createArchive { try? await server.createMailbox("Archive") }
        for m in messages { try await server.append(rawMessage: m, to: "INBOX", flags: [], internalDate: nil) }
        try await server.disconnect()
    }

    @Test func syncBodyActionsAndIdle() async throws {
        let user = "swift-\(UUID().uuidString.prefix(8).lowercased())@test.local"
        try await Self.seed(user: user, [Self.message("Primero", id: "first"), Self.message("Contrato", id: "second", html: true)],
                            createArchive: true)

        let store = try MailStore.inMemory()
        let account = Account.make(kind: .imap, label: "Dovecot", email: user, colorHex: "#16A34A",
                                   imapHost: "127.0.0.1", imapPort: 59993)
        try store.save(account)
        let transport = SwiftMailTransport(account: account, credential: .password(username: user, password: Self.password),
                                           trustSelfSignedOnLoopback: true)
        let engine = AccountSyncEngine(account: account, store: store, transport: transport)

        // Folders + first sync.
        try await engine.syncAll()
        #expect(await transport.capabilities().idle)
        let list = try store.summaries(filter: .all)
        #expect(Set(list.map(\.message.subject)) == ["Primero", "Contrato"])
        let contrato = try #require(list.first { $0.message.subject == "Contrato" })
        #expect(contrato.message.fromName == "Marco Díaz")
        #expect(contrato.message.hasAttachments)
        let primero = try #require(list.first { $0.message.subject == "Primero" })
        #expect(contrato.message.threadID == primero.message.threadID) // References threading

        // Body on demand + sanitizer.
        try await engine.loadBody(messageID: contrato.id)
        let body = try #require(try store.body(messageID: contrato.id))
        #expect(body.html?.contains("Revisión") == true)
        #expect(!HTMLSanitizer.sanitize(body.html!).body.contains("script"))
        #expect(try store.attachments(messageID: contrato.id).first?.filename == "c.pdf")

        // Mark read + archive go to the server.
        try store.apply(.markRead, messageIDs: [primero.id])
        try store.apply(.archive, messageIDs: [contrato.id])
        await engine.drainActions()
        #expect(try store.pendingActionCount() == 0)
        try await engine.syncAll()
        #expect(try store.summaries(mailbox: .inbox).map(\.message.subject) == ["Primero"])
        #expect(try store.summaries(mailbox: .inbox).first?.message.isRead == true)
        #expect(try store.summaries(mailbox: .archive).map(\.message.subject) == ["Contrato"])

        // IDLE: new mail shows up without an explicit sync.
        await engine.startWatching()
        try await Task.sleep(for: .seconds(2))
        try await Self.seed(user: user, [Self.message("Nuevo por IDLE", id: "third")])
        var found = false
        for _ in 0..<40 where !found {
            try await Task.sleep(for: .milliseconds(250))
            found = try store.summaries(mailbox: .inbox).contains { $0.message.subject == "Nuevo por IDLE" }
        }
        await engine.stopWatching()
        await transport.disconnect()
        #expect(found)
    }

    @Test func wrongPasswordFails() async throws {
        let account = Account.make(kind: .imap, label: "x", email: "bad@test.local", colorHex: "#000000",
                                   imapHost: "127.0.0.1", imapPort: 59993)
        let t = SwiftMailTransport(account: account, credential: .password(username: "bad@test.local", password: "nope"),
                                   trustSelfSignedOnLoopback: true)
        await #expect(throws: TransportError.self) { try await t.connect() }
    }
}
