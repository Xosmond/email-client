import CryptoKit
import Foundation

/// Hand-written OAuth 2.0 authorization code + PKCE for Microsoft identity (no MSAL).
/// Public client: no client secret. The UI runs `authorizationURL` in an
/// ASWebAuthenticationSession and passes the `gato://oauth/outlook?...` callback here.
public struct OutlookOAuthConfig: Sendable, Equatable {
    public var clientID: String
    public var tenant: String
    public var redirectURI: String
    public var scopes: [String]

    public static let defaultScopes = [
        "https://outlook.office.com/IMAP.AccessAsUser.All",
        "https://outlook.office.com/SMTP.Send",
        "offline_access",
    ]

    public init(clientID: String, tenant: String = "common", redirectURI: String = "gato://oauth/outlook",
                scopes: [String] = OutlookOAuthConfig.defaultScopes) {
        self.clientID = clientID
        self.tenant = tenant
        self.redirectURI = redirectURI
        self.scopes = scopes
    }

    /// The Azure app (client) id comes from Info.plist `GatoOutlookClientID`, which the build
    /// fills from `GATO_OUTLOOK_CLIENT_ID` in apps/apple/Config/App.xcconfig. Nil until the
    /// owner registers the app in Azure and fills it in.
    public static func fromBundle(_ bundle: Bundle = .main) -> OutlookOAuthConfig? {
        guard let id = bundle.object(forInfoDictionaryKey: "GatoOutlookClientID") as? String,
              !id.isEmpty, !id.hasPrefix("$("), !id.contains("REPLACE") else { return nil }
        return OutlookOAuthConfig(clientID: id)
    }

    var authorizeEndpoint: URL { URL(string: "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0/authorize")! }
    var tokenEndpoint: URL { URL(string: "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0/token")! }
}

public struct PKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String
    public let state: String

    /// RFC 7636: 32 random bytes → 43-char base64url verifier; S256 challenge.
    public static func generate() -> PKCE {
        PKCE(verifier: Base64URL.encode(randomBytes(32)), state: Base64URL.encode(randomBytes(16)))
    }

    public init(verifier: String, state: String) {
        self.verifier = verifier
        self.challenge = Self.challenge(for: verifier)
        self.state = state
    }

    public static func challenge(for verifier: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func randomBytes(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }
}

public struct OAuthTokens: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
    }

    public init(accessToken: String, refreshToken: String?, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try c.decode(String.self, forKey: .accessToken)
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken)
        let expiresIn = (try? c.decode(Double.self, forKey: .expiresIn)) ?? 3600
        expiresAt = Date().addingTimeInterval(expiresIn)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accessToken, forKey: .accessToken)
        try c.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try c.encode(expiresAt.timeIntervalSinceNow, forKey: .expiresIn)
    }
}

public enum OAuthError: Error, Equatable, LocalizedError {
    case notConfigured
    case stateMismatch
    case missingCode
    case provider(String, String?)
    case http(Int, String)
    case noRefreshToken

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Falta el client id de Azure (GATO_OUTLOOK_CLIENT_ID)."
        case .stateMismatch: "La respuesta de Microsoft no corresponde a esta solicitud."
        case .missingCode: "Microsoft no devolvió un código de autorización."
        case let .provider(code, desc): desc ?? code
        case let .http(status, body): "Microsoft respondió \(status): \(body.prefix(200))"
        case .noRefreshToken: "Microsoft no devolvió un refresh token (¿falta offline_access?)."
        }
    }
}

public struct OutlookOAuth: Sendable {
    public let config: OutlookOAuthConfig
    let session: URLSession

    public init(config: OutlookOAuthConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func authorizationURL(pkce: PKCE, loginHint: String?) -> URL {
        var c = URLComponents(url: config.authorizeEndpoint, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "prompt", value: "select_account"),
        ]
        if let loginHint, !loginHint.isEmpty { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        c.queryItems = items
        return c.url!
    }

    /// Extracts the authorization code from the redirect, checking `state`.
    public func authorizationCode(from callback: URL, pkce: PKCE) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        if let err = value("error") { throw OAuthError.provider(err, value("error_description")) }
        guard value("state") == pkce.state else { throw OAuthError.stateMismatch }
        guard let code = value("code"), !code.isEmpty else { throw OAuthError.missingCode }
        return code
    }

