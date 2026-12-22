import Foundation

/// What each agent's workspace holds: its diff, its uncommitted files, and what closing it would
/// put at risk. The poll, a turn's end and the standup all ask here, so they share one reading.
///
/// Asking costs no git at all while nothing changed. Three things say so:
///  - edits, new files and deletions: the system's file events for the checkout (`WorkspaceWatcher`);
///  - staging, commits, branch switches, fetches and base updates: `lstat` on the few files git
///    rewrites for them (`GitStamp`);
///  - as a safety net for anything those miss, everything is read again every five minutes.
/// When something did change, only what depends on it is asked again. Closing and cleaning up
/// never use this; they read fresh (`WorkAtRisk.evaluate`). Calls block; run them off the main thread.
final class WorkspaceStats: @unchecked Sendable {
    static let shared = WorkspaceStats()

    struct Target: Hashable {
        let path: String
        let base: String?
        /// Only a worktree of its own can put work at risk by going away.
        let isWorktree: Bool

        init(path: String, base: String?, isWorktree: Bool) {
            self.path = path
            self.base = base
            self.isWorktree = isWorktree
        }

        init(_ spec: LaunchSpec) { self.init(path: spec.workPath, base: spec.baseBranch, isWorktree: spec.isWorktree) }
    }

    /// Nil wherever git couldn't tell.
    struct Reading: Equatable {
        var diff: DiffStat?
        var uncommitted: Int?
        var risk: WorkAtRisk?
        var folderExists = true
    }

    private struct Known {
        var fullAt: TimeInterval
        var changes: UInt64?
        var stamp: GitStamp
        var status: WorkspaceStatus
        var files: [FileStamp?]
        var work: OwnWork
        var reading: Reading
    }

    private final class Entry {
        /// One reader at a time; the next finds the answer ready.
        let lock = NSLock()
        var place: GitPlace?
        /// The worktree's `.git` file, which names its git folder: another one is another place.
        var marker: FileStamp?
        var known: Known?
    }

    /// Guarded by `lock`, unlike what an entry holds.
    private struct Slot {
        let entry = Entry()
        var usedAt: TimeInterval
        var root: String?
    }

    static let fullInterval: TimeInterval = 300
    /// `DiffPace` asks about every agent each minute, or on the poll after that (30 s at the
    /// slowest, see `PollPace`); one not asked about for this long was closed.
    private static let forgetAfter: TimeInterval = 600

    private let git: GitRunner
    private let clock: () -> TimeInterval
    private let watcher: WorkspaceWatching
    private let lock = NSLock()
    private var slots: [Target: Slot] = [:]

    init(git: @escaping GitRunner = runGit, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         watcher: WorkspaceWatching = WorkspaceWatcher()) {
        self.git = git
        self.clock = clock
        self.watcher = watcher
    }

    /// `fresh` always runs `git status`: for a turn that just ended or someone looking right now.
    func reading(_ target: Target, fresh: Bool = false) -> Reading {
        let entry = entry(for: target)
        entry.lock.lock()
        defer { entry.lock.unlock() }
        guard FileManager.default.fileExists(atPath: target.path) else {
            forget(entry)
            return Reading(folderExists: false)
        }
        let now = clock()
        if let place = entry.place, Self.marker(place) != entry.marker { forget(entry) }
        let known = entry.known.flatMap { now - $0.fullAt < Self.fullInterval ? $0 : nil }
        if known == nil {
            entry.place = GitPlace.find(target.path, git: git)
            entry.marker = entry.place.flatMap(Self.marker)
            note(root: entry.place?.root, for: target)
        }
        guard let place = entry.place else { return Reading() }

        // Both taken before git looks, so a change made meanwhile shows up next time.
        let changes = watcher.changes(under: place.root)
        let stamp = GitStamp.read(place, base: target.base)
        if let known, !fresh, let changes, changes == known.changes, stamp == known.stamp { return known.reading }

        guard let status = WorkspaceStatus.read(at: target.path, git: git) else {
            // Perhaps another repository in the same place by now: start over next time.
            forget(entry)
            return Reading()
        }
        let files = status.stamps(root: place.root)
        guard let next = read(target, place: place, status: status, files: files, stamp: stamp, known: known) else {
            entry.known = nil
            return Reading(uncommitted: status.uncommitted)
        }
        entry.known = Known(fullAt: known?.fullAt ?? now, changes: changes, stamp: stamp, status: status, files: files,
                            work: next.work, reading: next.reading)
        return next.reading
    }

