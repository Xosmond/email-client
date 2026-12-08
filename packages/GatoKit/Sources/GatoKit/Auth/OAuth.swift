import CryptoKit
import Foundation

/// Hand-written OAuth 2.0 authorization code + PKCE for Microsoft (Outlook) and Google
/// (Gmail), no SDKs. Both are public clients: no client secret. The UI runs
/// `authorizationURL` in an ASWebAuthenticationSession and hands the redirect back here.
public enum OAuthProvider: String, Codable, Sendable {
    case microsoft, google

    /// The provider that signs in accounts of this kind, if any.
    public init?(kind: AccountKind) {
        switch kind {
        case .outlook: self = .microsoft
        case .gmail: self = .google
        default: return nil
        }
    }

    public var displayName: String { self == .google ? "Google" : "Microsoft" }
}

public struct OAuthConfig: Sendable, Equatable {
    public var provider: OAuthProvider
    public var clientID: String
    /// Microsoft only ("common" = work, school and personal accounts).
    public var tenant: String?
    public var redirectURI: String
    public var scopes: [String]

    public static let microsoftScopes = [
        "https://outlook.office.com/IMAP.AccessAsUser.All",
        "https://outlook.office.com/SMTP.Send",
        "offline_access",
    ]
    /// Full Gmail access is the only scope Google offers for IMAP and SMTP.
    public static let googleScopes = ["https://mail.google.com/"]

    public static func microsoft(clientID: String, tenant: String = "common") -> OAuthConfig {
        OAuthConfig(provider: .microsoft, clientID: clientID, tenant: tenant,
                    redirectURI: "gato://oauth/outlook", scopes: microsoftScopes)
    }

    /// Google iOS clients redirect to their reversed client id:
    /// `123-abc.apps.googleusercontent.com` → `com.googleusercontent.apps.123-abc:/oauth2redirect`.
    public static func google(clientID: String) -> OAuthConfig {
        let prefix = clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
        return OAuthConfig(provider: .google, clientID: clientID, tenant: nil,
                           redirectURI: "com.googleusercontent.apps.\(prefix):/oauth2redirect", scopes: googleScopes)
    }

    /// The client ids come from Info.plist (`GatoOutlookClientID`, `GatoGoogleClientID`),
    /// which the build fills from apps/apple/Config/App.xcconfig. Nil until filled in.
    public static func fromBundle(_ provider: OAuthProvider, bundle: Bundle = .main) -> OAuthConfig? {
        let key = provider == .google ? "GatoGoogleClientID" : "GatoOutlookClientID"
        guard let id = bundle.object(forInfoDictionaryKey: key) as? String,
              !id.isEmpty, !id.hasPrefix("$("), !id.contains("REPLACE") else { return nil }
        return provider == .google ? .google(clientID: id) : .microsoft(clientID: id)
    }

    /// Scheme ASWebAuthenticationSession waits for.
    public var callbackScheme: String { String(redirectURI.prefix { $0 != ":" }) }

    var authorizeEndpoint: URL {
        switch provider {
        case .microsoft: URL(string: "https://login.microsoftonline.com/\(tenant ?? "common")/oauth2/v2.0/authorize")!
        case .google: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        }
    }

    var tokenEndpoint: URL {
        switch provider {
        case .microsoft: URL(string: "https://login.microsoftonline.com/\(tenant ?? "common")/oauth2/v2.0/token")!
        case .google: URL(string: "https://oauth2.googleapis.com/token")!
        }
    }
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
        case .notConfigured: "Falta el client id (GATO_OUTLOOK_CLIENT_ID o GATO_GOOGLE_CLIENT_ID en App.xcconfig)."
        case .stateMismatch: "La respuesta del inicio de sesión no corresponde a esta solicitud."
        case .missingCode: "El inicio de sesión no devolvió un código de autorización."
        case let .provider(code, desc): desc ?? code
        case let .http(status, body): "El servidor de inicio de sesión respondió \(status): \(body.prefix(200))"
        case .noRefreshToken: "El inicio de sesión no devolvió un refresh token."
        }
    }
}

public struct OAuthClient: Sendable {
    public let config: OAuthConfig
    let session: URLSession

    public init(config: OAuthConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func authorizationURL(pkce: PKCE, loginHint: String?) -> URL {
        var c = URLComponents(url: config.authorizeEndpoint, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        switch config.provider {
        case .microsoft:
            items += [URLQueryItem(name: "response_mode", value: "query"),
                      URLQueryItem(name: "prompt", value: "select_account")]
        case .google:
            // offline + consent: Google only returns a refresh token when both are set.
            items += [URLQueryItem(name: "access_type", value: "offline"),
                      URLQueryItem(name: "prompt", value: "consent")]
        }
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
              ("redirect_uri", config.redirectURI), ("code_verifier", pkce.verifier)] + scopeField)
    }

    public func refreshRequest(refreshToken: String) -> URLRequest {
        form([("client_id", config.clientID), ("grant_type", "refresh_token"), ("refresh_token", refreshToken)]
             + scopeField)
    }

    /// Microsoft wants the scopes again at the token endpoint; Google keeps the consented ones.
    private var scopeField: [(String, String)] {
        config.provider == .microsoft ? [("scope", config.scopes.joined(separator: " "))] : []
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

/// Keeps an access token fresh for one OAuth account (Outlook or Gmail). The refresh token
/// lives in the Keychain (`gato.account.<id>`); when the provider rotates it, the new one
/// replaces it.
public actor OAuthTokenProvider {
    private let accountID: String
    private let oauth: OAuthClient
    private let secrets: any SecretStore
    private var cached: OAuthTokens?
    private var inflight: Task<OAuthTokens, any Error>?

    public init(accountID: String, oauth: OAuthClient, secrets: any SecretStore) {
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
    let oauth: [OAuthProvider: OAuthConfig]
    private let providers = ProviderCache()

    /// - Parameter oauth: client configs by provider; defaults to the ones in Info.plist.
    public init(secrets: any SecretStore, oauth: [OAuthProvider: OAuthConfig]? = nil) {
        self.secrets = secrets
        self.oauth = oauth ?? Self.bundleConfigs()
    }

    public static func bundleConfigs() -> [OAuthProvider: OAuthConfig] {
        var out: [OAuthProvider: OAuthConfig] = [:]
        for p in [OAuthProvider.microsoft, .google] { out[p] = OAuthConfig.fromBundle(p) }
        return out
    }

    public func credential(for account: Account) async throws -> TransportCredential {
        switch account.auth {
        case .password:
            guard let password = try secrets.string(for: SecretKey.account(account.id)) else {
                throw TransportError.authenticationFailed("Falta la contraseña en el llavero")
            }
            return .password(username: account.username, password: password)
        case .xoauth2:
            guard let kind = OAuthProvider(kind: account.kind), let config = oauth[kind] else { throw OAuthError.notConfigured }
            let provider = await providers.provider(for: account.id) {
                OAuthTokenProvider(accountID: account.id, oauth: OAuthClient(config: config), secrets: secrets)
            }
            return .oauth(username: account.username, accessToken: { try await provider.accessToken() })
        }
    }

    private actor ProviderCache {
        var providers: [String: OAuthTokenProvider] = [:]
        func provider(for id: String, make: () -> OAuthTokenProvider) -> OAuthTokenProvider {
            if let p = providers[id] { return p }
            let p = make()
            providers[id] = p
            return p
        }
    }
}
