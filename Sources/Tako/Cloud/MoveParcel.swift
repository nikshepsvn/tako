import Foundation

/// What of an agent leaves this Mac besides its commits and changes (LocalWork packs those): what
/// was staged, and the conversation with everything Claude keeps beside it.
struct MoveParcel: Sendable {
    var work: LocalWork
    /// Everything GitHub lacks fits in `work`; this holds "staged" and the conversation, zipped.
    var data: Data
    /// The index's id once the staged part is in place, and the transcript's hash.
    var staged: String
    /// Includes entries withheld from the upload. Used only to detect local staging races.
    var localIndex: String
    var talk: String

    /// Blocking: git, and reads the conversation. Nothing in the repository or the history changes.
    /// `root` is the account's config folder, `items` the conversation in it, its transcript last.
    static func pack(folder: String, id: String, items: [String], root: URL, database: Bool = false, limits: LocalWork.Limits = .init()) throws -> MoveParcel {
        let work = try work(folder, limits: limits)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tako-move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let inside = scratch.appendingPathComponent("x")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let index = try MoveGit.staged(folder, work: work, scratch: scratch)
        try index.diff.write(to: inside.appendingPathComponent("staged"))
        let talk: String
        if database, let item = items.last {
            let data = try MoveConversation.snapshot(root.appendingPathComponent(item))
            try data.write(to: inside.appendingPathComponent("conversation.db"))
            talk = CarryParcel.hex(data)
        } else {
            talk = try MoveTalk.collect(items, id: id, from: root, into: inside)
        }
        return MoveParcel(work: work, data: try MoveArchive.pack(inside), staged: index.tree, localIndex: index.digest, talk: talk)
    }

    /// The folder's commits and changes, or why they can't go. A move takes all of it or nothing.
    static func work(_ folder: String, limits: LocalWork.Limits = .init()) throws -> LocalWork {
        try MoveGit.refuse(folder)
        // No branch is called "", so the work always comes with its commit and tree.
        switch LocalWork.pack(folder, base: "", limits: limits) {
        case .work(let work): return work
        case .refused(let why, _): throw MoveFailure(why)
        case .nothing: throw MoveFailure("git couldn't describe the agent's folder")
        }
    }
}

enum MoveGit {
    private static let diff = ["diff-tree", "-r", "-p", "--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv",
                               "--no-color", "--src-prefix=a/", "--dst-prefix=b/"]

