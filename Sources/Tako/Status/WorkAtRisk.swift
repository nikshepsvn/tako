import Foundation

/// What closing or archiving an agent's worktree would put at risk: files that aren't committed
/// and commits that exist nowhere else yet. Measured against the base branch, the repository's
/// default branch, the remote's copies of both and wherever the branch was pushed (`OwnWork`), so
/// work that already landed or was pushed, squash-merged included, never counts. Calls block; run
/// them off the main thread.
struct WorkAtRisk: Equatable {
    var uncommitted: Int
    var unmerged: Int
    /// No base branch to compare with (it was deleted, and there's no main or master) and HEAD
    /// has commits no other branch or remote has, so
    /// `unmerged` is 0 only because nothing could be counted. Never treat that as safe.
    var baseUnknown = false

    var isEmpty: Bool { uncommitted == 0 && unmerged == 0 && !baseUnknown }

    /// "3 files aren't committed", "1 commit isn't in main yet", or both joined.
    func headline(base: String?) -> String {
        var parts: [String] = []
        if uncommitted > 0 { parts.append("\(uncommitted) file\(uncommitted == 1 ? " isn't" : "s aren't") committed") }
        if unmerged > 0 {
            let place = base.map { $0 == "main" || $0 == "master" ? $0 : "\($0) or the default branch" } ?? "the base branch"
            parts.append("\(unmerged) commit\(unmerged == 1 ? " isn't" : "s aren't") in \(place) or pushed yet")
        }
        if baseUnknown { parts.append("its commits couldn't be compared with \(base.map { "\($0), which is gone" } ?? "a base branch")") }
        let text = parts.joined(separator: " and ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Nil when git can't tell (no such folder, not a repository, a git command that failed).
    /// Always read fresh: closing and cleaning up decide on this.
    static func evaluate(at path: String, base: String?, git: GitRunner = runGit) -> WorkAtRisk? {
        guard FileManager.default.fileExists(atPath: path), let place = GitPlace.find(path, git: git),
              let status = WorkspaceStatus.read(at: path, git: git),
              let work = OwnWork.read(at: path, place: place, head: status.head, branch: status.branch, base: base, git: git) else { return nil }
        return evaluate(at: path, status: status, work: work, git: git)
    }

    /// The same from what was already read.
    static func evaluate(at path: String, status: WorkspaceStatus, work: OwnWork, git: GitRunner) -> WorkAtRisk? {
        work.unlanded(at: path, head: status.head, branch: status.branch, git: git)
            .map { WorkAtRisk(uncommitted: status.uncommitted, unmerged: $0.count, baseUnknown: $0.baseUnknown) }
    }
}