    /// Asks git only for what `known` can't answer. Nil when git failed on any of it, so a gap is
    /// neither shown as a number nor remembered.
    private func read(_ target: Target, place: GitPlace, status: WorkspaceStatus, files: [FileStamp?], stamp: GitStamp,
                      known: Known?) -> (work: OwnWork, reading: Reading)? {
        let sameHead = known.map { $0.stamp.refs == stamp.refs && $0.status.head == status.head && $0.status.branch == status.branch } ?? false
        guard let work = sameHead ? known?.work
                : OwnWork.read(at: target.path, place: place, head: status.head, branch: status.branch, base: target.base, git: git) else { return nil }
        var reading = Reading(uncommitted: status.uncommitted)
        if let known, known.work.baseCommit == work.baseCommit, known.status == status, known.files == files {
            reading.diff = known.reading.diff
        } else if status.head != nil {
            guard let diff = Review.diffStat(at: target.path, root: place.root, status: status, baseCommit: work.baseCommit, git: git) else { return nil }
            reading.diff = diff
        }
        guard target.isWorktree else { return (work, reading) }
        if sameHead, let risk = known?.reading.risk {
            reading.risk = WorkAtRisk(uncommitted: status.uncommitted, unmerged: risk.unmerged, baseUnknown: risk.baseUnknown)
        } else {
            guard let risk = WorkAtRisk.evaluate(at: target.path, status: status, work: work, git: git) else { return nil }
            reading.risk = risk
        }
        return (work, reading)
    }

    // MARK: - Entries

    private func entry(for target: Target) -> Entry {
        lock.lock()
        defer { lock.unlock() }
        let now = clock()
        for (key, slot) in slots where now - slot.usedAt > Self.forgetAfter && key != target {
            slots[key] = nil
            // Two agents can share a checkout, and its watch.
            if let root = slot.root, !slots.values.contains(where: { $0.root == root }) { watcher.stop(root) }
        }
        var slot = slots[target] ?? Slot(usedAt: now)
        slot.usedAt = now
        slots[target] = slot
        return slot.entry
    }

    private func note(root: String?, for target: Target) {
        lock.lock()
        slots[target]?.root = root
        lock.unlock()
    }

    /// Nil in a main checkout, whose `.git` is the folder itself.
    private static func marker(_ place: GitPlace) -> FileStamp? {
        place.gitDir == place.root + "/.git" ? nil : FileStamp(place.root + "/.git")
    }

    private func forget(_ entry: Entry) {
        entry.known = nil
        entry.place = nil
    }
}

private extension WorkspaceStatus {
    /// For the files whose contents the diff depends on: a second edit to a file that already
    /// shows as changed leaves git's answer the same. Beyond `Review.untrackedLines`' limit new
    /// files only count as files.
    func stamps(root: String) -> [FileStamp?] {
        (changed + untracked.prefix(50)).map { FileStamp((root as NSString).appendingPathComponent($0)) }
    }
}

/// The files git rewrites when something other than the workspace's own files changes. Reading
/// them is a handful of `lstat` calls and no process.
struct GitStamp: Equatable {
    /// What is staged and what is ignored: alters the status only.
    private let index: [FileStamp?]
    /// HEAD, this branch, its base, the default branches and every remote branch.
    let refs: Refs

    struct Refs: Equatable {
        fileprivate let head: String?
        fileprivate let files: [FileStamp?]
    }

    static func read(_ place: GitPlace, base: String?) -> GitStamp {
        let head = try? String(contentsOfFile: place.gitDir + "/HEAD", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = head.flatMap { $0.hasPrefix("ref: refs/heads/") ? String($0.dropFirst("ref: refs/heads/".count)) : nil }
        let heads = [branch, base, "main", "master"].compactMap { $0 }.map { "\(place.commonDir)/refs/heads/\($0)" }
        // A branch is replaced through a lock file beside it, so its folder's own time moves too:
        // the folders are enough, however many remote branches there are.
        let remotes = folders(under: "\(place.commonDir)/refs/remotes")
        // Where packed branches live, and all of them in repositories using the newer reftable.
        let stores = ["packed-refs", "reftable/tables.list"].map { "\(place.commonDir)/\($0)" } + ["\(place.gitDir)/reftable/tables.list"]
        return GitStamp(index: ["\(place.gitDir)/index", "\(place.commonDir)/config", "\(place.commonDir)/info/exclude"].map { FileStamp($0) },
                        refs: Refs(head: head, files: (heads + stores + remotes).map { FileStamp($0) }))
    }

    private static func folders(under root: String) -> [String] {
        guard let handle = opendir(root) else { return [root] }
        defer { closedir(handle) }
        var found = [root]
        while let entry = readdir(handle) {
            guard entry.pointee.d_type == UInt8(DT_DIR) else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { found += folders(under: root + "/" + name) }
        }
        return found
    }
}
