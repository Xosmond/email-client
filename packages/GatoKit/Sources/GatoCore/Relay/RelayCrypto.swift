import CryptoKit
import Foundation

/// Request signing, docs/relay-protocol.md §2.
///
///     mensaje = ts + "\n" + MÉTODO + "\n" + ruta + "\n" + hex(sha256(cuerpo))
///     firma   = hex(HMAC-SHA256(llave = PSK, mensaje))
public enum RelaySignature {
    public static let timestampHeader = "X-Gato-Timestamp"
    public static let signatureHeader = "X-Gato-Signature"

    public static func message(timestamp: Int64, method: String, path: String, body: Data) -> String {
        "\(timestamp)\n\(method.uppercased())\n\(path)\n\(SHA256.hash(data: body).hexString)"
    }

    public static func sign(psk: Data, timestamp: Int64, method: String, path: String, body: Data) -> String {
        let msg = message(timestamp: timestamp, method: method, path: path, body: body)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: psk))
        return Data(mac).hexString
    }
}

public enum SealError: Error, Equatable {
    case invalidEncoding
    case openFailed
    case invalidUTF8
}

/// Secret sealing, docs/relay-protocol.md §3.
///
///     llave_sello = HKDF-SHA256(ikm = PSK, salt = vacío, info = "gato-seal-v1", L = 32)
///     aad         = "gato-seal-v1:" + account_id
///     sello       = base64( nonce(12) || ciphertext || tag(16) )   // ChaCha20-Poly1305
public enum SecretSealer {
    public static let info = "gato-seal-v1"

    public static func sealKey(psk: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: psk), salt: Data(),
                               info: Data(info.utf8), outputByteCount: 32)
    }

    public static func aad(accountID: String) -> Data {
        Data("\(info):\(accountID)".utf8)
    }

    /// Seals `secret` for `accountID`. `nonce` is only for test vectors; production uses a random one.
    public static func seal(_ secret: String, accountID: String, psk: Data, nonce: ChaChaPoly.Nonce? = nil) throws -> String {
        let box = try ChaChaPoly.seal(Data(secret.utf8), using: sealKey(psk: psk),
                                      nonce: nonce ?? ChaChaPoly.Nonce(), authenticating: aad(accountID: accountID))
        return box.combined.base64EncodedString()
    }

    public static func open(_ sealed: String, accountID: String, psk: Data) throws -> String {
        guard let combined = Data(base64Encoded: sealed) else { throw SealError.invalidEncoding }
        let plain: Data
        do {
            let box = try ChaChaPoly.SealedBox(combined: combined)
            plain = try ChaChaPoly.open(box, using: sealKey(psk: psk), authenticating: aad(accountID: accountID))
        } catch {
            throw SealError.openFailed
        }
        guard let text = String(data: plain, encoding: .utf8) else { throw SealError.invalidUTF8 }
        return text
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        guard !string.contains("+"), !string.contains("/"), !string.contains("=") else { return nil }
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

extension Sequence where Element == UInt8 {
    public var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

extension Digest {
    var hexString: String { Array(makeIterator()).hexString }
}

public enum PairingError: Error, Equatable {
    case notAPairingLink
    case missingURL
    case insecureURL
    case missingPSK
    case invalidPSK
}

/// `gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=<base64url>` (relay protocol §1).
public struct PairingLink: Sendable, Equatable {
    public var relayURL: URL
    public var psk: Data

    public init(relayURL: URL, psk: Data) {
        self.relayURL = relayURL
        self.psk = psk
    }

    public init(parsing raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "gato", comps.host?.lowercased() == "pair"
        else { throw PairingError.notAPairingLink }
        let items = comps.queryItems ?? []
        guard let urlString = items.first(where: { $0.name == "url" })?.value,
              let url = URL(string: urlString), let host = url.host, !host.isEmpty
        else { throw PairingError.missingURL }
        let scheme = url.scheme?.lowercased()
        let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && isLoopback) else { throw PairingError.insecureURL }
        guard let pskString = items.first(where: { $0.name == "psk" })?.value, !pskString.isEmpty
        else { throw PairingError.missingPSK }
        guard pskString.count == 43, let psk = Base64URL.decode(pskString), psk.count == 32
        else { throw PairingError.invalidPSK }
        self.relayURL = url
        self.psk = psk
    }

    public var linkString: String {
        // URLComponents would leave ':' and '/' unescaped in query values; the protocol escapes them.
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        let url = relayURL.absoluteString.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        return "gato://pair?url=\(url)&psk=\(Base64URL.encode(psk))"
    }
}
