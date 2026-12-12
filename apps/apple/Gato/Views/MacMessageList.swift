#if os(macOS)
import GatoKit
import SwiftUI

// The Mac message list. SwiftUI's `List` on macOS is an NSTableView with automatic row
// heights: every change (a filter, a message marked read) made it diff and lay out all ~500
// rows on the main thread, freezing the window 0.7–1.2 s (Time Profiler, Dec 2026). A lazy
// stack builds only the rows on screen, and rows are small Equatable values, so a change
// redraws only the rows it touches. The cost: no trackpad swipe actions on Mac rows
// (right-click and the toolbar remain).

/// Everything a row shows, precomputed once per reload (no formatting while scrolling).
struct MacMessageRowModel: Equatable, Identifiable {
    let id: Int64
    let folderPath: String?
    let sender: String
    let subject: String
    let preview: String
    let time: String
    let isRead: Bool
    let isFlagged: Bool
    let hasAttachments: Bool
    let accountColor: Color
    let accountLabel: String
    let avatarKey: String
    let initials: String

    init(_ s: MessageSummary, now: Date) {
        let m = s.message
        id = s.id
        folderPath = s.folderPath
        sender = m.from.displayName
        subject = m.subject
        preview = m.preview
        time = DateLabels.rowTime(m.date, now: now)
        isRead = m.isRead
        isFlagged = m.isFlagged
        hasAttachments = m.hasAttachments
        accountColor = Color(hexString: s.account.colorHex)
        accountLabel = s.account.label
        avatarKey = m.fromAddress
        initials = m.from.initials
    }
}

struct MacListItem: Equatable, Identifiable {
    enum Kind: Equatable { case header(String), message(MacMessageRowModel) }
    let id: String
    let kind: Kind

    static func items(for summaries: [MessageSummary], now: Date = Date()) -> [MacListItem] {
        var out: [MacListItem] = []
        out.reserveCapacity(summaries.count + 4)
        var last: DateLabels.Section?
        for s in summaries {
            let section = DateLabels.section(s.message.date, now: now)
            if section != last {
                out.append(MacListItem(id: "h-\(section.rawValue)", kind: .header(section.rawValue)))
                last = section
            }
            out.append(MacListItem(id: "m-\(s.id)", kind: .message(MacMessageRowModel(s, now: now))))
        }
        return out
    }
}

struct MacMessageList: View {
    let items: [MacListItem]
    /// Server search status, shown above the results.
    let status: String?
    let searchingServer: Bool

    @Environment(AppModel.self) private var model
    /// The list takes keyboard focus so ⌫ / ⌦ reach it (not while typing in the search field).
    @FocusState private var focused: Bool

    static let rowHeight: CGFloat = 72

    var body: some View {
        let selected = model.selectedMessageID
        ScrollView {
            LazyVStack(spacing: 0) {
                if let status {
                    HStack(spacing: 8) {
                        if searchingServer { ProgressView().controlSize(.small) }
                        Text(status).font(.system(size: 12)).foregroundStyle(Palette.mute).lineLimit(2)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(items) { item in
                    switch item.kind {
                    case let .header(title):
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.mute)
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .bottomLeading)
                            .padding(.bottom, 2)
                            .accessibilityAddTraits(.isHeader)
                    case let .message(row):
                        Button {
                            focused = true
                            model.show(.message(row.id, folderPath: row.folderPath))
                        } label: {
                            MacMessageRow(row: row, selected: row.id == selected).equatable()
                        }
                        .buttonStyle(.plain)
                        .contextMenu { menu(row) }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onDeleteCommand { deleteSelected() }
        .onAppear { focused = true }
    }

    /// ⌫ / ⌦: moves the open message to Trash and opens the next one (the previous one at the
    /// end of the list), like the reader's Eliminar button.
    private func deleteSelected() {
        guard let id = model.selectedMessageID else { return }
        let rows = items.compactMap { item -> MacMessageRowModel? in
            if case let .message(row) = item.kind { return row }
            return nil
        }
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        let next = rows.indices.contains(i + 1) ? rows[i + 1] : (i > 0 ? rows[i - 1] : nil)
        model.perform(.delete, messageIDs: [id], sourceFolderPath: rows[i].folderPath)
        if let next {
            model.show(.message(next.id, folderPath: next.folderPath))
        } else {
            model.show(model.listRoute)
        }
    }

    @ViewBuilder
    private func menu(_ row: MacMessageRowModel) -> some View {
        Button("Archivar", systemImage: "archivebox") { model.perform(.archive, messageIDs: [row.id], sourceFolderPath: row.folderPath) }
        Button("Eliminar", systemImage: "trash") { model.perform(.delete, messageIDs: [row.id], sourceFolderPath: row.folderPath) }
        Button("Marcar como spam", systemImage: "exclamationmark.octagon") {
            model.perform(.spam, messageIDs: [row.id], sourceFolderPath: row.folderPath)
        }
        Divider()
        Button(row.isRead ? "Marcar como no leído" : "Marcar como leído", systemImage: "envelope") {
            model.perform(row.isRead ? .markUnread : .markRead, messageIDs: [row.id])
        }
        Button(row.isFlagged ? "Quitar de destacados" : "Destacar", systemImage: "star") {
            model.perform(row.isFlagged ? .unflag : .flag, messageIDs: [row.id])
        }
    }
}

/// One message row. Equatable: SwiftUI skips its body unless the row's data or selection changed.
struct MacMessageRow: View, Equatable {
    let row: MacMessageRowModel
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            ZStack(alignment: .topTrailing) {
                AvatarView(address: MailAddressLike(key: row.avatarKey, initials: row.initials))
                if !row.isRead {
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
                    Text(row.sender)
                        .font(.system(size: 14, weight: row.isRead ? .medium : .bold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(row.time)
                        .font(.system(size: 12, weight: row.isRead ? .regular : .semibold))
                        .foregroundStyle(row.isRead ? Palette.mute : Palette.accent)
                }
                HStack(spacing: 6) {
                    Text(row.subject)
                        .font(.system(size: 13, weight: row.isRead ? .regular : .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if row.hasAttachments {
                        Image(systemName: "paperclip").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.mute)
                            .accessibilityLabel("Con adjunto")
                    }
                    if row.isFlagged {
                        Image(systemName: "star.fill").font(.system(size: 11)).foregroundStyle(Palette.star)
                            .accessibilityLabel("Destacado")
                    }
                }
                Text(row.preview)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.mute)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(Palette.ink)
        .padding(.horizontal, 14)
        .frame(height: MacMessageList.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Palette.accentSoft : Palette.card)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(row.accountColor)
                .frame(width: 3)
                .padding(.vertical, 10)
                .accessibilityLabel(row.accountLabel)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.lines).frame(height: 1).padding(.leading, 59)
        }
        .contentShape(Rectangle())
    }
}
#endif
