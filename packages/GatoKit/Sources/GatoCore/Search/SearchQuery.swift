import Foundation

/// What the user typed in the search bar, split into free text and operators.
///
/// Operators (Spanish or English, case-insensitive; values may be quoted):
///   de: / from:            sender name or address
///   para: / to:            To or Cc
///   asunto: / subject:     words in the subject
///   tiene:adjunto / has:attachment
///   es:noleido / is:unread,  es:leido / is:read,  es:destacado / is:starred
///   despues: / after: / desde:   on or after a date (2026-12-01, 1/12/2026, hoy, ayer)
///   antes: / before: / hasta:    before a date
///   cuenta: / account:     account label or address ("trabajo", "gmail")
/// Anything else is free text; "quoted words" are a phrase.
public struct SearchQuery: Sendable, Equatable {
    public var terms: [String] = []
    public var from: [String] = []
    public var to: [String] = []
    public var subject: [String] = []
    public var hasAttachment = false
    public var isUnread: Bool?
    public var isStarred = false
    public var after: Date?
    public var before: Date?
    public var account: String?

    public init() {}

    public var isEmpty: Bool {
        terms.isEmpty && from.isEmpty && to.isEmpty && subject.isEmpty && !hasAttachment && isUnread == nil
            && !isStarred && after == nil && before == nil && account == nil
    }

    /// True when the server can narrow the search (flags or dates alone would match too much).
    public var hasServerCriteria: Bool { !terms.isEmpty || !from.isEmpty || !to.isEmpty || !subject.isEmpty }

    public static func parse(_ input: String, now: Date = Date(), calendar: Calendar = .current) -> SearchQuery {
        var q = SearchQuery()
        for token in tokenize(input) {
            guard let key = token.key else {
                q.terms.append(token.value)
                continue
            }
            let value = token.value
            let folded = fold(value)
            switch fold(key) {
            case "de", "from": q.from.append(value)
            case "para", "to": q.to.append(value)
            case "asunto", "subject": q.subject.append(value)
            case "tiene", "has":
                if ["adjunto", "adjuntos", "attachment", "attachments", "archivo"].contains(folded) { q.hasAttachment = true }
                else { q.terms.append(value) }
            case "es", "is":
                switch folded {
                case "noleido", "no-leido", "sinleer", "unread", "nuevo": q.isUnread = true
                case "leido", "read": q.isUnread = false
                case "destacado", "starred", "flagged", "estrella": q.isStarred = true
                default: q.terms.append(value)
                }
            case "despues", "after", "desde", "since":
                if let d = date(value, now: now, calendar: calendar) { q.after = d } else { q.terms.append(token.raw) }
            case "antes", "before", "hasta":
                if let d = date(value, now: now, calendar: calendar) { q.before = d } else { q.terms.append(token.raw) }
            case "cuenta", "account", "en", "in":
                q.account = value
            default:
                // "http://…" or "re:" in a subject: not an operator, keep the text.
                q.terms.append(token.raw)
            }
        }
        return q
    }

    // MARK: Tokens

    struct Token: Equatable {
        var key: String?
        var value: String
        var raw: String
    }

    static func tokenize(_ s: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var inQuotes = false
        func flush() {
            let raw = current.trimmingCharacters(in: .whitespaces)
            current = ""
            guard !raw.isEmpty else { return }
            if let colon = raw.firstIndex(of: ":"), raw.first != "\"", colon != raw.startIndex {
                let key = String(raw[..<colon])
                let value = unquote(String(raw[raw.index(after: colon)...]))
                if !value.isEmpty, key.allSatisfy(\.isLetter) {
                    tokens.append(Token(key: key, value: value, raw: unquote(raw)))
                    return
                }
            }
            tokens.append(Token(key: nil, value: unquote(raw), raw: unquote(raw)))
        }
        for ch in s {
            if ch == "\"" || ch == "“" || ch == "”" {
                inQuotes.toggle()
                current.append("\"")
            } else if ch.isWhitespace, !inQuotes {
                flush()
            } else {
                current.append(ch)
            }
        }
        flush()
        return tokens.filter { !$0.value.isEmpty }
    }

    static func unquote(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// Lowercased, accents removed: "Después" → "despues".
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "es")).lowercased()
    }

    static func date(_ s: String, now: Date, calendar: Calendar) -> Date? {
        switch fold(s) {
        case "hoy", "today": return calendar.startOfDay(for: now)
        case "ayer", "yesterday": return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        default: break
        }
        for format in ["yyyy-MM-dd", "d/M/yyyy", "d/M/yy", "d-M-yyyy", "yyyy/M/d"] {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.calendar = calendar
            df.timeZone = calendar.timeZone
            df.dateFormat = format
            df.isLenient = false
            if let d = df.date(from: s) { return calendar.startOfDay(for: d) }
        }
        return nil
    }
}

extension SearchQuery {
    /// Accounts the query applies to (`cuenta:` matches the label, the provider or part of the address).
    public func accounts(from all: [Account], restrictedTo accountID: String? = nil) -> [Account] {
        var out = all
        if let accountID { out = out.filter { $0.id == accountID } }
        if let hint = account.map(Self.fold) {
            out = out.filter { Self.fold($0.label) == hint || Self.fold($0.email).contains(hint)
                || Self.fold($0.kind.displayName) == hint }
        }
        return out
    }
}
