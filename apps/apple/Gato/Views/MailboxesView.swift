import GatoKit
import SwiftUI

/// "Buzones": unified mailboxes, accounts with their push status, and the relay.
struct MailboxesView: View {
    @Environment(AppModel.self) private var model
    @State private var editing = false
    @State private var counts: [UnifiedMailbox: Int] = [:]
    @State private var accountUnread: [String: Int] = [:]

    static let tiles: [(UnifiedMailbox, String, UInt32)] = [
        (.inbox, "tray", 0x4F46E5), (.snoozed, "clock", 0xD97706), (.starred, "star", 0xEAB308),
        (.drafts, "pencil", 0x8B5CF6), (.sent, "paperplane", 0x0284C7), (.archive, "archivebox", 0x64748B),
    ]

    var body: some View {
        List {
            Section {
                ForEach(Self.tiles, id: \.0) { mailbox, icon, color in
                    Button { open(.mailbox(mailbox, accountID: nil)) } label: {
                        row(tile: Tile(systemImage: icon, color: Color(hex: color)), title: mailbox.title,
                            trailing: counts[mailbox].flatMap { $0 > 0 ? "\($0)" : nil })
                    }
                    .buttonStyle(.plain)
                }
            }

            Section {
                ForEach(model.accounts) { account in
                    Button { open(.mailbox(.inbox, accountID: account.id)) } label: { accountRow(account) }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) { Task { await model.removeAccount(account) } } label: {
                                Label("Quitar", systemImage: "trash")
                            }
                        }
                }
                .onDelete(perform: editing ? { idx in
                    let doomed = idx.map { model.accounts[$0] }
                    Task { for a in doomed { await model.removeAccount(a) } }
                } : nil)
                Button { model.showAddAccount = true } label: {
                    HStack(spacing: 11) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Palette.accentSoft)
                            .frame(width: 28, height: 28)
                            .overlay(Image(systemName: "plus").font(.system(size: 14, weight: .bold)).foregroundStyle(Palette.accent))
                        Text("Agregar cuenta").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.accent)
                        Spacer()
                    }
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if model.accounts.isEmpty, !model.isSample {
                    Button("Probar con datos de ejemplo") { model.enterSampleMode() }
                        .font(.system(size: 14))
                }
            } header: {
                Text("Cuentas")
            }

            Section {
                @Bindable var model = model
                TextField("Tu nombre", text: $model.senderName)
                    .font(.system(size: 15))
                    .textContentType(.name)
                    .autocorrectionDisabled()
            } header: {
                Text("Nombre del remitente")
            } footer: {
                Text("Aparece junto a tu dirección en los correos que envías.")
            }

            Section {
                @Bindable var model = model
                Toggle("Cargar imágenes remotas", isOn: $model.loadRemoteImages)
                    .font(.system(size: 15))
            } header: {
                Text("Lectura")
            } footer: {
                Text("Excepto en correos de spam. Al cargarlas, el remitente puede saber que abriste el correo. Los píxeles de rastreo ocultos se quitan siempre.")
            }

            Section {
                Button { open(.relay) } label: {
                    HStack(spacing: 11) {
                        Tile(systemImage: "bell", color: model.relayPaired ? Color(hex: 0x16A34A) : Palette.slate)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Relay de push").font(.system(size: 15, weight: .medium))
                            Text(relaySummary).font(.system(size: 12)).foregroundStyle(Palette.mute).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.chevron)
                    }
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                Text("Notificaciones")
            }

            if model.isSample {
                Section {
                    Text("Modo de ejemplo: datos de demostración, nada se guarda ni se envía.")
                        .font(.system(size: 12)).foregroundStyle(Palette.mute)
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .environment(\.editMode, .constant(editing ? .active : .inactive))
        #else
        .listStyle(.sidebar)
        #endif
        .scrollContentBackground(.hidden)
        .background(Palette.ground.ignoresSafeArea())
        .navigationTitle("Buzones")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(editing ? "OK" : "Editar") { editing.toggle() }
            }
        }
        .task(id: model.revision) { reloadCounts() }
    }

    private func open(_ route: Route) { model.show(route) }

    private func reloadCounts() {
        counts = [.inbox: model.unreadCount(.inbox), .starred: model.unreadCount(.starred), .drafts: model.unreadCount(.drafts)]
        accountUnread = Dictionary(uniqueKeysWithValues: model.accounts.map { ($0.id, model.unreadCount(.inbox, accountID: $0.id)) })
    }

    private var relaySummary: String {
        guard model.relayPaired else { return "Sin emparejar · toca para configurar" }
        let watched = model.relayStatus?.accounts.filter { $0.state == "idle" || $0.state == "polling" }.count ?? 0
        var s = "\(watched) de \(model.accounts.filter(\.relayEnabled).count) cuentas vigiladas"
        if let last = model.relayStatus?.lastNotificationAt {
            s += " · último aviso \(DateLabels.rowTime(last))"
        }
        return s
    }

    private func row(tile: Tile, title: String, trailing: String?) -> some View {
        HStack(spacing: 11) {
            tile
            Text(title).font(.system(size: 15))
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 14)).foregroundStyle(Palette.mute) }
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.chevron)
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }

    private func accountRow(_ a: Account) -> some View {
        HStack(spacing: 11) {
            Tile(letter: a.initial, color: Color(hexString: a.colorHex))
            VStack(alignment: .leading, spacing: 1) {
                Text(a.label).font(.system(size: 15, weight: .medium))
                Text(a.email).font(.system(size: 12)).foregroundStyle(Palette.mute).lineLimit(1)
            }
            Spacer(minLength: 6)
            let (text, tone) = model.pushStatus(for: a)
            StatusPill(text: text, tone: tone)
            Text(accountUnread[a.id].flatMap { $0 > 0 ? "\($0)" : nil } ?? "")
                .font(.system(size: 14)).foregroundStyle(Palette.mute)
                .frame(minWidth: 12, alignment: .trailing)
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }
}

extension AppModel {
    /// "Push" when the relay watches it with IDLE, "2 min" when it polls, errors otherwise.
    func pushStatus(for a: Account) -> (String, StatusPill.Tone) {
        if case let .error(message)? = accountStates[a.id] { return (message.count > 18 ? "Error" : message, .error) }
        guard a.relayEnabled else { return ("Local", .neutral) }
        guard relayPaired else { return ("Sin push", .neutral) }
        switch relayState(for: a)?.state {
        case "idle": return ("Push", .ok)
        case "polling": return ("2 min", .warn)
        case "connecting": return ("Conectando", .warn)
        case "backoff": return ("Reintentando", .warn)
        case "auth_error": return ("Clave inválida", .error)
        case "disabled": return ("Pausado", .neutral)
        default: return ("Push", .neutral)
        }
    }
}
