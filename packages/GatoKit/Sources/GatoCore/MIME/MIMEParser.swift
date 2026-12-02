import Foundation

/// Hard limits that protect the parser (and the notification extension) from hostile messages.
public struct MIMELimits: Sendable, Equatable {
    /// Largest raw message accepted.
    public var maxMessageBytes: Int
    /// Deepest multipart nesting accepted (the top-level message is depth 0).
    public var maxDepth: Int
    /// Most MIME parts (leaves and containers) accepted in one message.
    public var maxParts: Int
    /// Largest header block of a single part.
    public var maxHeaderBytes: Int

    public init(maxMessageBytes: Int = 50 * 1024 * 1024, maxDepth: Int = 16, maxParts: Int = 500,
                maxHeaderBytes: Int = 256 * 1024) {
        self.maxMessageBytes = maxMessageBytes
        self.maxDepth = maxDepth
        self.maxParts = maxParts
        self.maxHeaderBytes = maxHeaderBytes
    }

    public static let `default` = MIMELimits()
}

public enum MIMEError: Error, Equatable {
    case messageTooLarge(Int)
    case nestingTooDeep(Int)
    case tooManyParts(Int)
    case headerTooLarge
}

/// One node of the MIME tree.
public struct MIMEPart: Sendable {
    public var headers: MIMEHeaders
    /// `type/subtype`, lowercased. Defaults to `text/plain` (RFC 2045 §5.2).
    public var contentType: String
    public var contentTypeParameters: [String: String]
    /// `inline`, `attachment` or nil.
    public var disposition: String?
    public var dispositionParameters: [String: String]
    /// Content-ID without angle brackets.
    public var contentID: String?
    public var transferEncoding: String?
    /// IMAP-style section path ("1", "1.2", …). Empty for a single-part message.
    public var partPath: String
    /// Raw (still transfer-encoded) body. Empty for multiparts.
    public var rawBody: ArraySlice<UInt8>
    public var children: [MIMEPart]

    public var isMultipart: Bool { contentType.hasPrefix("multipart/") }
    public var charset: String? { contentTypeParameters["charset"] }

    public var filename: String? {
        let name = dispositionParameters["filename"] ?? contentTypeParameters["name"]
        guard let name, !name.isEmpty else { return nil }
        // Never let a filename carry a path.
        return name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
    }

    public var decodedData: Data { Data(TransferEncoding.decode(rawBody, encoding: transferEncoding)) }

    public var decodedText: String {
        Charsets.decode(TransferEncoding.decode(rawBody, encoding: transferEncoding), charset: charset)
    }
}

public struct ParsedAttachment: Sendable, Equatable {
    public var partPath: String
    public var filename: String
    public var mimeType: String
    public var contentID: String?
    public var isInline: Bool
    public var data: Data
}

public struct ParsedMessage: Sendable {
    public var headers: MIMEHeaders
    public var root: MIMEPart
    public var html: String?
    public var text: String?
    /// User-visible attachments.
    public var attachments: [ParsedAttachment]
    /// Parts referenced (or referenceable) by `cid:` — usually images of a multipart/related.
    public var inlineParts: [ParsedAttachment]
    public var partCount: Int

    public var subject: String? { headers.decoded("Subject") }
    public var from: MailAddress? { headers["From"].flatMap { AddressParser.parseList($0).first } }
    public var to: [MailAddress] { headers["To"].map(AddressParser.parseList) ?? [] }
    public var cc: [MailAddress] { headers["Cc"].map(AddressParser.parseList) ?? [] }
    public var date: Date? { headers["Date"].flatMap(MailDate.parse) }
    public var messageID: String? { headers["Message-ID"].flatMap { ThreadResolver.parseMessageIDs($0).first } }
    public var inReplyTo: String? { headers["In-Reply-To"].flatMap { ThreadResolver.parseMessageIDs($0).first } }
    public var references: [String] { headers["References"].map(ThreadResolver.parseMessageIDs) ?? [] }

    /// Plain-text preview for list rows.
    public var previewText: String {
        if let text, !text.isEmpty { return Preview.make(fromText: text) }
        if let html { return Preview.make(fromHTML: html) }
        return ""
    }

