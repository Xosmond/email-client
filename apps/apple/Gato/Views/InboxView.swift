import GatoKit
import SwiftUI

/// Main screen: the unified inbox (or any unified mailbox / single account).
struct InboxView: View {
    let mailbox: UnifiedMailbox
    let accountID: String?

    @Environment(AppModel.self) private var model
    @State private var items: [MessageSummary] = []
    /// Section headers + messages, rebuilt only when `items` changes (not on every redraw).
    @State private var rows: [Row] = []
    #if os(macOS)
    /// The Mac list's precomputed rows (see MacMessageList).
    @State private var macItems: [MacListItem] = []
    #endif
    @State private var unread = 0
    @State private var query = ""
    @State private var serverIDs: [Int64] = []
    @State private var serverState: ServerSearchState = .idle
    @FocusState private var searchFocused: Bool

    enum ServerSearchState: Equatable { case idle, searching, done(Int), failed(String) }

    static let operators: [(label: String, insert: String)] = [
        ("de:", "de:"), ("para:", "para:"), ("asunto:", "asunto:"), ("tiene:adjunto", "tiene:adjunto "),
        ("es:noleido", "es:noleido "), ("es:destacado", "es:destacado "), ("despues:", "despues:"), ("antes:", "antes:"),
    ]

    private struct ReloadKey: Hashable {
        var revision: Int
        var filter: InboxFilter
        var query: String
    }

    var body: some View {
        platformBody
            .task(id: ReloadKey(revision: model.revision, filter: model.filter, query: query)) { reload() }
            .task(id: query) { await searchServer() }
    }

