import Foundation

/// Coordinates the per-account sync engines, the action queue and the relay.
public actor MailEngine {
    public let store: MailStore
    public let secrets: any SecretStore
    let factory: any MailTransportFactory
    let submitters: any MailSubmitterFactory
    let credentials: CredentialProvider
    let tuning: SyncTuning
    private var engines: [String: AccountSyncEngine] = [:]
    private let onState: @Sendable (String, AccountSyncState) -> Void

    public init(store: MailStore, secrets: any SecretStore, factory: any MailTransportFactory = SwiftMailTransportFactory(),
                submitters: any MailSubmitterFactory = SwiftMailSubmitterFactory(),
                credentials: CredentialProvider? = nil, tuning: SyncTuning = SyncTuning(),
                onState: @escaping @Sendable (String, AccountSyncState) -> Void = { _, _ in }) {
        self.store = store
        self.secrets = secrets
        self.factory = factory
        self.submitters = submitters
        self.credentials = credentials ?? CredentialProvider(secrets: secrets)
        self.tuning = tuning
        self.onState = onState
    }

    public func engine(for account: Account) async throws -> AccountSyncEngine {
        if let e = engines[account.id], e.account == account { return e }
        if let old = engines[account.id] { await old.stopWatching() }
        let credential = try await credentials.credential(for: account)
        let e = AccountSyncEngine(account: account, store: store,
                                  transport: factory.makeTransport(for: account, credential: credential),
                                  tuning: tuning, onState: onState)
        engines[account.id] = e
        return e
    }

    /// Syncs every account in parallel. Returns the errors by account id.
    @discardableResult
    public func syncAll() async -> [String: String] {
        let accounts = (try? store.accounts()) ?? []
        var errors: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for account in accounts {
                group.addTask {
                    do {
                        try await self.engine(for: account).syncAll()
                        return (account.id, nil)
                    } catch {
                        return (account.id, AccountSyncEngine.describe(error))
                    }
                }
            }
            for await (id, err) in group { if let err { errors[id] = err } }
        }
        return errors
    }

    /// IDLE on every account while the app is in the foreground.
    public func startWatching() async {
        for account in (try? store.accounts()) ?? [] {
            if let e = try? await engine(for: account) { await e.startWatching() }
        }
    }

    public func stopWatching() async {
        for e in engines.values { await e.stopWatching() }
    }

    /// Applies an action locally right away, then tries the server.
    public func perform(_ kind: ActionKind, messageIDs: [Int64], sourceFolderPath: String? = nil) async throws {
        let queued = try store.apply(kind, messageIDs: messageIDs, sourceFolderPath: sourceFolderPath)
        let accountIDs = Set(queued.map(\.accountID))
        for account in (try? store.accounts()) ?? [] where accountIDs.contains(account.id) {
            if let e = try? await engine(for: account) { await e.drainActions() }
        }
    }

    public func drainActions() async {
        for account in (try? store.accounts()) ?? [] {
            if let e = try? await engine(for: account) { await e.drainActions() }
        }
    }

    public func loadBody(messageID: Int64) async throws {
        guard let message = try store.message(id: messageID), let account = try store.account(id: message.accountID) else { return }
        // Getting the engine can mean reading the Keychain and refreshing an OAuth token.
        var laps = Laps()
        let e = try await engine(for: account)
        laps.lap("engine")
        Perf.log.debug("body msg=\(messageID) \(laps.summary, privacy: .public)")
        try await e.loadBody(messageID: messageID)
    }

    /// For a tapped notification: find the message, syncing its inbox first if needed.
    public func resolve(_ route: NotificationRoute) async throws -> MessageSummary? {
        if let found = try store.message(for: route) { return found }
        guard let account = try store.account(id: route.accountID) else { return nil }
        try await engine(for: account).syncInbox()
        return try store.message(for: route)
    }

    // MARK: - Search

    /// Server-side search on every matching account in parallel. Returns the local ids of the
    /// hits (now stored) and, per account, the error that stopped it.
    public func searchServer(_ q: SearchQuery, accountID: String? = nil) async -> (ids: [Int64], errors: [String: String]) {
        guard q.hasServerCriteria else { return ([], [:]) }
        let accounts = q.accounts(from: (try? store.accounts()) ?? [], restrictedTo: accountID)
        var ids: [Int64] = []
        var errors: [String: String] = [:]
        await withTaskGroup(of: (String, [Int64], String?).self) { group in
            for account in accounts {
                group.addTask {
                    do {
                        return (account.id, try await self.engine(for: account).searchServer(q), nil)
                    } catch {
                        return (account.id, [], AccountSyncEngine.describe(error))
                    }
                }
            }
            for await (id, found, error) in group {
                ids += found
                if let error { errors[id] = error }
            }
        }
        return (ids, errors)
    }

    // MARK: - Sending

    /// Sends a message over the account's SMTP server. Returns once the server accepted it;
    /// the follow-ups (Sent copy, \Answered on the original, archive) run afterwards and
    /// report problems through `onWarning`, since the message is already on its way.
    public func send(_ message: OutgoingMessage, accountID: String, originalMessageID: Int64? = nil,
                     archiveOriginal: Bool = false, sentCopyDelay: Duration = .seconds(3),
                     onWarning: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        guard let account = try store.account(id: accountID) else { throw TransportError.server("La cuenta ya no existe") }
        try message.validate()
        let raw = MessageBuilder.build(message)
        guard raw.count <= OutgoingMessage.maxEncodedBytes else { throw ComposeError.tooLarge(raw.count) }
        let credential = try await credentials.credential(for: account)
        let submitter = try submitters.makeSubmitter(for: account, credential: credential)
        try await submitter.submit(raw, envelopeFrom: account.email, recipients: message.envelopeRecipients)

        let kept = MessageBuilder.build(message, includeBcc: true)
        Task {
            await self.afterSend(account: account, kept: kept, messageID: message.messageID,
                                 originalMessageID: originalMessageID, archiveOriginal: archiveOriginal,
                                 delay: sentCopyDelay, onWarning: onWarning)
        }
    }

    func afterSend(account: Account, kept: Data, messageID: String, originalMessageID: Int64?,
                   archiveOriginal: Bool, delay: Duration, onWarning: @Sendable (String) -> Void) async {
        if let original = originalMessageID {
            try? await perform(.markAnswered, messageIDs: [original])
            if archiveOriginal { try? await perform(.archive, messageIDs: [original]) }
        }
        do {
            try await engine(for: account).fileSentCopy(kept, messageID: messageID, checkAfter: delay)
        } catch {
            onWarning("Se envió, pero no se guardó la copia en Enviados: \(AccountSyncEngine.describe(error))")
        }
    }

    /// Checks credentials by logging in and listing folders (AgregarCuenta "Conectar").
    public func verify(_ account: Account, credential: TransportCredential) async throws -> [RemoteFolder] {
        let t = factory.makeTransport(for: account, credential: credential)
        try await t.connect()
        let folders = try await t.listFolders()
        await t.disconnect()
        return folders
    }

    /// Adds an account: secret to the Keychain, row to the store, first sync.
    public func add(_ account: Account, secret: String) async throws {
        try secrets.set(secret, for: SecretKey.account(account.id))
        try store.save(account)
        engines[account.id] = nil
    }

    public func remove(accountID: String) async throws {
        if let e = engines.removeValue(forKey: accountID) { await e.stopWatching() }
        try store.deleteAccount(id: accountID)
        try secrets.remove(SecretKey.account(accountID))
    }
}

