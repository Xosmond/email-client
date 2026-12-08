import CryptoKit
import Foundation
import Testing
@testable import GatoCore

/// Test vectors from docs/relay-protocol.md §4. The relay (Rust) reproduces the same values.
@Suite("Relay protocol vectors")
struct RelayProtocolTests {
    static let pskHex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
    static let psk = Data((0..<32).map { UInt8($0) })
    static let accountID = "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d"

    @Test func pskEncoding() {
        #expect(Self.psk.hexString == Self.pskHex)
        #expect(Base64URL.encode(Self.psk) == "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        #expect(Base64URL.decode("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8") == Self.psk)
    }

    @Test func hmacVector1PutWithBody() {
        let body = Data(#"{"kind":"gmail","label":"Personal"}"#.utf8)
        #expect(SHA256.hash(data: body).hexString == "881f4b60a9c21bd38cfccec8ae94b74bd3e077add098fa7aa52b06dfebe03167")
        let sig = RelaySignature.sign(psk: Self.psk, timestamp: 1796170000, method: "PUT",
                                      path: "/v1/accounts/\(Self.accountID)", body: body)
        #expect(sig == "2b1d6b23bbebc186770a284216391053c93144ec896ba0ac7fb69ee186064b83")
    }

    @Test func hmacVector2EmptyBody() {
        #expect(SHA256.hash(data: Data()).hexString == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let sig = RelaySignature.sign(psk: Self.psk, timestamp: 1796170000, method: "get", path: "/v1/status", body: Data())
        #expect(sig == "ccb6bd895832dbdd550244c70accf260e8b5a5f8520641317e03bc1c7abb10ef")
    }

    @Test func sealKeyVector() {
        let key = SecretSealer.sealKey(psk: Self.psk).withUnsafeBytes { Data($0) }
        #expect(key.hexString == "5c8343d1f47e1f0f9bc40fbc96a34f1efc04e1d5b430186c96e9d440c6593f6a")
        #expect(SecretSealer.aad(accountID: Self.accountID) == Data("gato-seal-v1:\(Self.accountID)".utf8))
    }

    @Test func sealVector() throws {
        let nonce = try ChaChaPoly.Nonce(data: Data((0..<12).map { UInt8($0) }))
        let sealed = try SecretSealer.seal("abcd efgh ijkl mnop", accountID: Self.accountID, psk: Self.psk, nonce: nonce)
        #expect(sealed == "AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs=")
        #expect(try SecretSealer.open(sealed, accountID: Self.accountID, psk: Self.psk) == "abcd efgh ijkl mnop")
    }

    @Test func sealWithWrongAccountIDFails() throws {
        let sealed = try SecretSealer.seal("abcd efgh ijkl mnop", accountID: Self.accountID, psk: Self.psk)
        #expect(throws: SealError.openFailed) {
            try SecretSealer.open(sealed, accountID: "00000000-0000-4000-8000-000000000000", psk: Self.psk)
        }
        // The published vector cannot be moved to another account either.
        #expect(throws: SealError.openFailed) {
            try SecretSealer.open("AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs=",
                                  accountID: "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4e", psk: Self.psk)
        }
    }

    @Test func sealUsesRandomNonce() throws {
        let a = try SecretSealer.seal("x", accountID: Self.accountID, psk: Self.psk)
        let b = try SecretSealer.seal("x", accountID: Self.accountID, psk: Self.psk)
        #expect(a != b)
        #expect(Data(base64Encoded: a)?.count == 12 + 1 + 16)
    }

    @Test func signedRequestHeaders() throws {
        let client = RelayClient(configuration: RelayConfiguration(baseURL: URL(string: "https://mail.moscoso.dev")!, psk: Self.psk),
                                 now: { Date(timeIntervalSince1970: 1796170000) })
        let req = client.makeRequest(method: "GET", path: "/v1/status", body: nil)
        #expect(req.url?.absoluteString == "https://mail.moscoso.dev/v1/status")
        #expect(req.value(forHTTPHeaderField: "X-Gato-Timestamp") == "1796170000")
        #expect(req.value(forHTTPHeaderField: "X-Gato-Signature") == "ccb6bd895832dbdd550244c70accf260e8b5a5f8520641317e03bc1c7abb10ef")

        let body = Data(#"{"kind":"gmail","label":"Personal"}"#.utf8)
        let put = client.makeRequest(method: "PUT", path: "/v1/accounts/\(Self.accountID)", body: body)
        #expect(put.value(forHTTPHeaderField: "X-Gato-Signature") == "2b1d6b23bbebc186770a284216391053c93144ec896ba0ac7fb69ee186064b83")
        #expect(put.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(put.httpBody == body)
    }

    @Test func pairingLink() throws {
        let link = try PairingLink(parsing: "gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        #expect(link.relayURL.absoluteString == "https://mail.moscoso.dev")
        #expect(link.psk == Self.psk)
        #expect(link.linkString == "gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        #expect(try PairingLink(parsing: link.linkString) == link)

        #expect(throws: PairingError.insecureURL) {
            try PairingLink(parsing: "gato://pair?url=http%3A%2F%2Fmail.moscoso.dev&psk=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        }
        #expect(throws: PairingError.invalidPSK) {
            try PairingLink(parsing: "gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=AAECAwQF")
        }
        #expect(throws: PairingError.notAPairingLink) {
            try PairingLink(parsing: "https://mail.moscoso.dev")
        }
    }

    @Test func accountPayloadJSON() throws {
        let account = Account(id: Self.accountID, kind: .outlook, label: "Trabajo", email: "yo@empresa.com",
                              imapHost: "outlook.office365.com", auth: .xoauth2, colorHex: "#EA580C")
        let payload = RelayAccountPayload(account: account, sealedSecret: "SEALED",
                                          oauth: .init(clientID: "client-123"))
        let json = try JSONSerialization.jsonObject(with: RelayClient.encoder.encode(payload)) as! [String: Any]
        #expect(json["kind"] as? String == "outlook")
        #expect(json["auth"] as? String == "xoauth2")
        #expect(json["port"] as? Int == 993)
        #expect(json["mailboxes"] as? [String] == ["INBOX"])
        #expect((json["oauth"] as? [String: String])?["client_id"] == "client-123")
        #expect((json["oauth"] as? [String: String])?["tenant"] == "common")
        #expect((json["oauth"] as? [String: String])?["provider"] == "microsoft")
        // Google: no tenant on the wire.
        let google = try JSONEncoder().encode(RelayAccountPayload.OAuth(provider: "google", clientID: "1-x.apps.googleusercontent.com"))
        #expect(try JSONSerialization.jsonObject(with: google) as? [String: String]
                == ["provider": "google", "client_id": "1-x.apps.googleusercontent.com"])

        let gmail = Account(id: Self.accountID, kind: .gmail, label: "Personal", email: "yo@gmail.com",
                            imapHost: "imap.gmail.com", auth: .password, colorHex: "#0284C7")
        let gjson = try JSONSerialization.jsonObject(with: RelayClient.encoder.encode(
            RelayAccountPayload(account: gmail, sealedSecret: "S", oauth: .init(clientID: "ignored")))) as! [String: Any]
        #expect(gjson["oauth"] == nil)

        let device = RelayDevicePayload(token: "ab", env: .sandbox, bundleID: "dev.moscoso.gato", preview: .sender)
        let djson = try JSONSerialization.jsonObject(with: RelayClient.encoder.encode(device)) as! [String: String]
        #expect(djson == ["token": "ab", "env": "sandbox", "bundle_id": "dev.moscoso.gato", "preview": "sender"])
    }

    @Test func statusDecoding() throws {
        let json = """
        {"version":"0.1.0","devices":1,"accounts":[{"id":"7b1c","label":"Personal","kind":"gmail","state":"idle",
        "since":"2026-12-02T07:12:00Z","detail":null,"last_notification_at":"2026-12-02T08:40:00Z"}]}
        """
        let status = try RelayClient.decodeStatus(Data(json.utf8))
        #expect(status.accounts.first?.state == "idle")
        #expect(status.lastNotificationAt == ISO8601DateFormatter().date(from: "2026-12-02T08:40:00Z"))
    }

    @Test func apnsRoute() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["thread-id": "\(Self.accountID):INBOX"],
            "acct": Self.accountID, "mbox": "INBOX", "uid": NSNumber(value: 48213), "uidv": NSNumber(value: 1),
        ]
        let route = NotificationRoute(userInfo: userInfo)
        #expect(route == NotificationRoute(accountID: Self.accountID, mailbox: "INBOX", uid: 48213, uidValidity: 1))
        #expect(route?.threadIdentifier == "\(Self.accountID):INBOX")
        #expect(NotificationRoute(userInfo: ["acct": "x", "mbox": "INBOX"]) == nil)
        // Test notification (docs/relay-implementation-notes.md): no acct/uid → nothing to open.
        let test: [AnyHashable: Any] = ["aps": ["alert": ["title": "Gato", "subtitle": "Relay",
                                                          "body": "Aviso de prueba: el relay funciona"], "sound": "default"]]
        #expect(NotificationRoute(userInfo: test) == nil)
        #expect(NotificationRoute.isSummaryAlert(title: "7 correos nuevos"))
        #expect(!NotificationRoute.isSummaryAlert(title: "Ana Pérez"))
    }

    @Test func previewModes() {
        #expect(PreviewMode.full.alert(sender: "Ana Pérez", subject: "Factura").title == "Ana Pérez")
        #expect(PreviewMode.sender.alert(sender: "Ana Pérez", subject: "Factura").body == "Correo nuevo")
        #expect(PreviewMode.none.alert(sender: "Ana Pérez", subject: "Factura") == ("Correo nuevo", "Abre Gato para leerlo"))
    }
}
