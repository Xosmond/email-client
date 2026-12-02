import Foundation

/// What a folder is for. Derived from SPECIAL-USE attributes (RFC 6154) or well-known names.
public enum FolderRole: String, Codable, Sendable, CaseIterable {
    case inbox, archive, trash, junk, sent, drafts, all, flagged, important, other
}

/// IMAP system flags the app tracks.
public struct MessageFlags: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let seen = MessageFlags(rawValue: 1 << 0)
    public static let flagged = MessageFlags(rawValue: 1 << 1)
    public static let answered = MessageFlags(rawValue: 1 << 2)
    public static let deleted = MessageFlags(rawValue: 1 << 3)
    public static let draft = MessageFlags(rawValue: 1 << 4)
}

public struct MailAddress: Codable, Sendable, Hashable {
    public var name: String?
    public var address: String
    public init(name: String?, address: String) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = (trimmed?.isEmpty ?? true) ? nil : trimmed
        self.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Name if present, else the address.
    public var displayName: String { name ?? address }

    /// Two-letter initials for avatars ("Marco Díaz" → "MD", "github.com" → "GI").
    public var initials: String {
        let source = name ?? address.split(separator: "@").first.map(String.init) ?? address
        let words = source.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "_" || $0 == "-" })
            .filter { $0.first?.isLetter ?? false }
        if words.count >= 2, let a = words[0].first, let b = words[1].first {
            return (String(a) + String(b)).uppercased()
        }
        return String(source.filter(\.isLetter).prefix(2)).uppercased()
    }
}

/// A mailbox folder on the server, with its sync checkpoint.
public struct Folder: Codable, Sendable, Hashable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case id
        case accountID = "account_id"
        case path
        case name
        case role
        case delimiter
        case uidValidity = "uid_validity"
        case uidNext = "uid_next"
        case highestModseq = "highest_modseq"
        case lastSeenUID = "last_seen_uid"
        case syncedAt = "synced_at"
    }

    public var id: Int64?
    public var accountID: String
    public var path: String
    public var name: String
    public var role: FolderRole
    public var delimiter: String?
    public var uidValidity: Int64?
    public var uidNext: Int64?
    public var highestModseq: Int64?
    public var lastSeenUID: Int64?
    public var syncedAt: Date?

    public init(id: Int64? = nil, accountID: String, path: String, name: String? = nil, role: FolderRole,
                delimiter: String? = nil, uidValidity: Int64? = nil, uidNext: Int64? = nil,
                highestModseq: Int64? = nil, lastSeenUID: Int64? = nil, syncedAt: Date? = nil) {
        self.id = id
        self.accountID = accountID
        self.path = path
        self.name = name ?? path.split(separator: Character(delimiter ?? "/")).last.map(String.init) ?? path
        self.role = role
        self.delimiter = delimiter
        self.uidValidity = uidValidity
        self.uidNext = uidNext
        self.highestModseq = highestModseq
        self.lastSeenUID = lastSeenUID
        self.syncedAt = syncedAt
    }
}

