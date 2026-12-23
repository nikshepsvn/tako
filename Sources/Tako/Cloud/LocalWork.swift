import CryptoKit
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
        /// Of what is sent. Changed files are held to it by their size on disk, before one is read.
        var total = 25_000_000
        /// Changed files.
        var count = 10_000
        /// What unpushed commits may take in `.git`. Often far more than they take when sent, as
        /// every version of a file can lie there whole, so only their bundle is held to `total`.
        var stored = 100_000_000
        /// For all of it, from the first git command on.
        var seconds = 15.0
    }

    /// The time left for one look at this Mac's work. Every git command ends with it, and nothing
    /// goes on once it is over: the agent has started without the work by then.
    struct Clock: Sendable {
        private let limit: Double
        private let end: TimeInterval

        init(_ seconds: Double) { (limit, end) = (seconds, ProcessInfo.processInfo.systemUptime + seconds) }

        func left() throws -> TimeInterval {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else {
                throw Refusal(why: "checking it takes longer than \(Int(limit.rounded(.up))) seconds\(LocalWork.wayOut)", keeps: Refusals.timeKeeps)
            }
            return left
        }

        /// Nil when git fails; throws when the time is over.
        fileprivate func git(_ arguments: [String], at root: String) throws -> String? {
            let said = Git.run(arguments, at: root, timeout: min(30, try left()))
            if said == nil { _ = try left() }
            return said
        }
    }

    /// For work that is too much, not for work that holds a secret.
    fileprivate static let wayOut = " (to have it there, push it, or leave less uncommitted)"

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
        /// None of it can go, and why. `leftOut`: changes that `git status` doesn't show, so the user may
        /// not think of them.
        case refused(String, leftOut: [LeftOut] = [])
    }

    // MARK: - Reading

    /// The checkout a new agent carries on from. An agent with a worktree of its own is planned
    /// from the main checkout, but it was asked for on `base`, which may be checked out in a
    /// linked worktree: a branch is checked out in one place only.
    static func source(root: String, base: String?) -> String { (try? source(root: root, base: base, clock: Clock(60))) ?? root }

    private static func source(root: String, base: String?, clock: Clock) throws -> String {
        guard let base, try clock.git(["rev-parse", "--abbrev-ref", "HEAD"], at: root) != base,
              let list = try clock.git(["worktree", "list", "--porcelain"], at: root) else { return root }
        for block in list.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
            // Not in one that comes from a box and that the user hasn't said yes to.
            if lines.contains("branch refs/heads/" + base), let path = lines.first(where: { $0.hasPrefix("worktree ") }), !path.contains(MoveLanding.waiting) {
                return String(path.dropFirst("worktree ".count))
            }
        }
        return root
    }

    /// What a new agent planned from `root` takes along: `source`, then `pack`, in one time limit.
    static func find(root: String, base: String?, limits: Limits = Limits(), refusals: Refusals? = nil) -> Outcome {
        outcome(limits) { clock in
            try pack(try source(root: root, base: base, clock: clock), base: base, limits: limits, clock: clock, refusals: refusals)
        }
    }

    /// `base`: the branch the agent's own worktree would start from; nil when it works in the clone,
    /// on GitHub's default branch. Blocking: many git commands, and reads what it sends.
    static func pack(_ folder: String, base: String?, limits: Limits = Limits()) -> Outcome {
        outcome(limits) { clock in try pack(folder, base: base, limits: limits, clock: clock) }
    }

    private static func outcome(_ limits: Limits, _ work: (Clock) throws -> Outcome) -> Outcome {
        do { return try work(Clock(limits.seconds)) } catch let refusal as Refusal {
            return .refused(refusal.why)
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    private static func pack(_ folder: String, base: String?, limits: Limits, clock: Clock, refusals: Refusals? = nil) throws -> Outcome {
        guard let root = try clock.git(["rev-parse", "--show-toplevel"], at: folder),
              let commit = try clock.git(["rev-parse", "--verify", "HEAD^{commit}"], at: root) else {
            return .refused("this Mac's checkout has no commit yet")
        }
        for unfinished in ["MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
            if let path = try clock.git(["rev-parse", "--path-format=absolute", "--git-path", unfinished], at: root), FileManager.default.fileExists(atPath: path) {
                return .refused("a merge or rebase is in progress on this Mac")
            }
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tako-carry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("objects"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try Packer(root: root, commit: commit, scratch: scratch, limits: limits, clock: clock).pack(base: base, refusals: refusals)
    }

    fileprivate struct Refusal: Error {
        var why: String
        /// How long it holds for work that hasn't changed; nil when another look may end differently.
        var keeps: TimeInterval?
    }

    /// Work that was too much stays so until it changes: another try, or another agent in the same
    /// folder, hears it without a second look at the files.
    final class Refusals: @unchecked Sendable {
        /// A Mac that was busy may be faster later.
        fileprivate static let timeKeeps: TimeInterval = 600

        private let lock = NSLock()
        private var last: [String: (state: String, why: String, until: Date)] = [:]
        private let now: @Sendable () -> Date

        init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

        fileprivate func why(_ folder: String, in state: String) -> String? {
            lock.withLock { last[folder].flatMap { $0.state == state && now() < $0.until ? $0.why : nil } }
        }

        fileprivate func keep(_ refusal: Refusal, _ folder: String, in state: String) {
            guard let keeps = refusal.keeps else { return }
            lock.withLock { last[folder] = (state, refusal.why, now().addingTimeInterval(keeps)) }
        }
    }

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
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
        if bytes >= 1_000_000 { return String(format: bytes % 1_000_000 == 0 ? "%.0f MB" : "%.1f MB", Double(bytes) / 1_000_000) }
        return "\(max(1, bytes / 1000)) KB"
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

/// In this order: what is too much is refused by its size alone, before a file is read; then the
/// changes are staged, looked through for secrets and written out as a diff; the commits last.
private struct Packer {
    /// Files are read this much at a time.
    private static let portion = 4_000_000

    var root: String
    var commit: String
    var scratch: URL
    var limits: LocalWork.Limits
    var clock: LocalWork.Clock
    private var environment: [String: String]

    init(root: String, commit: String, scratch: URL, limits: LocalWork.Limits, clock: LocalWork.Clock) throws {
        (self.root, self.commit, self.scratch, self.limits, self.clock) = (root, commit, scratch, limits, clock)
        guard let objects = try clock.git(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: root) else {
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
        // A git that runs into the limit is stopped, with everything it started.
        let result = try autoreleasepool { try ChildProcess.run(process, input: input, capturesErrors: true, timeout: try clock.left()) }
        guard result.succeeded else {
            _ = try clock.left()
            let said = GitResult(errors: String(decoding: result.errors, as: UTF8.self), exitCode: result.exitCode, timedOut: result.timedOut).reason
            throw LocalWork.Refusal(why: "git \(arguments.first ?? "") failed: \(said)")
        }
        return result.output
    }

    private func text(_ arguments: [String], input: Data? = nil) throws -> String {
        String(decoding: try git(arguments, input: input), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func records(_ data: Data) -> [String] { data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }

    func pack(base: String?, refusals: LocalWork.Refusals?) throws -> LocalWork.Outcome {
        let name = try text(["rev-parse", "--abbrev-ref", "HEAD"])
        let unpushed = Int(try text(["rev-list", "--count", commit, "--not", "--remotes=origin"])) ?? 0
        let said = try status(), changes = try changes(in: said), seen = Set(changes.map(\.path))
        // Looked for each time, also when the answer is a remembered one: `status`, and so `state`, knows nothing of them.
        let hidden = try hidden().filter { !seen.contains($0) }.map { LeftOut(path: $0, why: "git is told to ignore changes to it") }
        let state = state(said, changes, unpushed: unpushed)
        if let why = refusals?.why(root, in: state) { return .refused(why, leftOut: hidden) }
        var work = LocalWork(branch: name == "HEAD" ? nil : name, commit: commit, tree: "", leftOut: hidden)
        do { return try pack(changes, unpushed: unpushed, base: base, into: &work) } catch let refusal as LocalWork.Refusal {
            refusals?.keep(refusal, root, in: state)
            return .refused(refusal.why, leftOut: hidden)
        }
    }

    private func pack(_ changes: [Change], unpushed: Int, base: String?, into work: inout LocalWork) throws -> LocalWork.Outcome {
        if unpushed > 0 { try checkStored(unpushed) }
        let paths = try changedPaths(changes, &work.leftOut)
        try stage(paths, into: &work)
        work.tree = try text(["write-tree"])
        work.diff = try diff(to: work.tree)
        if unpushed == 0, work.diff.isEmpty, startsThere(work.branch, base: base) { return .nothing(leftOut: work.leftOut) }
        if unpushed > 0 { try bundle(unpushed, into: &work) }
        return .work(work)
    }

    private func tooMuch(_ what: String) -> LocalWork.Refusal {
        LocalWork.Refusal(why: "\(what) over the \(LocalWork.size(limits.total)) Tako sends\(LocalWork.wayOut)", keeps: .infinity)
    }

    private func size(of file: URL) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
    }

    /// Whether the box starts the agent on this branch by itself.
    private func startsThere(_ branch: String?, base: String?) -> Bool {
        guard let branch else { return false }
        if let base { return base == branch && (try? git(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/" + branch])) != nil }
        return (try? text(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])) == "origin/" + branch
    }

    // MARK: - Uncommitted changes

    /// What `git status` says of one path.
    private struct Change {
        var path: String
        var isNew: Bool
        var isDeleted: Bool
        /// Its contents in the commit, when it is there.
        var old: String?
    }

    /// With the repository's own objects, and its own index or the one at `index`.
    private func withIndex(_ index: String?) -> Packer {
        var own = self
        own.environment["GIT_INDEX_FILE"] = index
        own.environment["GIT_OBJECT_DIRECTORY"] = nil
        own.environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = nil
        return own
    }

    /// Changed files that git was told not to look at, with `--assume-unchanged` or `--skip-worktree`, so
    /// that `status` says nothing of them. Asked in a copy of the index without those marks.
    private func hidden() throws -> [String] {
        // "H" is an ordinary file, "S" one to skip; a small letter is one assumed unchanged.
        let marked = records(try withIndex(nil).git(["ls-files", "-v", "-z"])).filter { $0.hasPrefix("S ") || $0.first?.isLowercase == true }
        guard !marked.isEmpty else { return [] }
        let paths = marked.map { String($0.dropFirst(2)) }
        let index = try withIndex(nil).text(["rev-parse", "--path-format=absolute", "--git-path", "index"]), copy = scratch.appendingPathComponent("unmarked")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: index), to: copy)
        let bare = withIndex(copy.path), list = Data(paths.flatMap { Array($0.utf8) + [0] })
        for mark in ["--no-assume-unchanged", "--no-skip-worktree"] { _ = try bare.git(["update-index", mark, "-z", "--stdin"], input: list) }
        let changed = Set(records(try bare.git(["diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all"])))
        // A sparse checkout leaves files out on purpose.
        let sparse = Set(marked.filter { $0.lowercased().hasPrefix("s ") }.map { String($0.dropFirst(2)) })
        return paths.filter { path in
            changed.contains(path) && (!sparse.contains(path) || (try? FileManager.default.attributesOfItem(atPath: (root as NSString).appendingPathComponent(path))) != nil)
        }
    }

    /// What a refusal was about: the commits, and what `git status` says, with the size and time of
    /// the files, as a file that is already in its list can change without another word from git.
    /// No more of them than are ever looked at.
    private func state(_ said: Data, _ changes: [Change], unpushed: Int) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(commit) \(unpushed) \(limits)\n".utf8))
        hash.update(data: said)
        for change in changes.prefix(limits.count) {
            var info = stat()
            guard lstat((root as NSString).appendingPathComponent(change.path), &info) == 0 else { continue }
            hash.update(data: Data("\(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec)\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The user's own index and ignore rules say what changed; only the paths are taken from it.
    private func status() throws -> Data {
        return try withIndex(nil).git(["status", "--porcelain=v2", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=none"])
    }

    private func changes(in said: Data) throws -> [Change] {
        try records(said).map { record in
            if record.hasPrefix("? ") { return Change(path: String(record.dropFirst(2)), isNew: true, isDeleted: false) }
            // "1 <XY> <sub> <3 modes> <id in HEAD> <id in the index> <path>"; "u" is a conflict, with 4
            // modes and 3 ids, the second one HEAD's.
            let isConflict = record.hasPrefix("u ")
            let fields = record.split(separator: " ", maxSplits: isConflict ? 10 : 8, omittingEmptySubsequences: false).map(String.init)
            guard isConflict || record.hasPrefix("1 "), fields.count == (isConflict ? 11 : 9), let path = fields.last else {
                throw LocalWork.Refusal(why: "git described a change in a way Tako doesn't know")
            }
            let old = fields[isConflict ? 8 : 6]
            return Change(path: path, isNew: false, isDeleted: fields[1].contains("D"), old: old.contains { $0 != "0" } ? old : nil)
        }
    }

    /// The paths to stage. Looks at names and sizes only, and no further than the limits.
    private func changedPaths(_ changes: [Change], _ leftOut: inout [LeftOut]) throws -> [String] {
        var paths: [String] = [], deleted: [String] = [], total = 0
        for change in changes {
            let path = change.path
            let attributes = try? FileManager.default.attributesOfItem(atPath: (root as NSString).appendingPathComponent(path))
            if path.hasSuffix("/") { leftOut.append(LeftOut(path: path, why: "a repository of its own")); continue }
            if attributes?[.type] as? FileAttributeType == .typeDirectory, !change.isDeleted { leftOut.append(LeftOut(path: path, why: "a submodule")); continue }
            if let attributes {
                if let why = CarrySecrets.name(path) { leftOut.append(LeftOut(path: path, why: why)); continue }
                let size = attributes[.size] as? Int ?? 0
                if size > limits.file {
                    leftOut.append(LeftOut(path: path, why: "over \(LocalWork.size(limits.file))"))
                    continue
                }
                total += size
            } else if change.isNew { continue } else if let old = change.old { deleted.append(old) }
            paths.append(path)
            guard total <= limits.total else { throw tooMuch("its changed files are") }
            guard paths.count <= limits.count else {
                throw LocalWork.Refusal(why: "it has more than the \(limits.count) changed files Tako sends\(LocalWork.wayOut)", keeps: .infinity)
            }
        }
        // A diff that deletes a file holds all of it.
        total += try objects(deleted).values.reduce(0) { $0 + $1.size }
        guard total <= limits.total else { throw tooMuch("its changed and deleted files are") }
        return paths
    }

    /// Fills the temporary index with the working tree as it is, but for what must stay here.
    private func stage(_ paths: [String], into work: inout LocalWork) throws {
        _ = try git(["read-tree", commit])
        guard !paths.isEmpty else { return }
        let list = Data(paths.flatMap { Array($0.utf8) + [0] })
        _ = try git(["update-index", "--add", "--remove", "--replace", "-z", "--stdin"], input: list)
        try unstageSecrets(into: &work)
    }

    /// Looks at what was staged rather than at the files, which may change meanwhile, and puts
    /// back GitHub's version of any that holds a secret or has grown too big.
    private func unstageSecrets(into work: inout LocalWork) throws {
        var undo = ""
        // ":<old mode> <new mode> <old id> <new id> <status>", then the path.
        let fields = records(try git(["diff-index", "--cached", "-z", "--no-renames", "--abbrev=64", commit]))
        let changes = try stride(from: 0, to: fields.count - 1, by: 2).map { index -> (info: [String], path: String) in
            let info = fields[index].dropFirst().split(separator: " ").map(String.init)
            guard info.count == 5 else { throw LocalWork.Refusal(why: "git described a change in a way Tako doesn't know") }
            return (info, fields[index + 1])
        }
        let staged = try objects(changes.map { $0.info[3] })
        var pieces: [String: [String: String]] = [:]
        try read(staged.filter { $0.value.isFile && $0.value.size <= limits.file }) { id, contents in
            let found = CarrySecrets.pieces(in: contents)
            if !found.isEmpty { pieces[id] = found }
        }
        for (info, path) in changes {
            let isNew = info[4] == "A"
            // 160000 is a submodule's commit, which is no file.
            if info[4] != "D", info[1] != "160000",
               let why = try reasonToStay(staged[info[3]], pieces: pieces[info[3]] ?? [:], old: isNew ? nil : info[2]) {
                work.leftOut.append(LeftOut(path: path, why: why))
                undo += isNew ? "0 \(String(repeating: "0", count: info[3].count))\t\(path)\0" : "\(info[0]) \(info[2])\t\(path)\0"
                continue
            }
            if isNew { work.added += 1 } else { work.changed += 1 }
        }
        if !undo.isEmpty { _ = try git(["update-index", "-z", "--index-info"], input: Data(undo.utf8)) }
    }

    private func reasonToStay(_ staged: Stored?, pieces: [String: String], old: String?) throws -> String? {
        guard let staged, staged.isFile else { return "git can't read it" }
        guard staged.size <= limits.file else { return "over \(LocalWork.size(limits.file))" }
        guard !pieces.isEmpty else { return nil }
        let known = try old.flatMap { try contents(of: $0, upTo: limits.file) }.map(CarrySecrets.pieces(in:)) ?? [:]
        return pieces.filter { known[$0.key] == nil }.values.min().map { "holds \($0)" }
    }

    private func diff(to tree: String) throws -> Data {
        let file = scratch.appendingPathComponent("changes")
        _ = try git(["diff-tree", "-r", "-p", "--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                     "--src-prefix=a/", "--dst-prefix=b/", "--output=" + file.path, commit, tree])
        guard try size(of: file) <= limits.total else { throw tooMuch("its changes are \(LocalWork.size(try size(of: file))),") }
        return try Data(contentsOf: file)
    }

    // MARK: - Commits

    private func their(_ count: Int) -> String { "its \(count) unpushed commit\(count == 1 ? " is" : "s are")" }

    /// Packing commits that hold gigabytes would take minutes; adding up what they take in `.git` doesn't.
    private func checkStored(_ count: Int) throws {
        guard let stored = Int(try text(["rev-list", "--objects", "--disk-usage", commit, "--not", "--remotes=origin"])) else {
            throw LocalWork.Refusal(why: "git couldn't say how big its unpushed commits are")
        }
        guard stored <= limits.stored else { throw tooMuch("\(their(count)) \(LocalWork.size(stored)),") }
    }

    private func bundle(_ count: Int, into work: inout LocalWork) throws {
        let file = scratch.appendingPathComponent("commits")
        _ = try git(["bundle", "create", "--quiet", file.path, "HEAD", "--not", "--remotes=origin"])
        let packed = try size(of: file)
        guard packed <= limits.total else { throw tooMuch("\(their(count)) \(LocalWork.size(packed)),") }
        let all = work.diff.count + packed
        guard all <= limits.total else { throw tooMuch("it is \(LocalWork.size(all)),") }
        // HEAD moved since it was read: the diff wouldn't fit the commits.
        guard try text(["rev-parse", "--verify", "HEAD^{commit}"]) == commit else { throw LocalWork.Refusal(why: "a commit was made just now") }
        work.needs = try text(["rev-list", "--boundary", commit, "--not", "--remotes=origin"]).split(separator: "\n")
            .filter { $0.hasPrefix("-") }.map { String($0.dropFirst()) }
        try checkCommits(needs: work.needs)
        work.bundle = try Data(contentsOf: file)
        work.commits = count
    }

    /// A commit can't travel without one of its files, so a secret in any of them keeps all here.
    private func checkCommits(needs: [String]) throws {
        var paths: [String: String] = [:]
        for line in String(decoding: try git(["rev-list", "--objects", commit, "--not", "--remotes=origin"]), as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { paths[String(parts[0])] = String(parts[1]) }
        }
        let files = try objects(Array(paths.keys)).filter { $0.value.isFile }
        for (id, file) in files {
            let path = paths[id] ?? ""
            if let why = CarrySecrets.name(path) { throw LocalWork.Refusal(why: "an unpushed commit holds \(path) (\(why))") }
            // Too big to look through is too big to send.
            guard file.size <= limits.total else { throw tooMuch("an unpushed commit holds \(path), which is \(LocalWork.size(file.size)),") }
        }
        try read(files) { id, contents in
            let found = CarrySecrets.pieces(in: contents), path = paths[id] ?? ""
            guard !found.isEmpty else { return }
            let known = try needs.compactMap { try self.contents(of: "\($0):\(path)", upTo: limits.total) }.map(CarrySecrets.pieces(in:))
            if let what = found.filter({ piece in !known.contains { $0[piece.key] != nil } }).values.min() {
                throw LocalWork.Refusal(why: "an unpushed commit holds \(what) in \(path)")
            }
        }
    }

    // MARK: - Objects

    /// What git says of an object without giving its contents.
    private struct Stored {
        var isFile: Bool
        var size: Int
    }

    /// By name as given, an id or "<commit>:<path>"; without those that aren't there.
    private func objects(_ names: [String]) throws -> [String: Stored] {
        // A name with a line break in it would be two.
        let names = Set(names).filter { $0.contains { $0 != "0" } && !$0.contains("\n") }.sorted()
        guard !names.isEmpty else { return [:] }
        let said = String(decoding: try git(["cat-file", "--batch-check=%(objecttype) %(objectsize)"], input: Data(names.map { $0 + "\n" }.joined().utf8)), as: UTF8.self)
        let lines = said.split(separator: "\n", omittingEmptySubsequences: false)
        var found: [String: Stored] = [:]
        for (name, line) in zip(names, lines) {
            // "<type> <size>", or "<name> missing".
            let parts = line.split(separator: " ")
            guard parts.count == 2, let size = Int(parts[1]) else { continue }
            found[name] = Stored(isFile: parts[0] == "blob", size: size)
        }
        return found
    }

    /// Hands over the contents of each, a portion in memory at a time.
    private func read(_ objects: [String: Stored], _ body: (String, Data) throws -> Void) throws {
        var portion: [String] = [], size = 0
        for (id, object) in objects.sorted(by: { $0.key < $1.key }) {
            if size + object.size > Self.portion, !portion.isEmpty {
                try readPortion(portion, body)
                (portion, size) = ([], 0)
            }
            portion.append(id)
            size += object.size
        }
        if !portion.isEmpty { try readPortion(portion, body) }
    }

    private func readPortion(_ ids: [String], _ body: (String, Data) throws -> Void) throws {
        let out = try git(["cat-file", "--batch=%(objectsize)"], input: Data(ids.map { $0 + "\n" }.joined().utf8))
        var rest = out[...]
        for id in ids {
            // The size, the contents and a line break.
            guard let end = rest.firstIndex(of: 10), let size = Int(String(decoding: rest[..<end], as: UTF8.self)), rest.endIndex - end > size + 1 else {
                throw LocalWork.Refusal(why: "git stopped half way through a file")
            }
            _ = try clock.left()
            try body(id, rest[(end + 1)..<(end + 1 + size)])
            rest = rest[(end + size + 2)...]
        }
    }

    /// Nil when it isn't there or is bigger than that: nothing in it counts as known then.
    private func contents(of name: String, upTo limit: Int) throws -> Data? {
        guard let object = try objects([name])[name], object.isFile, object.size <= limit else { return nil }
        return try git(["cat-file", "blob", name])
    }
}
