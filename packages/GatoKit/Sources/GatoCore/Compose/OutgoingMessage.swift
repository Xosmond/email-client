import Foundation

/// A file attached to an outgoing message.
public struct OutgoingAttachment: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var filename: String
    public var mimeType: String
    public var data: Data

    public init(id: UUID = UUID(), filename: String, mimeType: String, data: Data) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }
}

/// Everything needed to build and submit one message. Bcc recipients are only used
/// for the SMTP envelope; they never appear in the delivered headers.
public struct OutgoingMessage: Sendable, Hashable {
    public var from: MailAddress
    public var to: [MailAddress]
    public var cc: [MailAddress]
    public var bcc: [MailAddress]
    public var subject: String
    public var text: String
    /// Message-ID of the message being answered, without angle brackets.
    public var inReplyTo: String?
    /// Thread chain, oldest first, without angle brackets.
    public var references: [String]
    public var attachments: [OutgoingAttachment]
    public var date: Date
    /// Without angle brackets. Generated from the sender's domain when not given.
    public var messageID: String

    public init(from: MailAddress, to: [MailAddress], cc: [MailAddress] = [], bcc: [MailAddress] = [],
                subject: String, text: String, inReplyTo: String? = nil, references: [String] = [],
                attachments: [OutgoingAttachment] = [], date: Date = Date(), messageID: String? = nil) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.text = text
        self.inReplyTo = inReplyTo
        self.references = references
        self.attachments = attachments
        self.date = date
        self.messageID = messageID ?? Self.makeMessageID(for: from.address)
    }

    /// Every SMTP envelope recipient (To + Cc + Bcc), deduplicated case-insensitively.
    public var envelopeRecipients: [String] {
        var seen = Set<String>()
        return (to + cc + bcc).map(\.address).filter { seen.insert($0.lowercased()).inserted }
    }

    /// `<random>@<sender domain>`: random part only, nothing about the device.
    public static func makeMessageID(for address: String) -> String {
        let domain = address.split(separator: "@").last.map(String.init) ?? "gato.invalid"
        let random = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(random)@\(domain.lowercased())"
    }
}

public enum ComposeError: Error, Equatable, LocalizedError {
    case noRecipients
    case invalidAddress(String)
    case tooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .noRecipients: "Agrega al menos un destinatario."
        case let .invalidAddress(a): "La dirección «\(a)» no es válida."
        case let .tooLarge(n): "El mensaje pesa \(n / 1_048_576) MB; el máximo es 25 MB."
        }
    }
}

extension OutgoingMessage {
    /// Providers reject messages above ~25 MB once base64 grows the attachments by a third.
    public static let maxEncodedBytes = 25 * 1024 * 1024

    /// Checks recipients before anything touches the network.
    public func validate() throws {
        let all = to + cc + bcc
        guard !all.isEmpty else { throw ComposeError.noRecipients }
        for a in all + [from] where !Self.isValidAddress(a.address) {
            throw ComposeError.invalidAddress(a.address)
        }
    }

    /// Deliberately simple: one "@", a dot in the domain, no spaces or control characters,
    /// nothing that could break an SMTP command or a header.
    public static func isValidAddress(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !parts[1].hasPrefix("."), !parts[1].hasSuffix("."), s.utf8.count <= 254 else { return false }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "<>(),;:\"[]\\"))
        return s.unicodeScalars.allSatisfy { !forbidden.contains($0) }
    }
}
