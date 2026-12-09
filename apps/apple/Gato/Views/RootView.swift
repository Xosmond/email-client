import GatoKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        content
            .sheet(item: $model.compose) { draft in
                ComposeView(draft: draft)
            }
            .sheet(isPresented: $model.showAddAccount) {
                AddAccountView()
            }
            .alert("Gato", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.notice ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
        // Three panes: mailboxes | list | reader (or the relay).
        NavigationSplitView {
            MacSidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
        } content: {
            Group {
                if case let .mailbox(mailbox, accountID) = model.listRoute {
                    InboxView(mailbox: mailbox, accountID: accountID)
                }
            }
            .id(model.listRoute)
            .navigationSplitViewColumnWidth(min: 300, ideal: 370, max: 480)
        } detail: {
            Group {
                switch model.path.count > 1 ? model.path.last : nil {
                case let .message(id, folderPath)?:
                    ReaderView(messageID: id, folderPath: folderPath).id(id)
                case .relay?:
                    RelayView()
                default:
                    NoMessageSelected()
                }
            }
            .navigationSplitViewColumnWidth(min: 420, ideal: 620)
        }
        .frame(minWidth: 960, minHeight: 600)
        #else
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            MailboxesView()
                .navigationDestination(for: Route.self) { destination($0) }
        }
        #endif
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case let .mailbox(mailbox, accountID):
            InboxView(mailbox: mailbox, accountID: accountID)
        case let .message(id, folderPath):
            ReaderView(messageID: id, folderPath: folderPath)
        case .relay:
            RelayView()
        }
    }
}
