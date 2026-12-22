import Foundation

/// The ways an agent's work leaves its worktree: commit, push, pull request, merge. Each says
/// what really happened. Work that was left out is named, and a failure carries git's (or gh's)
/// own last lines. All calls block; run them off the main thread.
extension Review {
    /// The network and the size of the push decide how long it takes, not Tako.
    static let pushTimeout: TimeInterval = 120

    /// Files that aren't committed, or nil when git can't tell.
    static func uncommittedFiles(at path: String) -> Int? { WorkspaceStatus.read(at: path)?.uncommitted }

    // MARK: - Commit

    /// Commits everything in the workspace. Returns the short hash.
    static func commit(at path: String, message: String) -> Result<String, ReviewError> {
        let added = gitResult(["-C", path, "add", "-A"], timeout: 60)
        guard added.succeeded else { return .failure(.git("git add failed: \(added.reason)")) }
        let commit = ["-C", path, "-c", "commit.gpgsign=false", "commit", "-m", message]
        var committed = gitResult(commit, timeout: 60)
        // As the user, or, when Git has no identity for them, as Tako (the identity checkpoints
        // use), so a machine without user.email can still commit.
        if !committed.succeeded { committed = gitResult(commit, timeout: 60, environment: Git.identity) }
        guard committed.succeeded else { return .failure(.git("git commit failed: \(committed.reason)")) }
        return .success(runGit(["-C", path, "rev-parse", "--short", "HEAD"]) ?? "")
    }

    // MARK: - Push

    /// Pushes the current branch, setting its upstream the first time.
    static func push(at path: String) -> Result<String, ReviewError> {
        guard let branch = currentBranch(at: path), branch != "HEAD" else { return .failure(.git("not on a branch")) }
        let pushed = gitResult(["-C", path, "push", "-u", "origin", branch], timeout: pushTimeout)
        guard pushed.succeeded else {
            let reason = pushed.timedOut ? "it wasn't done after \(Int(pushTimeout / 60)) minutes, so it was stopped" : pushed.reason
            return .failure(.git("Couldn't push \(branch): \(reason)"))
        }
        // Git never translates this line.
        let text = pushed.errors.contains("Everything up-to-date") ? "\(branch) was already pushed" : "pushed \(branch)"
        return .success(text + leftOut(at: path, "pushed"))
    }

    /// ". 2 files aren't committed, so they weren't pushed", or nothing when all is committed.
    private static func leftOut(at path: String, _ verb: String) -> String {
        guard let files = uncommittedFiles(at: path) else { return ". Couldn't check for uncommitted files" }
        guard files > 0 else { return "" }
        return ". \(notCommitted(files)), so \(files == 1 ? "it wasn't" : "they weren't") \(verb)"
    }

    private static func notCommitted(_ files: Int) -> String {
        "\(files) file\(files == 1 ? " isn't" : "s aren't") committed"
    }

    /// Why there is nothing to hand over yet: `branch` has no commit that `target` lacks.
    private static func nothingToHandOver(_ branch: String, target: String, uncommitted: Int?) -> String {
        let text = "\(branch) has no commits that \(target) doesn't have"
        guard let uncommitted, uncommitted > 0 else { return text }
        return text + ". \(notCommitted(uncommitted)): commit \(uncommitted == 1 ? "it" : "them") first"
    }

    // MARK: - Pull request

    /// Why a pull request for this workspace would be empty, or nil when it wouldn't (or only
    /// GitHub can tell).
    static func nothingToPropose(at path: String, base: String?) -> String? {
        guard let base, base != "HEAD", let branch = currentBranch(at: path) else { return nil }
        // GitHub compares with its own copy of the base.
        for ref in ["refs/remotes/origin/\(base)", "refs/heads/\(base)"] {
            guard let count = runGit(["-C", path, "rev-list", "--count", "HEAD", "--not", ref]).flatMap({ Int($0) }) else { continue }
            return count > 0 ? nil : "No pull request to open: " + nothingToHandOver(branch, target: base, uncommitted: uncommittedFiles(at: path))
        }
        return nil
    }

    /// The committed work as one patch: what a pull request holds, and so what it is described from.
    static func committedPatch(at path: String, base: String?) -> String {
        guard let from = baseCommit(at: path, base: base ?? "main") else { return "" }
        return runGit(["-c", "core.quotePath=false", "-C", path, "diff", "--no-renames", from, "HEAD"]) ?? ""
    }

