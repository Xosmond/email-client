import GatoKit
import SwiftUI

/// "Lector": secure reader for one message.
struct ReaderView: View {
    let messageID: Int64
    let folderPath: String?

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var summary: MessageSummary?
    @State private var body_: MessageBody?
    @State private var sanitized: SanitizedHTML?
    @State private var document: String?
    @State private var allowRemote = false
    /// In Junk/Spam: remote images stay blocked even with automatic loading on.
    @State private var isSpam = false
    @State private var contentHeight: CGFloat = 120
    @State private var attachments: [MailAttachment] = []
    @State private var files: [Int64: URL] = [:]
    @State private var loadError: String?
    @State private var pendingLink: LinkInspection?
    @State private var showAddresses = false
    @State private var neighbours: [MessageSummary] = []
    /// Perf: when this message started opening, until its page first finishes loading.
    @State private var openStart: ContinuousClock.Instant?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let summary {
                    header(summary)
                    content(summary)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                }
            }
            #if os(macOS)
            .padding(.bottom, 24)
            #else
            .padding(.bottom, 90)
            #endif
        }
        .background(Palette.card.ignoresSafeArea())
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) { if let summary { bottomBar(summary) } }
        #endif
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbar }
        .task(id: messageID) { await load() }
        .onChange(of: model.revision) {
            if let fresh = try? model.store.message(id: messageID) { summary?.message = fresh }
        }
        .confirmationDialog(dialogTitle, isPresented: Binding(get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }),
                            titleVisibility: .visible, presenting: pendingLink) { link in
            Button(link.isSuspicious ? "Abrir de todos modos" : "Abrir en el navegador", role: link.isSuspicious ? .destructive : nil) {
                openURL(link.url)
            }
            Button("Copiar enlace") { copy(link.url.absoluteString) }
            Button("Cancelar", role: .cancel) {}
        } message: { link in
            Text(linkMessage(link))
        }
    }

    // MARK: Header

    private func header(_ s: MessageSummary) -> some View {
        let m = s.message
        let chip = Palette.accountChip(s.account.colorHex)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Text(m.subject)
                    .font(.system(size: 21, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(Palette.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.perform(m.isFlagged ? .unflag : .flag, messageIDs: [m.id ?? 0], sourceFolderPath: folderPath)
                } label: {
                    Image(systemName: m.isFlagged ? "star.fill" : "star")
                        .font(.system(size: 19))
                        .foregroundStyle(m.isFlagged ? Palette.star : Palette.mute)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .padding(.top, -8)
                .padding(.trailing, -10)
                .accessibilityLabel(m.isFlagged ? "Quitar de destacados" : "Destacar")
            }
            HStack(spacing: 10) {
                AvatarView(address: MailAddressLike(key: m.fromAddress, initials: m.from.initials), size: 36)
                Button { showAddresses.toggle() } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 4) {
                            Text(m.from.displayName).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Palette.mute)
                        }
                        Text("\(recipientsLabel(s)) · \(DateLabels.readerTime(m.date))")
                            .font(.system(size: 12)).foregroundStyle(Palette.mute).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(m.fromAddress)
                .accessibilityHint("Muestra remitente, destinatarios y cuenta")
                .popover(isPresented: $showAddresses, arrowEdge: .top) {
                    AddressDetailsView(summary: s) { showAddresses = false }
                        .presentationCompactAdaptation(.popover)
                }
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    Circle().fill(Color(hexString: s.account.colorHex)).frame(width: 6, height: 6)
                    Text(s.account.label).font(.system(size: 11.5, weight: .semibold))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(chip.bg, in: Capsule())
                .foregroundStyle(chip.fg)
            }
            if let sanitized, sanitized.hasRemoteImages, !allowRemote {
                remoteImagesBanner(s)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 4)
    }

    private func recipientsLabel(_ s: MessageSummary) -> String {
        let to = s.message.to
        if to.isEmpty || to.contains(where: { $0.address.lowercased() == s.account.email.lowercased() }) {
            return to.count > 1 ? "para mí y \(to.count - 1) más" : "para mí"
        }
        return "para \(to[0].displayName)"
    }

    private func remoteImagesBanner(_ s: MessageSummary) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield").foregroundStyle(Palette.accent).font(.system(size: 14, weight: .semibold))
            Text(isSpam ? "Imágenes remotas bloqueadas: está en spam" : "Imágenes remotas bloqueadas")
                .font(.system(size: 12.5)).foregroundStyle(Palette.ink2)
            Spacer()
            Menu {
                Button("Mostrar esta vez") { showRemote(always: false, s) }
                Button("Siempre para \(s.message.fromAddress)") { showRemote(always: true, s) }
            } label: {
                Text("Mostrar").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.accent)
            } primaryAction: {
                showRemote(always: false, s)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func showRemote(always: Bool, _ s: MessageSummary) {
        if always { try? model.store.setAllowsRemoteImages(true, from: s.message.fromAddress) }
        allowRemote = true
        rebuildDocument()
    }

    // MARK: Body

    @ViewBuilder
    private func content(_ s: MessageSummary) -> some View {
        if let document {
            SecureMailView(messageID: messageID, document: document, store: model.store,
                           contentHeight: $contentHeight, onLink: { url in
                pendingLink = LinkSafety.inspect(url: url, linkText: sanitized?.links[url.absoluteString])
            }, onFinish: {
                guard let start = openStart else { return }
                openStart = nil // only the first load; showing remote images reloads the page
                Perf.log.debug("open msg=\(messageID) visible=\(Perf.since(start))ms")
            })
            .frame(height: contentHeight)
            .padding(.top, 10)
        } else if let loadError {
            VStack(spacing: 8) {
                Text(loadError).font(.system(size: 14)).foregroundStyle(Palette.mute)
                Button("Reintentar") { Task { await load() } }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(s.message.preview).font(.system(size: 15)).foregroundStyle(Palette.mute)
                ProgressView()
            }
            .padding(18)
        }

        if !visibleAttachments.isEmpty {
            VStack(spacing: 8) {
                ForEach(visibleAttachments) { a in attachmentCard(a) }
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
        }
    }

    private var visibleAttachments: [MailAttachment] { attachments.filter { !$0.isInline } }

    private func attachmentCard(_ a: MailAttachment) -> some View {
        let ext = (a.filename as NSString).pathExtension.uppercased()
        let (bg, fg): (Color, Color) = switch ext {
        case "PDF": (Color(hex: 0xFEE2E2), Color(hex: 0xB91C1C))
        case "DOC", "DOCX": (Color(hex: 0xDBEAFE), Color(hex: 0x1D4ED8))
        case "XLS", "XLSX", "CSV": (Color(hex: 0xDCFCE7), Color(hex: 0x15803D))
        default: (Palette.segment, Palette.ink2)
        }
        return HStack(spacing: 11) {
            Text(ext.isEmpty ? "ARCH" : String(ext.prefix(4)))
                .font(.system(size: 9.5, weight: .heavy))
                .foregroundStyle(fg)
                .frame(width: 36, height: 42, alignment: .bottom)
                .padding(.bottom, 5)
                .background(bg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 0) {
                Text(a.filename).font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: a.size, countStyle: .file))
                    .font(.system(size: 12)).foregroundStyle(Palette.mute)
            }
            Spacer()
            if let id = a.id, let url = files[id] {
                ShareLink(item: url) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 40, height: 40)
                        .background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Descargar adjunto")
            }
        }
        .padding(10)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Palette.chipBorder, lineWidth: 1))
    }

    // MARK: Bars

    private func bottomBar(_ s: MessageSummary) -> some View {
        HStack(spacing: 4) {
            actionButton("Archivar", "archivebox") { act(.archive, s) }
            actionButton("Eliminar", "trash") { act(.delete, s) }
            actionButton("Marcar como spam", "exclamationmark.octagon") { act(.spam, s) }
            Spacer(minLength: 0)
            // Tap: reply. Hold (or right-click on Mac): reply all / forward.
            Menu {
                Button("Responder", systemImage: "arrowshape.turn.up.left") { compose(.reply, s) }
                Button("Responder a todos", systemImage: "arrowshape.turn.up.left.2") { compose(.replyAll, s) }
                Button("Reenviar", systemImage: "arrowshape.turn.up.right") { compose(.forward, s) }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrowshape.turn.up.left").font(.system(size: 15, weight: .semibold))
                    Text("Responder").font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(height: 46)
                .background(Palette.accent, in: Capsule())
            } primaryAction: {
                compose(.reply, s)
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityHint("Mantén presionado para responder a todos o reenviar")
        }
        .padding(5)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    private func compose(_ mode: ComposeMode, _ s: MessageSummary) {
        Task { await model.startCompose(mode, from: s) }
    }

    private func actionButton(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(Palette.ink2)
                .frame(width: 46, height: 46)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        #if os(macOS)
        // Mac: the reader's actions live in its toolbar, like Mail.
        ToolbarItemGroup(placement: .navigation) {
            if let s = summary {
                Button { act(.archive, s) } label: { Label("Archivar", systemImage: "archivebox") }
                    .help("Archivar")
                Button { act(.delete, s) } label: { Label("Eliminar", systemImage: "trash") }
                    .help("Eliminar")
                Button { act(.spam, s) } label: { Label("Spam", systemImage: "exclamationmark.octagon") }
                    .help("Marcar como spam")
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let s = summary {
                Button { compose(.reply, s) } label: { Label("Responder", systemImage: "arrowshape.turn.up.left") }
                    .help("Responder")
                Button { compose(.replyAll, s) } label: { Label("Responder a todos", systemImage: "arrowshape.turn.up.left.2") }
                    .help("Responder a todos")
                Button { compose(.forward, s) } label: { Label("Reenviar", systemImage: "arrowshape.turn.up.right") }
                    .help("Reenviar")
                Button {
                    model.perform(s.message.isFlagged ? .unflag : .flag, messageIDs: [s.id], sourceFolderPath: folderPath)
                } label: {
                    Label(s.message.isFlagged ? "Quitar de destacados" : "Destacar", systemImage: s.message.isFlagged ? "star.fill" : "star")
                }
                .help(s.message.isFlagged ? "Quitar de destacados" : "Destacar")
                Menu {
                    Button("Marcar como no leído", systemImage: "envelope.badge") {
                        model.perform(.markUnread, messageIDs: [s.id], sourceFolderPath: folderPath)
                        goBack()
                    }
                    Button("Copiar dirección del remitente", systemImage: "doc.on.doc") { copy(s.message.fromAddress) }
                    Divider()
                    Button("Posponer…", systemImage: "clock") {}.disabled(true)
                    Button("Mover a…", systemImage: "folder") {}.disabled(true)
                } label: {
                    Label("Más acciones", systemImage: "ellipsis.circle")
                }
                .help("Más acciones")
            }
        }
        #else
        ToolbarItemGroup(placement: .primaryAction) {
            Button { step(-1) } label: { Image(systemName: "chevron.up") }
                .accessibilityLabel("Correo anterior")
                .disabled(index.map { $0 == 0 } ?? true)
            Button { step(1) } label: { Image(systemName: "chevron.down") }
                .accessibilityLabel("Correo siguiente")
                .disabled(index.map { $0 >= neighbours.count - 1 } ?? true)
            Menu {
                Button("Posponer…", systemImage: "clock") {}.disabled(true)
                Button("Mover a…", systemImage: "folder") {}.disabled(true)
                Divider()
                if let s = summary {
                    Button("Responder a todos", systemImage: "arrowshape.turn.up.left.2") { compose(.replyAll, s) }
                    Button("Reenviar", systemImage: "arrowshape.turn.up.right") { compose(.forward, s) }
                    Divider()
                    Button("Marcar como no leído", systemImage: "envelope.badge") {
                        model.perform(.markUnread, messageIDs: [s.id], sourceFolderPath: folderPath)
                        goBack()
                    }
                    Button("Copiar dirección del remitente", systemImage: "doc.on.doc") { copy(s.message.fromAddress) }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("Más acciones")
        }
        #endif
    }

    private var index: Int? { neighbours.firstIndex { $0.id == messageID } }

    private func step(_ delta: Int) {
        guard let i = index, neighbours.indices.contains(i + delta) else { return }
        let next = neighbours[i + delta]
        replaceTop(with: .message(next.id, folderPath: next.folderPath))
    }

    private func act(_ kind: ActionKind, _ s: MessageSummary) {
        let next: MessageSummary? = index.flatMap { i in neighbours.indices.contains(i + 1) ? neighbours[i + 1] : nil }
        model.perform(kind, messageIDs: [s.id], sourceFolderPath: folderPath)
        if let next { replaceTop(with: .message(next.id, folderPath: next.folderPath)) } else { goBack() }
    }

    private func replaceTop(with route: Route) {
        if !model.path.isEmpty { model.path.removeLast() }
        model.path.append(route)
    }

    private func goBack() {
        if !model.path.isEmpty { model.path.removeLast() }
    }

    // MARK: Loading

    private func load() async {
        var laps = Laps()
        openStart = laps.start
        loadError = nil
        guard let message = try? model.store.message(id: messageID), let account = model.account(message.accountID) else {
            loadError = "Este correo ya no está disponible."
            return
        }
        summary = MessageSummary(message: message, account: account, folderPath: folderPath)
        laps.lap("local")
        if neighbours.isEmpty {
            neighbours = model.summaries(.inbox, accountID: nil, filter: .all)
        }
        isSpam = ((try? model.store.locations(messageID: messageID)) ?? []).contains { $0.folder.role == .junk }
        let senderAllowed = (try? model.store.allowsRemoteImages(from: message.fromAddress)) ?? false
        allowRemote = senderAllowed || (model.loadRemoteImages && !isSpam)
        laps.lap("neighbours")
        if !message.isRead {
            model.perform(.markRead, messageIDs: [messageID], sourceFolderPath: folderPath)
        }
        laps.lap("markRead")
        laps.note((try? model.store.body(messageID: messageID)) == nil ? "body=server" : "body=cached")
        do {
            try await model.loadBodyIfNeeded(messageID)
        } catch {
            loadError = "No se pudo descargar el correo: \(error.localizedDescription)"
        }
        laps.lap("download")
        body_ = try? model.store.body(messageID: messageID)
        attachments = (try? model.store.attachments(messageID: messageID)) ?? []
        writeAttachmentFiles()
        laps.lap("attachments")
        rebuildDocument()
        laps.lap("sanitize")
        Perf.log.debug("open msg=\(messageID) \(laps.summary, privacy: .public)")
        // Keep header flags (star) in sync after local actions.
        if let fresh = try? model.store.message(id: messageID) { summary?.message = fresh }
    }

    private func rebuildDocument() {
        guard let body_ else { return }
        let built = ReaderDocument.build(html: body_.html, text: body_.text, allowRemoteImages: allowRemote)
        sanitized = built.sanitized
        document = built.document
    }

    private func writeAttachmentFiles() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gato-attachments/\(messageID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for a in attachments where !a.isInline {
            guard let id = a.id, let data = a.data else { continue }
            let url = dir.appendingPathComponent(a.filename.replacingOccurrences(of: "/", with: "_"))
            if (try? data.write(to: url, options: [.atomic, .completeFileProtection])) != nil { files[id] = url }
        }
    }

    // MARK: Links

    private var dialogTitle: String {
        guard let link = pendingLink else { return "" }
        return link.isSuspicious ? "Este enlace podría engañarte" : "¿Abrir enlace?"
    }

    private func linkMessage(_ link: LinkInspection) -> String {
        var lines = [link.url.absoluteString]
        for w in link.warnings {
            switch w {
            case let .textShowsDifferentDomain(shown, actual):
                lines.append("⚠︎ El texto muestra \(shown), pero el enlace va a \(actual).")
            case let .punycode(host):
                lines.append("⚠︎ El dominio \(host) usa caracteres que imitan a otros (punycode).")
            case .embeddedCredentials:
                lines.append("⚠︎ El enlace oculta el dominio real detrás de un usuario (@).")
            case let .nonWebScheme(scheme):
                lines.append("Se abrirá con la app de \(scheme):.")
            }
        }
        return lines.joined(separator: "\n\n")
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
