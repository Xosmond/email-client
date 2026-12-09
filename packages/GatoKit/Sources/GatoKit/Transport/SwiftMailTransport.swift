import Foundation
import SwiftMail

/// `MailTransport` over SwiftMail (`IMAPServer`, swift-nio-imap underneath).
///
/// One instance = one primary IMAP connection (+ one dedicated connection while IDLE runs).
/// Always implicit TLS with full certificate verification (relay protocol §5: port 993).
public actor SwiftMailTransport: MailTransport {
    public nonisolated let account: Account
    private let credential: TransportCredential
    private var server: IMAPServer?
    private var caps = TransportCapabilities()
    private var idleSession: IMAPIdleSession?
    private var selectedPath: String?
    /// UIDVALIDITY of `selectedPath`, for `ensureSelected`.
    private var selectedUIDValidity: UInt32?

    static let headerFields = ["References", "List-Unsubscribe"]
    static let headerOptions: FetchMessageInfoOptions = [.envelope, .internalDate, .flags, .size, .bodyStructure]

    private let trustSelfSigned: Bool

    /// - Parameter trustSelfSignedOnLoopback: integration tests against the local Dovecot
    ///   (infra/test) only. Ignored unless the host is 127.0.0.1 / localhost.
    public init(account: Account, credential: TransportCredential, trustSelfSignedOnLoopback: Bool = false) {
        self.account = account
        self.credential = credential
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(account.imapHost.lowercased())
        self.trustSelfSigned = trustSelfSignedOnLoopback && loopback
    }

    public func connect() async throws {
        if let server, await server.isConnected { return }
        // A real (re)connection: TLS + login + capabilities. Logged because it can hide behind
        // an opened message after the Mac slept or the network changed.
        var laps = Laps()
        let reconnect = self.server != nil
        let server = IMAPServer(host: account.imapHost, port: account.imapPort, transportSecurity: .implicitTLS,
                                certificateVerificationPolicy: trustSelfSigned ? .noVerification : .fullVerification,
                                minimumCommandTimeoutSeconds: 20)
        try await server.connect()
        laps.lap("tls")
        do {
            switch credential {
            case let .password(username, password):
                try await server.login(username: username, password: password)
            case let .oauth(username, tokenProvider):
                let token = try await tokenProvider()
                try await server.authenticateXOAUTH2(email: username, accessToken: token)
                await server.setXOAUTH2AccessTokenProvider(email: username, accessTokenProvider: tokenProvider)
            }
        } catch {
            try? await server.disconnect()
            throw TransportError.authenticationFailed(String(describing: error))
        }
        laps.lap("login")
        let raw = (try? await server.fetchCapabilities()) ?? []
        let names = Set(raw.map { $0.name.uppercased() })
        caps = TransportCapabilities(
            idle: names.contains("IDLE"),
            condstore: await server.supportsCondStore || names.contains("CONDSTORE"),
            qresync: await server.supportsQResync,
            move: await server.supportsMove,
            uidplus: await server.supportsUIDPlus,
            gmail: await server.supportsGmailExtensions)
        if caps.qresync {
            // QRESYNC must be ENABLEd before a QRESYNC SELECT (RFC 7162 §3.2.3).
            if (try? await server.enable([.qresync])) == nil { caps.qresync = false }
        }
        self.server = server
        selectedPath = nil
        selectedUIDValidity = nil
        laps.lap("caps")
        Perf.log.debug("imap \(reconnect ? "reconnect" : "connect", privacy: .public) host=\(self.account.imapHost, privacy: .public) \(laps.summary, privacy: .public)")
    }

    public func disconnect() async {
        await stopIdle()
        if let server { try? await server.disconnect() }
        server = nil
        selectedPath = nil
        selectedUIDValidity = nil
    }

    public func capabilities() async -> TransportCapabilities { caps }

    private func connected() async throws -> IMAPServer {
        if server == nil { try await connect() }
        guard let server else { throw TransportError.notConnected }
        return server
    }

    // MARK: Folders

    public func listFolders() async throws -> [RemoteFolder] {
        let server = try await connected()
        let infos = try await server.listMailboxes()
        return infos.map { info in
            RemoteFolder(path: info.name, delimiter: info.hierarchyDelimiter,
                         role: Self.role(for: info, kind: account.kind), selectable: info.isSelectable)
        }
    }

    static func role(for info: Mailbox.Info, kind: AccountKind) -> FolderRole {
        let a = info.attributes
        if info.name.uppercased() == "INBOX" || a.contains(.inbox) { return .inbox }
        if a.contains(.all) { return .all }
        if a.contains(.archive) { return .archive }
        if a.contains(.trash) { return .trash }
        if a.contains(.junk) { return .junk }
        if a.contains(.sent) { return .sent }
        if a.contains(.drafts) { return .drafts }
        if a.contains(.flagged) { return .flagged }
        if a.contains(.important) { return .important }
        // Servers without SPECIAL-USE: well-known names.
        let last = (info.name.split(separator: Character(info.hierarchyDelimiter ?? "/")).last.map(String.init) ?? info.name).lowercased()
        switch last {
        case "archive", "archives", "archivo": return .archive
        case "trash", "deleted messages", "deleted items", "papelera", "deleted": return .trash
        case "junk", "spam", "junk email", "correo no deseado": return .junk
        case "sent", "sent messages", "sent items", "enviados": return .sent
        case "drafts", "borradores": return .drafts
        default: return .other
        }
    }

    // MARK: Select

    public func select(_ path: String) async throws -> FolderStatus {
        let server = try await connected()
        let sel = try await server.selectMailbox(path, enablingCondStore: caps.condstore)
        selectedPath = path
        selectedUIDValidity = sel.uidValidity.value
        return FolderStatus(uidValidity: sel.uidValidity.value, uidNext: sel.uidNext.value, exists: sel.messageCount,
                            highestModseq: sel.highestModificationSequenceValue)
    }

    public func selectResync(_ path: String, uidValidity: UInt32, modseq: UInt64) async throws -> ResyncResult {
        let server = try await connected()
        let r = try await server.selectMailbox(path, resyncingFromUIDValidity: uidValidity, modificationSequence: modseq)
        selectedPath = path
        let sel = r.selection
        selectedUIDValidity = sel.uidValidity.value
        let vanished = (r.vanishedEarlier.toArray() + r.vanished.toArray()).map(\.value)
        var changed: [UInt32: MessageFlags] = [:]
        for (uid, flags) in r.changedFlags { changed[uid.value] = Self.flags(flags) }
        return ResyncResult(status: FolderStatus(uidValidity: sel.uidValidity.value, uidNext: sel.uidNext.value,
                                                 exists: sel.messageCount, highestModseq: sel.highestModificationSequenceValue),
                            vanished: vanished, changedFlags: changed)
    }

    // MARK: Fetch

    public func fetchHeaders(uidsFrom: UInt32) async throws -> [RemoteHeader] {
        let server = try await connected()
        let infos = try await server.fetchMessageInfos(uidRange: UID(max(1, uidsFrom))..., options: Self.headerOptions,
                                                       headerFields: Self.headerFields)
        // "n:*" returns the last message even when n is above every UID (RFC 3501 §6.4.8).
        return try await headers(from: infos.filter { ($0.uid?.value ?? 0) >= uidsFrom }, server: server)
    }

    public func fetchLatestHeaders(count: Int, exists: Int) async throws -> [RemoteHeader] {
        guard exists > 0, count > 0 else { return [] }
        let server = try await connected()
        let low = max(1, exists - count + 1)
        let infos = try await server.fetchMessageInfos(sequenceRange: SequenceNumber(UInt32(low))...SequenceNumber(UInt32(exists)),
                                                       options: Self.headerOptions, headerFields: Self.headerFields)
        return try await headers(from: infos, server: server)
    }

    private func headers(from infos: [MessageInfo], server: IMAPServer) async throws -> [RemoteHeader] {
        var gmail: [UID: GmailMessageAttributes] = [:]
        let uids = infos.compactMap(\.uid)
        if caps.gmail, !uids.isEmpty {
            gmail = (try? await server.fetchGmailAttributes(for: UIDSet(uids))) ?? [:]
        }
        return infos.compactMap { info in
            guard let uid = info.uid else { return nil }
            return Self.header(info, gmail: gmail[uid].map {
                GmailAttributes(messageID: $0.messageID, threadID: $0.threadID, labels: $0.labels)
            })
        }
    }

    static func header(_ info: MessageInfo, gmail: GmailAttributes?) -> RemoteHeader {
        func addresses(_ list: [AddressListEntry]) -> [MailAddress] {
            list.flatMap { entry -> [MailAddress] in
                switch entry {
                case let .mailbox(a): [MailAddress(name: a.name, address: a.address)]
                case let .group(_, members): members.map { MailAddress(name: $0.name, address: $0.address) }
                case .invalid: []
                }
            }
        }
        func strip(_ id: MessageID?) -> String? {
            id.map { $0.description.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) }
        }
        let fields = info.additionalFields ?? [:]
        let refHeader = fields.first { $0.key.lowercased() == "references" }?.value
        let references = info.references.map { $0.compactMap { strip($0) } }
            ?? refHeader.map(ThreadResolver.parseMessageIDs) ?? []
        let hasAttachments = info.parts.contains { part in
            let disp = part.disposition?.lowercased()
            if disp == "attachment" { return true }
            if part.filename != nil {
                // An image with a Content-ID inside multipart/related is decoration, not an attachment.
                return !(part.contentType.lowercased().hasPrefix("image/") && part.contentId != nil && disp != "attachment")
            }
            return false
        }
        return RemoteHeader(
            uid: info.uid?.value ?? 0,
            messageID: strip(info.messageId), inReplyTo: strip(info.inReplyTo), references: references,
            subject: info.subject ?? "",
            from: addresses(info.fromAddresses).first ?? MailAddress(name: nil, address: "desconocido"),
            to: addresses(info.toAddresses), cc: addresses(info.ccAddresses),
            replyTo: addresses(info.replyToAddresses).first?.address,
            date: info.date ?? info.internalDate ?? Date(), size: info.size ?? 0,
            flags: flags(info.flags), hasAttachments: hasAttachments,
            listUnsubscribe: fields.first { $0.key.lowercased() == "list-unsubscribe" }?.value,
            gmail: gmail)
    }

    static func flags(_ flags: [Flag]) -> MessageFlags {
        var f: MessageFlags = []
        for flag in flags {
            switch flag {
            case .seen: f.insert(.seen)
            case .flagged: f.insert(.flagged)
            case .answered: f.insert(.answered)
            case .deleted: f.insert(.deleted)
            case .draft: f.insert(.draft)
            case .custom: break
            }
        }
        return f
    }

    static func swiftMailFlags(_ flags: MessageFlags) -> [Flag] {
        var out: [Flag] = []
        if flags.contains(.seen) { out.append(.seen) }
        if flags.contains(.flagged) { out.append(.flagged) }
        if flags.contains(.answered) { out.append(.answered) }
        if flags.contains(.deleted) { out.append(.deleted) }
        if flags.contains(.draft) { out.append(.draft) }
        return out
    }

    public func fetchFlags(uids range: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags] {
        let server = try await connected()
        let infos = try await server.fetchMessageInfosBulk(using: UIDSet(UID(range.lowerBound)...UID(range.upperBound)),
                                                           options: .uidFlagsOnly)
        var out: [UInt32: MessageFlags] = [:]
        for info in infos { if let uid = info.uid { out[uid.value] = Self.flags(info.flags) } }
        return out
    }

    public func fetchFlagsChanged(since modseq: UInt64) async throws -> [UInt32: MessageFlags] {
        let server = try await connected()
        let changed = try await server.fetchFlagsChangedSince(UIDSet(UID(1)...), modificationSequence: modseq)
        var out: [UInt32: MessageFlags] = [:]
        for c in changed { out[c.uid.value] = Self.flags(c.flags) }
        return out
    }

    public func ensureSelected(_ path: String) async throws -> UInt32 {
        if let server, await server.isConnected, selectedPath == path, let selectedUIDValidity { return selectedUIDValidity }
        return try await select(path).uidValidity
    }

    public func fetchRawMessage(uid: UInt32, maxBytes: Int, knownSize: Int?) async throws -> Data {
        let server = try await connected()
        var laps = Laps()
        if let knownSize, knownSize > 0 {
            if knownSize > maxBytes { throw TransportError.messageTooLarge(knownSize) }
            laps.note("size=known")
        } else {
            if let size = try await server.fetchMessageInfo(for: UID(uid), options: [.size])?.size, size > maxBytes {
                throw TransportError.messageTooLarge(size)
            }
            laps.lap("size")
        }
        let data = try await server.fetchRawMessage(identifier: UID(uid), timeoutSeconds: 120)
        laps.lap("body")
        Perf.log.debug("imap fetchRaw host=\(self.account.imapHost, privacy: .public) uid=\(uid) kb=\(Perf.kb(data.count)) \(laps.summary, privacy: .public)")
        guard data.count <= maxBytes else { throw TransportError.messageTooLarge(data.count) }
        return data
    }

    public func fetchRawMessages(uids: [UInt32]) async throws -> [UInt32: Data] {
        guard !uids.isEmpty else { return [:] }
        let server = try await connected()
        var out: [UInt32: Data] = [:]
        for try await (uid, data) in server.fetchRawMessages(using: UIDSet(uids.map(UID.init)), timeoutSeconds: 120) {
            out[uid.value] = data
        }
        return out
    }

    // MARK: Changes

    public func store(_ flags: MessageFlags, add: Bool, uids: [UInt32]) async throws {
        guard !uids.isEmpty else { return }
        let server = try await connected()
        try await server.store(flags: Self.swiftMailFlags(flags), on: UIDSet(uids.map(UID.init)),
                               operation: add ? .add : .remove)
    }

    public func move(uids: [UInt32], to path: String) async throws {
        guard !uids.isEmpty else { return }
        let server = try await connected()
        try await server.move(messages: UIDSet(uids.map(UID.init)), to: path)
    }

    // MARK: Search

    public func search(_ query: SearchQuery) async throws -> [UInt32] {
        let criteria = Self.criteria(for: query)
        guard !criteria.isEmpty else { return [] }
        let server = try await connected()
        let result: ExtendedSearchResult<UID> = try await server.extendedSearch(identifierSet: nil, criteria: criteria)
        if let all = result.all { return all.toArray().map(\.value) }
        return result.ordered?.map(\.value) ?? []
    }

    /// SearchQuery → IMAP SEARCH keys (RFC 3501 §6.4.4). Attachments are not searchable in
    /// IMAP; the caller filters on the fetched BODYSTRUCTURE instead.
    static func criteria(for q: SearchQuery) -> [SearchCriteria] {
        var c: [SearchCriteria] = []
        c += q.terms.map { .text($0) }
        c += q.from.map { .from($0) }
        c += q.to.map { .or(.to($0), .cc($0)) }
        c += q.subject.map { .subject($0) }
        if let unread = q.isUnread { c.append(unread ? .unseen : .seen) }
        if q.isStarred { c.append(.flagged) }
        if let after = q.after { c.append(.since(after)) }
        if let before = q.before { c.append(.before(before)) }
        return c
    }

    public func fetchHeaders(uids: [UInt32]) async throws -> [RemoteHeader] {
        guard !uids.isEmpty else { return [] }
        let server = try await connected()
        let infos = try await server.fetchMessageInfosBulk(using: UIDSet(uids.map(UID.init)), options: Self.headerOptions,
                                                           headerFields: Self.headerFields)
        return try await headers(from: infos, server: server)
    }

    public func append(_ raw: Data, to path: String, flags: MessageFlags) async throws {
        let server = try await connected()
        try await server.append(rawMessage: raw, to: path, flags: Self.swiftMailFlags(flags), internalDate: nil)
    }

    public func containsMessage(messageID: String, in path: String) async throws -> Bool {
        _ = try await select(path)
        let server = try await connected()
        let result: ExtendedSearchResult<UID> = try await server.extendedSearch(
            identifierSet: nil, criteria: [.header("Message-ID", "<\(messageID)>")])
        if let count = result.count { return count > 0 }
        return !(result.all?.isEmpty ?? true)
    }

    // MARK: IDLE

    public func idle(_ path: String) async throws -> AsyncStream<IdleEvent> {
        let server = try await connected()
        await stopIdle()
        let session = try await server.idle(on: path)
        idleSession = session
        return AsyncStream { continuation in
            let task = Task {
                for await event in session.events {
                    switch event {
                    case .exists: continuation.yield(.newMessages)
                    case .expunge, .vanished: continuation.yield(.expunged)
                    case .fetch, .fetchUID: continuation.yield(.flagsChanged)
                    case .bye:
                        continuation.yield(.disconnected)
                        continuation.finish()
                        return
                    default: break
                    }
                }
                continuation.yield(.disconnected)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func stopIdle() async {
        if let idleSession { try? await idleSession.done() }
        idleSession = nil
    }
}

/// Default factory: SwiftMail.
public struct SwiftMailTransportFactory: MailTransportFactory {
    public init() {}
    public func makeTransport(for account: Account, credential: TransportCredential) -> any MailTransport {
        SwiftMailTransport(account: account, credential: credential)
    }
}
