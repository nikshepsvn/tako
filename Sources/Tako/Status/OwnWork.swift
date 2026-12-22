import Foundation

typealias GitRunner = ([String]) -> String?

/// A checkout's root, its own git folder (a worktree has one inside the repository's) and the
/// folder all of the repository's worktrees share.
struct GitPlace: Equatable {
    let root: String
    let gitDir: String
    let commonDir: String

    static func find(_ path: String, git: GitRunner = runGit) -> GitPlace? {
        guard hasMarker(above: path) else { return nil }
        let lines = git(["-C", path, "rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir"])?
            .split(separator: "\n").map(String.init) ?? []
        return lines.count == 3 ? GitPlace(root: lines[0], gitDir: lines[1], commonDir: lines[2]) : nil
    }

    /// Whether `path` or a folder above it holds a `.git`, which every checkout has. No git run.
    static func hasMarker(above path: String) -> Bool {
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        var folder = String(cString: resolved)
        while true {
            if FileStamp((folder as NSString).appendingPathComponent(".git")) != nil { return true }
            guard folder.count > 1 else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }
}

/// What `lstat` says about a file. Any edit, replacement or touch changes it.
struct FileStamp: Equatable {
    private let inode: UInt64, size: Int64, modified: [Int], changed: [Int]

    /// Nil when there is no such file.
    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        // Also moves when the times are put back (cp -p, touch -r) or the mode changes.
        changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
}

/// `git status` for one checkout: where HEAD is and every file that isn't committed.
struct WorkspaceStatus: Equatable {
    /// Nil before the first commit.
    var head: String?
    /// Nil when HEAD is detached.
    var branch: String?
    /// Paths from the root of the checkout.
    var changed: [String] = []
    var untracked: [String] = []
    /// Git's whole answer, to tell whether anything moved.
    private(set) var text = ""

    var uncommitted: Int { changed.count + untracked.count }

    static func read(at path: String, git: GitRunner = runGit) -> WorkspaceStatus? {
        git(["-C", path, "status", "--porcelain=v2", "--branch", "-z", "--no-ahead-behind", "--untracked-files=all"]).map(parse)
    }

    static func parse(_ text: String) -> WorkspaceStatus {
        var status = WorkspaceStatus()
        status.text = text
        var entries = text.utf8.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.makeIterator()
        /// The path after `fields` space-separated fields; it may hold spaces itself.
        func pathField(_ entry: String, after fields: Int) -> String? {
            let parts = entry.split(separator: " ", maxSplits: fields, omittingEmptySubsequences: false)
            return parts.count > fields ? String(parts[fields]) : nil
        }
        while let entry = entries.next() {
            switch entry.prefix(2) {
            case "# ":
                let parts = entry.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3 else { continue }
                if parts[1] == "branch.oid", parts[2] != "(initial)" { status.head = parts[2] }
                if parts[1] == "branch.head", parts[2] != "(detached)" { status.branch = parts[2] }
            case "? ": status.untracked.append(String(entry.dropFirst(2)))
            case "1 ": if let path = pathField(entry, after: 8) { status.changed.append(path) }
            case "2 ":
                if let path = pathField(entry, after: 9) { status.changed.append(path) }
                // The name it had before follows as an entry of its own.
                _ = entries.next()
            case "u ": if let path = pathField(entry, after: 10) { status.changed.append(path) }
            default: break
            }
        }
        return status
    }
}

/// The one answer to "which commits are this agent's own", used for diffs, commit lists and
/// close warnings alike.
///
/// A commit is not the agent's own when a branch its work is meant to land on already has it:
/// the branch recorded as its base, the default branch, and the remote's copy of each. The
/// recorded base alone isn't enough. It is only what the main checkout had out when the agent
/// started, and that branch is often far behind the remote's, which Claude Code starts its
/// worktrees from: thousands of fetched commits then counted as the agent's work.
struct OwnWork: Equatable {
    struct Ref: Equatable {
        let name: String
        let commit: String
        let tree: String
        let upstream: String?
    }

    /// The branches the work is meant to land on.
    let targets: [Ref]
    /// Where the agent's own branch was pushed. Safe there, but still its work.
    let pushed: [Ref]
    /// Where the branch and its worktree were made together, so nothing before it is the agent's.
    /// Only the diff goes by this. What the worktree started with can still be the last copy (its
    /// remote branch was deleted, say), so `unlanded` leaves out only commits something else holds.
    let start: String?
    /// The commit the agent's changes are measured against. Nil before the first commit.
    let baseCommit: String?

