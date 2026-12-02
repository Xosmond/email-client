import Foundation
import GRDB

extension Account: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "accounts"
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

extension Folder: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "folders"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension MailMessage: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "messages"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension MessageLocation: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "message_folders"
}

extension MessageBody: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "bodies"
}

extension MailAttachment: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "attachments"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension PendingAction: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "actions"
    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

enum Schema {
    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.create(table: "accounts") { t in
                t.primaryKey("id", .text)
                t.column("kind", .text).notNull()
                t.column("label", .text).notNull()
                t.column("email", .text).notNull()
                t.column("username", .text).notNull()
                t.column("imap_host", .text).notNull()
                t.column("imap_port", .integer).notNull()
                t.column("smtp_host", .text)
                t.column("smtp_port", .integer)
                t.column("auth", .text).notNull()
                t.column("color_hex", .text).notNull()
                t.column("relay_enabled", .boolean).notNull().defaults(to: true)
                t.column("sort_order", .integer).notNull().defaults(to: 0)
                t.column("created_at", .datetime).notNull()
            }

            try db.create(table: "folders") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("account_id", .text).notNull().indexed().references("accounts", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.column("name", .text).notNull()
                t.column("role", .text).notNull()
                t.column("delimiter", .text)
                t.column("uid_validity", .integer)
                t.column("uid_next", .integer)
                t.column("highest_modseq", .integer)
                t.column("last_seen_uid", .integer)
                t.column("synced_at", .datetime)
                t.uniqueKey(["account_id", "path"])
            }

            try db.create(table: "messages") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("account_id", .text).notNull().references("accounts", onDelete: .cascade)
                t.column("gm_msgid", .integer)
                t.column("gm_thrid", .integer)
                t.column("message_id_header", .text)
                t.column("in_reply_to", .text)
                t.column("references_header", .text)
                t.column("thread_id", .text).notNull().indexed()
                t.column("subject", .text).notNull()
                t.column("from_name", .text)
                t.column("from_address", .text).notNull()
                t.column("to_json", .text).notNull()
                t.column("cc_json", .text).notNull()
                t.column("reply_to", .text)
                t.column("date", .datetime).notNull().indexed()
                t.column("size", .integer).notNull()
                t.column("preview", .text).notNull()
                t.column("is_read", .boolean).notNull()
                t.column("is_flagged", .boolean).notNull()
                t.column("is_answered", .boolean).notNull()
                t.column("has_attachments", .boolean).notNull()
                t.column("gm_labels", .text)
                t.column("list_unsubscribe", .text)
            }
            // Gmail: one row per X-GM-MSGID however many labels it has.
            try db.create(index: "messages_gm_msgid", on: "messages", columns: ["account_id", "gm_msgid"],
                          options: .unique, condition: Column("gm_msgid") != nil)
            try db.create(index: "messages_message_id", on: "messages", columns: ["account_id", "message_id_header"])

            // Folder membership: Gmail labels map to several rows for the same message.
            try db.create(table: "message_folders") { t in
                t.column("message_id", .integer).notNull().references("messages", onDelete: .cascade)
                t.column("folder_id", .integer).notNull().indexed().references("folders", onDelete: .cascade)
                t.column("uid", .integer)
                t.primaryKey(["message_id", "folder_id"])
            }
            try db.create(index: "message_folders_uid", on: "message_folders", columns: ["folder_id", "uid"],
                          options: .unique, condition: Column("uid") != nil)

            try db.create(table: "bodies") { t in
                t.primaryKey("message_id", .integer).references("messages", onDelete: .cascade)
                t.column("html", .text)
                t.column("text", .text)
                t.column("fetched_at", .datetime).notNull()
                t.column("raw_size", .integer).notNull()
            }

            try db.create(table: "attachments") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("message_id", .integer).notNull().indexed().references("messages", onDelete: .cascade)
                t.column("part_path", .text).notNull()
                t.column("filename", .text).notNull()
                t.column("mime_type", .text).notNull()
                t.column("size", .integer).notNull()
                t.column("content_id", .text)
                t.column("is_inline", .boolean).notNull()
                t.column("data", .blob)
            }

            try db.create(table: "actions") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("account_id", .text).notNull().indexed().references("accounts", onDelete: .cascade)
                t.column("kind", .text).notNull()
                t.column("message_ids_json", .text).notNull()
                t.column("source_folder_path", .text).notNull()
                t.column("source_folder_id", .integer)
                t.column("uid_validity", .integer)
                t.column("uids_json", .text).notNull()
                t.column("target_folder_path", .text)
                t.column("created_at", .datetime).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("next_attempt_at", .datetime).notNull()
                t.column("last_error", .text)
            }

            try db.create(table: "sender_prefs") { t in
                t.primaryKey("address", .text)
                t.column("allow_remote_images", .boolean).notNull()
            }

            // Full-text search. rowid = messages.id. Diacritics folded so "revision" finds "revisión".
            try db.execute(sql: """
                CREATE VIRTUAL TABLE messages_fts USING fts5(
                    subject, sender, preview, body,
                    tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER messages_fts_delete AFTER DELETE ON messages BEGIN
                    DELETE FROM messages_fts WHERE rowid = old.id;
                END;
                """)
        }
        return m
    }
}