    public func tokenRequest(code: String, pkce: PKCE) -> URLRequest {
        form([("client_id", config.clientID), ("grant_type", "authorization_code"), ("code", code),
              ("redirect_uri", config.redirectURI), ("code_verifier", pkce.verifier),
              ("scope", config.scopes.joined(separator: " "))])
    }

    public func refreshRequest(refreshToken: String) -> URLRequest {
        form([("client_id", config.clientID), ("grant_type", "refresh_token"), ("refresh_token", refreshToken),
              ("scope", config.scopes.joined(separator: " "))])
    }

    public func exchange(code: String, pkce: PKCE) async throws -> OAuthTokens {
        let tokens = try await perform(tokenRequest(code: code, pkce: pkce))
        guard tokens.refreshToken != nil else { throw OAuthError.noRefreshToken }
        return tokens
    }

    public func refresh(refreshToken: String) async throws -> OAuthTokens {
        var tokens = try await perform(refreshRequest(refreshToken: refreshToken))
        if tokens.refreshToken == nil { tokens.refreshToken = refreshToken }
        return tokens
    }

    private func form(_ fields: [(String, String)]) -> URLRequest {
        var req = URLRequest(url: config.tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        req.httpBody = Data(fields.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        return req
    }

    private func perform(_ request: URLRequest) async throws -> OAuthTokens {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let err = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let code = err["error"] as? String {
                throw OAuthError.provider(code, err["error_description"] as? String)
            }
            throw OAuthError.http(status, String(decoding: data, as: UTF8.self))
        }
        return try JSONDecoder().decode(OAuthTokens.self, from: data)
    }
}

/// Keeps an access token fresh for one Outlook account. The refresh token lives in the
/// Keychain (`gato.account.<id>`); when Microsoft rotates it, the new one replaces it.
public actor OutlookTokenProvider {
    private let accountID: String
    private let oauth: OutlookOAuth
    private let secrets: any SecretStore
    private var cached: OAuthTokens?
    private var inflight: Task<OAuthTokens, any Error>?

    public init(accountID: String, oauth: OutlookOAuth, secrets: any SecretStore) {
        self.accountID = accountID
        self.oauth = oauth
        self.secrets = secrets
    }

    public func accessToken() async throws -> String {
        if let cached, cached.expiresAt.timeIntervalSinceNow > 120 { return cached.accessToken }
        if let inflight { return try await inflight.value.accessToken }
        let key = SecretKey.account(accountID)
        guard let refresh = try secrets.string(for: key) else { throw OAuthError.noRefreshToken }
        let oauth = self.oauth
        let task = Task { try await oauth.refresh(refreshToken: refresh) }
        inflight = task
        defer { inflight = nil }
        let tokens = try await task.value
        if let rotated = tokens.refreshToken, rotated != refresh { try secrets.set(rotated, for: key) }
        cached = tokens
        return tokens.accessToken
    }
}

/// Resolves the transport credential of an account from the Keychain.
public struct CredentialProvider: Sendable {
    let secrets: any SecretStore
    let outlook: OutlookOAuthConfig?
    private let providers = ProviderCache()

    public init(secrets: any SecretStore, outlook: OutlookOAuthConfig? = .fromBundle()) {
        self.secrets = secrets
        self.outlook = outlook
    }

    public func credential(for account: Account) async throws -> TransportCredential {
        switch account.auth {
        case .password:
            guard let password = try secrets.string(for: SecretKey.account(account.id)) else {
                throw TransportError.authenticationFailed("Falta la contraseña en el llavero")
            }
            return .password(username: account.username, password: password)
        case .xoauth2:
            guard let outlook else { throw OAuthError.notConfigured }
            let provider = await providers.provider(for: account.id) {
                OutlookTokenProvider(accountID: account.id, oauth: OutlookOAuth(config: outlook), secrets: secrets)
            }
            return .oauth(username: account.username, accessToken: { try await provider.accessToken() })
        }
    }

    private actor ProviderCache {
        var providers: [String: OutlookTokenProvider] = [:]
        func provider(for id: String, make: () -> OutlookTokenProvider) -> OutlookTokenProvider {
            if let p = providers[id] { return p }
            let p = make()
            providers[id] = p
            return p
        }
    }
}
