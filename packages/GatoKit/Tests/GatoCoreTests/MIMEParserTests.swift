import Foundation
import Testing
@testable import GatoCore

@Suite("MIME")
struct MIMEParserTests {
    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
        return try Data(contentsOf: url)
    }

    @Test func multipartAlternativeWithInlineImageAndAttachment() throws {
        let parsed = try MIMEParser.parse(Self.fixture("multipart-alternative-inline-attachment.eml"))
        #expect(parsed.subject == "Revisión del contrato Q1")
        #expect(parsed.from == MailAddress(name: "Marco Díaz", address: "marco@empresa.com"))
        #expect(parsed.to == [MailAddress(name: "Yo", address: "yo@empresa.com")])
        #expect(parsed.messageID == "q1-review@empresa.com")
        #expect(parsed.inReplyTo == "q1-start@empresa.com")
        #expect(parsed.references == ["q1-root@empresa.com", "q1-start@empresa.com"])
        #expect(parsed.date == ISO8601DateFormatter().date(from: "2026-12-02T13:58:00Z"))

        // multipart/alternative: both bodies decoded (QP + base64, UTF-8).
        let text = try #require(parsed.text)
        #expect(text.contains("Revisión de la cláusula 7."))
        let html = try #require(parsed.html)
        #expect(html.contains("<img src=\"cid:logo@gato\""))
        #expect(html.contains("cláusula"))

        // Inline image of the multipart/related, resolvable by cid.
        #expect(parsed.inlineParts.count == 1)
        let logo = try #require(parsed.inlinePart(contentID: "<logo@gato>"))
        #expect(logo.mimeType == "image/png")
        #expect(logo.data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(logo.isInline)

        // The PDF is the only user-visible attachment; RFC 2231 filename decoded.
        #expect(parsed.attachments.count == 1)
        let pdf = try #require(parsed.attachments.first)
        #expect(pdf.filename == "Contrato_Q1_revisión.pdf")
        #expect(pdf.mimeType == "application/pdf")
        #expect(pdf.data == (try Self.fixture("pdf-bytes.bin")))
        #expect(pdf.partPath == "2")
        #expect(parsed.partCount == 7)
        #expect(parsed.previewText.hasPrefix("Hola, Te dejo los comentarios"))
    }

    @Test func messageSizeLimit() throws {
        let data = try Self.fixture("multipart-alternative-inline-attachment.eml")
        #expect(throws: MIMEError.messageTooLarge(data.count)) {
            try MIMEParser.parse(data, limits: MIMELimits(maxMessageBytes: 1000))
        }
    }

    static func nested(depth: Int) -> Data {
        var s = "Subject: deep\r\nContent-Type: multipart/mixed; boundary=\"b0\"\r\n\r\n"
        for i in 1..<depth {
            s += "--b\(i - 1)\r\nContent-Type: multipart/mixed; boundary=\"b\(i)\"\r\n\r\n"
        }
        s += "--b\(depth - 1)\r\nContent-Type: text/plain\r\n\r\nfondo\r\n--b\(depth - 1)--\r\n"
        for i in stride(from: depth - 2, through: 0, by: -1) { s += "--b\(i)--\r\n" }
        return Data(s.utf8)
    }

    @Test func nestingDepthLimit() throws {
        let ok = try MIMEParser.parse(Self.nested(depth: 5), limits: MIMELimits(maxDepth: 5))
        #expect(ok.text == "fondo")
        #expect(throws: MIMEError.nestingTooDeep(6)) {
            try MIMEParser.parse(Self.nested(depth: 6), limits: MIMELimits(maxDepth: 5))
        }
        // The default limit stops a pathological bomb.
        #expect(throws: MIMEError.self) { try MIMEParser.parse(Self.nested(depth: 200)) }
    }

    @Test func partCountLimit() throws {
        var s = "Content-Type: multipart/mixed; boundary=\"x\"\r\n\r\n"
        for i in 0..<20 { s += "--x\r\nContent-Type: text/plain\r\n\r\nparte \(i)\r\n" }
        s += "--x--\r\n"
        let parsed = try MIMEParser.parse(Data(s.utf8), limits: MIMELimits(maxParts: 21))
        #expect(parsed.partCount == 21)
        #expect(throws: MIMEError.tooManyParts(11)) {
            try MIMEParser.parse(Data(s.utf8), limits: MIMELimits(maxParts: 10))
        }
    }

    @Test func headerSizeLimit() {
        let s = "Subject: " + String(repeating: "a", count: 2000) + "\r\n\r\nbody"
        #expect(throws: MIMEError.headerTooLarge) {
            try MIMEParser.parse(Data(s.utf8), limits: MIMELimits(maxHeaderBytes: 1024))
        }
    }

    @Test func charsetsAndEncodedWords() throws {
        #expect(EncodedWord.decode("=?ISO-8859-1?Q?Jos=E9_P=E9rez?=") == "José Pérez")
        #expect(EncodedWord.decode("=?utf-8?b?w7Fhbg==?= =?utf-8?q?d=C3=BA?=") == "ñandú")
        #expect(EncodedWord.decode("Re: =?UTF-8?Q?caf=C3=A9?= mañana") == "Re: café mañana")
        let latin = "Content-Type: text/plain; charset=iso-8859-1\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nAdi=F3s ma=F1ana"
        #expect(try MIMEParser.parse(Data(latin.utf8)).text == "Adiós mañana")
        let win = "Content-Type: text/plain; charset=windows-1252\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
        var bytes = Data(win.utf8)
        bytes.append(contentsOf: [0x93, 0x68, 0x6F, 0x6C, 0x61, 0x94]) // “hola”
        #expect(try MIMEParser.parse(bytes).text == "\u{201C}hola\u{201D}")
    }

    @Test func addresses() {
        let list = AddressParser.parseList("\"Díaz, Marco\" <marco@x.com>, ana@y.com, =?UTF-8?Q?Pe=C3=B1a?= <p@z.com>")
        #expect(list == [MailAddress(name: "Díaz, Marco", address: "marco@x.com"),
                         MailAddress(name: nil, address: "ana@y.com"),
                         MailAddress(name: "Peña", address: "p@z.com")])
        #expect(MailAddress(name: "Marco Díaz", address: "m@x.com").initials == "MD")
        #expect(MailAddress(name: nil, address: "noreply@github.com").initials == "NO")
    }

    @Test func threading() {
        #expect(ThreadResolver.parseMessageIDs("<a@x> <b@y>\r\n <c@z>") == ["a@x", "b@y", "c@z"])
        let known = ["root@x": "mid:root@x"]
        #expect(ThreadResolver.threadID(gmailThreadID: 42, messageID: "m@x", inReplyTo: nil, references: [],
                                        lookup: { known[$0] }) == "gm:42")
        #expect(ThreadResolver.threadID(gmailThreadID: nil, messageID: "c@x", inReplyTo: "b@x", references: ["root@x", "b@x"],
                                        lookup: { known[$0] }) == "mid:root@x")
        // Child arriving before its parent still groups by the References root.
        #expect(ThreadResolver.threadID(gmailThreadID: nil, messageID: "d@x", inReplyTo: "c@x", references: ["r2@x", "c@x"],
                                        lookup: { _ in nil }) == "mid:r2@x")
        #expect(ThreadResolver.threadID(gmailThreadID: nil, messageID: "solo@x", inReplyTo: nil, references: [],
                                        lookup: { _ in nil }) == "mid:solo@x")
        #expect(ThreadResolver.normalizedSubject("Re: RV: Fwd: Hola") == "Hola")
    }
}