    @ViewBuilder
    private var platformBody: some View {
        @Bindable var model = model
        #if os(macOS)
        // Mac list column: title in the toolbar, search field and compose button there too.
        VStack(spacing: 0) {
            FilterChips(selection: $model.filter, unreadCount: unread)
            Divider()
            listCard
        }
        .background(Palette.card)
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .searchable(text: $query, placement: .toolbar,
                    prompt: accountID == nil ? "Buscar en todas las cuentas" : "Buscar en esta cuenta")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.compose = ComposeDraft(accountID: accountID ?? model.accounts.first?.id) } label: {
                    Label("Redactar", systemImage: "square.and.pencil")
                }
                .help("Redactar correo")
            }
        }
        #else
        VStack(spacing: 0) {
            header
            FilterChips(selection: $model.filter, unreadCount: unread)
            listCard
        }
        // The white card continues under the floating search bar down to the screen edge.
        .background(ZStack(alignment: .bottom) { Palette.ground; Palette.card.frame(height: 160) }.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
            ToolbarItem(placement: .primaryAction) { PushPill() }
        }
        #endif
    }

    private var title: String {
        if let accountID, let a = model.account(accountID) { return mailbox == .inbox ? a.label : "\(mailbox.title) · \(a.label)" }
        return mailbox.title
    }

    private var subtitle: String {
        let scope = accountID.flatMap { model.account($0)?.email } ?? "Todas las cuentas"
        return mailbox == .inbox ? "\(scope) · \(unread) sin leer" : scope
    }

    private func reload() {
        let start = ContinuousClock.now
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let fresh: [MessageSummary]
        if trimmed.isEmpty {
            fresh = model.summaries(mailbox, accountID: accountID, filter: model.filter)
        } else {
            // Local hits right away, plus whatever the servers found for this query.
            var seen = Set<Int64>()
            fresh = (model.search(trimmed, accountID: accountID) + model.summaries(ids: serverIDs))
                .filter { seen.insert($0.id).inserted }
                .sorted { $0.message.date > $1.message.date }
        }
        // Many DB changes (a body saved by prefetch, another folder) leave this list as it was:
        // don't hand the List a new array to diff while the user scrolls.
        let changed = fresh != items
        if changed {
            items = fresh
            #if os(macOS)
            macItems = MacListItem.items(for: fresh)
            #else
            rows = Self.rows(for: fresh)
            #endif
        }
        unread = model.unreadCount(.inbox, accountID: accountID)
        Perf.log.debug("list reload rows=\(fresh.count) changed=\(changed) query=\(Perf.since(start))ms")
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title)
                    .font(.system(size: 28, weight: .bold))
                    .tracking(-0.56)
                    .foregroundStyle(Palette.ink)
                Spacer()
                HStack(spacing: 4) {
                    ForEach(model.accounts.filter { accountID == nil || $0.id == accountID }) { a in
                        Circle().fill(Color(hexString: a.colorHex)).frame(width: 8, height: 8)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("\(model.accounts.count) cuentas")
            }
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Palette.mute)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
    }

    // MARK: List

    private struct Row: Identifiable {
        enum Kind { case header(String), message(MessageSummary) }
        var id: String
        var kind: Kind
    }

    private static func rows(for items: [MessageSummary]) -> [Row] {
        var out: [Row] = []
        var last: DateLabels.Section?
        let now = Date()
        for s in items {
            let section = DateLabels.section(s.message.date, now: now)
            if section != last {
                out.append(Row(id: "h-\(section.rawValue)", kind: .header(section.rawValue)))
                last = section
            }
            out.append(Row(id: "m-\(s.id)", kind: .message(s)))
        }
        return out
    }

    private var listCard: some View {
        Group {
            if items.isEmpty {
                EmptyInbox(searching: !query.isEmpty, serverSearching: serverState == .searching)
            } else {
                #if os(macOS)
                MacMessageList(items: macItems, status: query.isEmpty ? nil : serverStatusText,
                               searchingServer: serverState == .searching)
                    // A new filter starts at the top instead of diffing against the old list.
                    .id(model.filter)
                #else
                List {
                    if !query.isEmpty, let status = serverStatusText {
                        HStack(spacing: 8) {
                            if serverState == .searching { ProgressView().controlSize(.small) }
                            Text(status).font(.system(size: 12)).foregroundStyle(Palette.mute).lineLimit(2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Palette.card)
                    }
                    ForEach(rows) { row in
                        switch row.kind {
                        case let .header(title):
                            Text(title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Palette.mute)
                                .padding(.horizontal, 16)
                                .padding(.top, 10)
                                .padding(.bottom, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(Palette.card)
                                .accessibilityAddTraits(.isHeader)
                        case let .message(summary):
                            messageRow(summary)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 1)
                .refreshable { await model.refresh() }
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.card)
        #if os(iOS)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous))
        #endif
        #if os(iOS)
        .shadow(color: Palette.ink.opacity(0.04), radius: 0, y: -1)
        #endif
        .padding(.top, 0)
    }

    private func messageRow(_ s: MessageSummary) -> some View {
        Button {
            model.show(.message(s.id, folderPath: s.folderPath))
        } label: {
            MessageRow(summary: s)
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(model.selectedMessageID == s.id ? Palette.accentSoft : Palette.card)
        .listRowSeparatorTint(Palette.lines)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        // Exactly Spam, Eliminar, Archivar from left to right; Archivar sits at the edge and is the full swipe.
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button { model.perform(.archive, messageIDs: [s.id], sourceFolderPath: s.folderPath) } label: {
                Label("Archivar", systemImage: "archivebox")
            }
            .tint(Palette.accent)
            Button { model.perform(.delete, messageIDs: [s.id], sourceFolderPath: s.folderPath) } label: {
                Label("Eliminar", systemImage: "trash")
            }
            .tint(Palette.danger)
            Button { model.perform(.spam, messageIDs: [s.id], sourceFolderPath: s.folderPath) } label: {
                Label("Spam", systemImage: "exclamationmark.octagon")
            }
            .tint(Palette.slate)
        }
        .swipeActions(edge: .leading) {
            Button { model.perform(s.message.isRead ? .markUnread : .markRead, messageIDs: [s.id]) } label: {
                Label(s.message.isRead ? "No leído" : "Leído", systemImage: s.message.isRead ? "envelope.badge" : "envelope.open")
            }
            .tint(Palette.accent)
            Button { model.perform(s.message.isFlagged ? .unflag : .flag, messageIDs: [s.id]) } label: {
                Label(s.message.isFlagged ? "Quitar" : "Destacar", systemImage: "star")
            }
            .tint(Palette.star)
        }
        .contextMenu {
            Button("Archivar", systemImage: "archivebox") { model.perform(.archive, messageIDs: [s.id], sourceFolderPath: s.folderPath) }
            Button("Eliminar", systemImage: "trash") { model.perform(.delete, messageIDs: [s.id], sourceFolderPath: s.folderPath) }
            Button("Marcar como spam", systemImage: "exclamationmark.octagon") { model.perform(.spam, messageIDs: [s.id], sourceFolderPath: s.folderPath) }
            Divider()
            Button(s.message.isRead ? "Marcar como no leído" : "Marcar como leído", systemImage: "envelope") {
                model.perform(s.message.isRead ? .markUnread : .markRead, messageIDs: [s.id])
            }
        }
    }

    // MARK: Server search

    private var serverStatusText: String? {
        switch serverState {
        case .idle: nil
        case .searching: "Buscando también en el servidor…"
        case let .done(n): n == 0 ? "El servidor no encontró nada más." : "Incluye \(n) del servidor."
        case let .failed(message): "No se pudo buscar en el servidor. \(message)"
        }
    }

    /// Debounced: runs once the user stops typing, cancelled by the next keystroke.
    private func searchServer() async {
        serverIDs = []
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, SearchQuery.parse(trimmed).hasServerCriteria, !model.isSample else {
            serverState = .idle
            return
        }
        do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
        serverState = .searching
        let localBefore = Set(model.search(trimmed, accountID: accountID).map(\.id))
        let (ids, errors) = await model.searchServer(trimmed, accountID: accountID)
        guard !Task.isCancelled else { return }
        serverIDs = ids
        let extra = Set(ids).subtracting(localBefore).count
        serverState = errors.isEmpty || !ids.isEmpty ? .done(extra) : .failed(errors.joined(separator: " "))
        reload()
    }

    // MARK: Bottom bar

    private var operatorChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.operators, id: \.label) { op in
                    Button {
                        if !query.isEmpty, !query.hasSuffix(" ") { query += " " }
                        query += op.insert
                    } label: {
                        Text(op.label)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Agregar filtro \(op.label)")
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
        if searchFocused { operatorChips }
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.mute)
                TextField(accountID == nil ? "Buscar en todas las cuentas" : "Buscar en esta cuenta", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused($searchFocused)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.mute) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Borrar búsqueda")
                }
            }
            .padding(.horizontal, 15)
            .frame(height: 46)
            .glassEffect(.regular.interactive(), in: .capsule)

            Button {
                model.compose = ComposeDraft(accountID: accountID ?? model.accounts.first?.id)
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Palette.accent).interactive(), in: .circle)
            .accessibilityLabel("Redactar correo")
        }
        .padding(.horizontal, 14)
        }
        .padding(.bottom, 6)
        .padding(.top, 6)
    }
}

