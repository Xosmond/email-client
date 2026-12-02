import Foundation
import GRDB

/// Keeps a database observation alive; cancel by releasing it.
public final class StoreObservation: @unchecked Sendable {
    private let cancellable: AnyDatabaseCancellable
    init(_ cancellable: AnyDatabaseCancellable) { self.cancellable = cancellable }
    public func cancel() { cancellable.cancel() }
}

extension MailStore {
    /// Calls `onChange` (on the main queue) after every committed transaction that touched
    /// the mail tables, so the UI can re-query. Sync and the action queue write from other
    /// tasks; this is how the lists update instantly.
    public func observeChanges(_ onChange: @escaping @MainActor @Sendable () -> Void) -> StoreObservation {
        let observation = DatabaseRegionObservation(tracking: Table("accounts"), Table("folders"), Table("messages"),
                                                    Table("message_folders"), Table("bodies"), Table("actions"))
        let cancellable = observation.start(in: writer, onError: { _ in }, onChange: { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { onChange() } }
        })
        return StoreObservation(cancellable)
    }
}
