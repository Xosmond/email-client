import Foundation
import Network
import Synchronization

/// Whether the current network is in Low Data Mode, for background downloads (prefetch).
final class NetworkConditions: Sendable {
    static let shared = NetworkConditions()

    private let monitor = NWPathMonitor()
    private let constrained = Atomic<Bool>(false)

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.constrained.store(path.isConstrained, ordering: .relaxed)
        }
        monitor.start(queue: DispatchQueue(label: "dev.moscoso.gato.network"))
    }

    var isConstrained: Bool { constrained.load(ordering: .relaxed) }
}