    /// Inline part for a `cid:` URL value (with or without brackets, case-insensitive).
    public func inlinePart(contentID: String) -> ParsedAttachment? {
        let wanted = contentID.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased()
        return (inlineParts + attachments).first { $0.contentID?.lowercased() == wanted }
    }
}

/// MIME parser for RFC 5322 / 2045-2049 messages with hard limits.
public enum MIMEParser {
    public static func parse(_ data: Data, limits: MIMELimits = .default) throws -> ParsedMessage {
        guard data.count <= limits.maxMessageBytes else { throw MIMEError.messageTooLarge(data.count) }
        let bytes = [UInt8](data)
        var counter = 0
        let root = try parsePart(bytes[...], path: "", depth: 0, limits: limits, counter: &counter,
                                 defaultType: "text/plain")
        var message = ParsedMessage(headers: root.headers, root: root, html: nil, text: nil,
                                    attachments: [], inlineParts: [], partCount: counter)
        var collector = BodyCollector()
        collector.visit(root, inAlternative: false, inRelatedRoot: true)
        message.html = collector.html
        message.text = collector.text
        message.attachments = collector.attachments
        message.inlineParts = collector.inline
        return message
    }

    private static func parsePart(_ bytes: ArraySlice<UInt8>, path: String, depth: Int, limits: MIMELimits,
                                  counter: inout Int, defaultType: String) throws -> MIMEPart {
        counter += 1
        guard counter <= limits.maxParts else { throw MIMEError.tooManyParts(counter) }
        guard depth <= limits.maxDepth else { throw MIMEError.nestingTooDeep(depth) }

        let split = Bytes.headerBodySplit(bytes)
        let headers = try MIMEHeaders.parse(bytes[bytes.startIndex..<split.headerEnd], maxBytes: limits.maxHeaderBytes)
        let body = bytes[split.bodyStart..<bytes.endIndex]

        let ct = HeaderValueWithParameters(headers["Content-Type"] ?? defaultType)
        var contentType = ct.value.isEmpty || !ct.value.contains("/") ? defaultType : ct.value
        let disp = headers["Content-Disposition"].map(HeaderValueWithParameters.init)
        let cid = headers["Content-ID"].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }

        var children: [MIMEPart] = []
        if contentType.hasPrefix("multipart/") {
            if let boundary = ct.parameters["boundary"], !boundary.isEmpty {
                let childDefault = contentType == "multipart/digest" ? "message/rfc822" : "text/plain"
                let sections = splitMultipart(body, boundary: boundary)
                for (i, section) in sections.enumerated() {
                    let childPath = path.isEmpty ? "\(i + 1)" : "\(path).\(i + 1)"
                    children.append(try parsePart(section, path: childPath, depth: depth + 1, limits: limits,
                                                  counter: &counter, defaultType: childDefault))
                }
            } else {
                contentType = "text/plain" // multipart without boundary: show as text
            }
        }

        return MIMEPart(headers: headers, contentType: contentType, contentTypeParameters: ct.parameters,
                        disposition: disp?.value, dispositionParameters: disp?.parameters ?? [:],
                        contentID: cid?.isEmpty == true ? nil : cid,
                        transferEncoding: headers["Content-Transfer-Encoding"],
                        partPath: path.isEmpty && !contentType.hasPrefix("multipart/") ? "1" : path,
                        rawBody: contentType.hasPrefix("multipart/") ? [][...] : body, children: children)
    }

    /// Returns the byte ranges between `--boundary` delimiter lines (preamble and epilogue dropped).
    static func splitMultipart(_ body: ArraySlice<UInt8>, boundary: String) -> [ArraySlice<UInt8>] {
        let delimiter = Array("--\(boundary)".utf8)
        var sections: [ArraySlice<UInt8>] = []
        var currentStart: Int?
        var lineStart = body.startIndex
        var i = body.startIndex
        func handleLine(_ start: Int, _ end: Int, nextLineStart: Int) -> Bool {
            // end excludes LF; strip CR.
            var e = end
            if e > start, body[e - 1] == 0x0D { e -= 1 }
            let line = body[start..<e]
            guard line.starts(with: delimiter) else { return false }
            let rest = line.dropFirst(delimiter.count)
            let isClose = rest.starts(with: [0x2D, 0x2D])
            let trailing = isClose ? rest.dropFirst(2) : rest
            guard trailing.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) else { return false }
            if let s = currentStart {
                // The CRLF before the delimiter belongs to the delimiter.
                var sectionEnd = start
                if sectionEnd > s, body[sectionEnd - 1] == 0x0A { sectionEnd -= 1 }
                if sectionEnd > s, body[sectionEnd - 1] == 0x0D { sectionEnd -= 1 }
                sections.append(body[s..<max(s, sectionEnd)])
            }
            currentStart = isClose ? nil : nextLineStart
            return isClose
        }
        while i < body.endIndex {
            if body[i] == 0x0A {
                if handleLine(lineStart, i, nextLineStart: i + 1) { return sections }
                lineStart = i + 1
            }
            i += 1
        }
        if lineStart < body.endIndex, handleLine(lineStart, body.endIndex, nextLineStart: body.endIndex) {
            return sections
        }
        // Unterminated multipart: keep what we have.
        if let s = currentStart, s < body.endIndex { sections.append(body[s..<body.endIndex]) }
        return sections
    }
}

