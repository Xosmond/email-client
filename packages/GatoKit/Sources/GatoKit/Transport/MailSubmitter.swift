import Foundation
import SwiftMail

/// Hands a finished message to the account's SMTP server.
public protocol MailSubmitter: Sendable {
    /// - Parameters:
    ///   - raw: RFC 5322 bytes, already without a Bcc header.
    ///   - envelopeFrom: MAIL FROM (the account's address).
    ///   - recipients: RCPT TO, Bcc included.
    func submit(_ raw: Data, envelopeFrom: String, recipients: [String]) async throws
}

public protocol MailSubmitterFactory: Sendable {
    func makeSubmitter(for account: Account, credential: TransportCredential) throws -> any MailSubmitter
}

/// SMTP submission over SwiftMail. Port 465 is implicit TLS; any other port must offer
/// STARTTLS (never plaintext), with full certificate verification and TLS 1.2 or newer.
public struct SwiftMailSubmitter: MailSubmitter {
    public let host: String
    public let port: Int
    public let credential: TransportCredential
    let loopbackTesting: Bool

    /// - Parameter plaintextOnLoopback: tests against a local Mailpit only; ignored unless
    ///   the host is 127.0.0.1 / localhost.
    public init(host: String, port: Int, credential: TransportCredential, plaintextOnLoopback: Bool = false) {
        self.host = host
        self.port = port
        self.credential = credential
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(host.lowercased())
        self.loopbackTesting = plaintextOnLoopback && loopback
    }

    public func submit(_ raw: Data, envelopeFrom: String, recipients: [String]) async throws {
        let security: MailTransportSecurity = loopbackTesting ? .plainText : (port == 465 ? .implicitTLS : .startTLS)
        let server = SMTPServer(host: host, port: port, transportSecurity: security,
                                certificateVerificationPolicy: .fullVerification, minimumTLSVersion: .tlsv12)
        do {
            try await server.connect()
        } catch {
            throw TransportError.server("No se pudo conectar con \(host):\(port) (\(Self.describe(error)))")
        }
        defer { Task { try? await server.disconnect() } }

        if !loopbackTesting || credentialIsUsable {
            do {
                switch credential {
                case let .password(username, password):
                    try await server.login(username: username, password: password)
                case let .oauth(username, tokenProvider):
                    try await server.authenticateXOAUTH2(email: username, accessToken: try await tokenProvider())
                }
            } catch {
                throw TransportError.authenticationFailed("SMTP: \(Self.describe(error))")
            }
        }

        do {
            try await server.sendRawMessage(raw, from: EmailAddress(address: envelopeFrom),
                                            to: recipients.map { EmailAddress(address: $0) })
        } catch let e as SMTPSendError {
            if let rejected = e.rejectedRecipient {
                throw TransportError.server("El servidor rechazó a \(rejected.address): \(e.description)")
            }
            throw TransportError.server("No se envió: \(e.description)")
        } catch {
            throw TransportError.server("No se envió: \(Self.describe(error))")
        }
    }

    /// Mailpit accepts unauthenticated submissions; an empty password means "skip AUTH".
    private var credentialIsUsable: Bool {
        if case let .password(_, password) = credential { return !password.isEmpty }
        return true
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

public struct SwiftMailSubmitterFactory: MailSubmitterFactory {
    public init() {}
    public func makeSubmitter(for account: Account, credential: TransportCredential) throws -> any MailSubmitter {
        guard let host = account.smtpHost, !host.isEmpty, let port = account.smtpPort else {
            throw TransportError.unsupported("envío: falta configurar el servidor de salida (SMTP) de la cuenta")
        }
        return SwiftMailSubmitter(host: host, port: port, credential: credential)
    }
}