    /// Pushes the branch and opens a PR with `gh`. Returns the PR's address, and what isn't in it.
    static func openPullRequest(at path: String, base: String?, title: String, body: String = "Opened from Tako.",
                                gh: String? = nil) -> Result<String, ReviewError> {
        guard let branch = currentBranch(at: path), branch != "HEAD" else { return .failure(.git("not on a branch")) }
        if let nothing = nothingToPropose(at: path, base: base) { return .failure(.git(nothing)) }
        // Before the push, so a missing gh doesn't leave the job half done.
        guard let gh = gh ?? findGH() else {
            return .failure(.git("GitHub CLI (gh) not found. Install it (brew install gh), then run gh auth login"))
        }
        if case .failure(let error) = push(at: path) { return .failure(error) }
        var arguments = ["pr", "create", "--title", title, "--body", body, "--head", branch]
        if let base { arguments += ["--base", base] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = arguments
        // gh finds the repository from the folder it runs in.
        process.currentDirectoryURL = URL(fileURLWithPath: path)
        process.environment = ghEnvironment()
        let created: ChildProcess.Result
        do { created = try ChildProcess.run(process, capturesErrors: true, timeout: 60) } catch {
            return .failure(.git("\(branch) was pushed, but gh couldn't be started: \(error.localizedDescription)"))
        }
        let said = String(decoding: created.output, as: UTF8.self)
        guard created.succeeded else {
            let reason = created.timedOut ? "it wasn't done after a minute, so it was stopped"
                : GitResult.lastLines(String(decoding: created.errors, as: UTF8.self)) ?? GitResult.lastLines(said) ?? "it didn't say why"
            return .failure(.git("\(branch) was pushed, but gh couldn't open the pull request: \(reason)"))
        }
        guard let address = said.split(separator: "\n").last(where: { $0.hasPrefix("https://") }) else {
            return .failure(.git("gh finished without giving the pull request's address; look for it on GitHub"))
        }
        return .success(address + leftOut(at: path, "included"))
    }

    /// The repository is the agent's: git, which gh runs, gets the same protections as `runGit`,
    /// and nothing inherited may point it at another repository.
    private static func ghEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"] { environment[key] = nil }
        environment.merge(["GIT_CONFIG_COUNT": "2",
                           "GIT_CONFIG_KEY_0": "core.fsmonitor", "GIT_CONFIG_VALUE_0": "false",
                           "GIT_CONFIG_KEY_1": "core.hooksPath", "GIT_CONFIG_VALUE_1": "/dev/null",
                           "GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1", "NO_COLOR": "1"]) { _, new in new }
        return environment
    }

    /// gh in Homebrew's folders, else on the PATH the user's own terminals have.
    static func findGH(loginPATH: () -> String? = InstalledAgents.loginPATH,
                       isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        func search(_ folders: [String]) -> String? {
            folders.filter { $0.hasPrefix("/") }.map { ($0 as NSString).appendingPathComponent("gh") }.first(where: isExecutable)
        }
        return search(["/opt/homebrew/bin", "/usr/local/bin"])
            ?? search((loginPATH() ?? "").split(separator: ":").map(String.init))
    }

    // MARK: - Merge

    /// Merges the agent's branch into its base in the main checkout. Refuses when the main
    /// checkout is on another branch or has uncommitted work, and when there is nothing to merge.
    /// `worktree` is the agent's folder, whose uncommitted files a merge leaves out.
    static func merge(branch: String, into base: String, mainRoot: String, worktree: String? = nil) -> Result<String, ReviewError> {
        // A detached HEAD isn't a branch: "merging into HEAD" would land on whatever is checked out.
        guard base != "HEAD" else { return .failure(.git("there's no base branch to merge into")) }
        guard currentBranch(at: mainRoot) == base else { return .failure(.git("the main checkout isn't on \(base)")) }
        guard let dirty = uncommittedFiles(at: mainRoot) else { return .failure(.git("git couldn't read the main checkout")) }
        guard dirty == 0 else { return .failure(.git("the main checkout has uncommitted changes")) }
        let counted = gitResult(["-C", mainRoot, "rev-list", "--count", "HEAD..refs/heads/\(branch)"])
        guard counted.succeeded, let commits = Int(counted.output) else {
            return .failure(.git("couldn't compare \(branch) with \(base): \(counted.reason)"))
        }
        guard commits > 0 else {
            return .failure(.git("Nothing to merge: " + nothingToHandOver(branch, target: base, uncommitted: worktree.flatMap(uncommittedFiles))))
        }
        let merged = gitResult(["-C", mainRoot, "merge", "--no-ff", "-m", "Merge \(branch) (Tako)", branch], timeout: 120)
        guard merged.succeeded else { return .failure(.git(undoMerge(merged, branch: branch, base: base, mainRoot: mainRoot))) }
        return .success("merged \(branch) into \(base)" + (worktree.map { leftOut(at: $0, "merged") } ?? ""))
    }

    /// Puts the main checkout back after a merge that failed, and says why it did.
    private static func undoMerge(_ merged: GitResult, branch: String, base: String, mainRoot: String) -> String {
        let files = (runGit(["-C", mainRoot, "diff", "--name-only", "--diff-filter=U", "-z"]) ?? "").split(separator: "\0")
        _ = runGit(["-C", mainRoot, "merge", "--abort"])
        let stuck = runGit(["-C", mainRoot, "rev-parse", "--verify", "--quiet", "MERGE_HEAD"]) != nil
        let rest = stuck ? ". The main checkout is still in the middle of it: run git merge --abort there" : ""
        guard !files.isEmpty else { return "git merge failed: \(merged.reason)" + rest }
        let names = files.prefix(3).joined(separator: ", ") + (files.count > 3 ? " and \(files.count - 3) more" : "")
        return "Not merged: \(branch) and \(base) conflict in \(names). Merge \(base) into \(branch) in its worktree, settle it there, then try again" + rest
    }
}
