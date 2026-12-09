import GatoKit
import SwiftUI

/// "Relay de push": pairing, watcher status, alert preview mode, test notification.
struct RelayView: View {
    @Environment(AppModel.self) private var model
    @State private var linkText = ""
    @State private var scanning = false
    @State private var working = false

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Relay de push")
                    .font(.system(size: 28, weight: .bold)).tracking(-0.56)
                    .padding(.top, 2).padding(.bottom, 12)
                statusCard
                sectionTitle("Conexión")
                connectionCard
                if !model.relayPaired { pairCard }
                if let err = model.relayError {
                    Text(err).font(.system(size: 12.5)).foregroundStyle(Palette.danger).padding(.top, 8).padding(.horizontal, 4)
                }
                sectionTitle("Vigilantes")
                watchersCard
                sectionTitle("Qué muestra el aviso")
                previewPicker
                notificationPreview.padding(.top, 10)

                Button {
                    working = true
                    Task { await model.sendTestNotification(); working = false }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "paperplane")
                        Text("Enviar aviso de prueba").font(.system(size: 15, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
                .disabled(!model.relayPaired || working)
                .padding(.top, 24)

                if model.relayPaired {
                    Button("Olvidar este relay", role: .destructive) { model.forgetRelay() }
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)
                    // The pairing travels in iCloud Keychain, so forgetting it is not per device.
                    Text("También se olvida en tus otros dispositivos con el mismo iCloud.")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.mute)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
        .background(Palette.ground.ignoresSafeArea())
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await model.refreshRelayStatus() }
        .task { await model.refreshRelayStatus() }
        .task(id: model.pendingPairLink) {
            if let link = model.pendingPairLink {
                model.pendingPairLink = nil
                linkText = link
                await model.pair(with: link)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            QRScannerSheet { code in
                scanning = false
                linkText = code
                Task { await model.pair(with: code) }
            }
        }
        #endif
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.mute)
            .padding(.top, 16).padding(.bottom, 6).padding(.horizontal, 4)
    }

    private var statusCard: some View {
        let (title, detail, color, icon) = statusInfo
        return HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 16, weight: .bold))
                Text(detail).font(.system(size: 12)).foregroundStyle(Palette.mute)
            }
            Spacer()
        }
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var statusInfo: (String, String, Color, String) {
        guard model.relayPaired else {
            return ("Sin emparejar", "Pega el enlace gato://pair o escanea el QR de gato-relay pair", Palette.slate, "link")
        }
        guard let status = model.relayStatus else {
            return model.relayError == nil
                ? ("Conectando…", "Consultando el estado del relay", Palette.warnDot, "arrow.triangle.2.circlepath")
                : ("Sin conexión", "No se pudo consultar el relay", Palette.danger, "exclamationmark")
        }
        let active = status.accounts.filter { $0.state == "idle" || $0.state == "polling" }.count
        var detail = "\(active) vigilante\(active == 1 ? "" : "s") activo\(active == 1 ? "" : "s")"
        if let last = status.lastNotificationAt {
            detail += " · último aviso " + last.formatted(.relative(presentation: .named).locale(DateLabels.es))
        }
        if status.accounts.contains(where: { $0.state == "auth_error" }) {
            return ("Revisa las cuentas", detail, Palette.warnDot, "exclamationmark")
        }
        return ("Conectado", detail, Color(hex: 0x16A34A), "checkmark")
    }

    private var connectionCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Dirección").font(.system(size: 14))
                Spacer()
                Text(model.relayURL?.host() ?? "—").font(.system(size: 13)).foregroundStyle(Palette.mute)
            }
            .frame(minHeight: 44)
            .padding(.trailing, 14)
            Divider().overlay(Palette.lines)
            HStack(spacing: 8) {
                Text("Secreto compartido").font(.system(size: 14))
                Spacer()
                Text(model.relayPaired ? "••••••" : "—").font(.system(size: 13)).tracking(1.3).foregroundStyle(Palette.mute)
                #if os(iOS)
                Button { scanning = true } label: {
                    Label("Escanear", systemImage: "qrcode.viewfinder")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 9)
                        .frame(height: 30)
                        .background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .foregroundStyle(Palette.accentInk)
                }
                .buttonStyle(.plain)
                #endif
            }
            .frame(minHeight: 44)
            .padding(.trailing, 8)
        }
        .padding(.leading, 14)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var pairCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("gato://pair?url=…&psk=…", text: $linkText, axis: .vertical)
                .font(.system(size: 13, design: .monospaced))
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .lineLimit(1...3)
            HStack {
                PasteButton(payloadType: String.self) { strings in
                    if let s = strings.first { linkText = s }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                Spacer()
                Button("Emparejar") {
                    working = true
                    Task { await model.pair(with: linkText); working = false }
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.accent)
                .disabled(linkText.isEmpty || working)
            }
        }
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 10)
    }

    private var watchersCard: some View {
        let rows = watcherRows
        return VStack(spacing: 0) {
            if rows.isEmpty {
                Text(model.relayPaired ? "El relay no vigila ninguna cuenta todavía." : "Empareja el relay para ver sus vigilantes.")
                    .font(.system(size: 13)).foregroundStyle(Palette.mute)
                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                HStack(spacing: 11) {
                    Tile(letter: row.letter, color: row.color, size: 24)
                    HStack(spacing: 8) {
                        Text(row.name).font(.system(size: 14))
                        Spacer()
                        if let d = row.detail { Text(d).font(.system(size: 12)).foregroundStyle(Palette.mute).lineLimit(1) }
                        StatusPill(text: row.state, tone: row.tone)
                    }
                    .frame(minHeight: 46)
                    .padding(.trailing, 12)
                    .overlay(alignment: .bottom) { if i < rows.count - 1 { Palette.lines.frame(height: 1) } }
                }
            }
        }
        .padding(.leading, 12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private struct WatcherRow {
        var name: String
        var letter: String
        var color: Color
        var detail: String?
        var state: String
        var tone: StatusPill.Tone
    }

    private var watcherRows: [WatcherRow] {
        guard let status = model.relayStatus else { return [] }
        return status.accounts.map { w in
            let account = model.account(w.id)
            let since = w.since.map { "desde " + $0.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()) }
            let (state, tone): (String, StatusPill.Tone) = switch w.state {
            case "idle": ("Vigilando", .ok)
            case "polling": ("Cada 2 min", .warn)
            case "connecting": ("Conectando", .warn)
            case "backoff": ("Reintentando", .warn)
            case "auth_error": ("Clave inválida", .error)
            case "disabled": ("Pausado", .neutral)
            default: (w.state, .neutral)
            }
            return WatcherRow(name: account?.label ?? w.label, letter: account?.initial ?? String(w.label.prefix(1)),
                              color: Color(hexString: account?.colorHex ?? "#475569"),
                              detail: w.detail ?? (w.state == "idle" ? since : nil), state: state, tone: tone)
        }
    }

    private var previewPicker: some View {
        @Bindable var model = model
        return HStack(spacing: 3) {
            ForEach(PreviewMode.allCases) { mode in
                let on = mode == model.previewMode
                Button { model.previewMode = mode } label: {
                    Text(mode.title)
                        .font(.system(size: 12.5, weight: on ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(on ? Palette.card : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .shadow(color: on ? Palette.ink.opacity(0.14) : .clear, radius: 1.5, y: 1)
                        .foregroundStyle(Palette.ink)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Palette.segment, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var notificationPreview: some View {
        let label = model.accounts.first(where: { $0.kind == .outlook })?.label ?? model.accounts.first?.label ?? "Trabajo"
        let alert = model.previewMode.alert(sender: "Marco Díaz", subject: "Revisión del contrato Q1")
        return HStack(spacing: 11) {
            Image(systemName: "envelope")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Palette.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text("Gato · \(label)")
                    Spacer()
                    Text("ahora")
                }
                .font(.system(size: 11.5)).foregroundStyle(Palette.mute)
                Text(alert.title).font(.system(size: 14, weight: .semibold))
                Text(alert.body).font(.system(size: 13)).foregroundStyle(Palette.ink2).lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(Palette.card.opacity(0.9), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Palette.lines, lineWidth: 1))
        .shadow(color: Palette.ink.opacity(0.08), radius: 10, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Vista previa del aviso")
    }
}
