import Foundation

/// What a start found, which decides how long it may take.
enum StartKind: String, Codable, CaseIterable, Sendable {
    case running, resumed, copied, created

    var name: String {
        switch self {
        case .running: return "on a running box"
        case .resumed: return "on a stopped box"
        case .copied: return "on a copy of the prepared box"
        case .created: return "on a new box"
        }
    }
}

/// Times the steps of one start, from the click. Steps overlap, so they add up to more than the
/// whole: the slowest one is what to look at.
final class StartClock: @unchecked Sendable {
    /// The steps, by the names `ht doctor` shows.
    enum Step: String, CaseIterable, Sendable {
        case signIns = "sign-ins", box, connection, files, setup, attach, prompt
    }

    let begun: Date
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var spent: [Step: TimeInterval] = [:]

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        begun = now()
    }

    func time<T>(_ step: Step, _ work: () async throws -> T) async rethrows -> T {
        let start = now()
        defer { add(step, now().timeIntervalSince(start)) }
        return try await work()
    }

    private func add(_ step: Step, _ seconds: TimeInterval) { lock.withLock { spent[step, default: 0] += seconds } }

    /// Attaching ends when mosh or ssh holds the pane, and the start with the agent's first hook.
    /// Without one (Codex says nothing until its first turn) it ends at the attach.
    func finished(_ kind: StartKind, ready: Date, attached: Date, prompt: Date?) -> StartTimes.Entry {
        add(.attach, max(0, attached.timeIntervalSince(ready)))
        if let prompt { add(.prompt, max(0, prompt.timeIntervalSince(attached))) }
        let steps = lock.withLock { spent }
        return StartTimes.Entry(at: begun, kind: kind, total: Self.milliseconds(max(attached, prompt ?? attached).timeIntervalSince(begun)),
                                steps: Dictionary(uniqueKeysWithValues: steps.map { ($0.key.rawValue, Self.milliseconds($0.value)) }),
                                sawPrompt: prompt != nil)
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int { Int((seconds * 1000).rounded()) }
}

/// The last starts, in `cloud/timings.json`: step names and milliseconds, nothing about which
/// project or agent it was. It stays on this Mac.
struct StartTimes: Codable, Equatable {
    static let file = "timings.json"
    static let kept = 50

    struct Entry: Codable, Equatable {
        var at: Date
        var kind: StartKind
        var total: Int
        var steps: [String: Int]
        /// Whether `total` runs to the agent's first hook, or only to the attach.
        var sawPrompt: Bool

        var slowest: (step: String, ms: Int)? { steps.max { ($0.value, $1.key) < ($1.value, $0.key) }.map { ($0.key, $0.value) } }
    }

    var starts: [Entry] = []

    /// Blocking file work: off the main thread.
    static func add(_ entry: Entry, in directory: URL) {
        let url = directory.appendingPathComponent(file)
        // Only for looking at: one that can't be read is started again.
        var times = (try? CloudFile.read(url, empty: StartTimes())) ?? StartTimes()
        times.starts = (times.starts + [entry]).suffix(kept)
        try? JSONEncoder().encode(times).write(to: url, options: .atomic)
    }

    static func seconds(_ ms: Int) -> String { String(format: "%.1f s", Double(ms) / 1000) }

    /// "last start took 4.2 s to the prompt on a running box; slowest step: setup, 2.1 s", then
    /// what starts of each kind usually take.
    var line: String? {
        guard let last = starts.last else { return nil }
        let slowest = last.slowest.map { "; slowest step: \($0.step), \(Self.seconds($0.ms))" } ?? ""
        let usual = StartKind.allCases.compactMap { kind -> String? in
            let totals = starts.filter { $0.kind == kind }.map(\.total).sorted()
            return totals.count > 1 ? "\(Self.seconds(totals[totals.count / 2])) \(kind.name) (\(totals.count))" : nil
        }
        return "last start took \(Self.seconds(last.total)) to the \(last.sawPrompt ? "prompt" : "attached pane") \(last.kind.name)\(slowest)"
            + (usual.isEmpty ? "" : ". Median: " + usual.joined(separator: ", "))
    }
}
