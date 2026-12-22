import Foundation

/// What agents leave behind once they're gone: worktrees and checkpoint refs. A clean close in
/// the window archives its own worktree, but `ht close`, a shell that exits, "leave work in
/// folder" and crashes don't, so leftovers are collected at launch and after each close, and old checkpoints daily.
extension SessionStore {
    /// How long after a close its worktree is looked at again: the reaper has stopped the agent
    /// by then (releasing Claude's lock), and a clean close in the window has archived it itself.
    static let closeCollectionDelay: TimeInterval = 5

    /// At launch, once sessions are restored: worktrees and checkpoints nobody can use any more.
    func collectLeftoverWork() {
        // A saved session that couldn't be read still needs its worktree and checkpoints.
        guard persists, !restoration.hidesSessions else { return }
        let known = leftoverKnowledge()
        let specs = knownSpecs + recentlyClosed
        let (keep, closed) = (openSessionIDs, closedSessionDates)
        WorktreeJanitor.queue.async {
            var records = WorktreeLedger.load()
            for spec in specs where spec.isWorktree { records = WorktreeLedger.adding(Self.worktreeRecord(spec), to: records) }
            let roots = Self.repositoryRoots(records: records, specs: specs)
            if let known = known.withProcessDirectories() {
                records = WorktreeJanitor.collect(records: records, known: known)
            } else {
                EventLog.record("gc", "skipped worktrees: couldn't list processes' folders")
            }
            WorktreeLedger.save(records)
            CheckpointJanitor.collect(roots: roots, keep: keep, closed: closed, stillOpen: { [weak self] in self?.openSessionIDsNow() })
        }
    }

    /// Once a day while Tako runs (the steward's tick): closed agents' old checkpoints.
    func pruneOldCheckpoints() {
        // Before the saved sessions are read, every open agent would look closed.
        guard persists, restoration.isLoaded, !restoration.hidesSessions else { return }
        let specs = knownSpecs + recentlyClosed
        let (keep, closed) = (openSessionIDs, closedSessionDates)
        WorktreeJanitor.queue.async { [weak self] in
            let roots = Self.repositoryRoots(records: WorktreeLedger.load(), specs: specs)
            CheckpointJanitor.collect(roots: roots, keep: keep, closed: closed, stillOpen: { self?.openSessionIDsNow() })
        }
    }

    /// Sleeping agents are open: their CLI has quit, but they resume in the same tile. So are
    /// sessions still waiting to be restored after a launch.
    private var openSessionIDs: Set<String> { Set(knownSpecs.map(\.id.uuidString)) }

    private var closedSessionDates: [String: Date] {
        Dictionary(recentlyClosed.map { ($0.id.uuidString, $0.memory?.closedAt ?? $0.createdAt) }, uniquingKeysWith: max)
    }

    /// The same, asked from a background queue. The main thread never waits on the janitor's.
    nonisolated private func openSessionIDsNow() -> Set<String> {
        DispatchQueue.main.sync { MainActor.assumeIsolated { openSessionIDs } }
    }

    /// The repositories agents worked in: what the ledger knows, and open and closed sessions'.
    nonisolated static func repositoryRoots(records: [WorktreeRecord], specs: [LaunchSpec]) -> Set<String> {
        var roots = Set(records.compactMap(\.root))
        for spec in specs where !roots.contains(expandTilde(spec.cwd)) {
            if let root = repositoryRoot(of: spec) { roots.insert(root) }
        }
        return roots
    }

    /// What Tako could free now, for the disk warning. Only looks: nothing is removed.
    func measureReclaimable(_ completion: @escaping @MainActor (Reclaimable) -> Void) {
        let known = leftoverKnowledge()
        let specs = knownSpecs + recentlyClosed
        let (open, closed) = (openSessionIDs, closedSessionDates)
        WorktreeJanitor.queue.async {
            let records = WorktreeLedger.load()
            let found = Reclaimable.measure(records: records, known: known, inUse: known.withProcessDirectories()?.live,
                                            roots: Self.repositoryRoots(records: records, specs: specs),
                                            closed: Set(closed.keys).subtracting(open))
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(found) } }
        }
    }

    /// Remembers a worktree made for `spec`, so it is found again however the session ends.
    func recordWorktree(_ spec: LaunchSpec) {
        guard persists, spec.isWorktree else { return }
        WorktreeJanitor.queue.async {
            let records = WorktreeLedger.load()
            let updated = WorktreeLedger.adding(Self.worktreeRecord(spec), to: records)
            if updated != records { WorktreeLedger.save(updated) }
        }
    }

    /// After an agent with its own worktree closes, however it closed: archives the worktree if
    /// nothing in it is left to lose (unmerged work stays for `WorktreeJanitor.keepFor`).
    func collectWorktree(afterClosing spec: LaunchSpec) {
        guard persists, spec.isWorktree, !restoration.hidesSessions else { return }
        let path = spec.workPath
        SessionReaper.whenStopped(session: spec.id.uuidString) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeCollectionDelay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let known = self?.leftoverKnowledge() else { return }
                    WorktreeJanitor.queue.async {
                        guard let known = known.withProcessDirectories() else { return }
                        let records = WorktreeLedger.load()
                        let kept = WorktreeJanitor.collect(records: records, known: known, only: [path])
                        if kept != records { WorktreeLedger.save(kept) }
                    }
                }
            }
        }
    }

    /// What the janitor needs from the store, captured on the main actor.
    func leftoverKnowledge() -> WorktreeJanitor.Known {
        let worktrees = recentlyClosed.filter(\.isWorktree)
        var closed: [String: Date] = [:]
        for spec in worktrees { closed[spec.workPath] = max(closed[spec.workPath] ?? .distantPast, spec.memory?.closedAt ?? spec.createdAt) }
        let open = knownSpecs
        let all = open + recentlyClosed
        return WorktreeJanitor.Known(
            live: Set(open.map(\.workPath)),
            closed: closed,
            sessions: Dictionary(grouping: all.filter(\.isWorktree), by: \.workPath).mapValues { $0.map(\.id.uuidString) },
            bases: Dictionary(all.compactMap { spec in spec.baseBranch.map { (spec.workPath, $0) } }, uniquingKeysWith: { first, _ in first }))
    }

    nonisolated static func worktreeRecord(_ spec: LaunchSpec) -> WorktreeRecord {
        WorktreeRecord(path: spec.workPath, session: spec.id.uuidString, root: repositoryRoot(of: spec),
                       base: spec.baseBranch, created: spec.createdAt)
    }

    /// Claude's worktrees live in the repository its `cwd` names; Codex's know theirs.
    nonisolated static func repositoryRoot(of spec: LaunchSpec) -> String? {
        if spec.worktreeName != nil { return expandTilde(spec.cwd) }
        return [spec.workPath, expandTilde(spec.cwd)].lazy.compactMap { path in
            FileManager.default.fileExists(atPath: path) ? Review.mainRoot(of: path) : nil
        }.first
    }
}

extension WorktreeJanitor.Known {
    /// With every running process's folder counted as in use; nil when they can't be listed.
    func withProcessDirectories() -> Self? {
        guard let directories = WorktreeJanitor.processDirectories() else { return nil }
        var known = self
        known.live.formUnion(directories)
        return known
    }
}
