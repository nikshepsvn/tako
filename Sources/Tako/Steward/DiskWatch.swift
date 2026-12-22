import Darwin
import Foundation

/// Free disk space, and when it is short enough to say so. With the disk full, builds and
/// commits fail with errors that don't mention it, and Tako can't save its own state.
struct DiskWatch {
    /// Decimal, as Finder counts.
    static let lowBytes: UInt64 = 10_000_000_000
    static let criticalBytes: UInt64 = 3_000_000_000
    /// The id and label the warning carries.
    static let sessionID = "disk"

    struct Space: Equatable {
        var free: UInt64
        var total: UInt64
    }

    private(set) var space = Space(free: 0, total: 0)
    private(set) var warning: Escalation?

    /// Records a reading; returns the warning when it is new or has become critical. It clears
    /// only 20% above its line, so a build's temporary files don't raise it again and again.
    mutating func update(_ space: Space, now: Date) -> Escalation? {
        self.space = space
        func below(_ line: UInt64, held: Bool) -> Bool { space.free < (held ? line / 5 * 6 : line) }
        let kind: Escalation.Kind
        if below(Self.criticalBytes, held: warning?.kind == .diskCritical) {
            kind = .diskCritical
        } else if below(Self.lowBytes, held: warning != nil) {
            kind = .diskLow
        } else {
            warning = nil
            return nil
        }
        let previous = warning
        let size = Self.size(space.free)
        let message = kind == .diskCritical ? "Only \(size) of disk is free: builds, commits and saving will soon fail." : "The disk is getting full: \(size) is free."
        let current = Escalation(sessionID: Self.sessionID, label: Self.sessionID, kind: kind, footprintBytes: space.free,
                                 cpuPercent: 0, since: previous?.since ?? now, message: message)
        warning = current
        return previous == nil || (kind == .diskCritical && previous?.kind == .diskLow) ? current : nil
    }

    /// The volume Tako keeps its files on. What programs can write now (`df`), not Finder's
    /// "available", which counts space macOS has yet to clear.
    static func read(_ path: String = NSHomeDirectory()) -> Space? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return Space(free: UInt64(info.f_bavail) * UInt64(info.f_bsize), total: UInt64(info.f_blocks) * UInt64(info.f_bsize))
    }

    static func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
}

/// What Tako left on the disk that the user could remove without losing work.
struct Reclaimable: Equatable, Sendable {
    struct Worktree: Equatable, Sendable {
        let path: String
        /// Nil when it couldn't be measured.
        let bytes: UInt64?
    }

    /// Tako's own worktrees no session or process uses, with nothing uncommitted or unmerged.
    var worktrees: [Worktree] = []
    /// Unused ones that hold work, which only the user can judge.
    var holdingWork = 0
    /// Which folders are in use couldn't be told, so no worktree is offered.
    var worktreesUnknown = false
    var checkpointAgents = 0
    var checkpointBytes: Int64 = 0

    /// The same with no worktree offered, for when Tako can't know which are in use.
    func withoutWorktrees() -> Reclaimable {
        var copy = self
        copy.worktrees = []
        copy.holdingWork = 0
        copy.worktreesUnknown = true
        return copy
    }

    func describe() -> String {
        var parts: [String] = []
        // Removed since they were measured: no longer something to free.
        let left = worktrees.filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { ($0.bytes ?? 0, $1.path) > ($1.bytes ?? 0, $0.path) }
        if !left.isEmpty {
            let total = left.compactMap(\.bytes).reduce(0, +)
            let names = left.prefix(3).map { tree in
                (tree.path as NSString).lastPathComponent + (tree.bytes.map { " " + DiskWatch.size($0) } ?? "")
            }
            let more = left.count > 3 ? " and \(left.count - 3) more" : ""
            parts.append("\(left.count) unused worktree\(left.count == 1 ? " has" : "s have") nothing left to lose, up to \(DiskWatch.size(total)) "
                + "(\(names.joined(separator: ", "))\(more)): remove \(left.count == 1 ? "it" : "them") with Clean Up Worktrees in the Terminal menu.")
        }
        if holdingWork > 0 {
            parts.append("\(holdingWork) more unused worktree\(holdingWork == 1 ? " holds" : "s hold") work that isn't merged; the same window lists \(holdingWork == 1 ? "it" : "them").")
        }
        if worktreesUnknown { parts.append("Tako couldn't tell which worktrees are in use, so it lists none.") }
        // A few megabytes aren't worth a line in a warning about gigabytes.
        if checkpointBytes >= 50_000_000 {
            parts.append("Checkpoints of \(checkpointAgents) closed agent\(checkpointAgents == 1 ? "" : "s") hold \(DiskWatch.size(UInt64(checkpointBytes))): "
                + "they go 7 days after closing, and Git frees the space when it next cleans up.")
        }
        return parts.isEmpty ? "Tako has nothing of its own worth removing." : parts.joined(separator: " ")
    }

    /// Looks at Tako's worktrees and closed agents' checkpoints in `roots`. `inUse` is nil when
    /// the running processes' folders couldn't be listed. Blocks, for as long as `du` takes.
    static func measure(records: [WorktreeRecord], known: WorktreeJanitor.Known, inUse: Set<String>?, roots: Set<String>,
                        closed: Set<String>) -> Reclaimable {
        var result = Reclaimable()
        if let inUse {
            let bases = known.bases.merging(records.compactMap { record in record.base.map { (record.path, $0) } }) { _, recorded in recorded }
            let baseOf = Dictionary(bases.map { (WorktreeJanitor.canonical($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
            let made = Set((records.map(\.path) + known.closed.keys).map(WorktreeJanitor.canonical))
            let used = Set(inUse.map(WorktreeJanitor.canonical))
            let entries = WorktreeScanner.scan(repoRoots: Array(roots), inUse: used,
                                               context: WorktreeContext(closed: known.closed, bases: bases), ledger: records)
            for entry in entries where made.contains(WorktreeJanitor.canonical(entry.path)) {
                let path = WorktreeJanitor.canonical(entry.path)
                guard !used.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) else { continue }
                // Blocked ones are locked or unreadable: not Tako's to offer.
                guard entry.decision?.kind != .blocked else { continue }
                if WorkAtRisk.evaluate(at: entry.path, base: baseOf[path])?.isEmpty == true {
                    result.worktrees.append(Worktree(path: entry.path, bytes: folderSize(entry.path)))
                } else {
                    result.holdingWork += 1
                }
            }
        } else {
            result.worktreesUnknown = true
        }
        for root in roots {
            guard let found = CheckpointJanitor.found(in: root) else { continue }
            let mine = found.keys.filter(closed.contains).sorted()
            guard !mine.isEmpty, let bytes = CheckpointJanitor.usage(of: mine, besides: found.keys.filter { !closed.contains($0) }, at: root) else { continue }
            result.checkpointAgents += mine.count
            result.checkpointBytes += bytes
        }
        return result
    }

    /// `du` counts files cloned from another folder (APFS) in full, so this is the most that
    /// removing it frees.
    private static func folderSize(_ path: String) -> UInt64? {
        runProcess("/usr/bin/du", ["-skx", path], timeout: 120)?
            .split(whereSeparator: \.isWhitespace).first.flatMap { UInt64($0) }.map { $0 * 1024 }
    }
}
