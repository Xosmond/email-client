import Foundation
import SwiftSoup

public enum ComposeMode: String, Sendable, Hashable {
    case new, reply, replyAll, forward
}

/// The starting point of the compose screen for a reply or a forward.
public struct ComposeSeed: Sendable, Hashable {
    public var mode: ComposeMode
    public var accountID: String
    public var to: [MailAddress]
    public var cc: [MailAddress]
    public var subject: String
    /// Body text with the cursor meant to go at the top (starts with blank lines).
    public var body: String
    public var inReplyTo: String?
    public var references: [String]
    /// Local id of the original message (to mark it answered or archive it after sending).
    public var originalMessageID: Int64?
}

/// Reply / reply-all / forward rules. Pure functions, no I/O.
public enum ReplyComposer {
    public static func seed(_ mode: ComposeMode, original m: MailMessage, body: MessageBody?,
                            ownAddresses: Set<String>, now: Date = Date()) -> ComposeSeed {
        let own = Set(ownAddresses.map { $0.lowercased() })
        let text = plainText(from: body) ?? m.preview
        switch mode {
        case .forward:
            return ComposeSeed(mode: .forward, accountID: m.accountID, to: [], cc: [],
                               subject: forwardSubject(m.subject),
                               body: "\n\n" + forwardBlock(m, text: text),
                               inReplyTo: nil, references: [], originalMessageID: m.id)
        case .reply, .replyAll, .new:
            let (to, cc) = replyRecipients(m, own: own, all: mode == .replyAll)
            return ComposeSeed(mode: mode == .new ? .reply : mode, accountID: m.accountID, to: to, cc: cc,
                               subject: replySubject(m.subject),
                               body: "\n\n" + quote(text, from: m.from, date: m.date),
                               inReplyTo: m.messageIDHeader, references: references(of: m), originalMessageID: m.id)
        }
    }

    // MARK: Subjects

    static let replyPrefixes = ["re:", "res:", "aw:", "sv:", "rif:"]
    static let forwardPrefixes = ["fwd:", "fw:", "rv:", "tr:", "wg:", "enc:"]

    public static func replySubject(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if replyPrefixes.contains(where: { t.lowercased().hasPrefix($0) }) { return t }
        return "Re: " + (t == "(sin asunto)" ? "" : t)
    }

    public static func forwardSubject(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if forwardPrefixes.contains(where: { t.lowercased().hasPrefix($0) }) { return t }
        return "Fwd: " + (t == "(sin asunto)" ? "" : t)
    }

    // MARK: Recipients

    /// Reply goes to Reply-To (else From). If the original was sent by the user (replying
    /// from Sent), it goes to the original recipients instead. Reply-all adds every other
    /// To/Cc address, minus the user's own addresses and duplicates.
    public static func replyRecipients(_ m: MailMessage, own: Set<String>, all: Bool) -> (to: [MailAddress], cc: [MailAddress]) {
        let replyTo = m.replyTo.flatMap(AddressParser.parseOne)
        let primary = replyTo ?? m.from
        let fromIsMe = own.contains(m.from.address.lowercased()) && replyTo == nil
        let to = fromIsMe ? (m.to.isEmpty ? [m.from] : m.to) : [primary]
        guard all else { return (to, []) }
        var seen = Set(to.map { $0.address.lowercased() })
        var cc: [MailAddress] = []
        for a in m.to + m.cc {
            let key = a.address.lowercased()
            if own.contains(key) || seen.contains(key) { continue }
            seen.insert(key)
            cc.append(a)
        }
        return (to, cc)
    }

    public static func references(of m: MailMessage) -> [String] {
        var refs = m.referencesHeader.map(ThreadResolver.parseMessageIDs) ?? []
        if refs.isEmpty, let irt = m.inReplyTo { refs = [irt] }
        if let id = m.messageIDHeader, refs.last != id { refs.append(id) }
        return refs
    }

    // MARK: Body

    public static func quote(_ text: String, from: MailAddress, date: Date) -> String {
        let who = from.name.map { "\($0) <\(from.address)>" } ?? from.address
        let quoted = trimmed(text).components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        return "El \(spanishDate(date)), \(who) escribió:\n" + quoted
    }

    public static func forwardBlock(_ m: MailMessage, text: String) -> String {
        func list(_ a: [MailAddress]) -> String {
            a.map { addr in addr.name.map { "\($0) <\(addr.address)>" } ?? addr.address }.joined(separator: ", ")
        }
        var lines = ["---------- Mensaje reenviado ----------",
                     "De: " + list([m.from]),
                     "Fecha: " + spanishDate(m.date),
                     "Asunto: " + m.subject]
        if !m.to.isEmpty { lines.append("Para: " + list(m.to)) }
        if !m.cc.isEmpty { lines.append("Cc: " + list(m.cc)) }
        return lines.joined(separator: "\n") + "\n\n" + trimmed(text)
    }

    static func spanishDate(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "es_MX")
        df.dateFormat = "d MMM yyyy, HH:mm"
        return df.string(from: date)
    }

    static func trimmed(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The text to quote: the plain part when there is one, else the HTML flattened to lines.
    public static func plainText(from body: MessageBody?) -> String? {
        guard let body else { return nil }
        if let text = body.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return body.html.flatMap(htmlToText)
    }

    public static func htmlToText(_ html: String) -> String? {
        let mark = "\u{E000}" // private-use character standing in for line breaks
        guard let doc = try? SwiftSoup.parse(html) else { return nil }
        _ = try? doc.select("style, script, head, title").remove()
        for el in (try? doc.select("br").array()) ?? [] { _ = try? el.after(mark) }
        // Paragraph-like blocks end with a blank line, other blocks with a line break.
        for el in (try? doc.select("p, h1, h2, h3, h4, h5, h6, blockquote, table").array()) ?? [] {
            _ = try? el.append(mark + mark)
        }
        for el in (try? doc.select("div, li, tr").array()) ?? [] {
            _ = try? el.append(mark)
        }
        guard let text = try? doc.body()?.text() else { return nil }
        let lines = text.components(separatedBy: mark).map { $0.trimmingCharacters(in: .whitespaces) }
        // Collapse runs of blank lines.
        var out: [String] = []
        for line in lines where !(line.isEmpty && (out.last?.isEmpty ?? true)) { out.append(line) }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