/// Picks the displayable body and classifies the remaining parts.
private struct BodyCollector {
    var html: String?
    var text: String?
    var attachments: [ParsedAttachment] = []
    var inline: [ParsedAttachment] = []

    mutating func visit(_ part: MIMEPart, inAlternative: Bool, inRelatedRoot: Bool) {
        if part.isMultipart {
            switch part.contentType {
            case "multipart/alternative":
                // Last alternative is the preferred one; take the best html and text.
                for child in part.children { visit(child, inAlternative: true, inRelatedRoot: inRelatedRoot) }
            case "multipart/related":
                let startID = part.contentTypeParameters["start"]?.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                let rootIndex = part.children.firstIndex { startID != nil && $0.contentID == startID } ?? 0
                for (i, child) in part.children.enumerated() {
                    if i == rootIndex {
                        visit(child, inAlternative: inAlternative, inRelatedRoot: true)
                    } else {
                        addResource(child)
                    }
                }
            default: // mixed, signed, report, unknown
                for (i, child) in part.children.enumerated() {
                    // In multipart/signed the second part is the signature.
                    if part.contentType == "multipart/signed", i > 0 { addAttachment(child); continue }
                    visit(child, inAlternative: inAlternative, inRelatedRoot: false)
                }
            }
            return
        }

        let isAttachment = part.disposition == "attachment"
        if !isAttachment, part.contentType == "text/html" {
            if html == nil { html = part.decodedText } else if !inAlternative { html! += part.decodedText }
            return
        }
        if !isAttachment, part.contentType == "text/plain", part.filename == nil {
            if text == nil { text = part.decodedText; return }
            if !inAlternative { text! += "\n\n" + part.decodedText; return }
            return
        }
        if part.contentID != nil, part.contentType.hasPrefix("image/"), !isAttachment {
            addResource(part)
            return
        }
        addAttachment(part)
    }

    mutating func addResource(_ part: MIMEPart) {
        if part.isMultipart {
            for child in part.children { addResource(child) }
            return
        }
        if part.contentID != nil {
            inline.append(attachment(part, inline: true))
        } else {
            addAttachment(part)
        }
    }

    mutating func addAttachment(_ part: MIMEPart) {
        if part.isMultipart {
            for child in part.children { addAttachment(child) }
            return
        }
        let att = attachment(part, inline: false)
        attachments.append(att)
    }

    private func attachment(_ part: MIMEPart, inline: Bool) -> ParsedAttachment {
        let ext = part.contentType.split(separator: "/").last.map(String.init) ?? "bin"
        let fallbackName = part.contentType == "message/rfc822" ? "mensaje.eml" : "adjunto-\(part.partPath).\(ext)"
        return ParsedAttachment(partPath: part.partPath, filename: part.filename ?? fallbackName,
                                mimeType: part.contentType, contentID: part.contentID, isInline: inline,
                                data: part.decodedData)
    }
}

public enum Preview {
    public static let maxLength = 220

    public static func make(fromText text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix(">") }
        return String(lines.joined(separator: " ").prefix(maxLength))
    }

    public static func make(fromHTML html: String) -> String {
        make(fromText: HTMLSanitizer.plainText(fromHTML: html))
    }
}
