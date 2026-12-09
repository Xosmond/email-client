import Foundation
import GRDB

/// A header as received from the server, ready to be stored in one folder.
public struct IncomingHeader: Sendable {
    public var uid: Int64
    /// Prototype of the message row (id and threadID are filled by the store).
    public var message: MailMessage
    public var references: [String]

    public init(uid: Int64, message: MailMessage, references: [String]) {
        self.uid = uid
        self.message = message
        self.references = references
    }
}

/// SQLite store (GRDB). One DatabasePool shared by the app and, read-only, the notification extension.
public final class MailStore: Sendable {
    public let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Schema.migrator.migrate(writer)
    }

    /// Opens (or creates) the shared database. The file and its directory get Data Protection
    /// `completeUntilFirstUserAuthentication`, so the extension can read it while locked after the
    /// first unlock, and it is encrypted at rest before that.
    public static func open(at url: URL = SharedContainer.databaseURL) throws -> MailStore {
        var config = Configuration()
        #if os(iOS)
        config.observesSuspensionNotifications = true
        #endif
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        applyFileProtection(dir)
        let pool = try DatabasePool(path: url.path, configuration: config)
        let store = try MailStore(writer: pool)
        for suffix in ["", "-wal", "-shm"] {
            applyFileProtection(URL(fileURLWithPath: url.path + suffix))
        }
        return store
    }

    /// Read-only access for the notification extension.
    public static func openReadOnly(at url: URL = SharedContainer.databaseURL) -> MailStore? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var config = Configuration()
        config.readonly = true
        guard let pool = try? DatabasePool(path: url.path, configuration: config) else { return nil }
        return MailStore(readOnly: pool)
    }

    private init(readOnly writer: any DatabaseWriter) {
        self.writer = writer
    }

    public static func inMemory() throws -> MailStore {
        try MailStore(writer: DatabaseQueue())
    }

    static func applyFileProtection(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    // MARK: - Accounts

    public func save(_ account: Account) throws {
        try writer.write { db in try account.save(db) }
    }

    public func deleteAccount(id: String) throws {
        try writer.write { db in _ = try Account.deleteOne(db, key: id) }
    }

    public func accounts() throws -> [Account] {
        try writer.read { db in try Account.order(Column("sort_order"), Column("created_at")).fetchAll(db) }
    }

    public func account(id: String) throws -> Account? {
        try writer.read { db in try Account.fetchOne(db, key: id) }
    }

    // MARK: - Folders

    /// Inserts new folders and updates names/roles of known ones. Returns all folders of the account.
    @discardableResult
    public func upsertFolders(accountID: String, _ folders: [Folder]) throws -> [Folder] {
        try writer.write { db in
            for var f in folders {
                if var existing = try Folder.filter(Column("account_id") == accountID && Column("path") == f.path).fetchOne(db) {
                    existing.role = f.role
                    existing.name = f.name
                    existing.delimiter = f.delimiter
                    try existing.update(db)
                } else {
                    f.accountID = accountID
                    try f.insert(db)
                }
            }
            return try Folder.filter(Column("account_id") == accountID).fetchAll(db)
        }
    }

    public func folders(accountID: String) throws -> [Folder] {
        try writer.read { db in try Folder.filter(Column("account_id") == accountID).order(Column("path")).fetchAll(db) }
    }

    public func folder(accountID: String, role: FolderRole) throws -> Folder? {
        try writer.read { db in try Self.folder(db, accountID: accountID, role: role) }
    }

    public func folder(accountID: String, path: String) throws -> Folder? {
        try writer.read { db in try Folder.filter(Column("account_id") == accountID && Column("path") == path).fetchOne(db) }
    }

    static func folder(_ db: Database, accountID: String, role: FolderRole) throws -> Folder? {
        try Folder.filter(Column("account_id") == accountID && Column("role") == role.rawValue).order(Column("id")).fetchOne(db)
    }

    public func updateCheckpoint(folderID: Int64, uidValidity: Int64, uidNext: Int64?, highestModseq: Int64?,
                                 lastSeenUID: Int64?) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE folders SET uid_validity = ?, uid_next = ?, highest_modseq = ?,
                       last_seen_uid = COALESCE(?, last_seen_uid), synced_at = ?
                WHERE id = ?
                """, arguments: [uidValidity, uidNext, highestModseq, lastSeenUID, Date(), folderID])
        }
    }

    /// UIDVALIDITY changed: every stored UID of the folder is meaningless. Forget them.
    public func resetFolder(folderID: Int64, newUIDValidity: Int64) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM message_folders WHERE folder_id = ?", arguments: [folderID])
            try db.execute(sql: """
                UPDATE folders SET uid_validity = ?, uid_next = NULL, highest_modseq = NULL, last_seen_uid = NULL
                WHERE id = ?
                """, arguments: [newUIDValidity, folderID])
            try Self.deleteOrphans(db)
        }
    }

    // MARK: - Headers

    /// Stores headers fetched from `folder`. Deduplicates Gmail messages by X-GM-MSGID, resolves
    /// threads, keeps FTS in sync and never resurrects messages with a pending local action.
    public func upsertHeaders(_ headers: [IncomingHeader], in folder: Folder) throws {
        guard let folderID = folder.id else { return }
        try writer.write { db in
            let pending = try Self.pendingLocations(db)
            for h in headers {
                if pending.contains(LocationKey(folderID: folderID, uid: h.uid)) { continue }
                // 1. Already known at this UID: refresh flags.
                if let messageID = try Int64.fetchOne(db, sql: "SELECT message_id FROM message_folders WHERE folder_id = ? AND uid = ?",
                                                      arguments: [folderID, h.uid]) {
                    try Self.updateFlags(db, messageID: messageID, flags: h.message.flags, labels: h.message.gmLabels,
                                         skip: pending.messageIDs)
                    continue
                }
                // 2. Gmail: same message under another label.
                if let gm = h.message.gmMsgid,
                   let messageID = try Int64.fetchOne(db, sql: "SELECT id FROM messages WHERE account_id = ? AND gm_msgid = ?",
                                                      arguments: [folder.accountID, gm]) {
                    try MessageLocation(messageID: messageID, folderID: folderID, uid: h.uid).save(db)
                    try Self.updateFlags(db, messageID: messageID, flags: h.message.flags, labels: h.message.gmLabels,
                                         skip: pending.messageIDs)
                    continue
                }
                // 3. A local move landed here and the server assigned the UID.
                if let mid = h.message.messageIDHeader {
                    try db.execute(sql: """
                        UPDATE message_folders SET uid = ?
                        WHERE folder_id = ? AND uid IS NULL AND message_id IN
                              (SELECT id FROM messages WHERE account_id = ? AND message_id_header = ?)
                        """, arguments: [h.uid, folderID, folder.accountID, mid])
                    if db.changesCount > 0 { continue }
                }
                // 4. New message.
                var msg = h.message
                msg.accountID = folder.accountID
                msg.threadID = ThreadResolver.threadID(
                    gmailThreadID: msg.gmThrid.map { UInt64(bitPattern: $0) },
                    messageID: msg.messageIDHeader, inReplyTo: msg.inReplyTo, references: h.references,
                    lookup: { id in
                        try? String.fetchOne(db, sql: "SELECT thread_id FROM messages WHERE account_id = ? AND message_id_header = ? LIMIT 1",
                                             arguments: [folder.accountID, id])
                    })
                try msg.insert(db)
                guard let id = msg.id else { continue }
                try MessageLocation(messageID: id, folderID: folderID, uid: h.uid).insert(db)
                try db.execute(sql: "INSERT INTO messages_fts(rowid, subject, sender, preview, body) VALUES (?, ?, ?, ?, '')",
                               arguments: [id, msg.subject, "\(msg.fromName ?? "") \(msg.fromAddress)", msg.preview])
            }
        }
    }

    /// Applies server flags to messages of `folder`, skipping messages with pending local actions.
    public func applyFlags(_ flags: [Int64: MessageFlags], in folder: Folder) throws {
        guard let folderID = folder.id, !flags.isEmpty else { return }
        try writer.write { db in
            let pending = try Self.pendingLocations(db)
            for (uid, f) in flags {
                guard let messageID = try Int64.fetchOne(db, sql: "SELECT message_id FROM message_folders WHERE folder_id = ? AND uid = ?",
                                                         arguments: [folderID, uid]) else { continue }
                try Self.updateFlags(db, messageID: messageID, flags: f, labels: nil, skip: pending.messageIDs)
            }
        }
    }

    /// The server no longer has these UIDs in `folder`.
    public func removeUIDs(_ uids: [Int64], in folder: Folder) throws {
        guard let folderID = folder.id, !uids.isEmpty else { return }
        try writer.write { db in
            for chunk in stride(from: 0, to: uids.count, by: 500).map({ Array(uids[$0..<min($0 + 500, uids.count)]) }) {
                try db.execute(sql: "DELETE FROM message_folders WHERE folder_id = ? AND uid IN (\(chunk.map { _ in "?" }.joined(separator: ",")))",
                               arguments: StatementArguments([folderID] + chunk))
            }
            try Self.deleteOrphans(db)
        }
    }

    /// UIDs stored for `folder` in a range (used to detect expunges without QRESYNC).
    public func storedUIDs(in folder: Folder, from low: Int64 = 1) throws -> [Int64] {
        guard let folderID = folder.id else { return [] }
        return try writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT uid FROM message_folders WHERE folder_id = ? AND uid >= ? ORDER BY uid",
                               arguments: [folderID, low])
        }
    }

    static func updateFlags(_ db: Database, messageID: Int64, flags: MessageFlags, labels: String?, skip: Set<Int64>) throws {
        guard !skip.contains(messageID) else { return }
        try db.execute(sql: """
            UPDATE messages SET is_read = ?, is_flagged = ?, is_answered = ?, gm_labels = COALESCE(?, gm_labels)
            WHERE id = ?
            """, arguments: [flags.contains(.seen), flags.contains(.flagged), flags.contains(.answered), labels, messageID])
    }

    static func deleteOrphans(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM messages WHERE id NOT IN (SELECT message_id FROM message_folders)")
    }

    struct LocationKey: Hashable {
        var folderID: Int64
        var uid: Int64
    }

    struct PendingSet {
        var locations: Set<LocationKey> = []
        var messageIDs: Set<Int64> = []
        func contains(_ key: LocationKey) -> Bool { locations.contains(key) }
    }

    static func pendingLocations(_ db: Database) throws -> PendingSet {
        var set = PendingSet()
        for action in try PendingAction.fetchAll(db) {
            set.messageIDs.formUnion(action.messageIDs)
            if let folderID = action.sourceFolderID, action.kind.isMove {
                for uid in action.uids { set.locations.insert(LocationKey(folderID: folderID, uid: uid)) }
            }
        }
        return set
    }

    // MARK: - Queries

    /// Messages for a list, newest first.
    public func summaries(mailbox: UnifiedMailbox = .inbox, filter: InboxFilter = .all, accountID: String? = nil,
                          now: Date = Date(), calendar: Calendar = .current, limit: Int = 500) throws -> [MessageSummary] {
        try writer.read { db in try Self.summaries(db, mailbox: mailbox, filter: filter, accountID: accountID,
                                                   now: now, calendar: calendar, limit: limit) }
    }

    public static func summaries(_ db: Database, mailbox: UnifiedMailbox, filter: InboxFilter, accountID: String?,
                                 now: Date, calendar: Calendar, limit: Int) throws -> [MessageSummary] {
        let accounts = Dictionary(uniqueKeysWithValues: try Account.fetchAll(db).map { ($0.id, $0) })
        var conditions: [String] = []
        var args: [any DatabaseValueConvertible] = []
        switch mailbox {
        case .inbox: conditions.append("f.role = 'inbox'")
        case .archive: conditions.append("f.role IN ('archive', 'all')")
        case .sent: conditions.append("f.role = 'sent'")
        case .drafts: conditions.append("f.role = 'drafts'")
        case .starred: conditions.append("m.is_flagged = 1 AND f.role NOT IN ('trash', 'junk')")
        case .snoozed: conditions.append("0") // snoozing comes in a later phase
        }
        switch filter {
        case .all: break
        case .unread: conditions.append("m.is_read = 0")
        case .starred: conditions.append("m.is_flagged = 1")
        case .today:
            conditions.append("m.date >= ?")
            args.append(calendar.startOfDay(for: now))
        case .attachments: conditions.append("m.has_attachments = 1")
        }
        if let accountID {
            conditions.append("m.account_id = ?")
            args.append(accountID)
        }
        args.append(limit)
        let sql = """
            SELECT m.*, f.path AS loc_path, mf.uid AS loc_uid, f.uid_validity AS loc_uidv
            FROM messages m
            JOIN message_folders mf ON mf.message_id = m.id
            JOIN folders f ON f.id = mf.folder_id
            WHERE \(conditions.joined(separator: " AND "))
            GROUP BY m.id
            ORDER BY m.date DESC
            LIMIT ?
            """
        return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).compactMap { row in
            let message = try MailMessage(row: row)
            guard let account = accounts[message.accountID] else { return nil }
            return MessageSummary(message: message, account: account, folderPath: row["loc_path"],
                                  uid: row["loc_uid"], uidValidity: row["loc_uidv"])
        }
    }

    public func unreadCount(mailbox: UnifiedMailbox = .inbox, accountID: String? = nil) throws -> Int {
        try writer.read { db in try Self.unreadCount(db, mailbox: mailbox, accountID: accountID) }
    }

    public static func unreadCount(_ db: Database, mailbox: UnifiedMailbox, accountID: String?) throws -> Int {
        let role: String
        switch mailbox {
        case .inbox: role = "f.role = 'inbox' AND m.is_read = 0"
        case .starred: role = "m.is_flagged = 1 AND f.role NOT IN ('trash', 'junk')"
        case .drafts: role = "f.role = 'drafts'"
        default: return 0
        }
        var sql = """
            SELECT COUNT(DISTINCT m.id) FROM messages m
            JOIN message_folders mf ON mf.message_id = m.id JOIN folders f ON f.id = mf.folder_id
            WHERE \(role)
            """
        var args: [any DatabaseValueConvertible] = []
        if let accountID { sql += " AND m.account_id = ?"; args.append(accountID) }
        return try Int.fetchOne(db, sql: sql, arguments: StatementArguments(args)) ?? 0
    }

    public func message(id: Int64) throws -> MailMessage? {
        try writer.read { db in try MailMessage.fetchOne(db, key: id) }
    }

    /// The message a push notification points to.
    public func message(for route: NotificationRoute) throws -> MessageSummary? {
        try writer.read { db in
            let sql = """
                SELECT m.*, f.path AS loc_path, mf.uid AS loc_uid, f.uid_validity AS loc_uidv
                FROM messages m JOIN message_folders mf ON mf.message_id = m.id JOIN folders f ON f.id = mf.folder_id
                WHERE m.account_id = ? AND f.path = ? AND mf.uid = ? AND f.uid_validity = ?
                LIMIT 1
                """
            guard let row = try Row.fetchOne(db, sql: sql, arguments: [route.accountID, route.mailbox,
                                                                       Int64(route.uid), Int64(route.uidValidity)]),
                  let account = try Account.fetchOne(db, key: route.accountID) else { return nil }
            return MessageSummary(message: try MailMessage(row: row), account: account, folderPath: row["loc_path"],
                                  uid: row["loc_uid"], uidValidity: row["loc_uidv"])
        }
    }

    /// Where a message lives on the server.
    public func locations(messageID: Int64) throws -> [(folder: Folder, uid: Int64?)] {
        try writer.read { db in
            let locs = try MessageLocation.filter(Column("message_id") == messageID).fetchAll(db)
            return try locs.compactMap { loc in
                guard let f = try Folder.fetchOne(db, key: loc.folderID) else { return nil }
                return (f, loc.uid)
            }
        }
    }

    /// Full-text search across accounts (free text plus operators, see `SearchQuery`).
    public func search(_ text: String, accountID: String? = nil, limit: Int = 200) throws -> [MessageSummary] {
        try search(SearchQuery.parse(text), accountID: accountID, limit: limit)
    }

    public func search(_ q: SearchQuery, accountID: String? = nil, limit: Int = 200) throws -> [MessageSummary] {
        guard !q.isEmpty else { return [] }
        return try writer.read { db in
            let accounts = try Account.fetchAll(db)
            let allowed = q.accounts(from: accounts, restrictedTo: accountID)
            guard !allowed.isEmpty else { return [] }

            var conditions: [String] = ["m.account_id IN (\(allowed.map { _ in "?" }.joined(separator: ",")))"]
            var args: [any DatabaseValueConvertible] = allowed.map(\.id)
            var join = ""
            let pattern = Self.ftsPattern(q)
            if !pattern.isEmpty {
                join = "JOIN messages_fts ON messages_fts.rowid = m.id"
                conditions.append("messages_fts MATCH ?")
                args.append(pattern)
            }
            for f in q.from {
                conditions.append("(m.from_address LIKE ? ESCAPE '\\' OR m.from_name LIKE ? ESCAPE '\\')")
                args += [Self.like(f), Self.like(f)]
            }
            for t in q.to {
                conditions.append("(m.to_json LIKE ? ESCAPE '\\' OR m.cc_json LIKE ? ESCAPE '\\')")
                args += [Self.like(t), Self.like(t)]
            }
            if q.hasAttachment { conditions.append("m.has_attachments = 1") }
            if let unread = q.isUnread { conditions.append("m.is_read = ?"); args.append(!unread) }
            if q.isStarred { conditions.append("m.is_flagged = 1") }
            if let after = q.after { conditions.append("m.date >= ?"); args.append(after) }
            if let before = q.before { conditions.append("m.date < ?"); args.append(before) }
            args.append(limit)
            // One row per message; prefer a location outside Trash/Spam when there are several.
            let sql = """
                SELECT m.*, f.path AS loc_path, mf.uid AS loc_uid, f.uid_validity AS loc_uidv,
                       MIN(CASE f.role WHEN 'trash' THEN 2 WHEN 'junk' THEN 2 ELSE 0 END) AS rank
                FROM messages m \(join)
                JOIN message_folders mf ON mf.message_id = m.id
                JOIN folders f ON f.id = mf.folder_id
                WHERE \(conditions.joined(separator: " AND "))
                GROUP BY m.id
                ORDER BY m.date DESC
                LIMIT ?
                """
            let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).compactMap { row in
                let message = try MailMessage(row: row)
                guard let account = byID[message.accountID] else { return nil }
                return MessageSummary(message: message, account: account, folderPath: row["loc_path"],
                                      uid: row["loc_uid"], uidValidity: row["loc_uidv"])
            }
        }
    }

    /// Summaries for known message ids (server search hits), newest first.
    public func summaries(ids: [Int64]) throws -> [MessageSummary] {
        guard !ids.isEmpty else { return [] }
        return try writer.read { db in
            let byID = Dictionary(uniqueKeysWithValues: try Account.fetchAll(db).map { ($0.id, $0) })
            let sql = """
                SELECT m.*, f.path AS loc_path, mf.uid AS loc_uid, f.uid_validity AS loc_uidv
                FROM messages m JOIN message_folders mf ON mf.message_id = m.id JOIN folders f ON f.id = mf.folder_id
                WHERE m.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
                GROUP BY m.id ORDER BY m.date DESC
                """
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(ids)).compactMap { row in
                let message = try MailMessage(row: row)
                guard let account = byID[message.accountID] else { return nil }
                return MessageSummary(message: message, account: account, folderPath: row["loc_path"],
                                      uid: row["loc_uid"], uidValidity: row["loc_uidv"])
            }
        }
    }

    /// Local message ids for server UIDs of one folder.
    public func messageIDs(folderID: Int64, uids: [Int64]) throws -> [Int64] {
        guard !uids.isEmpty else { return [] }
        return try writer.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT message_id FROM message_folders WHERE folder_id = ? AND uid IN (\(uids.map { _ in "?" }.joined(separator: ",")))
                """, arguments: StatementArguments([folderID] + uids))
        }
    }

    /// Free text and subject words → FTS5: every word must match as a prefix, phrases stay
    /// phrases, and quotes inside the text are dropped so the user cannot inject FTS syntax.
    static func ftsPattern(_ q: SearchQuery) -> String {
        func phrase(_ s: String) -> String? {
            let words = s.replacingOccurrences(of: "\"", with: " ").split(whereSeparator: { $0.isWhitespace })
            guard !words.isEmpty else { return nil }
            return "\"\(words.joined(separator: " "))\"*"
        }
        let free = q.terms.compactMap(phrase)
        let subject = q.subject.compactMap(phrase).map { "subject : \($0)" }
        return (free + subject).joined(separator: " ")
    }

    static func ftsPattern(_ text: String) -> String { ftsPattern(SearchQuery.parse(text)) }

    static func like(_ s: String) -> String {
        "%" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "%"
    }

    // MARK: - Bodies

    public func saveBody(messageID: Int64, parsed: ParsedMessage, rawSize: Int) throws {
        try saveBodies([(messageID, parsed, rawSize)])
    }

    /// Stores several bodies in one transaction (prefetch), so the UI is notified once.
    public func saveBodies(_ items: [(messageID: Int64, parsed: ParsedMessage, rawSize: Int)]) throws {
        guard !items.isEmpty else { return }
        try writer.write { db in
            for (messageID, parsed, rawSize) in items {
                try MessageBody(messageID: messageID, html: parsed.html, text: parsed.text, rawSize: Int64(rawSize)).save(db)
                try db.execute(sql: "DELETE FROM attachments WHERE message_id = ?", arguments: [messageID])
                for a in parsed.attachments + parsed.inlineParts {
                    var row = MailAttachment(messageID: messageID, partPath: a.partPath, filename: a.filename,
                                             mimeType: a.mimeType, size: Int64(a.data.count), contentID: a.contentID,
                                             isInline: a.isInline, data: a.data)
                    try row.insert(db)
                }
                // Only touch the row when the list would show something new (preview, paperclip):
                // an untouched row does not wake the UI's observation.
                let hasAttachments = !parsed.attachments.isEmpty
                try db.execute(sql: """
                    UPDATE messages SET has_attachments = ?, preview = CASE WHEN preview = '' THEN ? ELSE preview END
                    WHERE id = ? AND (has_attachments != ? OR (preview = '' AND ? != ''))
                    """, arguments: [hasAttachments, parsed.previewText, messageID, hasAttachments, parsed.previewText])
                let bodyText = parsed.text ?? parsed.html.map(HTMLSanitizer.plainText(fromHTML:)) ?? ""
                try db.execute(sql: "UPDATE messages_fts SET body = ? WHERE rowid = ?", arguments: [bodyText, messageID])
            }
        }
    }

    /// Prefetch candidates: newest messages of a folder since `since`, without a stored body,
    /// with a UID and at most `maxBytes` (size from the header sync; 0 = unknown, allowed).
    public func bodyPrefetchCandidates(folderID: Int64, since: Date, maxBytes: Int64, limit: Int) throws
        -> [(messageID: Int64, uid: Int64, size: Int64)] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, mf.uid, m.size FROM message_folders mf
                JOIN messages m ON m.id = mf.message_id
                LEFT JOIN bodies b ON b.message_id = m.id
                WHERE mf.folder_id = ? AND mf.uid IS NOT NULL AND b.message_id IS NULL
                  AND m.date >= ? AND m.size <= ?
                ORDER BY m.date DESC LIMIT ?
                """, arguments: [folderID, since, maxBytes, limit])
                .map { (messageID: $0[0], uid: $0[1], size: $0[2]) }
        }
    }

    public func body(messageID: Int64) throws -> MessageBody? {
        try writer.read { db in try MessageBody.fetchOne(db, key: messageID) }
    }

    public func attachments(messageID: Int64) throws -> [MailAttachment] {
        try writer.read { db in
            try MailAttachment.filter(Column("message_id") == messageID).order(Column("part_path")).fetchAll(db)
        }
    }

    /// Inline part for a `cid:` URL, only from the same message.
    public func inlinePart(messageID: Int64, contentID: String) throws -> MailAttachment? {
        let cid = contentID.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        return try writer.read { db in
            try MailAttachment.fetchOne(db, sql: """
                SELECT * FROM attachments WHERE message_id = ? AND content_id = ? COLLATE NOCASE LIMIT 1
                """, arguments: [messageID, cid])
        }
    }

    // MARK: - Sender preferences

    public func allowsRemoteImages(from address: String) throws -> Bool {
        try writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT allow_remote_images FROM sender_prefs WHERE address = ?",
                              arguments: [address.lowercased()]) ?? false
        }
    }

    public func setAllowsRemoteImages(_ allow: Bool, from address: String) throws {
        try writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO sender_prefs(address, allow_remote_images) VALUES (?, ?)",
                           arguments: [address.lowercased(), allow])
        }
    }
}