/// Relay operations that combine the Keychain, the store and the HTTP client.
public struct RelayService: Sendable {
    public let secrets: any SecretStore
    public let oauth: [OAuthProvider: OAuthConfig]

    public init(secrets: any SecretStore, oauth: [OAuthProvider: OAuthConfig]? = nil) {
        self.secrets = secrets
        self.oauth = oauth ?? CredentialProvider.bundleConfigs()
    }

    public var client: RelayClient? { secrets.relayConfiguration().map { RelayClient(configuration: $0) } }

    public func pair(_ link: PairingLink) async throws -> RelayStatus {
        let client = RelayClient(configuration: RelayConfiguration(link: link))
        let status = try await client.status() // proves URL and PSK before saving them
        try secrets.saveRelay(link)
        return status
    }

    /// `PUT /v1/accounts/:id` with the account's secret sealed to its id.
    public func register(_ account: Account) async throws {
        guard let config = secrets.relayConfiguration() else { throw RelayError.notPaired }
        guard let secret = try secrets.string(for: SecretKey.account(account.id)) else {
            throw TransportError.authenticationFailed("Falta el secreto de la cuenta")
        }
        let sealed = try SecretSealer.seal(secret, accountID: account.id, psk: config.psk)
        var oauth: RelayAccountPayload.OAuth?
        if account.auth == .xoauth2 {
            guard let provider = OAuthProvider(kind: account.kind), let config = self.oauth[provider] else {
                throw OAuthError.notConfigured
            }
            oauth = RelayAccountPayload.OAuth(provider: provider.rawValue, clientID: config.clientID, tenant: config.tenant)
        }
        try await RelayClient(configuration: config).putAccount(id: account.id,
                                                                RelayAccountPayload(account: account, sealedSecret: sealed, oauth: oauth))
    }

    public func unregister(accountID: String) async throws {
        guard let client else { throw RelayError.notPaired }
        try await client.deleteAccount(id: accountID)
    }

    public func registerDevice(token: Data, environment: APNsEnvironment, bundleID: String, preview: PreviewMode) async throws {
        guard let client else { throw RelayError.notPaired }
        try await client.registerDevice(RelayDevicePayload(token: token.hexString, env: environment,
                                                           bundleID: bundleID, preview: preview))
    }
}
