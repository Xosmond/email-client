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
        @Bindable var model = model
        #if os(macOS)
        NavigationSplitView {
            MailboxesView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 270)
        } detail: {
            NavigationStack(path: Binding(
                get: { Array(model.path.dropFirst()) },
                set: { model.path = [model.path.first ?? .mailbox(.inbox, accountID: nil)] + $0 })) {
                    destination(model.path.first ?? .mailbox(.inbox, accountID: nil))
                        .navigationDestination(for: Route.self) { destination($0) }
                }
        }
        #else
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
