import Foundation

/// What a push alert shows (relay protocol §6).
public enum PreviewMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case full, sender, none
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .full: "Remitente y asunto"
        case .sender: "Solo remitente"
        case .none: "Sin detalles"
        }
    }

    /// The alert the relay will produce, for the preview on the Relay screen.
    public func alert(sender: String, subject: String) -> (title: String, body: String) {
        switch self {
        case .full: (sender, subject)
        case .sender: (sender, "Correo nuevo")
        case .none: ("Correo nuevo", "Abre Gato para leerlo")
        }
    }
}

public enum APNsEnvironment: String, Codable, Sendable {
    case sandbox, production
}

/// Body of `PUT /v1/accounts/:id`.
public struct RelayAccountPayload: Codable, Sendable, Equatable {
    public struct OAuth: Codable, Sendable, Equatable {
        /// "microsoft" (Outlook) or "google" (Gmail).
        public var provider: String
        public var clientID: String
        /// Microsoft only.
        public var tenant: String?
        enum CodingKeys: String, CodingKey {
            case provider
            case clientID = "client_id"
            case tenant
        }
        public init(provider: String = "microsoft", clientID: String, tenant: String? = "common") {
            self.provider = provider
            self.clientID = clientID
            self.tenant = provider == "microsoft" ? tenant : nil
        }
    }

    public var kind: AccountKind
    public var label: String
    public var email: String
    public var host: String
    public var port: Int
    public var username: String
    public var auth: AuthMethod
    /// Sealed secret (`SecretSealer.seal`), never the plain secret.
    public var secret: String
    public var oauth: OAuth?
    public var mailboxes: [String]
    public var enabled: Bool

    public init(account: Account, sealedSecret: String, oauth: OAuth? = nil,
                mailboxes: [String] = ["INBOX"], enabled: Bool = true) {
        self.kind = account.kind
        self.label = account.label
        self.email = account.email
        self.host = account.imapHost
        self.port = account.imapPort
        self.username = account.username
        self.auth = account.auth
        self.secret = sealedSecret
        self.oauth = account.auth == .xoauth2 ? oauth : nil
        self.mailboxes = mailboxes
        self.enabled = enabled
    }
}

/// Body of `POST /v1/devices`.
public struct RelayDevicePayload: Codable, Sendable, Equatable {
    public var token: String
    public var env: APNsEnvironment
    public var bundleID: String
    public var preview: PreviewMode
    enum CodingKeys: String, CodingKey {
        case token, env, preview
        case bundleID = "bundle_id"
    }
    public init(token: String, env: APNsEnvironment, bundleID: String, preview: PreviewMode) {
        self.token = token
        self.env = env
        self.bundleID = bundleID
        self.preview = preview
    }
}

/// `GET /v1/status`.
public struct RelayStatus: Codable, Sendable, Equatable {
    public struct AccountState: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var label: String
        public var kind: String
        /// idle | polling | connecting | backoff | auth_error | disabled
        public var state: String
        public var since: Date?
        public var detail: String?
        public var lastNotificationAt: Date?
        enum CodingKeys: String, CodingKey {
            case id, label, kind, state, since, detail
            case lastNotificationAt = "last_notification_at"
        }
        public init(id: String, label: String, kind: String, state: String, since: Date?, detail: String?, lastNotificationAt: Date?) {
            self.id = id
            self.label = label
            self.kind = kind
            self.state = state
            self.since = since
            self.detail = detail
            self.lastNotificationAt = lastNotificationAt
        }
    }

    public var version: String
    public var devices: Int
    public var accounts: [AccountState]

    public init(version: String, devices: Int, accounts: [AccountState]) {
        self.version = version
        self.devices = devices
        self.accounts = accounts
    }

    public var lastNotificationAt: Date? { accounts.compactMap(\.lastNotificationAt).max() }
}

public struct RelayErrorBody: Codable, Sendable, Equatable {
    public var error: String
    public var message: String?
}

public enum RelayError: Error, Equatable, LocalizedError {
    case notPaired
    case http(status: Int, code: String?, message: String?)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .notPaired: "El relay no está emparejado."
        case let .http(status, code, message):
            "Relay respondió \(status)" + (code.map { " (\($0))" } ?? "") + (message.map { ": \($0)" } ?? "")
        case .invalidResponse: "Respuesta inválida del relay."
        }
    }
}

public struct RelayConfiguration: Sendable, Equatable {
    public var baseURL: URL
    public var psk: Data
    public init(baseURL: URL, psk: Data) {
        self.baseURL = baseURL
        self.psk = psk
    }
    public init(link: PairingLink) {
        self.init(baseURL: link.relayURL, psk: link.psk)
    }

    /// The relay this deployment uses (docs/relay-protocol.md). Only a default for display;
    /// the real URL always comes from the pairing link.
    public static let defaultURL = URL(string: "https://mail.moscoso.dev")!
}

/// HTTP client for the gato-relay API (relay protocol §5). Every request except `/healthz` is signed.
public struct RelayClient: Sendable {
    public let configuration: RelayConfiguration
    let session: URLSession
    let now: @Sendable () -> Date

