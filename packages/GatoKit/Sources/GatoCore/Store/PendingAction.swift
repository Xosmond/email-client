import Foundation

/// User actions applied to the local store instantly and replayed against the server later.
public enum ActionKind: String, Codable, Sendable, CaseIterable {
    case archive, delete, spam, markRead, markUnread, flag, unflag, move
    /// \Answered after a reply is sent.
    case markAnswered

    /// Folder the messages end up in, for moving actions.
    public var targetRole: FolderRole? {
        switch self {
        case .archive: .archive
        case .delete: .trash
        case .spam: .junk
        default: nil
        }
    }

    public var isMove: Bool { self == .archive || self == .delete || self == .spam || self == .move }
}

/// A queued server operation. It remembers where the messages were on the server
/// (folder path + UIDVALIDITY + UIDs) when the user acted, because the local store has
/// already moved them.
public struct PendingAction: Codable, Sendable, Hashable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case id
        case accountID = "account_id"
        case kind
        case messageIdsJSON = "message_ids_json"
        case sourceFolderPath = "source_folder_path"
        case sourceFolderID = "source_folder_id"
        case uidValidity = "uid_validity"
        case uidsJSON = "uids_json"
        case targetFolderPath = "target_folder_path"
        case createdAt = "created_at"
        case attempts
        case nextAttemptAt = "next_attempt_at"
        case lastError = "last_error"
    }

    public var id: Int64?
    public var accountID: String
    public var kind: ActionKind
    public var messageIdsJSON: String
    public var sourceFolderPath: String
    public var sourceFolderID: Int64?
    public var uidValidity: Int64?
    public var uidsJSON: String
    public var targetFolderPath: String?
    public var createdAt: Date
    public var attempts: Int
    public var nextAttemptAt: Date
    public var lastError: String?

    public init(id: Int64? = nil, accountID: String, kind: ActionKind, messageIDs: [Int64], sourceFolderPath: String,
                sourceFolderID: Int64?, uidValidity: Int64?, uids: [Int64], targetFolderPath: String?,
                createdAt: Date = Date()) {
        self.id = id
        self.accountID = accountID
        self.kind = kind
        self.messageIdsJSON = MailMessage.encode(messageIDs)
        self.sourceFolderPath = sourceFolderPath
        self.sourceFolderID = sourceFolderID
        self.uidValidity = uidValidity
        self.uidsJSON = MailMessage.encode(uids)
        self.targetFolderPath = targetFolderPath
        self.createdAt = createdAt
        self.attempts = 0
        self.nextAttemptAt = createdAt
        self.lastError = nil
    }

    public var messageIDs: [Int64] { MailMessage.decode(messageIdsJSON) ?? [] }
    public var uids: [Int64] { MailMessage.decode(uidsJSON) ?? [] }

    /// Exponential backoff: 5 s, 10 s, 20 s … capped at 30 min.
    public static func backoff(attempts: Int) -> TimeInterval {
        min(1800, 5 * pow(2, Double(max(0, attempts - 1))))
    }

    /// After this many failures the action is dropped and the next sync restores server truth.
    public static let maxAttempts = 12
}
