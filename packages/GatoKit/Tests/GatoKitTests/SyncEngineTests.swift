import Foundation
import Testing
@testable import GatoKit

/// In-memory IMAP server double for sync and action-queue tests.
actor FakeTransport: MailTransport {
    struct Msg { var uid: UInt32; var subject: String; var flags: MessageFlags; var gm: UInt64? }
    var folders: [String: [Msg]] = ["INBOX": [], "Archive": []]
    var uidValidity: [String: UInt32] = ["INBOX": 1, "Archive": 1]
    var nextUID: [String: UInt32] = ["INBOX": 1, "Archive": 1]
    var caps = TransportCapabilities(idle: true, move: true, uidplus: true)
    var selected: String?
    var log: [String] = []
    var selectCount = 0
    /// Single-message fetches with the size the engine already knew.
    var rawFetches: [(uid: UInt32, knownSize: Int?)] = []
    /// Bulk (prefetch) fetches.
    var bulkFetches: [[UInt32]] = []
    var failMoves = 0

    func add(_ subject: String, to folder: String = "INBOX", flags: MessageFlags = []) -> UInt32 {
        let uid = nextUID[folder, default: 1]
        nextUID[folder] = uid + 1
        folders[folder, default: []].append(Msg(uid: uid, subject: subject, flags: flags, gm: nil))
        return uid
    }
    func expunge(_ uid: UInt32, from folder: String = "INBOX") { folders[folder]?.removeAll { $0.uid == uid } }
    func setFlags(_ uid: UInt32, _ flags: MessageFlags) {
        if let i = folders["INBOX"]?.firstIndex(where: { $0.uid == uid }) { folders["INBOX"]![i].flags = flags }
    }
    func resetUIDValidity(_ v: UInt32) { uidValidity["INBOX"] = v }
    func setFailMoves(_ n: Int) { failMoves = n }
    func subjects(_ folder: String) -> [String] { folders[folder, default: []].map(\.subject) }

    func connect() async throws {}
    func disconnect() async {}
    func capabilities() async -> TransportCapabilities { caps }
    func listFolders() async throws -> [RemoteFolder] {
        [RemoteFolder(path: "INBOX", delimiter: "/", role: .inbox), RemoteFolder(path: "Archive", delimiter: "/", role: .archive)]
    }
    func select(_ path: String) async throws -> FolderStatus {
        selected = path
        selectCount += 1
        return FolderStatus(uidValidity: uidValidity[path] ?? 1, uidNext: nextUID[path] ?? 1,
                            exists: folders[path]?.count ?? 0, highestModseq: nil)
    }
    func selectResync(_ path: String, uidValidity: UInt32, modseq: UInt64) async throws -> ResyncResult {
        throw TransportError.unsupported("QRESYNC")
    }
    private func header(_ m: Msg) -> RemoteHeader {
        RemoteHeader(uid: m.uid, messageID: "\(m.subject.lowercased().replacingOccurrences(of: " ", with: "-"))@x",
                     subject: m.subject, from: MailAddress(name: "Ana", address: "ana@x.com"),
                     date: Date(timeIntervalSince1970: 1_796_000_000 + Double(m.uid)), size: raw(m).count, flags: m.flags)
    }
    private func raw(_ m: Msg) -> Data {
        Data("Subject: \(m.subject)\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>Cuerpo de \(m.subject)</p>".utf8)
    }
    func fetchHeaders(uidsFrom: UInt32) async throws -> [RemoteHeader] {
        folders[selected!, default: []].filter { $0.uid >= uidsFrom }.map(header)
    }
    func fetchLatestHeaders(count: Int, exists: Int) async throws -> [RemoteHeader] {
        folders[selected!, default: []].suffix(count).map(header)
    }
    func fetchFlags(uids range: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags] {
        Dictionary(uniqueKeysWithValues: folders[selected!, default: []].filter { range.contains($0.uid) }.map { ($0.uid, $0.flags) })
    }
    func fetchFlagsChanged(since modseq: UInt64) async throws -> [UInt32: MessageFlags] { [:] }
    func fetchRawMessage(uid: UInt32, maxBytes: Int, knownSize: Int?) async throws -> Data {
        guard let m = folders[selected!]?.first(where: { $0.uid == uid }) else { throw TransportError.server("no uid") }
        rawFetches.append((uid, knownSize))
        return raw(m)
    }
    func fetchRawMessages(uids: [UInt32]) async throws -> [UInt32: Data] {
        bulkFetches.append(uids)
        var out: [UInt32: Data] = [:]
        for m in folders[selected!, default: []] where uids.contains(m.uid) { out[m.uid] = raw(m) }
        return out
    }
    func store(_ flags: MessageFlags, add: Bool, uids: [UInt32]) async throws {
        log.append("STORE \(add ? "+" : "-")\(flags.rawValue) \(uids)")
        for uid in uids {
            if let i = folders[selected!]?.firstIndex(where: { $0.uid == uid }) {
                if add { folders[selected!]![i].flags.formUnion(flags) } else { folders[selected!]![i].flags.subtract(flags) }
            }
        }
    }
    func move(uids: [UInt32], to path: String) async throws {
        if failMoves > 0 { failMoves -= 1; throw TransportError.server("NO [UNAVAILABLE]") }
        log.append("MOVE \(uids) \(path)")
        for uid in uids {
            if let i = folders[selected!]?.firstIndex(where: { $0.uid == uid }) {
                var m = folders[selected!]!.remove(at: i)
                m.uid = nextUID[path, default: 1]
                nextUID[path] = m.uid + 1
                folders[path, default: []].append(m)
            }
        }
    }
    func search(_ query: SearchQuery) async throws -> [UInt32] {
        log.append("SEARCH-Q \(selected!)")
        return folders[selected!, default: []].filter { m in
            query.terms.allSatisfy { m.subject.lowercased().contains($0.lowercased()) }
        }.map(\.uid)
    }
    func fetchHeaders(uids: [UInt32]) async throws -> [RemoteHeader] {
        folders[selected!, default: []].filter { uids.contains($0.uid) }.map(header)
    }
    var appended: [(path: String, raw: Data, flags: MessageFlags)] = []
    var serverFiledIDs: Set<String> = []
    func fileOnServer(_ id: String) { serverFiledIDs.insert(id) }
    func append(_ raw: Data, to path: String, flags: MessageFlags) async throws {
        log.append("APPEND \(path)")
        appended.append((path, raw, flags))
    }
    func containsMessage(messageID: String, in path: String) async throws -> Bool {
        log.append("SEARCH \(path)")
        return serverFiledIDs.contains(messageID)
    }
    func idle(_ path: String) async throws -> AsyncStream<IdleEvent> { AsyncStream { $0.finish() } }
    func stopIdle() async {}
}

