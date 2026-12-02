import Foundation
import Testing
@testable import GatoCore

@Suite("Redactor: armado MIME")
struct MessageBuilderTests {
    let me = MailAddress(name: "César Moscoso", address: "yo@moscoso.dev")
    let date = ISO8601DateFormatter().date(from: "2026-12-02T18:30:00Z")!

    func roundTrip(_ m: OutgoingMessage, includeBcc: Bool = false) throws -> (raw: String, parsed: ParsedMessage) {
        let data = MessageBuilder.build(m, includeBcc: includeBcc)
        #expect(data.allSatisfy { $0 < 0x80 }, "output must be 7-bit")
        let raw = try #require(String(data: data, encoding: .ascii))
        for line in raw.components(separatedBy: "\r\n") { #expect(line.utf8.count <= 998) }
        #expect(!raw.replacingOccurrences(of: "\r\n", with: "").contains("\n"), "bare LF")
        return (raw, try MIMEParser.parse(data))
    }

    @Test func plainASCIIUsesSevenBit() throws {
        let m = OutgoingMessage(from: me, to: [MailAddress(name: nil, address: "ana@x.com")], subject: "Hola",
                                text: "Hola Ana\nNos vemos.", date: date, messageID: "abc@moscoso.dev")
        let (raw, p) = try roundTrip(m)
        #expect(raw.contains("Content-Transfer-Encoding: 7bit"))
        #expect(raw.contains("Message-ID: <abc@moscoso.dev>"))
        #expect(p.subject == "Hola")
        #expect(p.text?.contains("Hola Ana\nNos vemos.") == true || p.text?.contains("Hola Ana\r\nNos vemos.") == true)
        #expect(p.messageID == "abc@moscoso.dev")
        #expect(p.date == date)
    }

    @Test func unicodeHeadersAndBodyRoundTrip() throws {
        let subject = "Revisión del contrato — cláusula 7 ✅ con un asunto bastante largo para obligar a doblar la línea"
        let body = "Hola Ana,\n\nAdjunto la revisión. Señor García: ¿podemos vernos mañana?\n" + String(repeating: "ñ", count: 120) + "\n.línea con punto\nFrom aquí \nfin "
        let m = OutgoingMessage(from: me, to: [MailAddress(name: "Ana Pérez", address: "ana@x.com")],
                                cc: [MailAddress(name: "Díaz, Marco", address: "marco@y.com")],
                                subject: subject, text: body, date: date)
        let (raw, p) = try roundTrip(m)
        #expect(raw.contains("quoted-printable"))
        #expect(p.subject == subject)
        #expect(p.from == me)
        #expect(p.to == [MailAddress(name: "Ana Pérez", address: "ana@x.com")])
        #expect(p.cc == [MailAddress(name: "Díaz, Marco", address: "marco@y.com")])
        let text = try #require(p.text).replacingOccurrences(of: "\r\n", with: "\n")
        #expect(text.hasPrefix(body))
    }

    @Test func bccOnlyInEnvelopeAndKeptCopy() throws {
        let m = OutgoingMessage(from: me, to: [MailAddress(name: nil, address: "a@x.com")],
                                bcc: [MailAddress(name: nil, address: "secreto@z.com"), MailAddress(name: nil, address: "A@x.com")],
                                subject: "s", text: "t", date: date)
        let (sent, _) = try roundTrip(m)
        #expect(!sent.lowercased().contains("secreto@z.com"))
        let (kept, _) = try roundTrip(m, includeBcc: true)
        #expect(kept.contains("Bcc: secreto@z.com"))
        #expect(m.envelopeRecipients == ["a@x.com", "secreto@z.com"])
    }

    @Test func onlyBccGetsUndisclosedRecipients() throws {
        let m = OutgoingMessage(from: me, to: [], bcc: [MailAddress(name: nil, address: "b@x.com")], subject: "s", text: "t")
        let (raw, _) = try roundTrip(m)
        #expect(raw.contains("To: undisclosed-recipients:;"))
    }

    @Test func threadingHeaders() throws {
        let refs = (1...30).map { "id\($0)@x.com" }
        let m = OutgoingMessage(from: me, to: [MailAddress(name: nil, address: "a@x.com")], subject: "Re: s", text: "t",
                                inReplyTo: "id30@x.com", references: refs)
        let (_, p) = try roundTrip(m)
        #expect(p.inReplyTo == "id30@x.com")
        #expect(p.references.count == 20)
        #expect(p.references.first == "id1@x.com")
        #expect(p.references.last == "id30@x.com")
    }

    @Test func attachmentsRoundTrip() throws {
        let pdf = Data((0..<5000).map { UInt8($0 % 251) })
        let m = OutgoingMessage(from: me, to: [MailAddress(name: nil, address: "a@x.com")], subject: "Adjuntos",
                                text: "Van dos archivos.",
                                attachments: [OutgoingAttachment(filename: "contrato final.pdf", mimeType: "application/pdf", data: pdf),
                                              OutgoingAttachment(filename: "foto añoranza.jpg", mimeType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF]))])
        let (raw, p) = try roundTrip(m)
        #expect(raw.contains("multipart/mixed"))
        #expect(raw.contains("filename*=UTF-8''foto%20a%C3%B1oranza.jpg"))
        #expect(p.text?.contains("Van dos archivos.") == true)
        #expect(p.attachments.count == 2)
        #expect(p.attachments[0].filename == "contrato final.pdf")
        #expect(p.attachments[0].mimeType == "application/pdf")
        #expect(p.attachments[0].data == pdf)
        #expect(p.attachments[1].filename == "foto añoranza.jpg")
    }

    @Test func hostileInputIsNeutralized() throws {
        let m = OutgoingMessage(from: me, to: [MailAddress(name: "Eve\r\nBcc: x@evil.com", address: "eve@x.com")],
                                subject: "hola\r\nBcc: x@evil.com", text: "t",
                                attachments: [OutgoingAttachment(filename: "a\"\r\nX: y.txt", mimeType: "text/plain\r\nX: y", data: Data("x".utf8))])
        let (raw, p) = try roundTrip(m)
        #expect(!raw.contains("\r\nBcc:"))
        #expect(!raw.contains("\r\nX:"))
        #expect(p.headers["Bcc"] == nil)
        #expect(p.attachments.first?.mimeType == "application/octet-stream")
    }

    @Test func validation() {
        #expect(throws: ComposeError.noRecipients) {
            try OutgoingMessage(from: me, to: [], subject: "", text: "").validate()
        }
        #expect(throws: ComposeError.invalidAddress("ana@")) {
            try OutgoingMessage(from: me, to: [MailAddress(name: nil, address: "ana@")], subject: "", text: "").validate()
        }
        #expect(OutgoingMessage.isValidAddress("ana.perez+tag@sub.x.com"))
        #expect(!OutgoingMessage.isValidAddress("ana perez@x.com"))
        #expect(!OutgoingMessage.isValidAddress("a@x.com>\r\nRCPT TO:<b@y.com"))
    }

    @Test func quotedPrintableLinesStayShort() {
        let line = String(repeating: "é", count: 200)
        let encoded = MessageBuilder.quotedPrintableLine(line)
        for l in encoded.components(separatedBy: "\r\n") { #expect(l.count <= 76) }
        let decoded = TransferEncoding.decodeQuotedPrintable(Array(encoded.utf8))
        #expect(String(decoding: decoded, as: UTF8.self) == line)
    }
}

