import Foundation
import os

/// A cloud agent's workspace, decided on this Mac and made on the box: names only, so launching
/// one costs this Mac no checkout and no disk.
extension CloudTransport {
    /// The names `Workspaces.prepare` would give a local agent. Each carries the session's id:
    /// this Mac can't see which branches the boxes have, and an agent must never be handed the
    /// worktree of an earlier one with the same name, nor push to a branch of one on another box.
    static func workspace(for spec: LaunchSpec) -> Result<LaunchSpec, WorktreeError> {
        guard let info = GitInspector.query(expandTilde(spec.cwd)) else { return .failure(.notARepo(spec.cwd)) }
        // Asked here, off the main thread: `plan` needs the answer on it a moment later.
        _ = origin(of: info.mainRoot)
        var spec = spec
        spec.cwd = info.mainRoot
        spec.baseBranch = info.branch == "HEAD" ? nil : info.branch
        let name = "\(spec.label)-\(spec.id.uuidString.lowercased().prefix(8))"
        if spec.kind == .claude {
            spec.worktreeName = name
            spec.worktreeBranch = "worktree-\(name)"
        } else {
            spec.worktreeBranch = "ht/\(name)"
        }
        return .success(spec)
    }

    /// The checkout's origin remote, remembered for a moment: ten agents started together would
    /// otherwise run git ten times on the main thread.
    static func origin(of root: String) -> String? {
        let now = Date()
        if let known = origins.withLock({ $0[root] }), now.timeIntervalSince(known.at) < 30 { return known.url }
        guard let url = runGit(["-C", root, "remote", "get-url", "origin"]) else { return nil }
        origins.withLock { $0[root] = (url, now) }
        return url
    }

    private static let origins = OSAllocatedUnfairLock<[String: (url: String, at: Date)]>(initialState: [:])

    /// The agent's own worktree relative to the clone, or nil when it works in the clone itself.
    static func worktreeFolder(for spec: LaunchSpec) -> String? {
        if let name = spec.worktreeName { return ".claude/worktrees/\(name)" }
        // An agent from before cloud agents stopped getting a local worktree: its folder is that one.
        guard let branch = spec.worktreeBranch, !isTakoWorktree(expandTilde(spec.cwd)) else { return nil }
        return ".tako/worktrees/" + (branch as NSString).lastPathComponent
    }

    static func isTakoWorktree(_ path: String) -> Bool {
        path.hasPrefix(ControlPaths.supportDirectory.appendingPathComponent("worktrees").path + "/")
    }
}

extension GitInfo {
    /// The project as a cloud agent sees it: grouped with this Mac's checkout, on its own branch.
    func onBox(_ spec: LaunchSpec) -> GitInfo {
        var info = self
        if let branch = spec.worktreeBranch { info.branch = branch }
        return info
    }
}

/// What this Mac's checkout has that GitHub doesn't, and so a box doesn't either.
struct LocalState: Equatable, Sendable {
    var branch: String?
    /// The branch exists on origin, as of the last fetch.
    var branchPushed: Bool
    var defaultBranch: String?
    var unpushed: Int
    var changed: Int
    var untracked: Int

    /// Blocking: several git commands. Nil when git can't say, which is said too.
    static func read(_ root: String) -> LocalState? {
        guard let status = Git.run(["status", "--porcelain"], at: root),
              let head = Git.run(["rev-parse", "--abbrev-ref", "HEAD"], at: root) else { return nil }
        let files = status.split(separator: "\n")
        let untracked = files.filter { $0.hasPrefix("??") }.count
        let unpushed = Git.run(["rev-list", "--count", "HEAD", "--not", "--remotes=origin"], at: root)
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let name = head.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = Git.run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], at: root)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = name == "HEAD" ? nil : name
        return LocalState(branch: branch, branchPushed: branch.map { Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\($0)"], at: root) != nil } ?? false,
                          defaultBranch: origin.flatMap { $0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : nil },
                          unpushed: unpushed, changed: files.count - untracked, untracked: untracked)
    }

    /// For the reply to an agent or Sumi that started a cloud agent from `folder`: their starts
    /// don't take this Mac's unpushed work along. One line, or nil when nothing stays behind.
    /// An agent on a box has its work there, not here. Blocking.
    static func reply(folder: String, isFromBox: Bool = false) -> String? {
        if isFromBox { return "It starts from what is on GitHub: push what it needs from your work, then tell it to fetch." }
        guard let state = read(expandTilde(folder)) else { return "It starts from what is on GitHub: Tako couldn't read what this Mac has besides." }
        guard !state.left.isEmpty else { return nil }
        return "It starts from what is on GitHub, without this Mac's \(state.left.joined(separator: ", "))"
            + (state.branch.map { " on branch \($0)" } ?? "") + ": if it needs them, commit and push, then tell it to fetch."
    }

    private var left: [String] {
        func count(_ number: Int, _ one: String, _ many: String) -> String? { number > 0 ? "\(number) \(number == 1 ? one : many)" : nil }
        return [count(unpushed, "unpushed commit", "unpushed commits"), count(changed, "changed file", "changed files"),
                count(untracked, "new file", "new files")].compactMap { $0 }
    }

    /// What the agent starts without, for its pane; nil when that is nothing. `base` is the branch
    /// its worktree starts from; without one it starts from GitHub's default branch.
    func note(base: String?) -> String? {
        var lines: [String] = []
        if !left.isEmpty {
            lines.append("Not on the box, only on this Mac: " + left.joined(separator: ", ") + (branch.map { " (branch \($0))" } ?? "") + ".")
        }
        let start = base.flatMap { $0 == branch && branchPushed ? $0 : nil }
        if let branch, start == nil, branch != defaultBranch {
            lines.append("The agent starts from GitHub's \(defaultBranch ?? "default branch"), not from \(branch).")
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: " ") + (left.isEmpty ? "" : " Commit and push to use it there.")
    }
}
