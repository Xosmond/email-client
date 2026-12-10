import GatoKit
import SwiftUI

/// The reader's "De / Para" detail: every address on the message and the account it arrived
/// in. Each address opens a menu to copy it or write to it.
struct AddressDetailsView: View {
    @Environment(AppModel.self) private var model
    let summary: MessageSummary
    var onDone: () -> Void = {}

    private var message: MailMessage { summary.message }
    private var account: Account { summary.account }

    /// Reply-To only when it points somewhere other than the sender.
    private var replyTo: MailAddress? {
        guard let raw = message.replyTo, let a = AddressParser.parseOne(raw),
              a.address.lowercased() != message.fromAddress.lowercased() else { return nil }
        return a
    }

    /// Recipients shown one per row; beyond this a single row offers to copy the rest.
    private static let maxRecipientRows = 8

    var body: some View {
        // No ScrollView: inside a popover it collapses to one row. Long lists are capped instead.
        VStack(alignment: .leading, spacing: 0) {
            section("De", [message.from])
            if let replyTo { section("Responder a", [replyTo]) }
            recipients("Para", message.to, limit: Self.maxRecipientRows)
            recipients("Cc", message.cc, limit: max(0, Self.maxRecipientRows - message.to.count))
            accountRow
        }
        .padding(.vertical, 6)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func section(_ title: String, _ addresses: [MailAddress]) -> some View {
        ForEach(Array(addresses.enumerated()), id: \.offset) { i, address in
            addressRow(i == 0 ? title : "", address)
            Divider().padding(.leading, 16)
        }
    }

    @ViewBuilder
    private func recipients(_ title: String, _ addresses: [MailAddress], limit: Int) -> some View {
        let shown = Array(addresses.prefix(max(limit, addresses.isEmpty ? 0 : 1)))
        section(title, shown)
        let rest = Array(addresses.dropFirst(shown.count))
        if !rest.isEmpty {
            Menu {
                Button("Copiar todas las direcciones", systemImage: "doc.on.doc") {
                    copy(addresses.map(\.address).joined(separator: ", "))
                }
            } label: {
                HStack(spacing: 8) {
                    Color.clear.frame(width: 82, height: 1)
                    Text("y \(rest.count) más").font(.system(size: 13)).foregroundStyle(Palette.mute)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            Divider().padding(.leading, 16)
        }
    }

    private func addressRow(_ title: String, _ address: MailAddress) -> some View {
        Menu {
            Button("Copiar dirección", systemImage: "doc.on.doc") { copy(address.address) }
            Button("Nuevo correo", systemImage: "square.and.pencil") { write(to: address) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.mute)
                    .frame(width: 82, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    if let name = address.name {
                        Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.ink)
                    }
                    HStack(spacing: 6) {
                        Text(address.address)
                            .font(.system(size: address.name == nil ? 14 : 12.5))
                            .foregroundStyle(address.name == nil ? Palette.ink : Palette.mute)
                        if isAccount(address) { youTag }
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.chevron)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("\(title.isEmpty ? "" : title + ": ")\(address.name.map { "\($0), " } ?? "")\(address.address)")
    }

    /// The account the message is stored in: the mailbox it was delivered to.
    private var accountRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Cuenta")
                .font(.system(size: 13))
                .foregroundStyle(Palette.mute)
                .frame(width: 82, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Circle().fill(Color(hexString: account.colorHex)).frame(width: 7, height: 7)
                    Text(account.label).font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.ink)
                }
                Text(account.email).font(.system(size: 12.5)).foregroundStyle(Palette.mute)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    private var youTag: some View {
        Text("tú")
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Palette.accentSoft, in: Capsule())
            .foregroundStyle(Palette.accentInk)
    }

    private func isAccount(_ address: MailAddress) -> Bool {
        address.address.lowercased() == account.email.lowercased()
    }

    private func write(to address: MailAddress) {
        var draft = ComposeDraft(accountID: account.id)
        draft.to = [address]
        onDone()
        model.compose = draft
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        onDone()
    }
}
