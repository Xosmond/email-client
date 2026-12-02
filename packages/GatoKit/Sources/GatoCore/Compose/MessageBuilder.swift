import Foundation

/// Builds RFC 5322 / MIME bytes for an `OutgoingMessage`.
///
/// The output is always 7-bit clean (non-ASCII headers as RFC 2047 encoded words, text as
/// quoted-printable, attachments as base64), so it can go to any SMTP server, with or
/// without 8BITMIME, and be APPENDed to IMAP unchanged. Lines end in CRLF.
public enum MessageBuilder {
    /// - Parameter includeBcc: true only for the copy kept in Sent, so the sender can see
    ///   who was blind-copied. Never for the bytes handed to SMTP.
    public static func build(_ m: OutgoingMessage, includeBcc: Bool = false, boundary: String? = nil) -> Data {
        var lines: [String] = []
        lines.append("Date: " + rfc5322Date(m.date))
        lines.append(header("From", addressList([m.from])))
        if m.to.isEmpty, m.cc.isEmpty {
            lines.append("To: undisclosed-recipients:;")
        } else if !m.to.isEmpty {
            lines.append(header("To", addressList(m.to)))
        }
        if !m.cc.isEmpty { lines.append(header("Cc", addressList(m.cc))) }
        if includeBcc, !m.bcc.isEmpty { lines.append(header("Bcc", addressList(m.bcc))) }
        lines.append(header("Subject", m.subject.isEmpty ? "" : encodeUnstructured(m.subject)))
        lines.append("Message-ID: <\(safeID(m.messageID))>")
        if let irt = m.inReplyTo.map(safeID), !irt.isEmpty { lines.append("In-Reply-To: <\(irt)>") }
        let refs = trimmedReferences(m.references.map(safeID).filter { !$0.isEmpty })
        if !refs.isEmpty { lines.append(header("References", refs.map { "<\($0)>" }.joined(separator: " "))) }
        lines.append("MIME-Version: 1.0")

        let (textHeaders, textBody) = textPart(m.text)
        if m.attachments.isEmpty {
            lines += textHeaders
            return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + textBody + "\r\n").utf8)
        }

        let b = boundary ?? "gato-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        lines.append("Content-Type: multipart/mixed; boundary=\"\(b)\"")
        var out = lines.joined(separator: "\r\n") + "\r\n\r\n"
        out += "This is a multi-part message in MIME format.\r\n"
        out += "--\(b)\r\n" + textHeaders.joined(separator: "\r\n") + "\r\n\r\n" + textBody + "\r\n"
        for a in m.attachments {
            out += "--\(b)\r\n" + attachmentHeaders(a).joined(separator: "\r\n") + "\r\n\r\n"
            out += a.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
            out += "\r\n"
        }
        out += "--\(b)--\r\n"
        return Data(out.utf8)
    }

    // MARK: Text

    static func textPart(_ text: String) -> (headers: [String], body: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let plain = normalized.unicodeScalars.allSatisfy { $0.isASCII && ($0.value >= 0x20 || $0 == "\n" || $0 == "\t") }
            && lines.allSatisfy { $0.utf8.count <= 76 && !$0.hasSuffix(" ") && !$0.hasSuffix("\t") && !$0.hasPrefix(".") && !$0.hasPrefix("From ") }
        if plain {
            return (["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: 7bit"],
                    lines.joined(separator: "\r\n"))
        }
        return (["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: quoted-printable"],
                lines.map(quotedPrintableLine).joined(separator: "\r\n"))
    }

    /// RFC 2045 §6.7 for one logical line: soft breaks keep every output line ≤ 76 characters.
    static func quotedPrintableLine(_ line: String) -> String {
        let bytes = Array(line.utf8)
        var out = ""
        var current = ""
        for (i, byte) in bytes.enumerated() {
            let isLast = i == bytes.count - 1
            let token: String
            switch byte {
            case 0x20, 0x09:
                // Whitespace at the end of a line would be stripped in transit.
                token = isLast ? String(format: "=%02X", byte) : String(UnicodeScalar(byte))
            case 0x2E where i == 0, 0x46 where i == 0 && line.hasPrefix("From "):
                // Leading "." (SMTP) and "From " (mbox) survive intact when encoded.
                token = String(format: "=%02X", byte)
            case 0x21...0x7E where byte != 0x3D:
                token = String(UnicodeScalar(byte))
            default:
                token = String(format: "=%02X", byte)
            }
            if current.count + token.count > 75 {
                out += current + "=\r\n"
                current = ""
            }
            current += token
        }
        return out + current
    }

    // MARK: Attachments

    static func attachmentHeaders(_ a: OutgoingAttachment) -> [String] {
        let type = safeMIMEType(a.mimeType)
        let name = a.filename.unicodeScalars.filter { $0.value >= 0x20 && $0 != "\"" && $0 != "\\" && $0 != "/" }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
        let filename = name.isEmpty ? "adjunto" : name
        let ascii = filename.unicodeScalars.allSatisfy(\.isASCII)
        // Encoded word in name= for old clients, RFC 2231 filename* for everyone else.
        let legacy = ascii ? filename : encodeUnstructured(filename).replacingOccurrences(of: "\r\n ", with: "")
        var disposition = "Content-Disposition: attachment; filename=\"\(legacy)\""
        if !ascii { disposition += ";\r\n filename*=UTF-8''" + rfc2231(filename) }
        return ["Content-Type: \(type); name=\"\(legacy)\"", disposition, "Content-Transfer-Encoding: base64"]
    }

    static func safeMIMEType(_ raw: String) -> String {
        let t = raw.lowercased().trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: "/", omittingEmptySubsequences: false)
        let token = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789!#$&-^_.+")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(token.contains) }) else {
            return "application/octet-stream"
        }
        return t
    }

    static func rfc2231(_ s: String) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s.utf8.map { byte in
            unreserved.contains(UnicodeScalar(byte)) ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
        }.joined()
    }

    // MARK: Headers

    /// "Name: value", folded at spaces so lines stay near 78 characters.
    static func header(_ name: String, _ value: String) -> String {
        let start = name + ":"
        var lines: [String] = []
        var current = start
        // Encoded words arrive pre-folded with CRLF SP: those are forced breaks.
        for (i, segment) in value.components(separatedBy: "\r\n ").enumerated() {
            if i > 0 {
                lines.append(current)
                current = ""
            }
            for word in segment.split(separator: " ") {
                if current != start, !current.isEmpty, current.count + 1 + word.count > 78 {
                    lines.append(current)
                    current = ""
                }
                current += " " + word
            }
        }
        lines.append(current)
        return lines.joined(separator: "\r\n")
    }

    static func addressList(_ list: [MailAddress]) -> String {
        list.map(formatAddress).joined(separator: ", ")
    }

    static func formatAddress(_ a: MailAddress) -> String {
        let address = a.address.filter { !$0.isWhitespace && $0 != "<" && $0 != ">" }
        guard let name = a.name?.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " "),
              !name.isEmpty else { return address }
        if !name.unicodeScalars.allSatisfy(\.isASCII) {
            return encodeUnstructured(name) + " <\(address)>"
        }
        let specials = CharacterSet(charactersIn: "()<>[]:;@\\,.\"")
        if name.unicodeScalars.contains(where: specials.contains) {
            let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\" <\(address)>"
        }
        return "\(name) <\(address)>"
    }

    /// Plain ASCII stays as is; anything else becomes RFC 2047 "B" encoded words of at most
    /// 75 characters, separated by CRLF SP (the space between encoded words is not displayed).
    static func encodeUnstructured(_ s: String) -> String {
        let clean = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
        if clean.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 }), !clean.contains("=?") {
            return clean
        }
        var words: [String] = []
        var chunk = Data()
        for ch in clean {
            let bytes = Data(String(ch).utf8)
            if chunk.count + bytes.count > 45 { // 45 bytes → 60 base64 chars, + 12 of framing = 72
                words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=")
                chunk = Data()
            }
            chunk.append(bytes)
        }
        if !chunk.isEmpty { words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=") }
        return words.joined(separator: "\r\n ")
    }

    static func rfc5322Date(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return df.string(from: date)
    }

    static func safeID(_ id: String) -> String {
        id.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
            .filter { !$0.isWhitespace && $0 != "<" && $0 != ">" }
    }

    /// Long threads: keep the first reference and the 19 most recent (RFC 5322 §3.6.4 allows trimming).
    static func trimmedReferences(_ refs: [String]) -> [String] {
        var seen = Set<String>()
        let unique = refs.filter { seen.insert($0).inserted }
        guard unique.count > 20 else { return unique }
        return [unique[0]] + unique.suffix(19)
    }
}
