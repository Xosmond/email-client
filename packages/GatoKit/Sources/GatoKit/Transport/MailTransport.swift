@_exported import GatoCore
import Foundation

/// What the server can do, as far as sync cares.
public struct TransportCapabilities: Sendable, Equatable {
    public var idle = false
    public var condstore = false
    public var qresync = false
    public var move = false
    public var uidplus = false
    public var gmail = false
    public init(idle: Bool = false, condstore: Bool = false, qresync: Bool = false, move: Bool = false,
                uidplus: Bool = false, gmail: Bool = false) {
        self.idle = idle
        self.condstore = condstore
        self.qresync = qresync
        self.move = move
        self.uidplus = uidplus
        self.gmail = gmail
    }
}

public struct RemoteFolder: Sendable, Equatable {
    public var path: String
    public var delimiter: String?
    public var role: FolderRole
    public var selectable: Bool
    public init(path: String, delimiter: String?, role: FolderRole, selectable: Bool = true) {
        self.path = path
        self.delimiter = delimiter
        self.role = role
        self.selectable = selectable
    }
}

public struct FolderStatus: Sendable, Equatable {
    public var uidValidity: UInt32
    public var uidNext: UInt32
    public var exists: Int
    /// HIGHESTMODSEQ when CONDSTORE is active, nil for NOMODSEQ or no CONDSTORE.
    public var highestModseq: UInt64?
    public init(uidValidity: UInt32, uidNext: UInt32, exists: Int, highestModseq: UInt64?) {
        self.uidValidity = uidValidity
        self.uidNext = uidNext
        self.exists = exists
        self.highestModseq = highestModseq
    }
}

/// Result of a QRESYNC SELECT (RFC 7162 §3.2.5).
public struct ResyncResult: Sendable, Equatable {
    public var status: FolderStatus
    public var vanished: [UInt32]
    public var changedFlags: [UInt32: MessageFlags]
    public init(status: FolderStatus, vanished: [UInt32], changedFlags: [UInt32: MessageFlags]) {
        self.status = status
        self.vanished = vanished
        self.changedFlags = changedFlags
    }
}

public struct GmailAttributes: Sendable, Equatable {
    public var messageID: UInt64
    public var threadID: UInt64
    public var labels: [String]
    public init(messageID: UInt64, threadID: UInt64, labels: [String]) {
        self.messageID = messageID
        self.threadID = threadID
        self.labels = labels
    }
}

public struct RemoteHeader: Sendable, Equatable {
    public var uid: UInt32
    public var messageID: String?
    public var inReplyTo: String?
    public var references: [String]
    public var subject: String
    public var from: MailAddress
    public var to: [MailAddress]
    public var cc: [MailAddress]
    public var replyTo: String?
    public var date: Date
    public var size: Int
    public var flags: MessageFlags
    public var hasAttachments: Bool
    public var listUnsubscribe: String?
    public var gmail: GmailAttributes?

    public init(uid: UInt32, messageID: String? = nil, inReplyTo: String? = nil, references: [String] = [],
                subject: String, from: MailAddress, to: [MailAddress] = [], cc: [MailAddress] = [], replyTo: String? = nil,
                date: Date, size: Int = 0, flags: MessageFlags = [], hasAttachments: Bool = false,
                listUnsubscribe: String? = nil, gmail: GmailAttributes? = nil) {
        self.uid = uid
        self.messageID = messageID
        self.inReplyTo = inReplyTo
        self.references = references
        self.subject = subject
        self.from = from
        self.to = to
        self.cc = cc
        self.replyTo = replyTo
        self.date = date
        self.size = size
        self.flags = flags
        self.hasAttachments = hasAttachments
        self.listUnsubscribe = listUnsubscribe
        self.gmail = gmail
    }

    /// Converts to the store's input type.
    public func incoming(accountID: String) -> IncomingHeader {
        IncomingHeader(uid: Int64(uid), message: MailMessage(
            accountID: accountID,
            gmMsgid: gmail.map { Int64(bitPattern: $0.messageID) },
            gmThrid: gmail.map { Int64(bitPattern: $0.threadID) },
            messageIDHeader: messageID, inReplyTo: inReplyTo,
            referencesHeader: references.isEmpty ? nil : references.map { "<\($0)>" }.joined(separator: " "),
            subject: subject.isEmpty ? "(sin asunto)" : subject, from: from, to: to, cc: cc, replyTo: replyTo,
            date: date, size: Int64(size), preview: "", flags: flags, hasAttachments: hasAttachments,
            gmLabels: gmail?.labels, listUnsubscribe: listUnsubscribe), references: references)
    }
}

