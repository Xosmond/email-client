import Foundation
import os

/// Timings of the mail paths (opening a message, syncs holding the connection), written to the
/// unified log: subsystem `dev.moscoso.gato`, category `perf`. Only durations, sizes, local ids,
/// folder roles and server hosts: never subjects, addresses or contents.
///
/// Read them in Xcode's console, in Console.app, or with:
///   log stream --level debug --predicate 'subsystem == "dev.moscoso.gato" AND category == "perf"'
public enum Perf {
    public static let log = Logger(subsystem: "dev.moscoso.gato", category: "perf")

    public static func ms(_ d: Duration) -> Int {
        let (s, atto) = d.components
        return Int(s) * 1000 + Int(atto / 1_000_000_000_000_000)
    }

    public static func since(_ start: ContinuousClock.Instant) -> Int { ms(.now - start) }

    public static func kb(_ bytes: Int) -> Int { (bytes + 1023) / 1024 }
}

/// Named laps of one operation: `lap("select")` records the time since the previous lap.
public struct Laps: Sendable {
    public let start: ContinuousClock.Instant
    private var last: ContinuousClock.Instant
    public private(set) var items: [String] = []

    public init(start: ContinuousClock.Instant = .now) {
        self.start = start
        last = start
    }

    public mutating func lap(_ name: String) {
        let now = ContinuousClock.now
        items.append("\(name)=\(Perf.ms(now - last))ms")
        last = now
    }

    public mutating func note(_ text: String) { items.append(text) }

    /// The next lap starts now (after time already recorded elsewhere, e.g. another Laps).
    public mutating func restart() { last = .now }

    public var total: Int { Perf.since(start) }
    public var summary: String { (items + ["total=\(total)ms"]).joined(separator: " ") }
}