struct MessageRow: View {
    let summary: MessageSummary

    var body: some View {
        let m = summary.message
        HStack(alignment: .top, spacing: 11) {
            ZStack(alignment: .topTrailing) {
                AvatarView(address: MailAddressLike(key: m.fromAddress, initials: m.from.initials))
                if !m.isRead {
                    Circle()
                        .fill(Palette.accent)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Palette.card, lineWidth: 2))
                        .offset(x: 2, y: -2)
                        .accessibilityLabel("No leído")
                }
            }
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(m.from.displayName)
                        .font(.system(size: 15, weight: m.isRead ? .medium : .bold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(DateLabels.rowTime(m.date))
                        .font(.system(size: 12, weight: m.isRead ? .regular : .semibold))
                        .foregroundStyle(m.isRead ? Palette.mute : Palette.accent)
                }
                HStack(spacing: 6) {
                    Text(m.subject)
                        .font(.system(size: 14, weight: m.isRead ? .regular : .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if m.hasAttachments {
                        Image(systemName: "paperclip").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.mute)
                            .accessibilityLabel("Con adjunto")
                    }
                    if m.isFlagged {
                        Image(systemName: "star.fill").font(.system(size: 12)).foregroundStyle(Palette.star)
                            .accessibilityLabel("Destacado")
                    }
                }
                Text(m.preview)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.mute)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(Palette.ink)
        .padding(.vertical, 9)
        .padding(.horizontal, 14)
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3)
                .fill(Color(hexString: summary.account.colorHex))
                .frame(width: 3)
                .padding(.vertical, 10)
                .accessibilityLabel(summary.account.label)
        }
        .contentShape(Rectangle())
    }
}

struct FilterChips: View {
    @Binding var selection: InboxFilter
    var unreadCount: Int

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(InboxFilter.allCases) { f in
                    let on = f == selection
                    Button { selection = f } label: {
                        HStack(spacing: 6) {
                            Text(f.title).font(.system(size: 13, weight: .medium))
                            if f == .unread {
                                Text("\(unreadCount)")
                                    .font(.system(size: 11, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .frame(minWidth: 18, minHeight: 18)
                                    .background(on ? Color.white.opacity(0.24) : Palette.accentSoft, in: Capsule())
                                    .foregroundStyle(on ? Color.white : Palette.accentInk)
                            }
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(on ? Palette.accent : Palette.card, in: Capsule())
                        .overlay(Capsule().stroke(on ? Palette.accent : Palette.chipBorder, lineWidth: 1))
                        .foregroundStyle(on ? Color.white : Palette.ink)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}

struct PushPill: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.show(.relay) } label: {
            let (text, tone): (String, StatusPill.Tone) = {
                guard model.relayPaired else { return ("Sin push", .neutral) }
                guard let status = model.relayStatus else { return model.relayError == nil ? ("Push", .ok) : ("Push sin conexión", .error) }
                if status.accounts.contains(where: { $0.state == "auth_error" || $0.state == "backoff" }) { return ("Push con errores", .warn) }
                return ("Push activo", .ok)
            }()
            StatusPill(text: text, tone: tone, size: 12)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Abre el estado del relay")
    }
}

private struct EmptyInbox: View {
    var searching: Bool
    var serverSearching = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: searching ? "magnifyingglass" : "tray")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Palette.accent)
                .frame(width: 56, height: 56)
                .background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Text(serverSearching ? "Buscando en el servidor…" : searching ? "Sin resultados" : "Todo al día")
                .font(.system(size: 16, weight: .semibold))
                .padding(.top, 6)
            Text(serverSearching ? "No hay coincidencias en este dispositivo; preguntando a tus cuentas."
                 : searching ? "Ningún correo coincide. Prueba con de:, asunto: o tiene:adjunto."
                 : "Ningún correo coincide con este filtro.")
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .font(.system(size: 13))
                .foregroundStyle(Palette.mute)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