    static func run(_ arguments: [String], at folder: String, environment: [String: String] = [:], input: Data? = nil,
                    timeout: TimeInterval = 120, or why: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", folder, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false"] + arguments
        process.environment = ProcessInfo.processInfo.environment
            .merging(["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "GIT_LITERAL_PATHSPECS": "1"]) { $1 }.merging(environment) { $1 }
        let result = try ChildProcess.run(process, input: input, capturesErrors: true, timeout: timeout)
        guard result.succeeded else {
            let said = String(decoding: result.errors, as: UTF8.self).split(separator: "\n").last.map { ": " + BoxText.printable(String($0)) } ?? ""
            throw MoveFailure(why + said)
        }
        return result.output
    }

    static func line(_ arguments: [String], at folder: String, environment: [String: String] = [:], input: Data? = nil, or why: String) throws -> String {
        String(decoding: try run(arguments, at: folder, environment: environment, input: input, or: why), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func indexState(_ folder: String, commit: String) throws -> Data {
        try run(["diff-index", "--cached", "-z", "--no-renames", "--abbrev=64", commit], at: folder, or: "git couldn't read what is staged")
    }

    /// The staged part as a diff on top of the commit, and the index it makes. Files `work` leaves
    /// here are left out of it too, and so is one whose staged version holds a secret.
    static func staged(_ folder: String, work: LocalWork, scratch: URL) throws -> (diff: Data, tree: String, digest: String) {
        let root = try line(["rev-parse", "--show-toplevel"], at: folder, or: "git couldn't find the agent's checkout")
        let objects = try line(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: root, or: "git can't find its objects")
        let own = scratch.appendingPathComponent("objects")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let aside = ["GIT_INDEX_FILE": scratch.appendingPathComponent("index").path, "GIT_OBJECT_DIRECTORY": own.path,
                     "GIT_ALTERNATE_OBJECT_DIRECTORIES": "\"" + objects.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""]
        let why = "git couldn't read what is staged"
        let stays = Set(work.leftOut.map(\.path))
        // ":<old mode> <new mode> <old id> <new id> <status>", then the path.
        let state = try indexState(root, commit: work.commit)
        let fields = state.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var update = ""
        for index in stride(from: 0, to: fields.count - 1, by: 2) {
            let info = fields[index].dropFirst().split(separator: " ").map(String.init), path = fields[index + 1]
            guard info.count == 5, info[4] != "U" else { throw MoveFailure("a merge isn't finished in \(path)") }
            guard !stays.contains(path), info[1] != "160000", CarrySecrets.name(path) == nil else { continue }
            if info[4] != "D" {
                let new = try run(["cat-file", "blob", info[3]], at: root, or: why)
                let old = info[4] == "A" ? nil : try? run(["cat-file", "blob", info[2]], at: root, or: why)
                if CarrySecrets.added(new, since: old) != nil { continue }
            }
            update += info[4] == "D" ? "0 \(String(repeating: "0", count: work.commit.count))\t\(path)\0" : "\(info[1]) \(info[3])\t\(path)\0"
        }
        _ = try run(["read-tree", work.commit], at: root, environment: aside, or: why)
        if !update.isEmpty { _ = try run(["update-index", "-z", "--index-info"], at: root, environment: aside, input: Data(update.utf8), or: why) }
        let tree = try line(["write-tree"], at: root, environment: aside, or: why)
        return (try run(diff + [work.commit, tree], at: root, environment: aside, or: why), tree, CarryParcel.hex(state))
    }

    /// Throws when something in the folder can't go (`MoveScripts.refusals`). Blocking.
    static func refuse(_ folder: String) throws {
        let root = try line(["rev-parse", "--show-toplevel"], at: folder, or: "git couldn't find the agent's checkout")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "fail() { echo \"$*\" >&2; exit 1; }\nscratch=$(mktemp -d) || fail \"there is no room for a temporary folder\"\ntrap 'rm -rf \"$scratch\"' EXIT\n"
            + MoveScripts.refusals + "refuse\n"]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        let environment = ProcessInfo.processInfo.environment
        process.environment = environment.merging([
            "PATH": (Git.executable as NSString).deletingLastPathComponent + ":" + (environment["PATH"] ?? "") + ":/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "TAKO_SESSION": ""]) { $1 }
        let result = try ChildProcess.run(process, capturesErrors: true, timeout: 120)
        guard result.succeeded else {
            let said = String(decoding: result.errors, as: UTF8.self).split(separator: "\n").last.map(String.init)
            throw MoveFailure(BoxText.printable(said ?? "git took too long to read the agent's folder"))
        }
    }

    /// Marks the folder an agent moved out of. Git then refuses to remove it, and Tako's own
    /// clean-up leaves a lock it didn't make alone, until the user takes it off.
    static func lock(_ folder: String) {
        // Claude's own lock names a process that has just ended.
        _ = Git.run(["worktree", "unlock", folder], at: folder)
        _ = Git.run(["worktree", "lock", "--reason", "its agent moved to a cloud box; the files here are as it left them", folder], at: folder)
    }

    /// The first of "name", "name-2", "name-3" that isn't taken.
    static func fresh(_ name: String, taken: Set<String>) -> String {
        taken.contains(name) ? (2...).lazy.map { "\(name)-\($0)" }.first { !taken.contains($0) } ?? name : name
    }
}

/// A conversation as files: the transcript, and what Claude keeps beside it for that id.
enum MoveTalk {
    /// Copies `items` (paths under `root`, the transcript last) into `folder` as talk/, file-history/
    /// and tasks/. Returns the transcript's hash.
    static func collect(_ items: [String], id: String, from root: URL, into folder: URL) throws -> String {
        let fm = FileManager.default
        guard let transcript = items.last else { throw MoveFailure("its saved conversation wasn't found on this Mac") }
        try fm.createDirectory(at: folder.appendingPathComponent("talk"), withIntermediateDirectories: true)
        for item in items.dropLast() {
            let first = item.split(separator: "/").first.map(String.init) ?? ""
            let target = folder.appendingPathComponent(["file-history", "tasks"].contains(first) ? item : "talk/\(id)")
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: root.appendingPathComponent(item), to: target)
        }
        let copy = folder.appendingPathComponent("talk/\(id).jsonl")
        try fm.copyItem(at: root.appendingPathComponent(transcript), to: copy)
        return CarryParcel.hex(try Data(contentsOf: copy))
    }

    /// Puts a conversation from a box where Claude looks for one resumed in `workFolder`. The copy
    /// that stayed here when it left is kept under another name: with two, Claude may take either.
    static func place(_ folder: URL, id: String, workFolder: String, root: URL) throws -> String {
        let fm = FileManager.default
        let projects = root.appendingPathComponent("projects"), home = projects.appendingPathComponent(AgentTranscript.projectFolder(workFolder))
        let staging = folder.appendingPathComponent("home")
        let inProject = "projects/" + AgentTranscript.projectFolder(workFolder)
        try fm.createDirectory(at: staging.appendingPathComponent(inProject), withIntermediateDirectories: true)
        var items: [String] = []
        for (from, to) in [("talk/\(id)", inProject + "/" + id), ("file-history/\(id)", "file-history/\(id)"), ("tasks/\(id)", "tasks/\(id)"),
                           ("talk/\(id).jsonl", inProject + "/\(id).jsonl")] where fm.fileExists(atPath: folder.appendingPathComponent(from).path) {
            try fm.createDirectory(at: staging.appendingPathComponent(to).deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: folder.appendingPathComponent(from), to: staging.appendingPathComponent(to))
            items.append(to)
        }
        guard items.last?.hasSuffix(".jsonl") == true else { throw MoveFailure("the box didn't send the conversation") }
        if case .failure(let failure) = ConversationCopy.copy(items, from: staging, to: root) { throw MoveFailure(failure.explanation) }
        return CarryParcel.hex(try Data(contentsOf: home.appendingPathComponent("\(id).jsonl")))
    }

    /// Other copies of the transcript under `root`.
    static func others(id: String, workFolder: String, root: URL) -> [URL] {
        let projects = root.appendingPathComponent("projects"), own = AgentTranscript.projectFolder(workFolder)
        return ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []).filter { $0 != own }.sorted()
            .map { projects.appendingPathComponent($0).appendingPathComponent("\(id).jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func setAside(_ file: URL) throws {
        try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("replaced-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(4))"))
    }
}

/// A branch or stash an agent had on its box besides the branch it was on. It becomes a branch here:
/// in the list of stashes it would be the first one the user's own next `git stash pop` takes.
struct MoveExtra: Equatable, Sendable {
    var isStash: Bool
    var number: Int
    var id: String
    /// The branch's name or the stash's message, as the box has it.
    var title: String
    /// The branch here.
    var branch = ""
    /// This Mac had it in that branch already.
    var isHere = false

    static func read(_ output: String) throws -> [MoveExtra] {
        // The box's script stops at 100.
        guard ["branch", "stash"].reduce(0, { $0 + MoveScripts.answers($1, in: output).count }) <= 100 else { throw MoveFailure("the box sent more than 100 branches and stashes") }
        return try ["branch", "stash"].flatMap { kind in
            try MoveScripts.answers(kind, in: output).map { line in
                let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3, let number = Int(parts[0]), parts[1].range(of: "^[0-9a-f]{40,64}$", options: .regularExpression) != nil else {
                    throw MoveFailure("the box described a branch in a way Tako doesn't know")
                }
                return MoveExtra(isStash: kind == "stash", number: number, id: parts[1], title: parts[2])
            }
        }
    }

    /// Gives each a branch that is free here: its own name if it can have it. Blocking: asks git.
    static func placed(_ extras: [MoveExtra], root: String, agent: LaunchSpec) -> [MoveExtra] {
        guard !extras.isEmpty else { return [] }
        var names = MoveNames(root: root), stashes = 0
        // Not for the agent's own branch, which has its name from this Mac and may well be on GitHub.
        if let branch = agent.worktreeBranch { names.take(branch) }
        return extras.map { extra in
            var extra = extra
            if extra.isStash { stashes += 1 }
            if let branch = Git.run(["for-each-ref", "--count=1", "--format=%(refname:lstrip=2)", "--contains", extra.id, "refs/heads"], at: root), !branch.isEmpty {
                (extra.branch, extra.isHere) = (branch, true)
                return extra
            }
            let folder = agent.worktreeName ?? "agent"
            let name = extra.isStash ? "\(folder)-stash-\(stashes)" : MoveNames.isBranch(extra.title) ? extra.title : "\(folder)-branch-\(extra.number)"
            let flat = name.replacingOccurrences(of: "/", with: "-") + "-box"
            extra.branch = names.isFree(name) && !names.isTheirs(name) ? name : names.fresh(flat) ?? flat
            names.take(extra.branch)
            return extra
        }
    }
}

/// Which names are left for a new branch on this Mac. A box chooses names too, and git takes a branch
/// `origin/main` for GitHub's, wherever the user or Tako writes that.
struct MoveNames {
    private let root: String
    /// Branches, and first parts of names that belong to something else, in small letters.
    private var taken: Set<String>
    /// What GitHub or another remote calls its own, in small letters: `git checkout develop` makes that
    /// branch from theirs, unless there is one of the name.
    private let theirs: Set<String>

    /// Blocking: asks git.
    init(root: String) {
        self.root = root
        func lines(_ arguments: [String]) -> [String] { Git.run(arguments, at: root)?.split(separator: "\n").map(String.init) ?? [] }
        // Also for names that GitHub gets later. One that was taken off the list still has its branches.
        let remotes = lines(["remote"]) + lines(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/remotes"]).compactMap { $0.split(separator: "/").first.map(String.init) }
        theirs = Set(lines(["for-each-ref", "--format=%(refname:lstrip=3)", "refs/remotes"]).map { $0.lowercased() })
        taken = Set((lines(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads"]) + remotes + ["refs", "heads", "tags", "remotes", "stash"]).map { $0.lowercased() })
    }

    mutating func take(_ name: String) { taken.insert(name.lowercased()) }

    func isTheirs(_ name: String) -> Bool { theirs.contains(name.lowercased()) }

    static func isBranch(_ name: String) -> Bool {
        CloudTransport.isSafeRef(name) && !name.hasPrefix("-") && Git.run(["check-ref-format", "refs/heads/" + name], at: "/") != nil
    }

    func isFree(_ wanted: String) -> Bool {
        let name = wanted.lowercased()
        // "a/b" can't be beside "a", and this Mac's disk ignores case.
        guard !taken.contains(where: { $0 == name || $0.hasPrefix(name + "/") || name.hasPrefix($0 + "/") }) else { return false }
        // HEAD, FETCH_HEAD; and what may be the start of a commit's id.
        guard name.contains("/") || !name.hasSuffix("head"), name.range(of: "^[0-9a-f]{4,64}$", options: .regularExpression) == nil else { return false }
        // Whatever else git finds by it, such as a tag.
        return Self.isBranch(wanted) && Git.run(["rev-parse", "-q", "--verify", "--end-of-options", wanted], at: root) == nil
    }

    /// The first of "name", "name-2", "name-3" that is free. Nil for "origin/main", which no number helps.
    func fresh(_ name: String) -> String? { isFree(name) ? name : (2...999).lazy.map { "\(name)-\($0)" }.first(where: isFree) }
}

/// Puts what a box packed into a new worktree on a new branch here, and proves it is the same. The
/// agent's old folder and every other one stay as they are.
///
/// It is made in `aside`, and gets its place among the agents' folders only with `settle`, once the
/// user has said that its files may run here: `git status` in it is enough to run them, and Tako asks
/// that of every agent's folder, also after a crash.
struct MoveLanding: Sendable {
    var root: String
    /// Where it ends up.
    var path: String
    var branch: String
    /// By the box: the commit, the folder's id, the index's id.
    var commit: String
    var tree: String
    var staged: String
    var extras: [MoveExtra] = []
    var limits = MoveLimits()

    /// Gets from GitHub what the box's commits build on, which can bring new branches along: before any
    /// name is chosen here. `folder`: the unpacked parcel. Blocking.
    static func fetchBase(of commit: String, _ folder: URL, root: String) throws {
        let bundle = folder.appendingPathComponent("commits").path
        func has(_ id: String) -> Bool { isId(id) && Git.run(["cat-file", "-e", id + "^{commit}"], at: root) != nil }
        let needs = ((try? String(contentsOf: folder.appendingPathComponent("needs"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        guard try needs.contains(where: { !has($0) }) || (!has(commit) && !holdsHead(heads(bundle, root))) else { return }
        _ = try MoveGit.run(["fetch", "-q", "--no-tags", "origin"], at: root, or: "git couldn't fetch from GitHub")
    }

    private static func isId(_ text: String) -> Bool { text.range(of: "^[0-9a-f]{40,64}$", options: .regularExpression) != nil }

    private static func heads(_ bundle: String, _ root: String) throws -> [Substring] {
        guard FileManager.default.fileExists(atPath: bundle) else { return [] }
        return try MoveGit.line(["bundle", "list-heads", bundle], at: root, or: "git couldn't read the commits from the box").split(separator: "\n")
    }

    private static func holdsHead(_ heads: [Substring]) -> Bool { heads.contains { $0.hasSuffix(" HEAD") } }

    /// Blocking, after `fetchBase`. Undone again when anything differs. Git runs none of its programs meanwhile: they can
    /// be files that come from the box. So LFS files are pointers until `GitPrograms.filter`.
    func land(_ folder: URL) throws {
        guard [commit, tree, staged].allSatisfy(Self.isId) else {
            throw MoveFailure("the box gave no commit to compare with")
        }
        guard ![path, aside].contains(where: FileManager.default.fileExists), Git.run(["show-ref", "--verify", "refs/heads/" + branch], at: root) == nil else {
            throw MoveFailure("\(abbreviateHome(path)) or its branch is there already")
        }
        do { try fill(folder) } catch {
            guard let left = undo() else { throw error }
            throw MoveFailure("\(error). \(left)")
        }
    }

    /// Where the commits are until the branches are made.
    static func refs(_ path: String) -> String { "refs/tako/move/" + (path as NSString).lastPathComponent }
    private var refs: String { Self.refs(path) }

    /// In git's own folder, where nothing looks for an agent.
    static let waiting = "/tako-landing/"
    static func aside(_ path: String, root: String) -> String {
        (Git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: root) ?? root + "/.git") + waiting + (path as NSString).lastPathComponent
    }
    var aside: String { Self.aside(path, root: root) }

    /// Moves the folder to its place. Not with `git worktree move`, which won't when there are submodules.
    func settle() throws {
        let why = "git couldn't put the agent's folder in its place", aside = aside
        guard !FileManager.default.fileExists(atPath: path) else { throw MoveFailure("\(abbreviateHome(path)) is there already") }
        // Until git knows the new place, a clean-up by anybody would take the folder for gone.
        _ = try MoveGit.run(["worktree", "lock", aside], at: root, or: why)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: aside, toPath: path)
        _ = try MoveGit.run(["worktree", "repair", path], at: root, or: why)
        _ = try MoveGit.run(["worktree", "unlock", path], at: root, or: why)
        // Only when it is empty.
        rmdir((aside as NSString).deletingLastPathComponent)
    }
    private var ref: String { refs + "/head" }

    private func fill(_ folder: URL) throws {
        let path = aside, bundle = folder.appendingPathComponent("commits").path
        func has(_ id: String) -> Bool { Git.run(["cat-file", "-e", id + "^{commit}"], at: root) != nil }
        let new = extras.filter { !$0.isHere }
        if !has(commit) || !new.isEmpty {
            let sent = try Self.heads(bundle, root)
            let wanted = (Self.holdsHead(sent) ? ["HEAD:" + ref] : []) + new.map { extra in
                (sent.first { $0.hasPrefix(extra.id + " refs/tako/move/") && $0.hasSuffix("/\(extra.number)") }.map { String($0.dropFirst(extra.id.count + 1)) } ?? extra.id) + ":\(refs)/\(extra.number)"
            }
            if !wanted.isEmpty { _ = try MoveGit.run(["fetch", "-q", "--no-tags", bundle] + wanted, at: root, or: "git couldn't read the commits from the box") }
        }
        guard has(commit) else { throw MoveFailure("commit \(commit.prefix(8)) didn't arrive") }
        try MoveMeasure.check(commit, patches: ["changes", "staged"].map(folder.appendingPathComponent), root: root, limits)
        for extra in new {
            guard try MoveGit.line(["rev-parse", "\(refs)/\(extra.number)"], at: root, or: "\(extra.title) didn't arrive") == extra.id else { throw MoveFailure("\(extra.title) didn't arrive") }
            // The zeros: only where there is none of that name.
            _ = try MoveGit.run(["update-ref", "refs/heads/" + extra.branch, extra.id, String(repeating: "0", count: extra.id.count)], at: root, or: "git couldn't make branch \(extra.branch)")
        }
        // The files come second: git can be set up differently for this folder or branch.
        _ = try MoveGit.run(["worktree", "add", "-q", "--no-checkout", "-b", branch, path, commit], at: root, or: "git couldn't make a folder for the agent")
        let off = try GitPrograms(at: path).off
        let why = "the uncommitted changes didn't apply", isWrong = MoveFailure("what arrived isn't what the box has")
        // First beside the folder, where nothing is written out: is it what the box has, and does it fit?
        let index = try MoveGit.line(["rev-parse", "--path-format=absolute", "--git-path", "tako-index"], at: path, environment: off, or: why)
        defer { try? FileManager.default.removeItem(atPath: index) }
        let beside = off.merging(["GIT_INDEX_FILE": index]) { $1 }
        _ = try MoveGit.run(["read-tree", commit], at: path, environment: beside, or: why)
        try MoveMeasure.checkWritten(at: path, beside, root: root, limits)
        try apply(folder.appendingPathComponent("changes"), beside, at: path, or: why)
        guard try MoveGit.line(["write-tree"], at: path, environment: beside, or: why) == tree else { throw isWrong }
        try MoveMeasure.checkWritten(at: path, beside, root: root, limits)

        _ = try MoveGit.run(["reset", "-q", "--hard"], at: path, environment: off, timeout: 600, or: "git couldn't make a folder for the agent")
        _ = try MoveGit.run(["read-tree", "--reset", "-u", tree], at: path, environment: off, timeout: 600, or: why)
        try writeOutside(path, off)
        guard try MoveGit.line(["rev-parse", "HEAD"], at: path, environment: off, or: why) == commit, try MoveGit.line(["write-tree"], at: path, environment: off, or: why) == tree,
              Git.run(["diff", "--quiet", "--no-ext-diff", "--no-textconv"], at: path, environment: off, timeout: 120) != nil else { throw isWrong }
        _ = try MoveGit.run(["reset", "-q"], at: path, environment: off, or: why)
        try apply(folder.appendingPathComponent("staged"), off, at: path, or: "what was staged didn't apply")
        guard try MoveGit.line(["write-tree"], at: path, environment: off, or: why) == staged else { throw MoveFailure("what is staged isn't what the box has staged") }
        dropRefs()
    }

    /// The changed files that git leaves out as this Mac has only a part of the project (sparse checkout).
    /// They are on no branch, so the agent would lose them.
    private func writeOutside(_ path: String, _ off: [String: String]) throws {
        let why = "the uncommitted changes didn't apply"
        let missing = try MoveGit.run(["diff-tree", "-r", "-z", "--name-only", "--no-renames", "--diff-filter=d", commit, tree], at: path, environment: off, or: why)
            .split(separator: 0).filter { (try? FileManager.default.attributesOfItem(atPath: path + "/" + String(decoding: $0, as: UTF8.self))) == nil }
        guard !missing.isEmpty else { return }
        _ = try MoveGit.run(["checkout-index", "-q", "-z", "--stdin", "--ignore-skip-worktree-bits"], at: path, environment: off, input: Data(missing.joined(separator: [0])), or: why)
    }

    private func dropRefs() {
        for ref in [ref] + extras.map({ "\(refs)/\($0.number)" }) { _ = Git.run(["update-ref", "-d", ref], at: root) }
    }

    /// Whether the folder is the one this made: nothing else is on its branch.
    private func isOwn(_ place: String) -> Bool { Git.run(["symbolic-ref", "-q", "HEAD"], at: place) == "refs/heads/" + branch }

    /// To the index alone.
    private func apply(_ patch: URL, _ environment: [String: String], at path: String, or why: String) throws {
        guard let size = try FileManager.default.attributesOfItem(atPath: patch.path)[.size] as? Int, size > 0 else { return }
        _ = try MoveGit.run(["apply", "--cached", "--binary", "--whitespace=nowarn", patch.path], at: path, environment: environment, or: why)
    }

    /// Only for a folder this made, in which no agent has worked. Returns what couldn't be taken away.
    func undo() -> String? {
        let places = [aside, path].filter(isOwn)
        for place in places {
            // Git may still look for it where it was made.
            _ = Git.run(["worktree", "repair", place], at: root)
            // Twice, as it may be locked. A large one takes minutes.
            _ = Git.run(["worktree", "remove", "--force", "--force", place], at: root, timeout: 900)
        }
        rmdir((aside as NSString).deletingLastPathComponent)
        defer { dropRefs() }
        // `git worktree remove` can stop halfway, with the folder no longer git's.
        if let stays = places.first(where: FileManager.default.fileExists) {
            return "Tako couldn't take away what had arrived here: \(abbreviateHome(stays)) on branch \(branch). It is a copy, so you can delete it"
        }
        _ = Git.run(["branch", "-D", branch], at: root)
        // Each only while it is what this put there.
        for extra in extras where !extra.isHere { _ = Git.run(["update-ref", "-d", "refs/heads/" + extra.branch, extra.id], at: root) }
        return nil
    }
}
