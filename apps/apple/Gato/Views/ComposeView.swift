import GatoKit
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// "Redactor": new message, reply, reply-all and forward. Sends over the account's SMTP.
struct ComposeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ComposeDraft
    @State private var pendingTo = ""
    @State private var pendingCc = ""
    @State private var pendingBcc = ""
    @State private var showCc: Bool
    @State private var archiveOnSend = false
    @State private var sending = false
    @State private var error: String?
    @State private var confirmDiscard = false
    @State private var importing = false
    @State private var photoItems: [PhotosPickerItem] = []
    private let initialBody: String

    init(draft: ComposeDraft) {
        _draft = State(initialValue: draft)
        _showCc = State(initialValue: !draft.cc.isEmpty || !draft.bcc.isEmpty)
        initialBody = draft.body
    }

    private var account: Account? { draft.accountID.flatMap(model.account) ?? model.accounts.first }

    private var totalAttachmentBytes: Int { draft.attachments.reduce(0) { $0 + $1.data.count } }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().overlay(Palette.lines)
            ScrollView {
                VStack(spacing: 0) {
                    fromRow
                    RecipientRow(label: "Para", list: $draft.to, pending: $pendingTo) {
                        Button(showCc ? "Ocultar" : "Cc, Cco") { showCc.toggle() }
                            .font(.system(size: 13)).foregroundStyle(Palette.mute).buttonStyle(.plain)
                    }
                    if showCc {
                        RecipientRow(label: "Cc", list: $draft.cc, pending: $pendingCc) { EmptyView() }
                        RecipientRow(label: "Cco", list: $draft.bcc, pending: $pendingBcc) { EmptyView() }
                    }
                    HStack(spacing: 10) {
                        Text("Asunto").font(.system(size: 14)).foregroundStyle(Palette.mute).frame(width: 52, alignment: .leading)
                        TextField("", text: $draft.subject).font(.system(size: 14, weight: .medium)).textFieldStyle(.plain)
                            .accessibilityLabel("Asunto")
                    }
                    .frame(minHeight: 44)
                    .overlay(alignment: .bottom) { Palette.lines.frame(height: 1) }

                    if !draft.attachments.isEmpty { attachmentList }

                    TextEditor(text: $draft.body)
                        .font(.system(size: 15))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 280)
                        .padding(.top, 10)
                        .accessibilityLabel("Mensaje")
                }
                .padding(.horizontal, 16)
            }
            bottomBar
        }
        .background(Palette.card.ignoresSafeArea())
        .disabled(sending)
        .alert("No se envió", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .confirmationDialog("¿Descartar este correo?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Descartar", role: .destructive) { dismiss() }
            Button("Seguir escribiendo", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { addFiles(urls) }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await addPhotos(items) }
        }
        .interactiveDismissDisabled(hasContent)
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 560)
        #endif
    }

    private var hasContent: Bool {
        draft.body != initialBody || (!draft.attachments.isEmpty && draft.mode != .forward)
            || !(pendingTo + pendingCc + pendingBcc).trimmingCharacters(in: .whitespaces).isEmpty
            || (draft.mode == .new && (!draft.subject.isEmpty || !draft.to.isEmpty || !draft.cc.isEmpty || !draft.bcc.isEmpty))
    }

    // MARK: Bars

    private var topBar: some View {
        HStack {
            Button("Cancelar") { if hasContent { confirmDiscard = true } else { dismiss() } }
                .foregroundStyle(Palette.accent)
            Spacer()
            Text(draft.title).font(.system(size: 16, weight: .semibold))
            Spacer()
            Button { Task { await send() } } label: {
                Group {
                    if sending {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Palette.accent, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Enviar")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var fromRow: some View {
        HStack(spacing: 10) {
            Text("De").font(.system(size: 14)).foregroundStyle(Palette.mute).frame(width: 52, alignment: .leading)
            Menu {
                ForEach(model.accounts) { a in
                    Button("\(a.label) · \(a.email)") { draft.accountID = a.id }
                }
            } label: {
                HStack(spacing: 8) {
                    if let account {
                        let chip = Palette.accountChip(account.colorHex)
                        HStack(spacing: 5) {
                            Circle().fill(Color(hexString: account.colorHex)).frame(width: 6, height: 6)
                            Text(account.label).font(.system(size: 12, weight: .semibold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(chip.bg, in: Capsule())
                        .foregroundStyle(chip.fg)
                        Text(account.email).font(.system(size: 14)).foregroundStyle(Palette.ink)
                    } else {
                        Text("Sin cuentas").font(.system(size: 14)).foregroundStyle(Palette.mute)
                    }
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.mute)
                }
            }
            .buttonStyle(.plain)
        }
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Palette.lines.frame(height: 1) }
    }

    private var bottomBar: some View {
        HStack(spacing: 2) {
            Button { importing = true } label: { toolIcon("paperclip") }
                .buttonStyle(.plain)
                .accessibilityLabel("Adjuntar archivo")
            PhotosPicker(selection: $photoItems, matching: .images) {
                Image(systemName: "photo").font(.system(size: 18)).foregroundStyle(Palette.ink2).frame(width: 44, height: 44)
            }
                .buttonStyle(.plain)
                .accessibilityLabel("Adjuntar foto")
            if totalAttachmentBytes > 0 {
                Text(ByteCountFormatter.string(fromByteCount: Int64(totalAttachmentBytes), countStyle: .file))
                    .font(.system(size: 12))
                    .foregroundStyle(totalAttachmentBytes > 18 * 1_048_576 ? Color.red : Palette.mute)
            }
            Spacer()
            if draft.isReply {
                Toggle("Archivar al enviar", isOn: $archiveOnSend)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.ink2)
                    .fixedSize()
                    #if os(iOS)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    #endif
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Palette.ground.opacity(0.6))
        .overlay(alignment: .top) { Palette.lines.frame(height: 1) }
    }

    private func toolIcon(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Palette.ink2).frame(width: 44, height: 44)
    }

    // MARK: Attachments

    private var attachmentList: some View {
        VStack(spacing: 6) {
            ForEach(draft.attachments) { a in
                HStack(spacing: 10) {
                    Image(systemName: "doc").font(.system(size: 15)).foregroundStyle(Palette.accent)
                    Text(a.filename).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(a.data.count), countStyle: .file))
                        .font(.system(size: 12)).foregroundStyle(Palette.mute)
                    Spacer()
                    Button { draft.attachments.removeAll { $0.id == a.id } } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.mute)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Quitar \(a.filename)")
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 38)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Palette.chipBorder, lineWidth: 1))
            }
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Palette.lines.frame(height: 1) }
    }

    private func addFiles(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                error = "No se pudo leer \(url.lastPathComponent)."
                continue
            }
            let type = UTType(filenameExtension: url.pathExtension)
            draft.attachments.append(OutgoingAttachment(filename: url.lastPathComponent,
                                                        mimeType: type?.preferredMIMEType ?? "application/octet-stream",
                                                        data: data))
        }
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for (i, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first ?? .jpeg
            // HEIC does not open everywhere: send JPEG unless it already is a common format.
            if type.conforms(to: .jpeg) || type.conforms(to: .png) || type.conforms(to: .gif) {
                let ext = type.preferredFilenameExtension ?? "jpg"
                draft.attachments.append(OutgoingAttachment(filename: "foto-\(i + 1).\(ext)",
                                                            mimeType: type.preferredMIMEType ?? "image/jpeg", data: data))
            } else if let jpeg = Self.jpeg(from: data) {
                draft.attachments.append(OutgoingAttachment(filename: "foto-\(i + 1).jpg", mimeType: "image/jpeg", data: jpeg))
            }
        }
        photoItems = []
    }

    static func jpeg(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        if let orientation = props?[kCGImagePropertyOrientation] { options[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: Send

    private func commitPending() -> Bool {
        for (text, keyPath) in [(pendingTo, \ComposeDraft.to), (pendingCc, \.cc), (pendingBcc, \.bcc)] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parsed = AddressParser.parseList(trimmed)
            guard !parsed.isEmpty else {
                error = "La dirección «\(trimmed)» no es válida."
                return false
            }
            draft[keyPath: keyPath] += parsed
        }
        pendingTo = ""
        pendingCc = ""
        pendingBcc = ""
        return true
    }

    private func send() async {
        guard !sending, commitPending() else { return }
        sending = true
        defer { sending = false }
        do {
            try await model.send(draft, archiveOriginal: archiveOnSend)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Para / Cc / Cco": chips plus a text field. Typing a comma, semicolon or return turns
/// the text into chips; whatever is left is committed when sending.
private struct RecipientRow<Trailing: View>: View {
    let label: String
    @Binding var list: [MailAddress]
    @Binding var pending: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 14)).foregroundStyle(Palette.mute).frame(width: 52, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(list, id: \.self) { r in
                        HStack(spacing: 6) {
                            AvatarView(address: MailAddressLike(key: r.address, initials: r.initials), size: 20)
                            Text(r.displayName).font(.system(size: 13, weight: .medium))
                        }
                        .padding(.leading, 3)
                        .padding(.trailing, 9)
                        .padding(.vertical, 3)
                        .background(OutgoingMessage.isValidAddress(r.address) ? Palette.accentSoft : Color.red.opacity(0.15),
                                    in: Capsule())
                        .foregroundStyle(Palette.accentDeep)
                        .help(r.address)
                        .contextMenu { Button("Quitar", role: .destructive) { list.removeAll { $0 == r } } }
                        .accessibilityLabel("\(r.displayName), \(r.address)")
                    }
                    TextField("", text: $pending)
                        .font(.system(size: 14))
                        .textFieldStyle(.plain)
                        .frame(minWidth: 140)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .textContentType(.emailAddress)
                        .onSubmit(commit)
                        .onChange(of: pending) { _, new in
                            if new.hasSuffix(",") || new.hasSuffix(";") { commit() }
                        }
                        .onKeyPress(.delete) {
                            guard pending.isEmpty, !list.isEmpty else { return .ignored }
                            list.removeLast()
                            return .handled
                        }
                        .accessibilityLabel("Agregar destinatario en \(label)")
                }
            }
            trailing()
        }
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Palette.lines.frame(height: 1) }
    }

    private func commit() {
        let parsed = AddressParser.parseList(pending)
        if !parsed.isEmpty {
            list += parsed
            pending = ""
        }
    }
}
