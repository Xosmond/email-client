import Foundation

/// Conversation threading.
///
/// - Gmail: X-GM-THRID is authoritative → `gm:<thrid>`.
/// - Everyone else: References / In-Reply-To (RFC 5322 §3.6.4). A message joins the thread of
///   any already-known message it references; otherwise its thread is keyed by the root of its
///   References chain (so siblings that arrive before their parent still group together), or
///   by its own Message-ID when it starts a conversation.
public enum ThreadResolver {
    /// Extracts `<id>` tokens from a Message-ID / In-Reply-To / References value, without brackets.
    public static func parseMessageIDs(_ header: String) -> [String] {
        var ids: [String] = []
        var current: String?
        for ch in header {
            if ch == "<" {
                current = ""
            } else if ch == ">" {
                if let c = current?.trimmingCharacters(in: .whitespaces), !c.isEmpty { ids.append(c) }
                current = nil
            } else if current != nil, !ch.isWhitespace {
                current!.append(ch)
            }
        }
        if ids.isEmpty {
            // Some mailers omit the brackets.
            ids = header.split(whereSeparator: { $0.isWhitespace || $0 == "," })
                .map(String.init).filter { $0.contains("@") }
        }
        return ids
    }

    /// - Parameter lookup: thread id of an already-stored message with this Message-ID, if any.
    public static func threadID(gmailThreadID: UInt64?, messageID: String?, inReplyTo: String?,
                                references: [String], lookup: (String) -> String?) -> String {
        if let gmailThreadID { return "gm:\(gmailThreadID)" }
        var related = references
        if let inReplyTo, !related.contains(inReplyTo) { related.append(inReplyTo) }
        // Prefer the closest known ancestor.
        for id in related.reversed() {
            if let known = lookup(id) { return known }
        }
        if let root = references.first { return "mid:\(root)" }
        if let inReplyTo { return "mid:\(inReplyTo)" }
        if let messageID {
            if let known = lookup(messageID) { return known }
            return "mid:\(messageID)"
        }
        return "local:\(UUID().uuidString.lowercased())"
    }

    /// "Re: Fwd: RE: Asunto" → "Asunto", for display grouping.
    public static func normalizedSubject(_ subject: String) -> String {
        var s = subject.trimmingCharacters(in: .whitespaces)
        let prefixes = ["re:", "fw:", "fwd:", "rv:", "reenviar:", "aw:", "wg:", "tr:"]
        var changed = true
        while changed {
            changed = false
            for p in prefixes where s.lowercased().hasPrefix(p) {
                s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
        }
        return s
    }
}
