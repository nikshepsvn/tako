import Foundation

/// Git facts and actions behind the review queue. All calls block; run them off the main thread.
enum Review {
    struct FileDiff: Identifiable, Equatable {
        var id: String { path }
        let path: String
        let added: Int
        let removed: Int
        let patch: String
    }

    /// The commit the agent's work is measured against: where it left the branches it is meant to
    /// land on (`OwnWork`) for worktrees, otherwise HEAD (uncommitted changes only).
    static func baseCommit(at path: String, base: String?) -> String? {
        if base == nil || base == "HEAD" { return runGit(["-C", path, "rev-parse", "HEAD"]) }
        return ownWork(at: path, base: base)?.work.baseCommit
    }

    private static func ownWork(at path: String, base: String?) -> (head: String, work: OwnWork)? {
        guard let place = GitPlace.find(path),
              let lines = runGit(["-C", path, "rev-parse", "HEAD", "--symbolic-full-name", "HEAD"])?.split(separator: "\n").map(String.init),
              lines.count == 2 else { return nil }
        let branch = lines[1].hasPrefix("refs/heads/") ? String(lines[1].dropFirst("refs/heads/".count)) : nil
        return OwnWork.read(at: path, place: place, head: lines[0], branch: branch, base: base).map { (lines[0], $0) }
    }

    /// The agent's own commits, newest first, one line each. Nil without a base to compare with.
    static func ownCommits(at path: String, base: String?, limit: Int = 30) -> [String]? {
        guard let base, base != "HEAD", let (head, work) = ownWork(at: path, base: base) else { return nil }
        let known = work.targets.map(\.commit) + [work.baseCommit].compactMap { $0 }
        return runGit(["-C", path, "log", "--oneline", "--no-decorate", "-n", "\(limit)", head, "--not"] + known)?
            .split(separator: "\n").map(String.init)
    }

    /// Nil when git can't tell.
    static func diffStat(at path: String, base: String?) -> DiffStat? {
        guard let place = GitPlace.find(path), let status = WorkspaceStatus.read(at: path),
              let work = OwnWork.read(at: path, place: place, head: status.head, branch: status.branch, base: base) else { return nil }
        return diffStat(at: path, root: place.root, status: status, baseCommit: work.baseCommit, git: runGit)
    }