struct FakeTransportFactory: MailTransportFactory {
    let transport: FakeTransport
    func makeTransport(for account: Account, credential: TransportCredential) -> any MailTransport { transport }
}

actor FakeSubmitter: MailSubmitter, MailSubmitterFactory {
    var sent: [(raw: Data, from: String, to: [String])] = []
    var failWith: TransportError?
    func setFailure(_ e: TransportError?) { failWith = e }
    func submit(_ raw: Data, envelopeFrom: String, recipients: [String]) async throws {
        if let failWith { throw failWith }
        sent.append((raw, envelopeFrom, recipients))
    }
    nonisolated func makeSubmitter(for account: Account, credential: TransportCredential) throws -> any MailSubmitter { self }
}

@Suite("Sync engine and action queue")
struct SyncEngineTests {
    static func make() throws -> (MailStore, Account, FakeTransport, AccountSyncEngine) {
        let store = try MailStore.inMemory()
        let account = Account.make(kind: .imap, label: "Dominio", email: "yo@midominio.mx", colorHex: "#16A34A",
                                   imapHost: "mail.midominio.mx")
        try store.save(account)
        let t = FakeTransport()
        return (store, account, t, AccountSyncEngine(account: account, store: store, transport: t))
    }

    @Test func initialAndIncrementalSync() async throws {
        let (store, _, t, engine) = try Self.make()
        _ = await t.add("Uno")
        _ = await t.add("Dos", flags: [.seen])
        try await engine.syncAll()
        #expect(try store.summaries(filter: .all).map(\.message.subject) == ["Dos", "Uno"])
        #expect(try store.unreadCount() == 1)

        let tres = await t.add("Tres")
        await t.setFlags(1, [.seen, .flagged])   // flags changed on another device
        await t.expunge(2)                       // deleted on another device
        try await engine.syncInbox()
        #expect(try store.summaries(filter: .all).map(\.message.subject) == ["Tres", "Uno"])
        #expect(try store.summaries(filter: .starred).map(\.message.subject) == ["Uno"])
        let inbox = try #require(try store.folder(accountID: engine.account.id, role: .inbox))
        #expect(inbox.lastSeenUID == Int64(tres))
    }

    @Test func uidValidityChangeRefetches() async throws {
        let (store, _, t, engine) = try Self.make()
        _ = await t.add("Uno")
        try await engine.syncAll()
        await t.resetUIDValidity(99)
        try await engine.syncInbox()
        #expect(try store.summaries(filter: .all).map(\.message.subject) == ["Uno"])
        #expect(try store.folder(accountID: engine.account.id, role: .inbox)?.uidValidity == 99)
    }

    @Test func archiveRetriesUntilServerAccepts() async throws {
        let (store, _, t, engine) = try Self.make()
        _ = await t.add("Minuta")
        try await engine.syncAll()
        let id = try #require(try store.summaries().first?.id)
        await t.setFailMoves(1)

        try store.apply(.archive, messageIDs: [id])
        #expect(try store.summaries(mailbox: .inbox).isEmpty)   // instant in the UI
        await engine.drainActions()
        #expect(try store.pendingActionCount() == 1)            // failed once, kept with backoff
        #expect(await t.subjects("INBOX") == ["Minuta"])
        try await engine.syncInbox()                            // stale server state doesn't resurrect it
        #expect(try store.summaries(mailbox: .inbox).isEmpty)

        await engine.drainActions(now: Date().addingTimeInterval(3600))
        #expect(try store.pendingActionCount() == 0)
        #expect(await t.subjects("Archive") == ["Minuta"])
        #expect(await t.subjects("INBOX").isEmpty)
    }

