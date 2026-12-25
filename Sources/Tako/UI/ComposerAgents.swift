import Foundation

/// How many of each agent take the task typed in the sidebar.
struct ComposerAgents: Equatable {
    var claude = 1
    var codex = 0
    var agy = 0
    var kumo = 0

    private var counts: [(kind: SessionKind, name: String, count: Int)] {
        [(.claude, "Claude", claude), (.codex, "Codex", codex), (.agy, "Antigravity", agy), (.kumo, "Kumo", kumo)].filter { $0.2 > 0 }
    }

    var kinds: [SessionKind] { counts.flatMap { Array(repeating: $0.kind, count: $0.count) } }

    /// "Claude", "3 × Codex", "Claude + Codex".
    var title: String {
        guard let first = counts.first else { return "No agents" }
        if counts.count > 1 { return counts.map(\.name).joined(separator: " + ") }
        return first.count == 1 ? first.name : "\(first.count) × \(first.name)"
    }
}
