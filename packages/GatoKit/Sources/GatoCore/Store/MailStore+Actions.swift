import Foundation
import GRDB

extension MailStore {
    /// Applies an action to the local store immediately (the UI updates through observation)
    /// and queues the matching server operation(s), one per account and source folder.
    ///
    /// - Parameter sourceFolderPath: the folder the user acted from; defaults to the inbox.
    @discardableResult
    public func apply(_ kind: ActionKind, messageIDs: [Int64], sourceFolderPath: String? = nil,
                      targetFolderPath: String? = nil, now: Date = Date()) throws -> [PendingAction] {
        try writer.write { db in
            struct GroupKey: Hashable { var accountID: String; var folderID: Int64 }
            var groups: [GroupKey: [(messageID: Int64, uid: Int64?)]] = [:]
            var folders: [Int64: Folder] = [:]

            for messageID in messageIDs {
                guard let message = try MailMessage.fetchOne(db, key: messageID) else { continue }
                let locs = try MessageLocation.filter(Column("message_id") == messageID).fetchAll(db)
                var chosen: (Folder, Int64?)?
                for loc in locs {
                    guard let f = try Folder.fetchOne(db, key: loc.folderID) else { continue }
                    folders[loc.folderID] = f
                    if let sourceFolderPath, f.path == sourceFolderPath { chosen = (f, loc.uid); break }
                    if sourceFolderPath == nil, f.role == .inbox { chosen = (f, loc.uid); break }
                    if chosen == nil { chosen = (f, loc.uid) }
                }
                guard let (folder, uid) = chosen, let folderID = folder.id else { continue }
                groups[GroupKey(accountID: message.accountID, folderID: folderID), default: []].append((messageID, uid))
            }

            var queued: [PendingAction] = []
            for (key, items) in groups {
                guard let source = folders[key.folderID],
                      let account = try Account.fetchOne(db, key: key.accountID) else { continue }
                let ids = items.map(\.messageID)
                var targetPath = targetFolderPath
                var targetFolder: Folder?
                if kind.isMove {
                    if let targetFolderPath {
                        targetFolder = try Folder.filter(Column("account_id") == account.id && Column("path") == targetFolderPath).fetchOne(db)
                    } else if let role = kind.targetRole {
                        let lookupRole: FolderRole = (role == .archive && account.kind == .gmail) ? .all : role
                        targetFolder = try Self.folder(db, accountID: account.id, role: lookupRole)
                            ?? (role == .archive ? Self.folder(db, accountID: account.id, role: .archive) : nil)
                        targetPath = targetFolder?.path ?? Self.fallbackPath(for: role, kind: account.kind)
                    }
                    if targetFolder?.id == source.id { continue } // already there
                }

                // Local effect.
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                switch kind {
                case .markRead, .markUnread:
                    try db.execute(sql: "UPDATE messages SET is_read = ? WHERE id IN (\(placeholders))",
                                   arguments: StatementArguments([(kind == .markRead) as any DatabaseValueConvertible] + ids.map { $0 as any DatabaseValueConvertible }))
                case .flag, .unflag:
                    try db.execute(sql: "UPDATE messages SET is_flagged = ? WHERE id IN (\(placeholders))",
                                   arguments: StatementArguments([(kind == .flag) as any DatabaseValueConvertible] + ids.map { $0 as any DatabaseValueConvertible }))
                case .markAnswered:
                    try db.execute(sql: "UPDATE messages SET is_answered = 1 WHERE id IN (\(placeholders))",
                                   arguments: StatementArguments(ids))
                case .archive, .delete, .spam, .move:
                    try db.execute(sql: "DELETE FROM message_folders WHERE folder_id = ? AND message_id IN (\(placeholders))",
                                   arguments: StatementArguments([key.folderID] + ids))
                    if let targetID = targetFolder?.id {
                        for id in ids {
                            try db.execute(sql: "INSERT OR IGNORE INTO message_folders(message_id, folder_id, uid) VALUES (?, ?, NULL)",
                                           arguments: [id, targetID])
                        }
                    } else {
                        // No local copy of the target folder: the message leaves the store.
                        try Self.deleteOrphans(db)
                    }
                }

                let uids = items.compactMap(\.uid)
                guard !uids.isEmpty else { continue } // nothing on the server yet (sample data, pending move)
                var action = PendingAction(accountID: account.id, kind: kind, messageIDs: ids,
                                           sourceFolderPath: source.path, sourceFolderID: source.id,
                                           uidValidity: source.uidValidity, uids: uids,
                                           targetFolderPath: kind.isMove ? targetPath : nil, createdAt: now)
                try action.insert(db)
                queued.append(action)
            }
            return queued
        }
    }

    public static func fallbackPath(for role: FolderRole, kind: AccountKind) -> String {
        switch (role, kind) {
        case (.archive, .gmail): "[Gmail]/All Mail"
        case (.trash, .gmail): "[Gmail]/Trash"
        case (.junk, .gmail): "[Gmail]/Spam"
        case (.archive, .outlook): "Archive"
        case (.trash, .outlook): "Deleted Items"
        case (.junk, .outlook): "Junk Email"
        case (.trash, .icloud): "Deleted Messages"
        case (.archive, _): "Archive"
        case (.trash, _): "Trash"
        case (.junk, _): "Junk"
        case (.sent, .gmail): "[Gmail]/Sent Mail"
        case (.sent, .outlook): "Sent Items"
        case (.sent, .icloud): "Sent Messages"
        case (.sent, _): "Sent"
        default: "INBOX"
        }
    }

    public func dueActions(accountID: String? = nil, now: Date = Date()) throws -> [PendingAction] {
        try writer.read { db in
            var request = PendingAction.filter(Column("next_attempt_at") <= now)
            if let accountID { request = request.filter(Column("account_id") == accountID) }
            return try request.order(Column("id")).fetchAll(db)
        }
    }

    public func pendingActionCount() throws -> Int {
        try writer.read { db in try PendingAction.fetchCount(db) }
    }

    public func completeAction(id: Int64) throws {
        try writer.write { db in _ = try PendingAction.deleteOne(db, key: id) }
    }

    /// Records a failure and schedules a retry with backoff; gives up after `maxAttempts`
    /// (the next sync then restores the server's state).
    public func failAction(id: Int64, error: String, now: Date = Date()) throws {
        try writer.write { db in
            guard var action = try PendingAction.fetchOne(db, key: id) else { return }
            action.attempts += 1
            action.lastError = error
            if action.attempts >= PendingAction.maxAttempts {
                try action.delete(db)
            } else {
                action.nextAttemptAt = now.addingTimeInterval(PendingAction.backoff(attempts: action.attempts))
                try action.update(db)
            }
        }
    }
}