@Suite("Redactor: responder y reenviar")
struct ReplyComposerTests {
    let own: Set<String> = ["yo@moscoso.dev", "cesar@gmail.com"]

    func original(from: MailAddress = MailAddress(name: "Ana", address: "ana@x.com"), replyTo: String? = nil) -> MailMessage {
        MailMessage(id: 7, accountID: "acc", messageIDHeader: "m3@x.com", inReplyTo: "m2@x.com",
                    referencesHeader: "<m1@x.com> <m2@x.com>", subject: "Contrato", from: from,
                    to: [MailAddress(name: nil, address: "yo@moscoso.dev"), MailAddress(name: "Luis", address: "luis@x.com")],
                    cc: [MailAddress(name: nil, address: "ANA@x.com"), MailAddress(name: nil, address: "cesar@gmail.com"),
                         MailAddress(name: "Marta", address: "marta@y.com")],
                    replyTo: replyTo, date: ISO8601DateFormatter().date(from: "2026-12-02T16:05:00Z")!)
    }

    @Test func replyGoesToSenderWithThreading() {
        let s = ReplyComposer.seed(.reply, original: original(),
                                   body: MessageBody(messageID: 7, html: nil, text: "Hola\n\nSaludos"), ownAddresses: own)
        #expect(s.to == [MailAddress(name: "Ana", address: "ana@x.com")])
        #expect(s.cc.isEmpty)
        #expect(s.subject == "Re: Contrato")
        #expect(s.inReplyTo == "m3@x.com")
        #expect(s.references == ["m1@x.com", "m2@x.com", "m3@x.com"])
        #expect(s.body.hasPrefix("\n\nEl "))
        #expect(s.body.contains("Ana <ana@x.com> escribió:\n> Hola\n>\n> Saludos"))
        #expect(s.originalMessageID == 7)
    }

