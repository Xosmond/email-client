import Foundation

/// Serializes use of a single IMAP connection (SELECT state is per connection).
actor AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func unlock() {
        if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await lock()
        do {
            let value = try await body()
            unlock()
            return value
        } catch {
            unlock()
            throw error
        }
    }
}

public struct SyncTuning: Sendable {
    /// Headers fetched the first time a folder is synced.
    public var initialWindow = 300
    /// Without CONDSTORE: how many of the newest stored UIDs get their flags re-read each sync
    /// (also used to notice expunges when QRESYNC is unavailable).
    public var recentFlagWindow = 300
    /// Secondary folders (sent, archive, drafts) get a smaller first window.
    public var secondaryWindow = 100
    /// Bodies larger than this are not downloaded.
    public var maxBodyBytes = 25 * 1024 * 1024
    /// Poll interval when the server has no IDLE.
    public var pollInterval: TimeInterval = 120
    public init() {}
}

public enum AccountSyncState: Sendable, Equatable {
    case idle(Date?)
    case syncing
    case watching
    case polling
    case error(String)
}

/// One actor per account: folders, headers, flags, bodies on demand, IDLE, and replaying
/// queued actions. All IMAP traffic of the account goes through its transport.
public actor AccountSyncEngine {
    public nonisolated let account: Account
    let store: MailStore
    let transport: any MailTransport
    let tuning: SyncTuning
    private let connection = AsyncLock()
    private var idleTask: Task<Void, Never>?
    public private(set) var state: AccountSyncState = .idle(nil)
    private let onState: @Sendable (String, AccountSyncState) -> Void

    public init(account: Account, store: MailStore, transport: any MailTransport, tuning: SyncTuning = SyncTuning(),
                onState: @escaping @Sendable (String, AccountSyncState) -> Void = { _, _ in }) {
        self.account = account
        self.store = store
        self.transport = transport
        self.tuning = tuning
        self.onState = onState
    }

    private func set(_ s: AccountSyncState) {
        state = s
        onState(account.id, s)
    }

    // MARK: - Folders

    @discardableResult
    public func syncFolders() async throws -> [Folder] {
        try await connection.run { [transport, store, account] in
            try await transport.connect()
            let remote = try await transport.listFolders().filter(\.selectable)
            var seenRoles = Set<FolderRole>()
            let folders = remote.map { r -> Folder in
                // Only the first folder of a role keeps it (some servers flag two as \Trash).
                var role = r.role
                if role != .other, seenRoles.contains(role) { role = .other }
                seenRoles.insert(role)
                return Folder(accountID: account.id, path: r.path, role: role, delimiter: r.delimiter)
            }
            return try store.upsertFolders(accountID: account.id, folders)
        }
    }

    // MARK: - Sync

    /// Inbox plus sent/archive/drafts. Errors of secondary folders don't fail the pass.
    public func syncAll() async throws {
        set(.syncing)
        do {
            var folders = try store.folders(accountID: account.id)
            if folders.isEmpty { folders = try await syncFolders() }
            guard let inbox = folders.first(where: { $0.role == .inbox }) else {
                throw TransportError.server("No se encontró INBOX")
            }
            try await sync(folder: inbox)
            let archiveRole: FolderRole = account.kind == .gmail ? .all : .archive
            for role in [FolderRole.sent, archiveRole, .drafts] {
                if let f = folders.first(where: { $0.role == role }) {
                    try? await sync(folder: f, window: tuning.secondaryWindow)
                }
            }
            await drainActions()
            set(.idle(Date()))
        } catch {
            set(.error(Self.describe(error)))
            throw error
        }
    }

    public func syncInbox() async throws {
        guard let inbox = try store.folder(accountID: account.id, role: .inbox) else {
            try await syncAll()
            return
        }
        try await sync(folder: inbox)
    }

    /// Incremental sync of one folder:
    /// 1. SELECT (QRESYNC from the stored checkpoint when possible, else CONDSTORE SELECT).
    /// 2. UIDVALIDITY changed → forget the folder's UIDs and start over.
    /// 3. New UIDs above the last seen one (first time: the newest `window` messages).
    /// 4. Flags: QRESYNC/CONDSTORE changes since HIGHESTMODSEQ, else the recent window.
    /// 5. Expunges: QRESYNC VANISHED, else UIDs of the recent window the server no longer has.
    public func sync(folder initial: Folder, window: Int? = nil) async throws {
        let accountID = account.id
        let tuning = self.tuning
        try await connection.run { [transport, store] in
            try await transport.connect()
            let caps = await transport.capabilities()
            var folder = initial
            guard let folderID = folder.id else { return }

            var status: FolderStatus
            var flagUpdates: [UInt32: MessageFlags] = [:]
            var vanished: [UInt32] = []
            var resynced = false
            if caps.qresync, let uidv = folder.uidValidity, let modseq = folder.highestModseq, modseq > 0 {
                let r = try await transport.selectResync(folder.path, uidValidity: UInt32(truncatingIfNeeded: uidv),
                                                         modseq: UInt64(modseq))
                status = r.status
                flagUpdates = r.changedFlags
                vanished = r.vanished
                resynced = true
            } else {
                status = try await transport.select(folder.path)
            }

            if let stored = folder.uidValidity, stored != Int64(status.uidValidity) {
                try store.resetFolder(folderID: folderID, newUIDValidity: Int64(status.uidValidity))
                folder = try store.folder(accountID: accountID, path: folder.path) ?? folder
                flagUpdates = [:]
                vanished = []
                resynced = false
            }

            let lastSeen = folder.lastSeenUID
            var headers: [RemoteHeader] = []
            if let lastSeen {
                if Int64(status.uidNext) > lastSeen + 1 {
                    headers = try await transport.fetchHeaders(uidsFrom: UInt32(lastSeen + 1))
                }
            } else {
                headers = try await transport.fetchLatestHeaders(count: window ?? tuning.initialWindow, exists: status.exists)
            }
            try store.upsertHeaders(headers.map { $0.incoming(accountID: accountID) }, in: folder)
            let newest = max(lastSeen ?? 0, Int64(headers.map(\.uid).max() ?? 0),
                             lastSeen == nil ? Int64(status.uidNext) - 1 : 0)

            if !resynced, lastSeen != nil {
                let useCondstore = caps.condstore && folder.highestModseq != nil && status.highestModseq != nil
                if useCondstore, let modseq = folder.highestModseq, Int64(clamping: status.highestModseq ?? 0) != modseq {
                    flagUpdates = try await transport.fetchFlagsChanged(since: UInt64(modseq))
                }
                let stored = try store.storedUIDs(in: folder)
                if let low = stored.suffix(tuning.recentFlagWindow).first, newest >= low {
                    let server = try await transport.fetchFlags(uids: UInt32(low)...UInt32(newest))
                    if !useCondstore { flagUpdates.merge(server) { _, new in new } }
                    vanished += stored.suffix(tuning.recentFlagWindow)
                        .filter { server[UInt32($0)] == nil }.map { UInt32($0) }
                }
            }

            try store.applyFlags(Dictionary(uniqueKeysWithValues: flagUpdates.map { (Int64($0.key), $0.value) }), in: folder)
            try store.removeUIDs(vanished.map(Int64.init), in: folder)
            try store.updateCheckpoint(folderID: folderID, uidValidity: Int64(status.uidValidity),
                                       uidNext: Int64(status.uidNext),
                                       highestModseq: status.highestModseq.map { Int64(clamping: $0) },
                                       lastSeenUID: newest > 0 ? newest : nil)
        }
    }

    // MARK: - Bodies

    /// Downloads, parses and stores the body of a message (on demand, when it is opened).
    public func loadBody(messageID: Int64) async throws {
        let locations = try store.locations(messageID: messageID).filter { $0.uid != nil }
        guard let (folder, uid) = locations.first(where: { $0.folder.role == .inbox }) ?? locations.first,
              let uid else { throw TransportError.server("El correo aún no tiene UID en el servidor") }
        let maxBytes = tuning.maxBodyBytes
        let raw = try await connection.run { [transport] in
            try await transport.connect()
            let status = try await transport.select(folder.path)
            if let v = folder.uidValidity, v != Int64(status.uidValidity) {
                throw TransportError.server("UIDVALIDITY cambió; sincroniza de nuevo")
            }
            return try await transport.fetchRawMessage(uid: UInt32(uid), maxBytes: maxBytes)
        }
        let parsed = try MIMEParser.parse(raw)
        try store.saveBody(messageID: messageID, parsed: parsed, rawSize: raw.count)
    }

    // MARK: - Actions

    /// Replays due queued actions of this account against the server.
    public func drainActions(now: Date = Date()) async {
        guard let due = try? store.dueActions(accountID: account.id, now: now), !due.isEmpty else { return }
        for action in due {
            guard let id = action.id else { continue }
            do {
                try await perform(action)
                try store.completeAction(id: id)
            } catch {
                try? store.failAction(id: id, error: Self.describe(error), now: Date())
            }
        }
    }

    func perform(_ action: PendingAction) async throws {
        try await connection.run { [transport, store] in
            try await transport.connect()
            let status = try await transport.select(action.sourceFolderPath)
            if let v = action.uidValidity, v != Int64(status.uidValidity) {
                // The UIDs no longer mean anything; drop it, the next sync shows the truth.
                return
            }
            let uids = action.uids.map { UInt32($0) }
            switch action.kind {
            case .markRead: try await transport.store(.seen, add: true, uids: uids)
            case .markUnread: try await transport.store(.seen, add: false, uids: uids)
            case .flag: try await transport.store(.flagged, add: true, uids: uids)
            case .unflag: try await transport.store(.flagged, add: false, uids: uids)
            case .markAnswered: try await transport.store(.answered, add: true, uids: uids)
            case .archive, .delete, .spam, .move:
                guard let target = action.targetFolderPath else { throw TransportError.server("Sin carpeta destino") }
                try await transport.move(uids: uids, to: target)
            }
            _ = store
        }
    }

    // MARK: - Server search

    /// Folders worth searching on the server: Gmail's All Mail (it holds every label), else
    /// every folder except Trash, Spam and Drafts, Inbox/Archive/Sent first.
    func searchFolders(max: Int) throws -> [Folder] {
        let folders = try store.folders(accountID: account.id)
        if account.kind == .gmail, let all = folders.first(where: { $0.role == .all }) { return [all] }
        let order: [FolderRole: Int] = [.inbox: 0, .archive: 1, .sent: 2, .all: 3]
        let candidates = folders.filter { ![.trash, .junk, .drafts].contains($0.role) }
            .sorted { (order[$0.role] ?? 9, $0.path) < (order[$1.role] ?? 9, $1.path) }
        return Array(candidates.prefix(max))
    }

    /// Runs the query on the server, stores the newest `perFolder` hits of each folder as
    /// ordinary headers (so they open, archive and reply like any other message) and returns
    /// their local ids. Folders that fail are skipped; it throws only if every folder failed.
    public func searchServer(_ q: SearchQuery, perFolder: Int = 40, maxFolders: Int = 12) async throws -> [Int64] {
        guard q.hasServerCriteria else { return [] }
        if try store.folders(accountID: account.id).isEmpty { _ = try await syncFolders() }
        let folders = try searchFolders(max: maxFolders)
        let accountID = account.id
        return try await connection.run { [transport, store] in
            try await transport.connect()
            var ids: [Int64] = []
            var firstError: (any Error)?
            var succeeded = 0
            for folder in folders {
                guard let folderID = folder.id else { continue }
                do {
                    let status = try await transport.select(folder.path)
                    if let v = folder.uidValidity, v != Int64(status.uidValidity) { continue } // next sync resets it
                    if folder.uidValidity == nil {
                        try store.updateCheckpoint(folderID: folderID, uidValidity: Int64(status.uidValidity), uidNext: nil,
                                                   highestModseq: nil, lastSeenUID: nil)
                    }
                    let uids = Array(try await transport.search(q).sorted().suffix(perFolder))
                    succeeded += 1
                    guard !uids.isEmpty else { continue }
                    var headers = try await transport.fetchHeaders(uids: uids)
                    if q.hasAttachment { headers = headers.filter(\.hasAttachments) }
                    let refreshed = try store.folder(accountID: accountID, path: folder.path) ?? folder
                    try store.upsertHeaders(headers.map { $0.incoming(accountID: accountID) }, in: refreshed)
                    ids += try store.messageIDs(folderID: folderID, uids: headers.map { Int64($0.uid) })
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if succeeded == 0, let firstError { throw firstError }
            return ids
        }
    }

    // MARK: - Sent copy

    /// Keeps a copy of a just-sent message in the Sent folder (as read) unless the server
    /// already filed one. Gmail always does; others are checked by Message-ID first, so a
    /// provider that files SMTP submissions on its own never ends up with two copies.
    /// - Returns: true when a copy is (now) in Sent.
    @discardableResult
    public func fileSentCopy(_ raw: Data, messageID: String, checkAfter delay: Duration = .seconds(3)) async throws -> Bool {
        if account.kind == .gmail { return true }
        let path = try store.folder(accountID: account.id, role: .sent)?.path
            ?? MailStore.fallbackPath(for: .sent, kind: account.kind)
        try? await Task.sleep(for: delay)
        try await connection.run { [transport] in
            try await transport.connect()
            if try await transport.containsMessage(messageID: messageID, in: path) { return }
            try await transport.append(raw, to: path, flags: .seen)
        }
        if let folder = try store.folder(accountID: account.id, role: .sent) {
            try? await sync(folder: folder)
        }
        return true
    }

    // MARK: - IDLE

    /// While the app is open: IDLE on INBOX (or poll if the server lacks IDLE), syncing on changes.
    public func startWatching() {
        guard idleTask == nil else { return }
        idleTask = Task { [weak self] in await self?.watchLoop() }
    }

    public func stopWatching() async {
        idleTask?.cancel()
        idleTask = nil
        await transport.stopIdle()
        if case .watching = state { set(.idle(Date())) }
        if case .polling = state { set(.idle(Date())) }
    }

    private func watchLoop() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                try await transport.connect()
                if await transport.capabilities().idle {
                    set(.watching)
                    let stream = try await transport.idle("INBOX")
                    failures = 0
                    var lastSync = Date.distantPast
                    for await event in stream {
                        if Task.isCancelled { break }
                        if event == .disconnected { break }
                        // Coalesce bursts (a batch of EXISTS/FETCH) into one sync.
                        if Date().timeIntervalSince(lastSync) < 1 {
                            try? await Task.sleep(for: .seconds(1))
                        }
                        lastSync = Date()
                        try? await syncInbox()
                        await drainActions()
                    }
                } else {
                    set(.polling)
                    try await Task.sleep(for: .seconds(tuning.pollInterval))
                    try await syncInbox()
                    await drainActions()
                }
            } catch {
                if Task.isCancelled { break }
                failures += 1
                set(.error(Self.describe(error)))
                try? await Task.sleep(for: .seconds(min(300, 5 * pow(2, Double(min(failures, 6))))))
            }
        }
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
