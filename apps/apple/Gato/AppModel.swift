import Foundation
import GatoKit
import Observation
import SwiftUI
import UserNotifications

enum Route: Hashable {
    case mailbox(UnifiedMailbox, accountID: String?)
    case message(Int64, folderPath: String?)
    case relay
}

/// Draft shown by the Redactor sheet.
struct ComposeDraft: Identifiable, Hashable {
    let id = UUID()
    var mode: ComposeMode = .new
    var accountID: String?
    var to: [MailAddress] = []
    var cc: [MailAddress] = []
    var bcc: [MailAddress] = []
    var subject = ""
    var body = ""
    var inReplyTo: String?
    var references: [String] = []
    /// Local id of the message being answered or forwarded.
    var originalMessageID: Int64?
    var attachments: [OutgoingAttachment] = []

    init(accountID: String?) { self.accountID = accountID }

    init(seed: ComposeSeed, attachments: [OutgoingAttachment] = []) {
        mode = seed.mode
        accountID = seed.accountID
        to = seed.to
        cc = seed.cc
        subject = seed.subject
        body = seed.body
        inReplyTo = seed.inReplyTo
        references = seed.references
        originalMessageID = seed.originalMessageID
        self.attachments = attachments
    }

    var isReply: Bool { mode == .reply || mode == .replyAll }

    var title: String {
        switch mode {
        case .new: "Mensaje nuevo"
        case .reply, .replyAll: "Respuesta"
        case .forward: "Reenviar"
        }
    }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Mode { case live, sample }

    private(set) var mode: Mode
    private(set) var store: MailStore
    private(set) var secrets: any SecretStore
    private var engine: MailEngine?
    private var observation: StoreObservation?
    /// Accounts and preferences shared with the user's other devices through iCloud (live mode).
    private var cloud: CloudSync?

    /// Bumped on every committed DB change; views reload with `.task(id:)`.
    private(set) var revision = 0
    private(set) var accounts: [Account] = []
    var accountStates: [String: AccountSyncState] = [:]

    var path: [Route] = [.mailbox(.inbox, accountID: nil)]
    var filter: InboxFilter = .unread
    var compose: ComposeDraft?
    var showAddAccount = false
    var notice: String?

    // Relay
    private(set) var relayPaired = false
    private(set) var relayURL: URL?
    var relayStatus: RelayStatus?
    var relayError: String?
    var previewMode: PreviewMode {
        didSet {
            guard previewMode != oldValue else { return }
            SharedContainer.defaults.set(previewMode.rawValue, forKey: "previewMode")
            cloud?.didChange(.previewMode, to: previewMode.rawValue)
            Task { await registerDeviceIfPossible() }
        }
    }
    private(set) var pushToken: Data?

    /// Load remote images automatically, except for messages in Junk/Spam. Hidden 1×1 trackers
    /// are removed either way. Off: ask per message or sender, as before.
    var loadRemoteImages: Bool {
        didSet {
            guard loadRemoteImages != oldValue else { return }
            SharedContainer.defaults.set(loadRemoteImages, forKey: "loadRemoteImages")
            cloud?.didChange(.remoteImages, to: loadRemoteImages ? "1" : "0")
        }
    }
    var pendingPairLink: String?

    // Icon badge
    /// The paired relay counts unread mail on the server and pushes the icon's number to every
    /// device. False for `relay/`, which has no `/v1/check`: then the icon shows the local count.
    private var relayHandlesBadge = true
    private var localBadgeTask: Task<Void, Never>?
    private var relayCheckTask: Task<Void, Never>?

    var isSample: Bool { mode == .sample }

    private init() {
        previewMode = PreviewMode(rawValue: SharedContainer.defaults.string(forKey: "previewMode") ?? "") ?? .full
        senderName = UserDefaults.standard.string(forKey: "senderName") ?? ""
        loadRemoteImages = SharedContainer.defaults.object(forKey: "loadRemoteImages") as? Bool ?? true
        let wantsSample = UserDefaults.standard.bool(forKey: "GatoSampleData")
            || ProcessInfo.processInfo.environment["GATO_SAMPLE"] == "1"
        if wantsSample {
            mode = .sample
            store = Self.sampleStore()
            secrets = InMemorySecretStore()
        } else {
            mode = .live
            secrets = KeychainStore()
            do {
                store = try MailStore.open()
            } catch {
                store = try! MailStore.inMemory()
                notice = "No se pudo abrir la base de datos: \(error.localizedDescription)"
            }
        }
        configure()
    }

