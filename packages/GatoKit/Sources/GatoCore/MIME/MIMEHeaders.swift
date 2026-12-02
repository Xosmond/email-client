import Foundation

/// Unfolded header fields in wire order.
public struct MIMEHeaders: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        /// Raw (undecoded) value with folding removed.
        public var value: String
    }

    public var fields: [Field]

    public init(fields: [Field] = []) { self.fields = fields }

    /// First raw value of `name` (case-insensitive).
    public subscript(_ name: String) -> String? {
        let lower = name.lowercased()
        return fields.first { $0.name.lowercased() == lower }?.value
    }

    public func all(_ name: String) -> [String] {
        let lower = name.lowercased()
        return fields.filter { $0.name.lowercased() == lower }.map(\.value)
    }

    /// First value of `name` with RFC 2047 encoded-words decoded.
    public func decoded(_ name: String) -> String? {
        self[name].map(EncodedWord.decode)
    }

    /// Parses a header block (bytes up to, not including, the blank line).
    static func parse(_ bytes: ArraySlice<UInt8>, maxBytes: Int) throws -> MIMEHeaders {
        guard bytes.count <= maxBytes else { throw MIMEError.headerTooLarge }
        var fields: [Field] = []
        var currentName: String?
        var currentValue = ""
        for line in Bytes.lines(bytes) {
            if line.isEmpty { continue }
            if line.first == 0x20 || line.first == 0x09 {
                // Folded continuation.
                if currentName != nil { currentValue += " " + Bytes.string(line).trimmingCharacters(in: .whitespaces) }
                continue
            }
            if let name = currentName { fields.append(Field(name: name, value: currentValue)) }
            currentName = nil
            guard let colon = line.firstIndex(of: 0x3A) else { continue }
            let name = Bytes.string(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else { continue }
            currentName = name
            currentValue = Bytes.string(line[(colon + 1)...]).trimmingCharacters(in: .whitespaces)
        }
        if let name = currentName { fields.append(Field(name: name, value: currentValue)) }
        return MIMEHeaders(fields: fields)
    }
}

/// `type/subtype; param=value` (Content-Type) or `attachment; filename=...` (Content-Disposition),
/// including RFC 2231 extended and continued parameters.
public struct HeaderValueWithParameters: Sendable, Equatable {
    public var value: String
    public var parameters: [String: String]

    public init(_ raw: String) {
        var parts = HeaderValueWithParameters.splitParameters(raw)
        value = parts.isEmpty ? "" : parts.removeFirst().trimmingCharacters(in: .whitespaces).lowercased()
        var simple: [String: String] = [:]
        var extended: [String: [(index: Int, encoded: Bool, value: String)]] = [:]
        for part in parts {
            guard let eq = part.firstIndex(of: "=") else { continue }
            var key = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 {
                val = String(val.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            }
            // RFC 2231: name*=charset'lang'value, name*0=..., name*0*=...
            if let star = key.firstIndex(of: "*") {
                let base = String(key[..<star])
                let rest = key[key.index(after: star)...]
                var encoded = false
                var index = 0
                if rest.isEmpty {
                    encoded = true
                } else {
                    var digits = String(rest)
                    if digits.hasSuffix("*") { encoded = true; digits.removeLast() }
                    index = Int(digits) ?? 0
                }
                extended[base, default: []].append((index, encoded, val))
                continue
            }
            key = key.trimmingCharacters(in: .whitespaces)
            simple[key] = val
        }
        for (name, pieces) in extended {
            let sorted = pieces.sorted { $0.index < $1.index }
            var charset = "utf-8"
            var bytes: [UInt8] = []
            for (i, piece) in sorted.enumerated() {
                var v = piece.value
                if piece.encoded, i == 0 {
                    let comps = v.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if comps.count == 3 {
                        charset = comps[0].isEmpty ? "utf-8" : String(comps[0])
                        v = String(comps[2])
                    }
                }
                bytes += piece.encoded ? Self.percentDecode(v) : Array(v.utf8)
            }
            simple[name] = Charsets.decode(bytes, charset: charset)
        }
        // Some mailers send RFC 2047 encoded words inside parameters (non-standard but common).
        parameters = simple.mapValues { $0.contains("=?") ? EncodedWord.decode($0) : $0 }
    }

    private static func percentDecode(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var it = Array(s.utf8)[...]
        while let c = it.popFirst() {
            if c == 0x25, it.count >= 2, let v = UInt8(String(decoding: it.prefix(2), as: UTF8.self), radix: 16) {
                out.append(v)
                it = it.dropFirst(2)
            } else {
                out.append(c)
            }
        }
        return out
    }

    /// Splits on ';' outside quoted strings.
    private static func splitParameters(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in raw {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" && inQuotes { current.append(ch); escaped = true; continue }
            if ch == "\"" { inQuotes.toggle() }
            if ch == ";" && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty || result.isEmpty { result.append(current) }
        return result
    }
}

/// RFC 2047 encoded-word decoding: `=?charset?B|Q?text?=`.
public enum EncodedWord {
    public static func decode(_ input: String) -> String {
        guard input.contains("=?") else { return input }
        var output = ""
        var rest = Substring(input)
        var pendingWhitespace = ""
        var lastWasEncoded = false
        while !rest.isEmpty {
            if let range = rest.range(of: "=?"), let word = parseWord(rest[range.lowerBound...]) {
                let before = rest[..<range.lowerBound]
                if !before.isEmpty {
                    // Whitespace between two encoded words is dropped (RFC 2047 §6.2).
                    if lastWasEncoded && before.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }) {
                        pendingWhitespace = ""
                    } else {
                        output += pendingWhitespace + before
                        pendingWhitespace = ""
                    }
                }
                output += word.text
                rest = rest[word.end...]
                lastWasEncoded = true
            } else {
                output += pendingWhitespace + rest
                break
            }
        }
        return output
    }

