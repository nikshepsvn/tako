import Foundation

/// The work of this Mac's checkout that GitHub doesn't have, packed for a new cloud agent: the
/// commits as a git bundle, everything uncommitted as one binary diff on top of them.
///
/// Nothing in the repository changes: the diff is made in a temporary index, and the objects that
/// takes go to a temporary folder instead of `.git/objects`. The id of the resulting tree is the
/// proof on the other side: git computes the same id there only if every file arrived as it was.
struct LocalWork: Equatable, Sendable {
    struct Limits: Sendable {
        var file = 5_000_000
        var total = 25_000_000
    }

    var branch: String?
    var commit: String
    /// The working tree's id, without what was left out.
    var tree: String
    /// Commits the bundle builds on, which the box has or fetches from GitHub.
    var needs: [String] = []
    var bundle: Data?
    var diff = Data()
    var commits = 0
    var changed = 0
    var added = 0
    var leftOut: [LeftOut] = []

    enum Outcome: Equatable, Sendable {
        /// A box gets everything that may go from GitHub.
        case nothing(leftOut: [LeftOut])
        case work(LocalWork)
        /// None of it can go, and why.
        case refused(String)
    }

    // MARK: - Reading

    /// The checkout a new agent carries on from. An agent with a worktree of its own is planned
    /// from the main checkout, but it was asked for on `base`, which may be checked out in a
    /// linked worktree: a branch is checked out in one place only.
    static func source(root: String, base: String?) -> String {
        guard let base, Git.run(["rev-parse", "--abbrev-ref", "HEAD"], at: root) != base,
              let list = Git.run(["worktree", "list", "--porcelain"], at: root) else { return root }
        for block in list.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
            if lines.contains("branch refs/heads/" + base), let path = lines.first(where: { $0.hasPrefix("worktree ") }) {
                return String(path.dropFirst("worktree ".count))
            }
        }
        return root
    }

    /// `base`: the branch the agent's own worktree would start from; nil when it works in the clone,
    /// on GitHub's default branch. Blocking: many git commands, and reads what it sends.
    static func pack(_ folder: String, base: String?, limits: Limits = Limits()) -> Outcome {
        guard let root = Git.run(["rev-parse", "--show-toplevel"], at: folder),
              let commit = Git.run(["rev-parse", "--verify", "HEAD^{commit}"], at: root) else {
            return .refused("this Mac's checkout has no commit yet")
        }
        for unfinished in ["MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
            if let path = Git.run(["rev-parse", "--path-format=absolute", "--git-path", unfinished], at: root), FileManager.default.fileExists(atPath: path) {
                return .refused("a merge or rebase is in progress on this Mac")
            }
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tako-carry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            try FileManager.default.createDirectory(at: scratch.appendingPathComponent("objects"), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return try Packer(root: root, commit: commit, scratch: scratch, limits: limits).pack(base: base)
        } catch let refusal as Refusal {
            return .refused(refusal.why)
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    fileprivate struct Refusal: Error { var why: String }

    /// The parcel for the box: `head` names what it must end up with.
    var parcel: CarryParcel {
        var entries: [(name: String, contents: Data)] = [
            ("head", Data("\(commit)\n\(tree)\n\(branch ?? "")\n".utf8)),
            ("needs", Data(needs.map { $0 + "\n" }.joined().utf8)),
        ]
        if let bundle { entries.append(("commits", bundle)) }
        if !diff.isEmpty { entries.append(("changes", diff)) }
        return CarryParcel(kind: .work, entries: entries)
    }

    // MARK: - Words

    static func size(_ bytes: Int) -> String {
        bytes >= 1_000_000 ? String(format: bytes % 1_000_000 == 0 ? "%.0f MB" : "%.1f MB", Double(bytes) / 1_000_000) : "\(max(1, bytes / 1000)) KB"
    }

    /// For the pane, once the box has proven it has it.
    var arrivedNote: String {
        func count(_ number: Int, _ one: String) -> String? { number > 0 ? "\(number) \(one)\(number == 1 ? "" : "s")" : nil }
        let parts = [count(commits, "unpushed commit"), count(changed, "changed file"), count(added, "new file")].compactMap { $0 }
        let from = branch.map { "branch \($0)" } ?? "commit \(commit.prefix(8))"
        return parts.isEmpty ? "The agent starts from this Mac's \(from)."
            : "The agent starts from this Mac's \(from), with " + parts.joined(separator: ", ") + " that GitHub doesn't have."
    }

    var leftOutNote: String? {
        leftOut.isEmpty ? nil : "Left on this Mac, not on the box: \(LeftOut.list(leftOut))."
    }
}

private struct Packer {
    var root: String
    var commit: String
    var scratch: URL
    var limits: LocalWork.Limits
    private var environment: [String: String]

    init(root: String, commit: String, scratch: URL, limits: LocalWork.Limits) throws {
        (self.root, self.commit, self.scratch, self.limits) = (root, commit, scratch, limits)
        guard let objects = Git.run(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: root) else {
            throw LocalWork.Refusal(why: "git can't find its objects")
        }
        environment = [
            "GIT_INDEX_FILE": scratch.appendingPathComponent("index").path,
            "GIT_OBJECT_DIRECTORY": scratch.appendingPathComponent("objects").path,
            // Quoted, as git reads it, in case the path holds a colon.
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": "\"" + objects.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"",
            "GIT_LITERAL_PATHSPECS": "1", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
        ]
    }

    private func git(_ arguments: [String], input: Data? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", root, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let result = try ChildProcess.run(process, input: input, capturesErrors: true, timeout: 120)
        guard result.succeeded else {
            let said = GitResult(errors: String(decoding: result.errors, as: UTF8.self), exitCode: result.exitCode, timedOut: result.timedOut).reason
            throw LocalWork.Refusal(why: "git \(arguments.first ?? "") failed: \(said)")
        }
        return result.output
    }

    private func text(_ arguments: [String], input: Data? = nil) throws -> String {
        String(decoding: try git(arguments, input: input), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func records(_ data: Data) -> [String] { data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }

    func pack(base: String?) throws -> LocalWork.Outcome {
        let name = try text(["rev-parse", "--abbrev-ref", "HEAD"])
        var work = LocalWork(branch: name == "HEAD" ? nil : name, commit: commit, tree: "")
        let unpushed = Int(try text(["rev-list", "--count", commit, "--not", "--remotes=origin"])) ?? 0
        try stage(into: &work)
        work.tree = try text(["write-tree"])
        work.diff = try git(["diff-tree", "-r", "-p", "--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                             "--src-prefix=a/", "--dst-prefix=b/", commit, work.tree])
        if unpushed == 0, work.diff.isEmpty, startsThere(work.branch, base: base) { return .nothing(leftOut: work.leftOut) }
        if unpushed > 0 { try bundle(unpushed, into: &work) }
        let size = work.diff.count + (work.bundle?.count ?? 0)
        guard size <= limits.total else {
            throw LocalWork.Refusal(why: "it is \(LocalWork.size(size)), over the \(LocalWork.size(limits.total)) Tako sends")
        }
        return .work(work)
    }

    /// Whether the box starts the agent on this branch by itself.
    private func startsThere(_ branch: String?, base: String?) -> Bool {
        guard let branch else { return false }
        if let base { return base == branch && (try? git(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/" + branch])) != nil }
        return (try? text(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])) == "origin/" + branch
    }

    // MARK: - Uncommitted changes

    /// Fills the temporary index with the working tree as it is, but for what must stay here.
    private func stage(into work: inout LocalWork) throws {
        _ = try git(["read-tree", commit])
        // The user's own index and ignore rules say what changed; only the paths are taken from it.
        var paths: [String] = []
        for record in try status() {
            let isNew = record.hasPrefix("??"), path = String(record.dropFirst(3))
            let full = (root as NSString).appendingPathComponent(path)
            let attributes = try? FileManager.default.attributesOfItem(atPath: full)
            if path.hasSuffix("/") { work.leftOut.append(LeftOut(path: path, why: "a repository of its own")); continue }
            if attributes?[.type] as? FileAttributeType == .typeDirectory, !record.prefix(2).contains("D") { work.leftOut.append(LeftOut(path: path, why: "a submodule")); continue }
            if attributes != nil {
                if let why = CarrySecrets.name(path) { work.leftOut.append(LeftOut(path: path, why: why)); continue }
                if let size = attributes?[.size] as? Int, size > limits.file {
                    work.leftOut.append(LeftOut(path: path, why: "over \(LocalWork.size(limits.file))"))
                    continue
                }
            } else if isNew { continue }
            paths.append(path)
        }
        guard !paths.isEmpty else { return }
        let list = Data(paths.flatMap { Array($0.utf8) + [0] })
        _ = try git(["update-index", "--add", "--remove", "--replace", "-z", "--stdin"], input: list)
        try unstageSecrets(into: &work)
    }

    private func status() throws -> [String] {
        var own = self
        own.environment["GIT_INDEX_FILE"] = nil
        own.environment["GIT_OBJECT_DIRECTORY"] = nil
        own.environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = nil
        return records(try own.git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=none"]))
    }

    /// Looks at what was staged rather than at the files, which may change meanwhile, and puts
    /// back GitHub's version of any that holds a secret.
    private func unstageSecrets(into work: inout LocalWork) throws {
        var undo = ""
        // ":<old mode> <new mode> <old id> <new id> <status>", then the path.
        let fields = records(try git(["diff-index", "--cached", "-z", "--no-renames", "--abbrev=64", commit]))
        let changes = try stride(from: 0, to: fields.count - 1, by: 2).map { index -> (info: [String], path: String) in
            let info = fields[index].dropFirst().split(separator: " ").map(String.init)
            guard info.count == 5 else { throw LocalWork.Refusal(why: "git described a change in a way Tako doesn't know") }
            return (info, fields[index + 1])
        }
        let blobs = try blobs(changes.flatMap { [$0.info[2], $0.info[3]] })
        for (info, path) in changes {
            let isNew = info[4] == "A"
            if info[4] != "D", let contents = blobs[info[3]], let what = CarrySecrets.added(contents, since: blobs[info[2]]) {
                work.leftOut.append(LeftOut(path: path, why: "holds \(what)"))
                undo += isNew ? "0 \(String(repeating: "0", count: info[3].count))\t\(path)\0" : "\(info[0]) \(info[2])\t\(path)\0"
                continue
            }
            if isNew { work.added += 1 } else { work.changed += 1 }
        }
        if !undo.isEmpty { _ = try git(["update-index", "-z", "--index-info"], input: Data(undo.utf8)) }
    }

    // MARK: - Commits

    private func bundle(_ count: Int, into work: inout LocalWork) throws {
        let file = scratch.appendingPathComponent("commits")
        _ = try git(["bundle", "create", "--quiet", file.path, "HEAD", "--not", "--remotes=origin"])
        let data = try Data(contentsOf: file)
        guard data.count <= limits.total else {
            throw LocalWork.Refusal(why: "its \(count) unpushed commit\(count == 1 ? " is" : "s are") \(LocalWork.size(data.count)), "
                + "over the \(LocalWork.size(limits.total)) Tako sends")
        }
        // HEAD moved since it was read: the diff wouldn't fit the commits.
        guard try text(["rev-parse", "--verify", "HEAD^{commit}"]) == commit else { throw LocalWork.Refusal(why: "a commit was made just now") }
        work.needs = try text(["rev-list", "--boundary", commit, "--not", "--remotes=origin"]).split(separator: "\n")
            .filter { $0.hasPrefix("-") }.map { String($0.dropFirst()) }
        try checkCommits(needs: work.needs)
        work.bundle = data
        work.commits = count
    }

    /// A commit can't travel without one of its files, so a secret in any of them keeps all here.
    private func checkCommits(needs: [String]) throws {
        var paths: [String: String] = [:]
        for line in String(decoding: try git(["rev-list", "--objects", commit, "--not", "--remotes=origin"]), as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { paths[String(parts[0])] = String(parts[1]) }
        }
        for (id, contents) in try blobs(paths.keys.sorted()) {
            let path = paths[id] ?? ""
            if let why = CarrySecrets.name(path) { throw LocalWork.Refusal(why: "an unpushed commit holds \(path) (\(why))") }
            let found = CarrySecrets.pieces(in: contents)
            guard !found.isEmpty else { continue }
            let known = needs.compactMap { try? git(["cat-file", "blob", "\($0):\(path)"]) }.map(CarrySecrets.pieces(in:))
            if let what = found.filter({ piece in !known.contains { $0[piece.key] != nil } }).values.min() {
                throw LocalWork.Refusal(why: "an unpushed commit holds \(what) in \(path)")
            }
        }
    }

    /// The contents of those ids that are files, in one git process.
    private func blobs(_ ids: [String]) throws -> [String: Data] {
        let ids = Set(ids).filter { $0.contains { $0 != "0" } }
        guard !ids.isEmpty else { return [:] }
        let out = try git(["cat-file", "--batch"], input: Data(ids.map { $0 + "\n" }.joined().utf8))
        var found: [String: Data] = [:]
        var rest = out[...]
        while let end = rest.firstIndex(of: 10) {
            // "<id> <type> <size>", the contents and a line break; "<id> missing" has neither.
            let head = String(decoding: rest[..<end], as: UTF8.self).split(separator: " ").map(String.init)
            rest = rest[(end + 1)...]
            guard head.count == 3, let size = Int(head[2]) else { continue }
            guard rest.count > size else { throw LocalWork.Refusal(why: "git stopped half way through a file") }
            if head[1] == "blob" { found[head[0]] = Data(rest.prefix(size)) }
            rest = rest.dropFirst(size + 1)
        }
        return found
    }
}