    private static func sampleStore() -> MailStore {
        let store = try! MailStore.inMemory()
        try? SampleData.seed(into: store)
        return store
    }

    private func configure() {
        observation?.cancel()
        observation = store.observeChanges { [weak self] in self?.scheduleRevisionBump() }
        reloadAccounts()
        if mode == .live {
            // Secrets saved before iCloud Keychain sync existed become synchronizable (once).
            if let keychain = secrets as? KeychainStore { _ = try? keychain.migrateToSynchronizable() }
            engine = MailEngine(store: store, secrets: secrets, tuning: Self.syncTuning, onState: { id, state in
                Task { @MainActor in AppModel.shared.accountStates[id] = state }
            })
            relayURL = secrets.relayConfiguration()?.baseURL
            relayPaired = relayURL != nil
            startCloudSync()
            scheduleLocalBadge()
            // At launch: the relay recounts now, or answers 404 (no badge support) → local count.
            scheduleRelayCheck()
        } else {
            engine = nil
            cloud = nil
            relayURL = URL(string: "https://mail.moscoso.dev")
            relayPaired = true
            relayStatus = SampleData.relayStatus()
        }
        revision += 1
    }

    /// Prefetch of recent inbox bodies, except on Low Data Mode networks.
    private static var syncTuning: SyncTuning {
        var t = SyncTuning()
        t.prefetchCount = 200
        t.prefetchAllowed = { !NetworkConditions.shared.isConstrained }
        return t
    }

    private var revisionBumpScheduled = false