    /// The same from what was already read.
    static func diffStat(at path: String, root: String, status: WorkspaceStatus, baseCommit: String?, git: GitRunner) -> DiffStat? {
        guard let baseCommit else { return nil }
        var stat = DiffStat(added: untrackedLines(status.untracked, at: root), removed: 0, files: status.untracked.count)
        // Nothing committed since and nothing edited: git would only confirm it.
        if baseCommit == status.head, status.changed.isEmpty { return stat }
        guard let numstat = git(["-C", path, "diff", "--numstat", baseCommit]) else { return nil }
        for line in numstat.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count >= 3 else { continue }
            stat.added += Int(parts[0]) ?? 0
            stat.removed += Int(parts[1]) ?? 0
            stat.files += 1
        }
        return stat
    }

    /// Lines in new files, for the ~10 s poll: only the first `maxFiles` files under `maxBytes`
    /// are read; the rest still count as added files, with 0 lines.
    static func untrackedLines(_ files: [String], at path: String, maxFiles: Int = 50, maxBytes: Int = 256 * 1024) -> Int {
        files.prefix(maxFiles).reduce(0) { total, file in
            total + lineCount((path as NSString).appendingPathComponent(file), maxBytes: maxBytes)
        }
    }

    /// What a diff is measured against.
    enum Scope: Hashable {
        /// Everything since the branch left its base (or since HEAD outside a worktree).
        case branch
        /// Only what isn't committed yet.
        case uncommitted
        /// One turn, between two checkpoints (`to` nil: up to the live workspace).
        case turn(from: String, to: String?)
    }

    static func fileDiffs(at path: String, base: String?, scope: Scope = .branch, ignoreWhitespace: Bool = false) -> [FileDiff] {
        (try? changes(at: path, base: base, scope: scope, ignoreWhitespace: ignoreWhitespace).get()) ?? []
    }

    /// `fileDiffs`, or why git couldn't read them, so a failure never shows as "no changes".
    static func changes(at path: String, base: String?, scope: Scope = .branch, ignoreWhitespace: Bool = false) -> Result<[FileDiff], ReviewError> {
        if case .turn(let from, let to) = scope {
            return .success(files(fromPatch: Checkpoints.diff(at: path, from: from, to: to, ignoreWhitespace: ignoreWhitespace)))
        }
        let commit = scope == .uncommitted ? runGit(["-C", path, "rev-parse", "HEAD"]) : baseCommit(at: path, base: base)
        // Not a repository, or one with no commit yet: there is nothing to compare with.
        guard let commit, let root = GitPlace.find(path)?.root else { return .success([]) }
        // Renames off: each side is its own file, so every numstat path names a real file.
        var diff = ["-c", "core.quotePath=false", "-C", path, "diff", "--no-renames"]
        if ignoreWhitespace { diff.append("-w") }
        let listing = gitResult(diff + ["--numstat", commit], timeout: 60)
        guard listing.succeeded else { return .failure(.git("Couldn't read the changes: " + listing.reason)) }
        // One process for every patch, split per file, instead of one `git diff` per file.
        let whole = gitResult(diff + [commit], timeout: 60)
        guard whole.succeeded else { return .failure(.git("Couldn't read the changes: " + whole.reason)) }
        let patches = splitPatch(whole.output)
        var result: [FileDiff] = listing.output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3 else { return nil }
            let file = String(parts[2])
            let patch = patches[file] ?? runGit(diff + [commit, "--", file]) ?? ""
            return FileDiff(path: file, added: Int(parts[0]) ?? 0, removed: Int(parts[1]) ?? 0, patch: patch)
        }
        for file in untrackedFiles(at: path).prefix(untrackedLimit) {
            let full = (root as NSString).appendingPathComponent(file)
            let size = (try? FileManager.default.attributesOfItem(atPath: full))?[.size] as? Int ?? 0
            let content = size > 1_000_000 ? "(file too large to show)"
                : (try? String(contentsOfFile: full, encoding: .utf8)) ?? "(binary or unreadable file)"
            // A final newline ends the last line; it doesn't start another (as `lineCount` counts).
            var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map { "+" + $0 }
            if content.isEmpty || content.hasSuffix("\n") { lines.removeLast() }
            result.append(FileDiff(path: file, added: lines.count, removed: 0, patch: "new file\n@@ -0,0 +1,\(lines.count) @@\n" + lines.joined(separator: "\n")))
        }
        return .success(result)
    }

    /// Per-file diffs from one multi-file patch, counting lines as Git's numstat would.
    static func files(fromPatch patch: String) -> [FileDiff] {
        splitPatch(patch).map { path, text in
            var added = 0, removed = 0
            // Lines still to come in the current hunk: inside one, a removed "---" or an added
            // "+++" is content, not a file header.
            var oldLeft = 0, newLeft = 0
            // Empty lines are kept: with `diff.suppressBlankEmpty` a blank context line is "".
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                // No content line starts with "@@", so a hunk header always starts a new hunk.
                if line.hasPrefix("@@"), let lengths = hunkLengths(line) {
                    oldLeft = lengths.old
                    newLeft = lengths.new
                } else if oldLeft > 0 || newLeft > 0 {
                    if line.hasPrefix("+") { added += 1; newLeft -= 1 }
                    else if line.hasPrefix("-") { removed += 1; oldLeft -= 1 }
                    else if !line.hasPrefix("\\") { oldLeft -= 1; newLeft -= 1 }
                }
            }
            return FileDiff(path: path, added: added, removed: removed, patch: text)
        }
        .sorted { $0.path < $1.path }
    }

    /// "@@ -a,b +c,d @@" → (b, d), the old and new lines the hunk spans (a missing count is 1).
    static func hunkLengths(_ header: Substring) -> (old: Int, new: Int)? {
        let fields = header.split(separator: " ")
        guard fields.count >= 3, fields[0] == "@@", fields[1].hasPrefix("-"), fields[2].hasPrefix("+") else { return nil }
        func length(_ field: Substring) -> Int? {
            let parts = field.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard let start = parts.first, Int(start) != nil else { return nil }
            return parts.count > 1 ? Int(parts[1]) : 1
        }
        guard let old = length(fields[1]), let new = length(fields[2]) else { return nil }
        return (old, new)
    }

    /// The whole diff as text, for writing commit messages and PR descriptions.
    static func patchText(at path: String, base: String?, scope: Scope) -> String {
        fileDiffs(at: path, base: base, scope: scope).map(\.patch).joined(separator: "\n")
    }

    /// Splits a multi-file unified diff into per-file patches keyed by path. A path git had to
    /// quote (tabs, newlines, quotes) is left out; callers fall back to diffing that file alone.
    static func splitPatch(_ patch: String) -> [String: String] {
        var result: [String: String] = [:]
        var current: [Substring] = []
        func flush() {
            guard !current.isEmpty else { return }
            defer { current = [] }
            guard let file = headerPath(current[0]), !file.hasPrefix("\"") else { return }
            result[file] = current.joined(separator: "\n")
        }
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { flush() }
            current.append(line)
        }
        flush()
        return result
    }

    /// "diff --git a/P b/P" → P. Without renames both sides are the same path, which makes the
    /// split unambiguous even when P contains " b/". Covers binary and mode-only entries, which
    /// have no ---/+++ lines.
    private static func headerPath(_ line: Substring) -> String? {
        let rest = line.dropFirst("diff --git ".count)
        guard rest.hasPrefix("a/"), (rest.count - 5) % 2 == 0, rest.count > 5 else { return nil }
        let length = (rest.count - 5) / 2
        let path = rest.dropFirst(2).prefix(length)
        guard rest.dropFirst(2 + length) == " b/" + path else { return nil }
        return String(path)
    }

    static func currentBranch(at path: String) -> String? {
        runGit(["-C", path, "rev-parse", "--abbrev-ref", "HEAD"])
    }

    /// Snapshots any work as a commit on the workspace branch, then removes the worktree. The
    /// branch stays, so nothing is lost. Git's own check stays on: no `--force`.
    static func archive(worktree path: String, mainRoot: String) -> Result<String, ReviewError> {
        if let loose = commitsOnNoBranch(at: path) { return .failure(.git(loose)) }
        if !(runGit(["-C", path, "status", "--porcelain"]) ?? "").isEmpty {
            // A failed snapshot stops here with the reason, instead of a vague "worktree remove failed".
            if case .failure(let error) = commit(at: path, message: "Tako snapshot before archiving") {
                return .failure(.git("couldn't commit the leftover work, so the worktree was kept: \(error.description)"))
            }
        }
        let branch = currentBranch(at: path) ?? "?"
        // Claude locks its worktrees while a session uses them; a lock whose process is gone is
        // stale. A live session keeps its lock, and removal is refused.
        if let reason = lockReason(path: path, mainRoot: mainRoot) {
            if let pid = reason.split(separator: " ").firstIndex(of: "(pid").flatMap({ index -> Int32? in
                let parts = reason.split(separator: " ")
                return index + 1 < parts.count ? Int32(parts[index + 1]) : nil
            }), kill(pid, 0) == 0 {
                return .failure(.git("a Claude session (pid \(pid)) is still using this worktree"))
            }
            _ = runGit(["-C", mainRoot, "worktree", "unlock", path])
        }
        let removed = gitResult(["-C", mainRoot, "worktree", "remove", path], timeout: 60)
        guard removed.succeeded else { return .failure(.git("couldn't remove the worktree: \(removed.reason)")) }
        return .success("archived; work kept on branch \(branch)")
    }

    /// Why a worktree whose HEAD is on no branch can't go: the branch is what keeps its work, and
    /// there is none. Nil when there is a branch, or nothing that only this folder holds.
    private static func commitsOnNoBranch(at path: String) -> String? {
        guard currentBranch(at: path) == "HEAD" else { return nil }
        let holders = runGit(["-C", path, "for-each-ref", "--contains", "HEAD", "--count=1", "refs/heads", "refs/remotes", "refs/tags"])
        guard holders?.isEmpty != false || (uncommittedFiles(at: path) ?? 1) > 0 else { return nil }
        return "it isn't on a branch, so removing it would lose its work; run `git switch -c <name>` in it first"
    }

    private static func lockReason(path: String, mainRoot: String) -> String? {
        let listing = runGit(["-C", mainRoot, "worktree", "list", "--porcelain"]) ?? ""
        // The whole line: "…/worktrees/api" is also a prefix of "…/worktrees/api-2".
        for block in listing.components(separatedBy: "\n\n") where block.split(separator: "\n").contains(Substring("worktree \(path)")) {
            if let line = block.split(separator: "\n").first(where: { $0.hasPrefix("locked") }) {
                return String(line.dropFirst("locked".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    static func mainRoot(of path: String) -> String? {
        runGit(["-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"]).map { ($0 as NSString).deletingLastPathComponent }
    }

    /// New files `fileDiffs` reads at most.
    private static let untrackedLimit = 200

    /// How many new files `fileDiffs` leaves out, or nil when it has them all.
    static func untrackedBeyondLimit(at path: String) -> Int? {
        let count = untrackedFiles(at: path).count
        return count > untrackedLimit ? count - untrackedLimit : nil
    }

    /// New files in the whole checkout, as paths from its root. NUL-separated, so git never quotes
    /// a name ("é.txt") into one that doesn't exist.
    private static func untrackedFiles(at path: String) -> [String] {
        (runGit(["-C", path, "ls-files", "--others", "--exclude-standard", "--full-name", "-z", "--", ":/"]) ?? "")
            .split(separator: "\0").map(String.init)
    }

    private static func lineCount(_ file: String, maxBytes: Int) -> Int {
        let size = (try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? Int ?? 0
        guard size > 0, size <= maxBytes, let data = FileManager.default.contents(atPath: file), !data.isEmpty else { return 0 }
        let newlines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return data.last == 0x0A ? newlines : newlines + 1
    }
}

enum ReviewError: Error, CustomStringConvertible {
    case git(String)
    var description: String {
        switch self { case .git(let message): return message }
    }
}