/// Events from an IDLE session.
public enum IdleEvent: Sendable, Equatable {
    /// EXISTS grew: new mail.
    case newMessages
    /// EXPUNGE or VANISHED.
    case expunged
    /// FETCH with FLAGS.
    case flagsChanged
    /// BYE or a dropped connection.
    case disconnected
}

/// Credentials handed to the transport. The OAuth case resolves a fresh access token on demand,
/// so reconnects never reuse a stale token.
public enum TransportCredential: Sendable {
    case password(username: String, password: String)
    case oauth(username: String, accessToken: @Sendable () async throws -> String)
}

public enum TransportError: Error, Equatable, LocalizedError {
    case notConnected
    case authenticationFailed(String)
    case unsupported(String)
    case messageTooLarge(Int)
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: "Sin conexión con el servidor."
        case let .authenticationFailed(m): "No se pudo iniciar sesión: \(m)"
        case let .unsupported(m): "El servidor no admite \(m)."
        case let .messageTooLarge(n): "El correo es demasiado grande (\(n / 1_048_576) MB)."
        case let .server(m): m
        }
    }
}

/// The IMAP operations Gato needs. `SwiftMailTransport` implements it today; the sync engine,
/// the action queue and the tests only see this protocol, so the library can be swapped.
public protocol MailTransport: Sendable {
    func connect() async throws
    func disconnect() async
    func capabilities() async -> TransportCapabilities

    func listFolders() async throws -> [RemoteFolder]
    /// SELECT, with CONDSTORE when available.
    func select(_ path: String) async throws -> FolderStatus
    /// SELECT … (QRESYNC (uidvalidity modseq)). Only when `capabilities().qresync`.
    func selectResync(_ path: String, uidValidity: UInt32, modseq: UInt64) async throws -> ResyncResult
    /// Makes `path` the selected folder, skipping the SELECT round trip when it already is.
    /// Returns its UIDVALIDITY. For reading by UID; syncs use `select` for fresh counts.
    func ensureSelected(_ path: String) async throws -> UInt32

    /// UID FETCH headers (envelope, flags, size, structure, References) for UIDs ≥ `from`.
    func fetchHeaders(uidsFrom: UInt32) async throws -> [RemoteHeader]
    /// Headers of the last `count` messages by sequence number (first sync of a folder).
    func fetchLatestHeaders(count: Int, exists: Int) async throws -> [RemoteHeader]
    /// FLAGS for every message with UID in `range`.
    func fetchFlags(uids range: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags]
    /// CONDSTORE: flags changed since `modseq`.
    func fetchFlagsChanged(since modseq: UInt64) async throws -> [UInt32: MessageFlags]
    /// The full RFC 822 message (BODY.PEEK: does not set \\Seen), refusing anything larger than
    /// `maxBytes`. With `knownSize` (from the header sync) it skips asking the server for it.
    func fetchRawMessage(uid: UInt32, maxBytes: Int, knownSize: Int?) async throws -> Data
    /// Several full messages in one UID FETCH (BODY.PEEK), keyed by UID. Missing UIDs are absent.
    func fetchRawMessages(uids: [UInt32]) async throws -> [UInt32: Data]

    func store(_ flags: MessageFlags, add: Bool, uids: [UInt32]) async throws
    func move(uids: [UInt32], to path: String) async throws

    /// UID SEARCH in the selected folder (call `select` first). Returns matching UIDs.
    func search(_ query: SearchQuery) async throws -> [UInt32]
    /// Headers for specific UIDs of the selected folder.
    func fetchHeaders(uids: [UInt32]) async throws -> [RemoteHeader]

    /// APPEND a complete message (the Sent copy).
    func append(_ raw: Data, to path: String, flags: MessageFlags) async throws
    /// SELECTs `path` and searches it for a Message-ID (without angle brackets).
    func containsMessage(messageID: String, in path: String) async throws -> Bool

    /// Starts IDLE on a dedicated connection; the stream ends when `stopIdle` is called.
    func idle(_ path: String) async throws -> AsyncStream<IdleEvent>
    func stopIdle() async
}

extension MailTransport {
    public func ensureSelected(_ path: String) async throws -> UInt32 { try await select(path).uidValidity }

    public func fetchRawMessage(uid: UInt32, maxBytes: Int) async throws -> Data {
        try await fetchRawMessage(uid: uid, maxBytes: maxBytes, knownSize: nil)
    }

    public func fetchRawMessages(uids: [UInt32]) async throws -> [UInt32: Data] {
        var out: [UInt32: Data] = [:]
        for uid in uids { out[uid] = try? await fetchRawMessage(uid: uid, maxBytes: .max, knownSize: nil) }
        return out
    }
}

/// Builds transports for accounts.
public protocol MailTransportFactory: Sendable {
    func makeTransport(for account: Account, credential: TransportCredential) -> any MailTransport
}