/// One message. On Gmail a message that carries several labels is stored once
/// (deduplicated by X-GM-MSGID) and linked to every folder through `message_folders`.
public struct MailMessage: Codable, Sendable, Hashable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case id
        case accountID = "account_id"
        case gmMsgid = "gm_msgid"
        case gmThrid = "gm_thrid"
        case messageIDHeader = "message_id_header"
        case inReplyTo = "in_reply_to"
        case referencesHeader = "references_header"
        case threadID = "thread_id"
        case subject
        case fromName = "from_name"
        case fromAddress = "from_address"
        case toJSON = "to_json"
        case ccJSON = "cc_json"
        case replyTo = "reply_to"
        case date
        case size
        case preview
        case isRead = "is_read"
        case isFlagged = "is_flagged"
        case isAnswered = "is_answered"
        case hasAttachments = "has_attachments"
        case gmLabels = "gm_labels"
        case listUnsubscribe = "list_unsubscribe"
    }

    public var id: Int64?
    public var accountID: String
    public var gmMsgid: Int64?
    public var gmThrid: Int64?
    public var messageIDHeader: String?
    public var inReplyTo: String?
    public var referencesHeader: String?
    public var threadID: String
    public var subject: String
    public var fromName: String?
    public var fromAddress: String
    public var toJSON: String
    public var ccJSON: String
    public var replyTo: String?
    public var date: Date
    public var size: Int64
    public var preview: String
    public var isRead: Bool
    public var isFlagged: Bool
    public var isAnswered: Bool
    public var hasAttachments: Bool
    public var gmLabels: String?
    public var listUnsubscribe: String?

    public init(id: Int64? = nil, accountID: String, gmMsgid: Int64? = nil, gmThrid: Int64? = nil,
                messageIDHeader: String? = nil, inReplyTo: String? = nil, referencesHeader: String? = nil,
                threadID: String = "", subject: String, from: MailAddress, to: [MailAddress] = [],
                cc: [MailAddress] = [], replyTo: String? = nil, date: Date, size: Int64 = 0,
                preview: String = "", flags: MessageFlags = [], hasAttachments: Bool = false,
                gmLabels: [String]? = nil, listUnsubscribe: String? = nil) {
        self.id = id
        self.accountID = accountID
        self.gmMsgid = gmMsgid
        self.gmThrid = gmThrid
        self.messageIDHeader = messageIDHeader
        self.inReplyTo = inReplyTo
        self.referencesHeader = referencesHeader
        self.threadID = threadID
        self.subject = subject
        self.fromName = from.name
        self.fromAddress = from.address
        self.toJSON = Self.encode(to)
        self.ccJSON = Self.encode(cc)
        self.replyTo = replyTo
        self.date = date
        self.size = size
        self.preview = preview
        self.isRead = flags.contains(.seen)
        self.isFlagged = flags.contains(.flagged)
        self.isAnswered = flags.contains(.answered)
        self.hasAttachments = hasAttachments
        self.gmLabels = gmLabels.map { Self.encode($0) }
        self.listUnsubscribe = listUnsubscribe
    }

    public var from: MailAddress { MailAddress(name: fromName, address: fromAddress) }
    public var to: [MailAddress] { Self.decode(toJSON) ?? [] }
    public var cc: [MailAddress] { Self.decode(ccJSON) ?? [] }

    public var flags: MessageFlags {
        var f: MessageFlags = []
        if isRead { f.insert(.seen) }
        if isFlagged { f.insert(.flagged) }
        if isAnswered { f.insert(.answered) }
        return f
    }

    static func encode<T: Encodable>(_ value: T) -> String {
        (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? "[]"
    }

    static func decode<T: Decodable>(_ json: String) -> T? {
        try? JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
}

/// Where a message lives: (folder, UID). `uid` is nil while a local move is pending.
public struct MessageLocation: Codable, Sendable, Hashable {
    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case folderID = "folder_id"
        case uid
    }

    public var messageID: Int64
    public var folderID: Int64
    public var uid: Int64?
    public init(messageID: Int64, folderID: Int64, uid: Int64?) {
        self.messageID = messageID
        self.folderID = folderID
        self.uid = uid
    }
}

/// The decoded body of a message, fetched on demand.
public struct MessageBody: Codable, Sendable, Hashable {
    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case html
        case text
        case fetchedAt = "fetched_at"
        case rawSize = "raw_size"
    }

    public var messageID: Int64
    public var html: String?
    public var text: String?
    public var fetchedAt: Date
    public var rawSize: Int64
    public init(messageID: Int64, html: String?, text: String?, fetchedAt: Date = Date(), rawSize: Int64 = 0) {
        self.messageID = messageID
        self.html = html
        self.text = text
        self.fetchedAt = fetchedAt
        self.rawSize = rawSize
    }
}

public struct MailAttachment: Codable, Sendable, Hashable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case id
        case messageID = "message_id"
        case partPath = "part_path"
        case filename
        case mimeType = "mime_type"
        case size
        case contentID = "content_id"
        case isInline = "is_inline"
        case data
    }

    public var id: Int64?
    public var messageID: Int64
    public var partPath: String
    public var filename: String
    public var mimeType: String
    public var size: Int64
    /// Content-ID without angle brackets, for `cid:` references.
    public var contentID: String?
    public var isInline: Bool
    public var data: Data?

    public init(id: Int64? = nil, messageID: Int64, partPath: String, filename: String, mimeType: String,
                size: Int64, contentID: String?, isInline: Bool, data: Data?) {
        self.id = id
        self.messageID = messageID
        self.partPath = partPath
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.contentID = contentID
        self.isInline = isInline
        self.data = data
    }
}

/// A message plus the context the lists need.
public struct MessageSummary: Sendable, Hashable, Identifiable {
    public var message: MailMessage
    public var account: Account
    /// Folder path and UID in the folder the summary was listed from (INBOX for the unified inbox).
    public var folderPath: String?
    public var uid: Int64?
    public var uidValidity: Int64?

    public var id: Int64 { message.id ?? -1 }

    public init(message: MailMessage, account: Account, folderPath: String? = nil, uid: Int64? = nil, uidValidity: Int64? = nil) {
        self.message = message
        self.account = account
        self.folderPath = folderPath
        self.uid = uid
        self.uidValidity = uidValidity
    }
}

/// Quick filters of the unified inbox, in the order the design shows them.
public enum InboxFilter: String, CaseIterable, Sendable, Identifiable {
    case unread, all, starred, today, attachments
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .unread: "No leídos"
        case .all: "Todo"
        case .starred: "Destacados"
        case .today: "Hoy"
        case .attachments: "Adjuntos"
        }
    }
}

/// Mailboxes of the "Buzones" screen that aggregate across accounts.
public enum UnifiedMailbox: String, CaseIterable, Sendable, Hashable, Identifiable {
    case inbox, snoozed, starred, drafts, sent, archive
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .inbox: "Entrada"
        case .snoozed: "Pospuestos"
        case .starred: "Destacados"
        case .drafts: "Borradores"
        case .sent: "Enviados"
        case .archive: "Archivo"
        }
    }
}