    @Test func replyToHeaderWins() {
        let (to, _) = ReplyComposer.replyRecipients(original(replyTo: "Lista <lista@x.com>"), own: own, all: false)
        #expect(to == [MailAddress(name: "Lista", address: "lista@x.com")])
    }

    @Test func replyAllSkipsOwnAndDuplicates() {
        let (to, cc) = ReplyComposer.replyRecipients(original(), own: own, all: true)
        #expect(to.map(\.address) == ["ana@x.com"])
        #expect(cc.map(\.address) == ["luis@x.com", "marta@y.com"])
    }

    @Test func replyingToOwnSentMessageTargetsOriginalRecipients() {
        let m = MailMessage(accountID: "a", subject: "x", from: MailAddress(name: nil, address: "yo@moscoso.dev"),
                            to: [MailAddress(name: nil, address: "luis@x.com")], date: Date())
        #expect(ReplyComposer.replyRecipients(m, own: own, all: false).to.map(\.address) == ["luis@x.com"])
    }

    @Test func subjectsDoNotStack() {
        #expect(ReplyComposer.replySubject("RE: hola") == "RE: hola")
        #expect(ReplyComposer.replySubject("hola") == "Re: hola")
        #expect(ReplyComposer.forwardSubject("RV: hola") == "RV: hola")
        #expect(ReplyComposer.forwardSubject("Re: hola") == "Fwd: Re: hola")
    }

    @Test func forwardHasHeaderBlockAndNoThreading() {
        let s = ReplyComposer.seed(.forward, original: original(),
                                   body: MessageBody(messageID: 7, html: "<p>Hola <b>Luis</b></p><p>Línea 2<br>Línea 3</p><style>p{}</style>", text: nil),
                                   ownAddresses: own)
        #expect(s.to.isEmpty)
        #expect(s.subject == "Fwd: Contrato")
        #expect(s.inReplyTo == nil)
        #expect(s.references.isEmpty)
        #expect(s.body.contains("---------- Mensaje reenviado ----------\nDe: Ana <ana@x.com>"))
        #expect(s.body.contains("Asunto: Contrato"))
        #expect(s.body.hasSuffix("Hola Luis\n\nLínea 2\nLínea 3"))
        #expect(!s.body.contains("p{}"))
    }
}
