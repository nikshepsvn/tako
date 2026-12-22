import Foundation

/// Deletes checkpoint refs (`refs/kuronami/<session>/…`) of agents that are closed. Closing keeps
/// them for a while, since a closed agent can be reopened and its turns reviewed. Every closed
/// agent Tako could still reopen used to keep them for good, which held gigabytes in the user's
/// repositories. Runs at launch and once a day.
///
/// Only refs under Tako's own namespace go. That frees no space by itself: Git drops what
/// nothing refers to in its own cleanup, which Tako leaves to Git.
enum CheckpointJanitor {
    /// A closed agent's checkpoints stay this long after it closed or last worked, whichever is
    /// later. A session this Tako doesn't know (another Tako with its own HT_HOME, a dev build)
    /// may still be open there, so for it only its newest checkpoint counts.
    static let keepFor: TimeInterval = 7 * 24 * 3600
    /// The most that closed agents' checkpoints may hold in one repository before the oldest go
    /// early. Without large untracked files a long session is tens of megabytes, so this is a
    /// week of heavy use, not a limit most repositories meet.
    static let maxBytes: Int64 = 2 << 30

    /// `for-each-ref --format=%(refname)%09%(committerdate:unix)` → each session's newest checkpoint.
    static func sessions(inListing listing: String) -> [String: Date] {
        var newest: [String: Date] = [:]
        let prefix = Checkpoints.namespace + "/"
        for line in listing.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            guard fields.count == 2, fields[0].hasPrefix(prefix) else { continue }
            let parts = fields[0].dropFirst(prefix.count).split(separator: "/")
            guard parts.count >= 2, let seconds = Double(fields[1]) else { continue }
            let date = Date(timeIntervalSince1970: seconds)
            newest[String(parts[0])] = max(newest[String(parts[0])] ?? date, date)
        }
        return newest
    }

    /// Sessions whose refs can go: not kept, and quiet for `keepFor`.
    static func stale(_ found: [String: Date], keep: Set<String>, now: Date = Date(), keepFor: TimeInterval = keepFor) -> [String] {
        found.filter { !keep.contains($0.key) && now.timeIntervalSince($0.value) >= keepFor }.keys.sorted()
    }

    /// How many of `newestFirst` to keep so they hold at most `cap`. `usage` gives what a list
    /// of sessions holds together: they share objects, so sizes can't be added up. Nil when it
    /// can't be measured.
    static func keepCount(_ newestFirst: [String], cap: Int64, usage: ([String]) -> Int64?) -> Int? {
        guard !newestFirst.isEmpty else { return 0 }
        guard let all = usage(newestFirst) else { return nil }
        if all <= cap { return newestFirst.count }
        // Holding fewer sessions never holds more bytes, so halving finds the most that fit.
        var fits = 0, tooMany = newestFirst.count
        while tooMany - fits > 1 {
            let middle = (fits + tooMany) / 2
            guard let bytes = usage(Array(newestFirst.prefix(middle))) else { return nil }
            if bytes <= cap { fits = middle } else { tooMany = middle }
        }
        return fits
    }

    /// Bytes on disk only `sessions`' checkpoints refer to: not a branch, a tag, or `others`'.
    static func usage(of sessions: [String], besides others: [String], at root: String) -> Int64? {
        guard !sessions.isEmpty else { return 0 }
        func globs(_ list: [String]) -> [String] { list.map { "--glob=\(Checkpoints.namespace)/\($0)/*" } }
        let arguments = ["rev-list", "--objects", "--disk-usage"] + globs(sessions)
            + ["--not", "--exclude=\(Checkpoints.namespace)/*", "--all"] + globs(others)
        return Git.run(arguments, at: root, timeout: 180).flatMap { Int64($0) }
    }

    /// Every session with checkpoints in `root`, and its newest one's date.
    static func found(in root: String) -> [String: Date]? {
        Git.run(["for-each-ref", "--format=%(refname)%09%(committerdate:unix)", Checkpoints.namespace + "/"], at: root).map(sessions(inListing:))
    }

    /// Prunes closed agents' checkpoints in each repository and notes them in events.jsonl.
    /// `keep` are the open sessions, asleep ones included; `closed` the ones that can be reopened,
    /// and when each closed. `stillOpen` is asked again right before deleting, since measuring
    /// takes a while and an agent may be reopened meanwhile; nil deletes nothing.
    /// Blocks; run it off the main thread.
    static func collect(roots: Set<String>, keep: Set<String>, closed: [String: Date] = [:], now: Date = Date(), maxBytes: Int64 = maxBytes,
                        stillOpen: (() -> Set<String>?)? = nil,
                        log: (String, String?) -> Void = { EventLog.record("gc", session: $1, $0) }) {
        for root in roots.sorted() {
            guard let found = found(in: root) else { continue }
            let last = found.merging(closed.filter { found[$0.key] != nil }) { max($0, $1) }
            let old = Set(stale(last, keep: keep, now: now))
            let recent = closed.keys.filter { last[$0] != nil && !old.contains($0) && !keep.contains($0) }
                .sorted { (last[$0] ?? now, $0) > (last[$1] ?? now, $1) }
            let others = found.keys.filter { !old.contains($0) && !recent.contains($0) }.sorted()
            let fitting = keepCount(recent, cap: maxBytes) { usage(of: $0, besides: others, at: root) }
            if fitting == nil { log("couldn't measure closed agents' checkpoints in \(abbreviateHome(root)), so only old ones were pruned", nil) }
            let over = recent.dropFirst(fitting ?? recent.count)
            guard !old.isEmpty || !over.isEmpty, let open = stillOpen.map({ $0() }) ?? keep else { continue }
            func prune(_ sessions: some Sequence<String>, _ why: String) {
                let going = sessions.filter { !open.contains($0) }
                for session in going { Checkpoints.prune(at: root, session: session) }
                guard !going.isEmpty else { return }
                log("pruned checkpoints of \(going.count) closed session\(going.count == 1 ? "" : "s") in \(abbreviateHome(root))\(why)", nil)
            }
            prune(old.sorted(), "")
            prune(over, ": closed agents' held over \(ByteCountFormatter.string(fromByteCount: maxBytes, countStyle: .file))")
        }
    }
}
