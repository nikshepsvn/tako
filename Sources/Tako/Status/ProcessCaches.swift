import Foundation

/// A process and the program it runs: `exec` keeps the pid and start time but changes the name,
/// so what was read before it doesn't stand for what runs after.
struct ProcessKey: Hashable {
    let pid: pid_t
    let start: UInt64
    let name: String
}

/// When to look for a process's listening ports. That reads every file it has open, which is most
/// of what a poll costs, and few processes ever listen.
struct PortScan {
    /// A server starts listening soon after it starts.
    static let youngFor: TimeInterval = 60
    /// Leaves room for polls that run a little early.
    static let every: TimeInterval = 9.5

    private var found: [ProcessKey: (ports: [Int], at: Date)] = [:]

    /// The process's ports: read now when it is young or its last reading is old, else as last read.
    mutating func ports(of key: ProcessKey, now: Date, read: () -> [Int]) -> [Int] {
        let age = now.timeIntervalSince1970 - Double(key.start) / 1_000_000
        if age >= Self.youngFor, let last = found[key], now.timeIntervalSince(last.at) < Self.every { return last.ports }
        let ports = read()
        found[key] = (ports, now)
        return ports
    }

    mutating func forget(except alive: Set<ProcessKey>) { found = found.filter { alive.contains($0.key) } }
}

/// When to rewrite the list of running processes that the next launch cleans up from after a
/// crash. Agents start short-lived commands all day, and each used to rewrite the file twice.
///
/// Leaving out what ended is safe: an entry only counts while a process with that pid and start
/// time runs. What a crash can miss is a job started since the last write and orphaned by the
/// crash: at most `every`, or one poll when polls are further apart.
struct LedgerThrottle {
    static let every: TimeInterval = 10

    private(set) var written: Set<TrackedProcess> = []
    private var sessions: Set<String> = []
    private var at = Date.distantPast

    func isDue(_ all: Set<TrackedProcess>, now: Date) -> Bool {
        // A terminal opened or closed: at once, since a closed one's jobs are no longer Tako's to stop.
        if Set(all.map(\.session)) != sessions { return true }
        return now.timeIntervalSince(at) >= Self.every && !all.isSubset(of: written)
    }

    mutating func wrote(_ all: Set<TrackedProcess>, now: Date) {
        written = all
        sessions = Set(all.map(\.session))
        at = now
    }
}
