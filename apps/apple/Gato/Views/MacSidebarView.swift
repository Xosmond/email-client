#if os(macOS)
import GatoKit
import SwiftUI

/// Mac sidebar (first of the three panes): unified mailboxes, accounts with their folders,
/// and the push status. Selecting a row fills the list column.
struct MacSidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var counts: [UnifiedMailbox: Int] = [:]
    @State private var accountUnread: [String: Int] = [:]
    @State private var expanded: Set<String> = []
    @State private var removing: Account?

    /// Folders listed under each account; its row itself is that account's inbox.
    private static let accountFolders: [UnifiedMailbox] = [.starred, .drafts, .sent, .archive]

    var body: some View {
        List(selection: selection) {
            Section("Favoritos") {
                ForEach(MailboxesView.tiles, id: \.0) { mailbox, icon, color in
                    Label { Text(mailbox.title) } icon: {
                        Image(systemName: icon).foregroundStyle(Color(hex: color))
                    }
                    .badge(counts[mailbox] ?? 0)
                    .tag(Route.mailbox(mailbox, accountID: nil))
                }
            }

            Section("Cuentas") {
                ForEach(model.accounts) { account in
                    DisclosureGroup(isExpanded: binding(for: account.id)) {
                        ForEach(Self.accountFolders) { mailbox in
                            Text(mailbox.title)
                                .tag(Route.mailbox(mailbox, accountID: account.id))
                        }
                    } label: {
                        accountLabel(account)
                    }
                    .tag(Route.mailbox(.inbox, accountID: account.id))
                    .contextMenu {
                        Button("Quitar cuenta…", role: .destructive) { removing = account }
                    }
                }
                Button { model.showAddAccount = true } label: {
                    Label("Agregar cuenta", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
                if model.accounts.isEmpty, !model.isSample {
                    Button("Probar con datos de ejemplo") { model.enterSampleMode() }
                        .buttonStyle(.link)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { pushFooter }
        .task(id: model.revision) { reloadCounts() }
        .confirmationDialog("¿Quitar \(removing?.label ?? "la cuenta")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { account in
            Button("Quitar", role: .destructive) { Task { await model.removeAccount(account) } }
        } message: { _ in
            Text("Se borra de este dispositivo, de tus otros dispositivos con el mismo iCloud y del relay. El correo sigue en el servidor.")
        }
    }

    /// The sidebar shows what fills the list column; the relay row is the footer, so a
    /// message or the relay in the right column keeps the mailbox selected.
    private var selection: Binding<Route?> {
        Binding(get: { model.listRoute }, set: { route in if let route { model.show(route) } })
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })
    }

    private func accountLabel(_ a: Account) -> some View {
        let (status, tone) = model.pushStatus(for: a)
        return HStack(spacing: 8) {
            Circle().fill(Color(hexString: a.colorHex)).frame(width: 9, height: 9)
            Text(a.label).lineLimit(1)
            Spacer(minLength: 4)
            if tone == .error || tone == .warn {
                Image(systemName: tone == .error ? "exclamationmark.circle.fill" : "clock")
                    .foregroundStyle(tone == .error ? Palette.danger : Palette.warnDot)
                    .help(status)
                    .accessibilityLabel(status)
            }
        }
        .badge(accountUnread[a.id] ?? 0)
        .help(a.email)
    }

    private var pushFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Button { model.show(.relay) } label: {
                HStack(spacing: 7) {
                    Circle().fill(pushDot).frame(width: 7, height: 7)
                    Text(pushText).font(.system(size: 12)).foregroundStyle(Palette.mute)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Estado del relay de push")
            .padding(.horizontal, 14)
            if model.isSample {
                Text("Modo de ejemplo: nada se guarda ni se envía.")
                    .font(.system(size: 11)).foregroundStyle(Palette.mute)
                    .padding(.horizontal, 14)
            }
        }
        .padding(.bottom, 10)
    }

    private var pushText: String {
        guard model.relayPaired else { return "Sin push" }
        guard let status = model.relayStatus else { return model.relayError == nil ? "Push" : "Push sin conexión" }
        if status.accounts.contains(where: { $0.state == "auth_error" || $0.state == "backoff" }) { return "Push con errores" }
        return "Push activo"
    }

    private var pushDot: Color {
        switch pushText {
        case "Push activo", "Push": Palette.okDot
        case "Sin push": Palette.mute
        default: Palette.warnDot
        }
    }

    private func reloadCounts() {
        counts = [.inbox: model.unreadCount(.inbox), .starred: model.unreadCount(.starred), .drafts: model.unreadCount(.drafts)]
        accountUnread = Dictionary(uniqueKeysWithValues: model.accounts.map { ($0.id, model.unreadCount(.inbox, accountID: $0.id)) })
    }
}

/// Right column when nothing is selected.
struct NoMessageSelected: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "envelope.open")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Palette.mute)
            Text("Ningún correo seleccionado")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.mute)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.card)
    }
}

/// Gato ▸ Ajustes… (⌘,).
struct MacSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("Nombre del remitente", text: $model.senderName, prompt: Text("Tu nombre"))
                Text("Aparece junto a tu dirección en los correos que envías.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Cargar imágenes remotas", isOn: $model.loadRemoteImages)
                Text("Excepto en correos de spam. Al cargarlas, el remitente puede saber que abriste el correo. Los píxeles de rastreo ocultos se quitan siempre.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section {
                Picker("Vista previa de avisos", selection: $model.previewMode) {
                    ForEach(PreviewMode.allCases) { Text($0.title).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