    public init(configuration: RelayConfiguration, session: URLSession = .shared,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.session = session
        self.now = now
    }

    public func putAccount(id: String, _ payload: RelayAccountPayload) async throws {
        try await send("PUT", "/v1/accounts/\(id.lowercased())", body: payload, expect: 204)
    }

    public func deleteAccount(id: String) async throws {
        try await send("DELETE", "/v1/accounts/\(id.lowercased())", expect: 204)
    }

    public func registerDevice(_ payload: RelayDevicePayload) async throws {
        try await send("POST", "/v1/devices", body: payload, expect: 204)
    }

    public func unregisterDevice(token: String) async throws {
        try await send("DELETE", "/v1/devices/\(token)", expect: 204)
    }

    public func status() async throws -> RelayStatus {
        let data = try await send("GET", "/v1/status", expect: 200)
        do {
            return try Self.decoder.decode(RelayStatus.self, from: data)
        } catch {
            throw RelayError.invalidResponse
        }
    }

    public func sendTestNotification() async throws {
        try await send("POST", "/v1/test-notification", expect: 202)
    }

    /// Asks the relay to recount unread mail now and push the icon's number to every device.
    /// Only the Workers relay has it: `relay/` answers 404 (`RelayError.http(404, …)`).
    public func requestCheck() async throws {
        try await send("POST", "/v1/check", expect: 202)
    }

    // MARK: - Request building

    /// Builds a signed request. Exposed for tests.
    public func makeRequest(method: String, path: String, body: Data?) -> URLRequest {
        let url = URL(string: path, relativeTo: configuration.baseURL)!.absoluteURL
        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        let payload = body ?? Data()
        if body != nil {
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var signedPath = comps?.percentEncodedPath ?? path
        if let query = comps?.percentEncodedQuery { signedPath += "?" + query }
        let ts = Int64(now().timeIntervalSince1970)
        request.setValue(String(ts), forHTTPHeaderField: RelaySignature.timestampHeader)
        request.setValue(RelaySignature.sign(psk: configuration.psk, timestamp: ts, method: method,
                                             path: signedPath, body: payload),
                         forHTTPHeaderField: RelaySignature.signatureHeader)
        request.timeoutInterval = 20
        return request
    }

    @discardableResult
    private func send(_ method: String, _ path: String, expect: Int) async throws -> Data {
        try await perform(makeRequest(method: method, path: path, body: nil), expect: expect)
    }

    @discardableResult
    private func send<B: Encodable>(_ method: String, _ path: String, body: B, expect: Int) async throws -> Data {
        let data = try Self.encoder.encode(body)
        return try await perform(makeRequest(method: method, path: path, body: data), expect: expect)
    }

    private func perform(_ request: URLRequest, expect: Int) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.invalidResponse }
        guard http.statusCode == expect || (200..<300).contains(http.statusCode) else {
            let body = try? Self.decoder.decode(RelayErrorBody.self, from: data)
            throw RelayError.http(status: http.statusCode, code: body?.error, message: body?.message)
        }
        return data
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            let plain = ISO8601DateFormatter()
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = plain.date(from: s) ?? frac.date(from: s) { return d }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Bad date \(s)")
        }
        return d
    }()

    public static func decodeStatus(_ data: Data) throws -> RelayStatus {
        try decoder.decode(RelayStatus.self, from: data)
    }
}

/// The custom keys of a relay push (relay protocol §6): which message to open on tap.
public struct NotificationRoute: Codable, Sendable, Hashable {
    public var accountID: String
    public var mailbox: String
    public var uid: UInt32
    public var uidValidity: UInt32

    public init(accountID: String, mailbox: String, uid: UInt32, uidValidity: UInt32) {
        self.accountID = accountID
        self.mailbox = mailbox
        self.uid = uid
        self.uidValidity = uidValidity
    }

    /// Parses `acct`, `mbox`, `uid`, `uidv` from an APNs `userInfo`.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let acct = userInfo["acct"] as? String, !acct.isEmpty,
              let mbox = userInfo["mbox"] as? String,
              let uid = Self.uint32(userInfo["uid"]),
              let uidv = Self.uint32(userInfo["uidv"])
        else { return nil }
        self.init(accountID: acct.lowercased(), mailbox: mbox, uid: uid, uidValidity: uidv)
    }

    /// The relay sends one summary alert ("N correos nuevos") when more than 5 messages arrive
    /// at once; its `uid` is the highest new one. Tapping it should open the inbox, not one message.
    public static func isSummaryAlert(title: String) -> Bool {
        title.range(of: #"^\d+ correos nuevos$"#, options: .regularExpression) != nil
    }

    /// `thread-id` the relay sets: `<account_id>:<mailbox>`.
    public var threadIdentifier: String { "\(accountID):\(mailbox)" }

    private static func uint32(_ value: Any?) -> UInt32? {
        switch value {
        case let n as NSNumber: n.int64Value >= 0 && n.int64Value <= Int64(UInt32.max) ? UInt32(n.int64Value) : nil
        case let s as String: UInt32(s)
        case let i as Int: UInt32(exactly: i)
        default: nil
        }
    }
}