    /// Coalesces DB change notifications into one list refresh a moment later. Refreshing the
    /// lists runs on the main thread; done at once, it delayed the reader showing a message that
    /// had just been downloaded (~300 ms measured), and prefetch writes in bursts.
    private func scheduleRevisionBump() {
        guard !revisionBumpScheduled else { return }
        revisionBumpScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self else { return }
            revisionBumpScheduled = false
            revision += 1
            reloadAccounts()
            scheduleLocalBadge()
        }
    }

    /// From the empty state: explore the UI with demo data (nothing is saved).
    func enterSampleMode() {
        mode = .sample
        store = Self.sampleStore()
        secrets = InMemorySecretStore()
        configure()
        path = [.mailbox(.inbox, accountID: nil)]
    }

    func reloadAccounts() {
        accounts = (try? store.accounts()) ?? []
    }

    func account(_ id: String) -> Account? { accounts.first { $0.id == id } }

    // MARK: - Navigation

    /// Goes to a route. iPhone: pushes it. Mac (three panes): `path[0]` fills the list column and
    /// `path[1]`, if any, the right column (a message or the relay), so a mailbox replaces the
    /// whole path and a message or the relay replaces only the right column.
    func show(_ route: Route) {
        #if os(macOS)
        switch route {
        case .mailbox: path = [route]
        case .message, .relay: path = [listRoute, route]
        }
        #else
        path.append(route)
        #endif
    }

    /// The mailbox shown in the list column on Mac.
    var listRoute: Route {
        if case .mailbox? = path.first { return path[0] }
        return .mailbox(.inbox, accountID: nil)
    }

    /// The message open in the reader, if any.
    var selectedMessageID: Int64? {
        if case let .message(id, _)? = path.last { return id }
        return nil
    }

    // MARK: - Queries

    func summaries(_ mailbox: UnifiedMailbox, accountID: String?, filter: InboxFilter) -> [MessageSummary] {
        (try? store.summaries(mailbox: mailbox, filter: filter, accountID: accountID)) ?? []
    }

    func search(_ text: String, accountID: String? = nil) -> [MessageSummary] {
        (try? store.search(text, accountID: accountID)) ?? []
    }

    /// Asks the servers for matches that are not on this device yet (older mail, words in
    /// bodies never opened). Hits are stored like synced mail; returns their ids.
    func searchServer(_ text: String, accountID: String? = nil) async -> (ids: [Int64], errors: [String]) {
        guard mode == .live, let engine else { return ([], []) }
        let (ids, errors) = await engine.searchServer(SearchQuery.parse(text), accountID: accountID)
        let messages = errors.map { id, error in "\(account(id)?.label ?? "Cuenta"): \(error)" }.sorted()
        return (ids, messages)
    }

    func summaries(ids: [Int64]) -> [MessageSummary] { (try? store.summaries(ids: ids)) ?? [] }

    func unreadCount(_ mailbox: UnifiedMailbox = .inbox, accountID: String? = nil) -> Int {
        (try? store.unreadCount(mailbox: mailbox, accountID: accountID)) ?? 0
    }

    // MARK: - Lifecycle

    func didBecomeActive() {
        guard mode == .live, let engine else { return }
        reloadRelayPairing()
        Task {
            await cloud?.pull()
            await engine.syncAll()
            await engine.startWatching()
        }
        Task { await refreshRelayStatus() }
    }

    func didEnterBackground() {
        guard let engine else { return }
        Task { await engine.stopWatching() }
    }

    func refresh() async {
        if let engine { await engine.syncAll() }
        await refreshRelayStatus()
    }

    // MARK: - Messages

    /// Applies instantly to the store (lists update through observation), then replays on the server.
    func perform(_ kind: ActionKind, messageIDs: [Int64], sourceFolderPath: String? = nil) {
        do {
            let queued = try store.apply(kind, messageIDs: messageIDs, sourceFolderPath: sourceFolderPath)
            if mode == .sample {
                for a in queued { if let id = a.id { try? store.completeAction(id: id) } }
            } else if let engine {
                Task {
                    await engine.drainActions()
                    // Once the server has it, the relay recounts so every device's icon follows.
                    if kind != .flag && kind != .unflag && kind != .markAnswered { scheduleRelayCheck() }
                }
            }
        } catch {
            notice = error.localizedDescription
        }
    }

    func loadBodyIfNeeded(_ messageID: Int64) async throws {
        guard (try? store.body(messageID: messageID)) == nil, let engine else { return }
        try await engine.loadBody(messageID: messageID)
    }

    /// Tapped push notification → open that exact message (acct/mbox/uid/uidv).
    func open(_ route: NotificationRoute, isSummary: Bool) async {
        if isSummary {
            path = [.mailbox(.inbox, accountID: route.accountID)]
            return
        }
        var summary = try? store.message(for: route)
        if summary == nil, let engine { summary = try? await engine.resolve(route) }
        if let summary {
            path = [.mailbox(.inbox, accountID: nil), .message(summary.id, folderPath: summary.folderPath)]
        } else {
            path = [.mailbox(.inbox, accountID: nil)]
            notice = "No se encontró ese correo (quizá ya se movió)."
        }
    }

    // MARK: - Compose

    /// Name shown in From (the account label is not a person's name).
    var senderName: String {
        didSet {
            guard senderName != oldValue else { return }
            UserDefaults.standard.set(senderName, forKey: "senderName")
            cloud?.didChange(.senderName, to: senderName)
        }
    }

    /// Opens the Redactor answering or forwarding a message. Forwarding carries the
    /// original's attachments (those already downloaded with the body).
    func startCompose(_ mode: ComposeMode, from summary: MessageSummary) async {
        let m = summary.message
        try? await loadBodyIfNeeded(summary.id)
        let body = try? store.body(messageID: summary.id)
        let seed = ReplyComposer.seed(mode, original: m, body: body, ownAddresses: Set(accounts.map(\.email)))
        var files: [OutgoingAttachment] = []
        if mode == .forward {
            let all = ((try? store.attachments(messageID: summary.id)) ?? []).filter { !$0.isInline }
            files = all.compactMap { a in a.data.map { OutgoingAttachment(filename: a.filename, mimeType: a.mimeType, data: $0) } }
            if files.count < all.count {
                notice = "No se incluyeron \(all.count - files.count) adjuntos que no se habían descargado."
            }
        }
        compose = ComposeDraft(seed: seed, attachments: files)
    }

    func reply(to summary: MessageSummary) {
        Task { await startCompose(.reply, from: summary) }
    }

    /// Sends through the account's SMTP server. Throws for anything that stopped the
    /// message; problems after it left (Sent copy) arrive later as a notice.
    func send(_ draft: ComposeDraft, archiveOriginal: Bool) async throws {
        guard let accountID = draft.accountID ?? accounts.first?.id, let account = account(accountID) else {
            throw TransportError.server("Agrega una cuenta para enviar correo.")
        }
        let name = senderName.trimmingCharacters(in: .whitespaces)
        let message = OutgoingMessage(from: MailAddress(name: name.isEmpty ? nil : name, address: account.email),
                                      to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject,
                                      text: draft.body, inReplyTo: draft.inReplyTo, references: draft.references,
                                      attachments: draft.attachments)
        try message.validate()
        guard mode == .live, let engine else {
            notice = "Modo de ejemplo: el correo no se envió."
            return
        }
        try await engine.send(message, accountID: account.id, originalMessageID: draft.originalMessageID,
                              archiveOriginal: archiveOriginal && draft.isReply,
                              onWarning: { warning in Task { @MainActor in AppModel.shared.notice = warning } })
        notice = "Enviado."
    }

    // MARK: - Accounts

    /// Verifies credentials, stores the secret in the Keychain and the account in the DB,
    /// registers it with the relay (sealed) and runs the first sync.
    func addAccount(_ account: Account, secret: String, credential: TransportCredential) async throws {
        var account = account
        account.sortOrder = accounts.count
        if mode == .sample {
            try store.save(account)
            return
        }
        guard let engine else { return }
        _ = try await engine.verify(account, credential: credential)
        try await engine.add(account, secret: secret)
        cloud?.didSave(account)
        if account.relayEnabled, relayPaired {
            do { try await RelayService(secrets: secrets).register(account) } catch {
                notice = "La cuenta se agregó, pero el relay respondió: \(error.localizedDescription)"
            }
        }
        Task {
            _ = try? await engine.engine(for: account).syncAll()
            await engine.startWatching()
        }
    }

    func removeAccount(_ account: Account) async {
        if mode == .live, account.relayEnabled, relayPaired {
            try? await RelayService(secrets: secrets).unregister(accountID: account.id)
        }
        if let engine { try? await engine.remove(accountID: account.id) } else { try? store.deleteAccount(id: account.id) }
        cloud?.didRemove(accountID: account.id)
    }

    // MARK: - iCloud sync

    private func startCloudSync() {
        let sync = CloudSync(
            store: store,
            removeAccount: { [weak self] id in
                // Removed on another device, which already dropped it from the relay and
                // (through iCloud Keychain) its secret: only the local copy is left.
                guard let self else { return }
                if let engine { try? await engine.remove(accountID: id) } else { try? store.deleteAccount(id: id) }
            },
            applySetting: { [weak self] setting, value in
                guard let self else { return }
                switch setting {
                case .previewMode: if let mode = PreviewMode(rawValue: value) { previewMode = mode }
                case .senderName: senderName = value
                case .remoteImages: loadRemoteImages = value == "1"
                }
            },
            onAccountsAdded: { [weak self] in
                guard let engine = self?.engine else { return }
                Task {
                    await engine.syncAll()
                    await engine.startWatching()
                }
            })
        cloud = sync
        // Upload only preferences the user actually set, so a fresh device does not
        // overwrite the other one's choices with its defaults.
        var local: [CloudSetting: String] = [:]
        if SharedContainer.defaults.string(forKey: "previewMode") != nil { local[.previewMode] = previewMode.rawValue }
        if !senderName.isEmpty { local[.senderName] = senderName }
        if SharedContainer.defaults.object(forKey: "loadRemoteImages") != nil { local[.remoteImages] = loadRemoteImages ? "1" : "0" }
        Task { await sync.start(local: local) }
    }

    /// The relay pairing lives in iCloud Keychain: it can show up (or go away) because of
    /// another device while the app runs.
    private func reloadRelayPairing() {
        let url = secrets.relayConfiguration()?.baseURL
        guard url != relayURL else { return }
        relayURL = url
        relayPaired = url != nil
        relayStatus = nil
        relayHandlesBadge = true
        if relayPaired { Task { await registerDeviceIfPossible() } }
        scheduleLocalBadge()
        scheduleRelayCheck()
    }

    // MARK: - Relay

    func pair(with linkString: String) async {
        relayError = nil
        do {
            let link = try PairingLink(parsing: linkString)
            if mode == .sample {
                relayURL = link.relayURL
                relayPaired = true
                return
            }
            relayStatus = try await RelayService(secrets: secrets).pair(link)
            relayURL = link.relayURL
            relayPaired = true
            // Register every relay-enabled account and this device.
            for account in accounts where account.relayEnabled {
                try? await RelayService(secrets: secrets).register(account)
            }
            await registerDeviceIfPossible()
            await refreshRelayStatus()
        } catch let error as PairingError {
            relayError = switch error {
            case .notAPairingLink: "Eso no es un enlace gato://pair."
            case .missingURL: "Al enlace le falta la dirección del relay."
            case .insecureURL: "El relay debe usar https."
            case .missingPSK, .invalidPSK: "El secreto compartido del enlace no es válido."
            }
        } catch {
            relayError = error.localizedDescription
        }
    }

    func forgetRelay() {
        try? secrets.forgetRelay()
        relayPaired = false
        relayURL = nil
        relayStatus = nil
        scheduleLocalBadge()
    }

    func refreshRelayStatus() async {
        guard mode == .live, let client = RelayService(secrets: secrets).client else { return }
        do {
            relayStatus = try await client.status()
            relayError = nil
        } catch {
            relayError = error.localizedDescription
        }
    }

    func sendTestNotification() async {
        if mode == .sample {
            notice = "Modo de ejemplo: no se envía nada."
            return
        }
        do {
            guard let client = RelayService(secrets: secrets).client else { throw RelayError.notPaired }
            try await client.sendTestNotification()
            notice = "Aviso de prueba enviado."
        } catch {
            relayError = error.localizedDescription
        }
    }

    // MARK: - Push

    func didRegisterForRemoteNotifications(token: Data) {
        pushToken = token
        Task { await registerDeviceIfPossible() }
    }

    func registerDeviceIfPossible() async {
        guard mode == .live, relayPaired, let token = pushToken else { return }
        let envString = Bundle.main.object(forInfoDictionaryKey: "GatoAPNsEnvironment") as? String
        let env = APNsEnvironment(rawValue: envString ?? "") ?? .production
        do {
            try await RelayService(secrets: secrets).registerDevice(
                token: token, environment: env, bundleID: Bundle.main.bundleIdentifier ?? "dev.moscoso.gato",
                preview: previewMode)
        } catch {
            relayError = error.localizedDescription
        }
    }

    // MARK: - Icon badge

    /// Without a relay that counts on the server, the icon shows the local unread count. With
    /// one, the relay's number wins: the app only holds the newest headers of each folder, so
    /// its own count can be lower than the server's.
    private func scheduleLocalBadge() {
        guard mode == .live, !(relayPaired && relayHandlesBadge) else { return }
        localBadgeTask?.cancel()
        localBadgeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            try? await UNUserNotificationCenter.current().setBadgeCount(unreadCount(.inbox))
        }
    }

    /// After a change reached the server (read, archived…): the relay recounts now and pushes
    /// the number to every device. Debounced, so reading several in a row asks once.
    private func scheduleRelayCheck() {
        guard mode == .live, relayPaired, relayHandlesBadge else { return }
        relayCheckTask?.cancel()
        relayCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled, let client = RelayService(secrets: secrets).client else { return }
            do {
                try await client.requestCheck()
            } catch let RelayError.http(status, _, _) where status == 404 {
                relayHandlesBadge = false
                scheduleLocalBadge()
            } catch {
                // Offline or relay down: the next minute's check sends the number anyway.
            }
        }
    }

    /// State of an account's watcher on the relay, for the status pills.
    func relayState(for account: Account) -> RelayStatus.AccountState? {
        relayStatus?.accounts.first { $0.id == account.id }
    }
}