    private static func parseWord(_ s: Substring) -> (text: String, end: Substring.Index)? {
        // =?charset?enc?text?=
        let body = s.dropFirst(2)
        guard let q1 = body.firstIndex(of: "?") else { return nil }
        let charsetFull = body[..<q1]
        let afterCharset = body[body.index(after: q1)...]
        guard let q2 = afterCharset.firstIndex(of: "?") else { return nil }
        let enc = afterCharset[..<q2].uppercased()
        let textStart = afterCharset.index(after: q2)
        guard let endRange = afterCharset[textStart...].range(of: "?=") else { return nil }
        let text = afterCharset[textStart..<endRange.lowerBound]
        guard !text.contains(" ") else { return nil }
        // charset may carry a language: utf-8*es
        let charset = charsetFull.split(separator: "*").first.map(String.init) ?? "utf-8"
        let bytes: [UInt8]
        switch enc {
        case "B":
            guard let d = TransferEncoding.decodeBase64(Array(text.utf8)) else { return nil }
            bytes = d
        case "Q":
            bytes = TransferEncoding.decodeQuotedPrintable(Array(text.utf8), headerMode: true)
        default:
            return nil
        }
        return (Charsets.decode(bytes, charset: charset), endRange.upperBound)
    }
}

public enum AddressParser {
    /// Parses an address-list header value: `"Díaz, Marco" <marco@x.com>, ana@y.com`.
    public static func parseList(_ raw: String) -> [MailAddress] {
        var result: [MailAddress] = []
        var current = ""
        var inQuotes = false
        var angle = 0
        for ch in raw {
            if ch == "\"" { inQuotes.toggle() }
            if !inQuotes {
                if ch == "<" { angle += 1 }
                if ch == ">" { angle = max(0, angle - 1) }
            }
            if (ch == "," || ch == ";") && !inQuotes && angle == 0 {
                if let a = parseOne(current) { result.append(a) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        if let a = parseOne(current) { result.append(a) }
        return result
    }

    public static func parseOne(_ raw: String) -> MailAddress? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Group syntax "Team: a@x, b@y;" — keep the part after ':' when it has no '<' before it.
        if let colon = s.firstIndex(of: ":"), !s[..<colon].contains("<"), !s[..<colon].contains("\"") {
            s = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty else { return nil }
        if let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
            let address = String(s[s.index(after: lt)..<gt])
            var name = String(s[..<lt]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
            name = EncodedWord.decode(name).replacingOccurrences(of: "\\\"", with: "\"")
            return MailAddress(name: name, address: address)
        }
        // "addr (Comment Name)"
        if let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")"), open < close {
            let address = s[..<open].trimmingCharacters(in: .whitespaces)
            return MailAddress(name: EncodedWord.decode(String(s[s.index(after: open)..<close])), address: address)
        }
        return s.contains("@") ? MailAddress(name: nil, address: s) : nil
    }
}

enum MailDate {
    private static let formats = [
        "EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z",
        "EEE, d MMM yy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss zzz",
    ]

    static func parse(_ raw: String) -> Date? {
        var s = raw
        if let paren = s.firstIndex(of: "(") { s = String(s[..<paren]) }
        s = s.trimmingCharacters(in: .whitespaces)
        for f in formats {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = f
            if let d = df.date(from: s) { return d }
        }
        return nil
    }
}