    static func read(at path: String, place: GitPlace, head: String?, branch: String?, base: String?, git: GitRunner = runGit) -> OwnWork? {
        let base = base == "HEAD" || base?.isEmpty == true ? nil : base
        guard let refs = refs(at: path, base: base, branch: branch, git: git) else { return nil }
        let targetNames = Set(names(base: base))
        // "refs/remotes/origin/feat/x" → "feat/x"
        func remoteBranch(_ ref: Ref) -> String? {
            guard ref.name.hasPrefix("refs/remotes/") else { return nil }
            return ref.name.split(separator: "/", maxSplits: 3).last.map(String.init)
        }
        let baseUpstream = refs.first { $0.name == "refs/heads/\(base ?? "")" }?.upstream
        let ownUpstream = branch.flatMap { name in refs.first { $0.name == "refs/heads/\(name)" }?.upstream }
        let targets = refs.filter { ref in
            if let name = remoteBranch(ref) { return name == "HEAD" || targetNames.contains(name) || ref.name == baseUpstream }
            return targetNames.contains(String(ref.name.dropFirst("refs/heads/".count)))
        }
        let pushed = refs.filter { ref in ref.name == ownUpstream || (branch != nil && remoteBranch(ref) == branch) }
        let made = branch.flatMap { BranchStart.read(branch: $0, place: place) }
        let start = made.flatMap { $0.withWorktree ? $0.commit : nil }
        return OwnWork(targets: targets, pushed: pushed, start: start,
                       baseCommit: baseCommit(at: path, head: head, base: base, targets: targets.map(\.commit), start: start, git: git))
    }

    /// Commits on `head` that exist nowhere else: not on a branch they were meant to land on, not
    /// on any remote, and not there under another hash (a cherry-pick, a rebase, a squash merge).
    /// Nil when git can't tell, which must never read as "none".
    func unlanded(at path: String, head: String?, branch: String?, git: GitRunner = runGit) -> (count: Int, baseUnknown: Bool)? {
        guard let head else { return (0, false) }
        let places = targets + pushed
        if places.contains(where: { $0.commit == head }) { return (0, false) }
        let commits = Array(Set(places.map(\.commit)))
        guard let listed = git(["-C", path, "rev-list", head, "--not", "--remotes"] + commits) else { return nil }
        var onlyHere = Set(listed.split(separator: "\n"))
        guard !onlyHere.isEmpty else { return (0, false) }
        guard !places.isEmpty else {
            // Nothing to compare with. Another branch here that has it all keeps it safe.
            guard let holders = git(["-C", path, "for-each-ref", "--contains", head, "--format=%(refname)", "refs/heads"]) else { return nil }
            let elsewhere = holders.split(separator: "\n").contains { $0 != "refs/heads/\(branch ?? "")" }
            return (0, !elsewhere)
        }
        for place in Self.tips(of: places, at: path, git: git) {
            // A squash merge leaves no matching commits, but merging the branch again would change
            // nothing. That is also so when the agent has since undone what was merged, so each
            // commit is then looked at by itself.
            let merged = git(["-C", path, "merge-tree", "--write-tree", "--no-messages", place.commit, head])
            if merged?.split(separator: "\n").first.map(String.init) == place.tree {
                onlyHere = onlyHere.filter { !Self.landed(String($0), of: head, in: place.commit, at: path, git: git) }
                if onlyHere.isEmpty { return (0, false) }
                continue
            }
            // "-" marks a commit whose change is there under another hash. If git fails here,
            // the commits stay counted.
            let cherry = git(["-C", path, "cherry", place.commit, head]) ?? ""
            onlyHere.subtract(cherry.split(separator: "\n").filter { $0.hasPrefix("- ") }.map { $0.dropFirst(2) })
            if onlyHere.isEmpty { return (0, false) }
        }
        return (onlyHere.count, false)
    }

    /// Whether `place` has what the branch made of its work from `commit` on, or at least what
    /// `commit` itself did. A removal made after the squash merge is in neither.
    private static func landed(_ commit: String, of head: String, in place: String, at path: String, git: GitRunner) -> Bool {
        /// Whether going from `commit`'s parent to `end` is a change `place` already has. This older
        /// form of merge-tree takes the starting point, which --write-tree can't before git 2.40.
        /// It prints what would change; a file both sides changed is listed even if nothing would.
        func has(_ end: String) -> Bool {
            guard let changes = git(["-C", path, "merge-tree", "\(commit)^", place, end]) else { return false }
            return changes.split(separator: "\n").allSatisfy { $0 == "changed in both" || $0 == "added in both" || $0.hasPrefix("  ") }
        }
        return has(head) || has(commit)
    }