    @Test func markReadReachesServerAndBodiesLoadOnDemand() async throws {
        let (store, _, t, engine) = try Self.make()
        _ = await t.add("Hola")
        try await engine.syncAll()
        let id = try #require(try store.summaries().first?.id)
        #expect(try store.body(messageID: id) == nil)
        try await engine.loadBody(messageID: id)
        #expect(try store.body(messageID: id)?.html?.contains("Cuerpo de Hola") == true)

        try store.apply(.markRead, messageIDs: [id])
        await engine.drainActions()
        #expect(await t.log.contains("STORE +1 [1]"))
        try await engine.syncInbox()
        #expect(try store.message(id: id)?.isRead == true)
    }

    @Test func pkceAndAuthorizationURL() throws {
        // RFC 7636 appendix B.
        #expect(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let pkce = PKCE.generate()
        #expect(pkce.verifier.count == 43)
        let oauth = OAuthClient(config: .microsoft(clientID: "abc"))
        let url = oauth.authorizationURL(pkce: pkce, loginHint: "yo@empresa.com")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.host == "login.microsoftonline.com")
        #expect(items["redirect_uri"] == "gato://oauth/outlook")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["code_challenge"] == pkce.challenge)
        #expect(items["scope"] == "https://outlook.office.com/IMAP.AccessAsUser.All https://outlook.office.com/SMTP.Send offline_access")

        let ok = URL(string: "gato://oauth/outlook?code=XYZ&state=\(pkce.state)")!
        #expect(try oauth.authorizationCode(from: ok, pkce: pkce) == "XYZ")
        #expect(throws: OAuthError.stateMismatch) {
            try oauth.authorizationCode(from: URL(string: "gato://oauth/outlook?code=XYZ&state=other")!, pkce: pkce)
        }
        let body = String(decoding: oauth.tokenRequest(code: "XYZ", pkce: pkce).httpBody!, as: UTF8.self)
        #expect(body.contains("grant_type=authorization_code"))
        #expect(body.contains("code_verifier=\(pkce.verifier)"))
        #expect(!body.contains("client_secret"))
    }

    @Test func googleAuthorizationAndTokenRequests() throws {
        let config = OAuthConfig.google(clientID: "123-abc.apps.googleusercontent.com")
        #expect(config.redirectURI == "com.googleusercontent.apps.123-abc:/oauth2redirect")
        #expect(config.callbackScheme == "com.googleusercontent.apps.123-abc")
        let oauth = OAuthClient(config: config)
        let pkce = PKCE.generate()
        let url = oauth.authorizationURL(pkce: pkce, loginHint: "yo@gmail.com")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.host == "accounts.google.com")
        #expect(items["scope"] == "https://mail.google.com/")
        #expect(items["access_type"] == "offline")
        #expect(items["prompt"] == "consent")
        #expect(items["login_hint"] == "yo@gmail.com")
        #expect(items["response_mode"] == nil)

        let token = oauth.tokenRequest(code: "C", pkce: pkce)
        #expect(token.url?.absoluteString == "https://oauth2.googleapis.com/token")
        let body = String(decoding: token.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("redirect_uri=com.googleusercontent.apps.123-abc%3A%2Foauth2redirect"))
        #expect(!body.contains("scope="))
        let refresh = String(decoding: oauth.refreshRequest(refreshToken: "1//r").httpBody ?? Data(), as: UTF8.self)
        #expect(refresh == "client_id=123-abc.apps.googleusercontent.com&grant_type=refresh_token&refresh_token=1%2F%2Fr")

        // A redirect from Google with a code.
        let back = URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?state=\(pkce.state)&code=4/abc&scope=https://mail.google.com/")!
        #expect(try oauth.authorizationCode(from: back, pkce: pkce) == "4/abc")
        #expect(OAuthProvider(kind: .gmail) == .google && OAuthProvider(kind: .icloud) == nil)
    }

    @Test func sampleDataSeeds() throws {
        let store = try MailStore.inMemory()
        try SampleData.seed(into: store)
        #expect(try store.accounts().count == 4)
        #expect(try store.summaries(filter: .all).count == 9)
        #expect(try store.unreadCount() == 5)
        let marco = try #require(try store.summaries().first { $0.message.subject == "Revisión del contrato Q1" })
        #expect(try store.attachments(messageID: marco.id).first?.filename == "Contrato_Q1_comentarios.pdf")
        let sanitized = HTMLSanitizer.sanitize(try store.body(messageID: marco.id)!.html!)
        #expect(sanitized.hasRemoteImages)
        #expect(sanitized.removedTrackers == 1)
    }
}