    // MARK: - Reading refs

    private static func names(base: String?) -> [String] { [base, "main", "master"].compactMap { $0 } }

    private static func refs(at path: String, base: String?, branch: String?, git: GitRunner) -> [Ref]? {
        func read(_ patterns: [String]) -> [Ref]? {
            // The name goes last: it is never empty, and runGit trims the end of what git prints.
            guard let text = git(["-C", path, "for-each-ref", "--format=%(objectname)%09%(tree)%09%(upstream)%09%(refname)"] + patterns) else { return nil }
            var refs: [Ref] = []
            for line in text.split(separator: "\n") {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                // A branch dropped here would silently change what counts as the agent's own.
                guard fields.count == 4, !fields[1].isEmpty else { return nil }
                refs.append(Ref(name: fields[3], commit: fields[0], tree: fields[1], upstream: fields[2].isEmpty ? nil : fields[2]))
            }
            return refs
        }
        let wanted = names(base: base) + [branch].compactMap { $0 }
        guard var refs = read(wanted.map { "refs/heads/\($0)" } + (["HEAD"] + wanted).map { "refs/remotes/*/\($0)" }) else { return nil }
        // An upstream by another name (local main tracking origin/trunk) takes a second look.
        let followed = ["refs/heads/\(base ?? "")", "refs/heads/\(branch ?? "")"]
        let missing = refs.filter { followed.contains($0.name) }.compactMap(\.upstream).filter { name in !refs.contains { $0.name == name } }
        if !missing.isEmpty {
            guard let more = read(missing) else { return nil }
            refs += more
        }
        return refs
    }

    // MARK: - The commit to measure from

    private static func baseCommit(at path: String, head: String?, base: String?, targets: [String], start: String?, git: GitRunner) -> String? {
        // No base: an agent in a shared checkout, whose own work is what isn't committed yet.
        guard let head, base != nil else { return head }
        /// The best common ancestors of HEAD and all of `commits` taken together.
        func nearest(_ commits: [String]) -> [String]? {
            guard !commits.isEmpty else { return nil }
            if commits.contains(head) { return [head] }
            return git(["-C", path, "merge-base", "--all", head] + commits)?.split(separator: "\n").map(String.init)
        }
        let known = Array(Set(targets)).sorted()
        // A start git has since thrown away (after a rebase) would fail the whole question.
        guard let found = start.flatMap({ nearest(known + [$0]) }) ?? nearest(known), let first = found.first else { return head }
        guard found.count > 1 else { return first }
        // Two branches were merged into this one: measure from the one that leaves the least.
        let ahead = found.prefix(5).compactMap { commit in
            git(["-C", path, "rev-list", "--count", "\(commit)..\(head)"]).flatMap { Int($0) }.map { (commit: commit, count: $0) }
        }
        return ahead.min { $0.count < $1.count }?.commit ?? first
    }

    /// `refs` without the ones another already contains: a stale local main says nothing that
    /// origin/main doesn't, and comparing against it is the slow part.
    private static func tips(of refs: [Ref], at path: String, git: GitRunner) -> [Ref] {
        var seen = Set<String>()
        let distinct = refs.filter { seen.insert($0.commit).inserted }
        guard distinct.count > 1, let independent = git(["-C", path, "merge-base", "--independent"] + distinct.map(\.commit)) else { return distinct }
        let kept = Set(independent.split(separator: "\n").map(String.init))
        return distinct.filter { kept.contains($0.commit) }
    }
}

/// How the checked-out branch began, from the first line of git's log for it. Only a line that
/// creates the branch counts: git drops old entries after 90 days, and whatever is oldest then
/// is just a point partway through the work.
struct BranchStart {
    let commit: String
    /// The worktree was made at the same commit. If not, the branch may have been made from the
    /// agent's own earlier commits, or an old branch checked out again: its past is its work.
    let withWorktree: Bool

    static func read(branch: String, place: GitPlace) -> BranchStart? {
        guard let made = creation("\(place.commonDir)/logs/refs/heads/\(branch)") else { return nil }
        return BranchStart(commit: made, withWorktree: creation("\(place.gitDir)/logs/HEAD") == made)
    }

    /// <new> from "<old> <new> <who> <when>\t<message>", when <old> is all zeros.
    private static func creation(_ log: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: log) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096),
              let line = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).first else { return nil }
        let fields = line.split(separator: " ", maxSplits: 2)
        guard fields.count == 3, fields[0].allSatisfy({ $0 == "0" }), fields[1].count >= 40 else { return nil }
        return String(fields[1])
    }
}
