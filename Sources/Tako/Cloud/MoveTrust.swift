import Foundation

/// An agent that comes home from a box brings files Claude loads or runs by itself, with the user's
/// rights and without asking: settings with their hooks and helper commands, MCP servers, skills, and
/// the instructions it follows. On the box they could do little harm; here they could. So before anything starts they are
/// compared with what this Mac already has, and the user decides about the rest.
///
/// It also looks at what the user's own settings run (`MoveCommands`): a command that may lead to a
/// file the box changed is a question too. What such files load in turn it doesn't see, so one that runs
/// a file of the project, or is given one, is named as soon as any code there has changed. What skills
/// and plugins do it doesn't see either, and the question says so.
enum MoveTrust {
    /// The commits this Mac trusts such files from.
    struct Known: Sendable {
        /// GitHub's default branch as it was last fetched.
        var main: String?
        /// The one the agent left this Mac with.
        var left: String?
    }

    /// Read before the box's commits come in, since fetching moves the first. Blocking.
    static func known(root: String, left: String?) -> Known {
        let main = ["origin/HEAD", "origin/main", "origin/master"].lazy.compactMap { commit("refs/remotes/" + $0, at: root) }.first
        return Known(main: main, left: left.flatMap { commit($0, at: root) })
    }

    private static func commit(_ name: String, at root: String) -> String? {
        Git.run(["rev-parse", "-q", "--verify", "--end-of-options", name + "^{commit}"], at: root)
    }

    struct Found: Equatable, Sendable {
        /// Paths in the project.
        var files: [String] = []
        /// Commands of settings that may be the user's own, which may run files that differ.
        var commands: [String] = []
        var isEmpty: Bool { files.isEmpty && commands.isEmpty }
    }

    /// The files in `folder` that Claude or git would load or run and that `known` doesn't have just
    /// like this, those missing that the agent started out with (they may have held it back), and the
    /// commands that can't be followed. An older state of the default branch counts as known too.
    /// `account` is the config folder of the agent's account, `project` its checkout. Blocking.
    static func found(in folder: String, known: Known, project: String, account: URL) throws -> Found {
        let why = "git couldn't compare what Claude runs by itself"
        let programs = try GitPrograms(at: folder), off = programs.off
        let older = known.main.flatMap { Git.run(["merge-base", "HEAD", $0], at: folder, environment: off) }
        let commits = Array(Set([known.main, known.left, older].compactMap { $0 }))
        let differing = try differing(in: folder, from: commits, off: off, or: why)
        let place = hooksPlace(in: folder, off), hooks = place.flatMap { inside($0, folder) }
        var here = try loaded(in: folder, off, or: why)
        // Where agents that came home before work, and what a conversation brings along.
        let brought = [".claude/worktrees", ".tako/worktrees"].map { project + "/" + $0 } + ["projects", "file-history", "tasks"].map { account.appendingPathComponent($0).path }
        var settings = named(by: settings(in: folder, project: project, account: account), programs, in: folder, differing: differing, brought: brought)
        here.formUnion(settings.files)
        here.formUnion(instructions(from: here, in: folder))
        if let hooks {
            var seen: Set<String> = []
            var run: Set<String> = []
            walk(hooks, in: folder, real: CloudTransport.realPath(folder), seen: &seen, into: &run)
            here.formUnion(run)
            if !run.isEmpty, run.isDisjoint(with: differing), differing.contains(where: isCode) { settings.commands.append("git's hooks in " + hooks) }
        } else if let place, differing.contains(where: isCode) {
            // This Mac's own. What they call in the project isn't followed.
            let names = installedHooks(at: place), root = project + "/"
            if !names.isEmpty { settings.commands.append("git's hooks in \(place.hasPrefix(root) ? String(place.dropFirst(root.count)) : abbreviateHome(place)): \(names.joined(separator: ", "))") }
        }
        let before = try (known.left ?? older ?? known.main).map {
            try list(["ls-tree", "-r", "-z", "--name-only", $0], at: folder, off, or: why).filter { path in isLoaded(path) || hooks.map { path.hasPrefix($0 + "/") } == true }
        } ?? []
        let removed = before.filter { !exists(folder + "/" + $0) }.map { $0 + " (removed)" }

        let unseen = programs.onFiles.isEmpty || exists(folder + "/.lfsconfig") ? [] : hiddenLFSConfig(in: folder, commits, off)

        // Git takes these one to a line.
        let odd = here.filter { $0.contains("\n") }
        let paths = here.subtracting(odd).sorted()
        let now = try contents(of: paths, in: folder, off, or: why)
        var trusted = [Set<String>](repeating: [], count: paths.count)
        for commit in commits {
            for (index, id) in try contents(of: paths, at: commit, in: folder, off, or: why).enumerated() {
                if let id { trusted[index].insert(id) }
            }
        }
        return Found(files: (paths.indices.filter { !trusted[$0].contains(now[$0]) }.map { paths[$0] } + odd + removed + unseen).sorted(),
                     commands: settings.commands)
    }

    /// Git LFS asks the index and then the commit for its settings when the folder has none.
    private static func hiddenLFSConfig(in folder: String, _ commits: [String], _ off: [String: String]) -> [String] {
        func id(_ place: String) -> String? { Git.run(["rev-parse", "-q", "--verify", place + ":.lfsconfig"], at: folder, environment: off) }
        let known = Set(commits.compactMap(id))
        return ["", "HEAD"].compactMap(id).allSatisfy(known.contains) ? [] : [".lfsconfig" + hidden]
    }

    /// Every file that no trusted commit has like this.
    private static func differing(in folder: String, from commits: [String], off: [String: String], or why: String) throws -> Set<String> {
        var all: Set<String>?
        for commit in commits {
            let paths = Set(try list(["diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", commit], at: folder, off, or: why))
            all = all?.intersection(paths) ?? paths
        }
        return try (all ?? Set(list(["ls-files", "-z"], at: folder, off, or: why))).union(list(["ls-files", "-z", "--others"], at: folder, off, or: why))
    }

    // MARK: - Which files

    /// What can make a program run comes first, and of that what lies highest: a question may not be read
    /// to its end, and a box could name a hundred dull files before the one that counts.
    static func byRisk(_ files: [String]) -> [String] {
        files.map { (path: $0, rank: rank($0), depth: $0.split(separator: "/").count) }
            .sorted { ($0.rank, $0.depth, $0.path) < ($1.rank, $1.depth, $1.path) }.map(\.path)
    }

    private static let hidden = " (in git, not in the folder)"

    private static func rank(_ named: String) -> Int {
        let path = [" (removed)", hidden].reduce(named) { $0.hasSuffix($1) ? String($0.dropLast($1.count)) : $0 }.lowercased(), parts = path.split(separator: "/"), isClaudes = parts.contains(".claude")
        guard let name = parts.last else { return 4 }
        if name == ".mcp.json" || name == ".lfsconfig" || (isClaudes && name.hasPrefix("settings") && name.hasSuffix(".json")) { return 0 }
        // Named by a command, or one of git's hooks.
        if isCode(path) { return isClaudes && !parts.contains("hooks") ? 2 : 1 }
        return !parts.filter { ["skills", "commands", "agents"].contains($0) }.isEmpty ? 3 : 4
    }

    /// Whether a program could take a file for more than something to read. By what it surely isn't:
    /// requirements.txt and package.json are run in their way as much as a script.
    private static func isCode(_ path: String) -> Bool {
        !["md", "markdown", "rst", "adoc", "png", "jpg", "jpeg", "gif", "webp", "heic", "ico", "pdf", "csv", "mp3", "mp4", "mov", "wav", "woff", "woff2", "ttf", "otf"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    /// By its name in git. This Mac's disk ignores case, so `.Claude` is `.claude` here.
    static func isLoaded(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        return parts.contains(where: { [".claude", ".codex", ".agents", ".gemini", ".agent", ".antigravity"].contains($0) }) || parts.last == ".mcp.json" || isInstructions(path)
    }

    /// What Claude reads as its instructions, in any folder. AGENTS.md is read where there is no
    /// CLAUDE.md, so it counts either way (https://code.claude.com/docs/en/memory).
    private static func isInstructions(_ path: String) -> Bool {
        let path = "/" + path.lowercased()
        return ["claude.md", "claude.local.md", "agents.md", "agents.override.md", "gemini.md"].contains((path as NSString).lastPathComponent) || path.contains("/.claude/rules/")
    }

    private static func loaded(in folder: String, _ off: [String: String], or why: String) throws -> Set<String> {
        var paths = Set(try list(["ls-files", "-z", "--cached", "--others"], at: folder, off, or: why).filter(isLoaded).filter { exists(folder + "/" + $0) })
        // As the disk has them, whatever git calls them, and through links to other folders.
        let real = CloudTransport.realPath(folder)
        var seen: Set<String> = []
        for path in paths.union([".claude", ".mcp.json", ".agents", ".agent", ".codex", ".gemini", ".antigravity"]) {
            paths.remove(path)
            walk(path, in: folder, real: real, seen: &seen, into: &paths)
        }
        return paths
    }

    /// Where git looks for its hooks, which run at the user's next commit there: `core.hooksPath`, else
    /// `.git/hooks`, one for all of the project's folders.
    private static func hooksPlace(in folder: String, _ off: [String: String]) -> String? {
        // One line each, "local<tab>.githooks", the last one counts. "command" is Tako's own: its git runs no hooks.
        let said = Git.run(["config", "--type=path", "--show-scope", "--get-all", "core.hooksPath"], at: folder, environment: off)?.split(separator: "\n") ?? []
        guard let set = said.last(where: { !$0.hasPrefix("command\t") })?.split(separator: "\t", maxSplits: 1).last.map(String.init) else {
            return Git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: folder, environment: off).map { $0 + "/hooks" }
        }
        return set.hasPrefix("/") ? set : folder + "/" + set
    }

    /// Its path in the project, when it is there. Where the folder isn't there yet, the one above it, which
    /// is what an installer makes it from.
    private static func inside(_ place: String, _ folder: String) -> String? {
        let real = CloudTransport.realPath(folder)
        var place = place
        while !exists(place), place.count > 1 { place = (place as NSString).deletingLastPathComponent }
        place = CloudTransport.realPath(place)
        return place.hasPrefix(real + "/") ? String(place.dropFirst(real.count + 1)) : nil
    }

    /// The hooks in a folder that git would run, without those of Git LFS, which call nothing else.
    private static func installedHooks(at place: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: place)) ?? []).sorted().filter { name in
            // Git's examples end in ".sample", and no hook has a dot in its name.
            guard !name.contains("."), FileManager.default.isExecutableFile(atPath: place + "/" + name) else { return false }
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: place + "/" + name, isDirectory: &isFolder), !isFolder.boolValue else { return false }
            return FileManager.default.contents(atPath: place + "/" + name).map { !isOfLFS(String(decoding: $0, as: UTF8.self)) } ?? true
        }
    }

    /// As `git lfs install` writes them: is git-lfs there, then the call.
    private static func isOfLFS(_ hook: String) -> Bool {
        let lines = hook.split(separator: "\n").filter { !$0.hasPrefix("#") }
        return lines.last?.range(of: #"^git lfs [a-z-]+ "\$@"$"#, options: .regularExpression) != nil && lines.dropLast().allSatisfy {
            $0.range(of: #"^command -v git-lfs >/dev/null 2>&1 \|\| \{ (echo|printf) >&2( "[^"$`]*")+; exit [0-9]+; \}$"#, options: .regularExpression) != nil
        }
    }

    private static func instructions(from paths: Set<String>, in folder: String) -> Set<String> {
        var paths = paths
        // Instructions take in other files, and those take in more.
        var unread = paths.filter(isInstructions), read: Set<String> = []
        while let path = unread.popFirst() {
            guard read.insert(path).inserted, let data = FileManager.default.contents(atPath: folder + "/" + path) else { continue }
            for name in imported(in: String(decoding: data, as: UTF8.self), of: path) {
                var isFolder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: folder + "/" + name, isDirectory: &isFolder), !isFolder.boolValue else { continue }
                paths.insert(name)
                unread.insert(name)
            }
        }
        return paths
    }

    /// Paths in the project that the instructions at `path` take in, written as `@path` from their own
    /// folder. An @ that means something else names no file, or one that is looked at for nothing.
    static func imported(in text: String, of path: String) -> Set<String> {
        let folder = path.split(separator: "/").dropLast().map(String.init)
        var names: Set<String> = []
        for part in text.components(separatedBy: "@").dropFirst() {
            // A space in a path has a backslash in front.
            let word = part.replacingOccurrences(of: "\\ ", with: "\0").prefix { !$0.isWhitespace }.replacingOccurrences(of: "\0", with: " ")
            guard !word.hasPrefix("/"), !word.hasPrefix("~") else { continue }
            // The end of a sentence, a quote or a bracket may follow.
            for name in [word, String(word.reversed().drop { ".,;:!?)]}>\"'`*".contains($0) }.reversed())] {
                var place: [String]? = folder
                for step in name.split(separator: "/") where step != "." {
                    if step != ".." { place?.append(String(step)) } else if place?.popLast() == nil { place = nil }
                }
                if let place, !place.isEmpty { names.insert(place.joined(separator: "/")) }
            }
        }
        return names
    }

    private static func walk(_ path: String, in folder: String, real: String, seen: inout Set<String>, into paths: inout Set<String>) {
        let full = folder + "/" + path
        var isFolder: ObjCBool = false
        guard exists(full) else { return }
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isFolder), isFolder.boolValue else {
            paths.insert(path)
            return
        }
        let place = CloudTransport.realPath(full)
        // A link out of the project isn't followed: it is named, as something no commit has.
        guard place.hasPrefix(real + "/") else { paths.insert(path); return }
        guard seen.insert(place).inserted else { return }
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: full)) ?? []).sorted() {
            walk(path + "/" + name, in: folder, real: real, seen: &seen, into: &paths)
        }
    }

    /// What settings say, by the name the user is shown for them; nil for a file that isn't JSON.
    private static func settings(in folder: String, project: String, account: URL) -> [(name: String, contents: Any?)] {
        func read(_ path: String) -> (isThere: Bool, object: [String: Any]?) {
            guard let data = FileManager.default.contents(atPath: path) else { return (exists(path), nil) }
            return (true, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
        }
        var all: [(name: String, contents: Any?)] = []
        for (place, name) in [".claude/settings.json", ".claude/settings.local.json", ".mcp.json"].map({ (folder + "/" + $0, $0) })
            + [(account.appendingPathComponent("settings.json").path, abbreviateHome(account.path) + "/settings.json")] {
            var file = read(place)
            // Rules name files too, but don't run them.
            file.object?["permissions"] = nil
            if file.isThere { all.append((name, file.object)) }
        }
        // The default account keeps its state beside its folder (FolderTrust). Only the servers in it count.
        let state = (account.lastPathComponent == ".claude" ? account.deletingLastPathComponent() : account).appendingPathComponent(".claude.json").path
        let file = read(state)
        if let object = file.object {
            let projects = object["projects"] as? [String: Any] ?? [:]
            let servers = [object] + [project, folder].compactMap { projects[$0] as? [String: Any] }
            all.append((abbreviateHome(state), servers.compactMap { $0["mcpServers"] }))
        } else if file.isThere { all.append((abbreviateHome(state), nil)) }
        return all
    }

    /// The project's files that settings name, to be compared, and the commands that can't be followed
    /// to theirs. With nothing of the box's in the project, those do what they always did.
    private static func named(by settings: [(name: String, contents: Any?)], _ programs: GitPrograms, in folder: String, differing: Set<String>, brought: [String]) -> (files: Set<String>, commands: [String]) {
        let follow = MoveCommands(folder: folder, real: CloudTransport.realPath(folder), differing: differing,
                                  brought: brought.flatMap { [$0, CloudTransport.realPath($0)] })
        let inPath = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/@+"))
        var files: Set<String> = [], unknown: [String] = []
        let hasCode = differing.contains(where: isCode)
        /// `isOnFiles`: it runs on the project's files, wherever it is itself.
        func note(_ command: MoveCommands.Command, isOnFiles: Bool = false) {
            let found = follow.files(of: command)
            files.formUnion(found ?? [])
            // A file that differs is named itself.
            let mayLoad = found.map { hasCode && (!$0.isEmpty || isOnFiles) && !follow.areChanged($0) && !follow.onlyReads(command) } ?? true
            if mayLoad, !unknown.contains(command.text) { unknown.append(command.text) }
        }
        for text in programs.onFiles {
            let command = MoveCommands.Command(text: text, words: MoveCommands.words(text, folder: folder, home: follow.home))
            note(command, isOnFiles: !follow.isKnownFilter(command))
        }
        // Says from where Git LFS gets the files.
        if !programs.onFiles.isEmpty, exists(folder + "/.lfsconfig") { files.insert(".lfsconfig") }
        for (name, contents) in settings + [("git config", programs.onFiles + programs.others)] {
            guard let contents else {
                unknown.append(name + " (can't be read)")
                continue
            }
            let said = MoveCommands.read(contents, folder: folder)
            for command in said.commands { note(command) }
            for word in said.texts.flatMap({ $0.components(separatedBy: inPath.inverted) }) {
                let path = word.replacingOccurrences(of: "CLAUDE_PROJECT_DIR/", with: "").split(separator: "/").filter { $0 != "." }.joined(separator: "/")
                var isFolder: ObjCBool = false
                guard !path.isEmpty, !path.split(separator: "/").contains(".."), FileManager.default.fileExists(atPath: folder + "/" + path, isDirectory: &isFolder) else { continue }
                files.formUnion(isFolder.boolValue ? MoveCommands.beneath(path, in: differing).filter { exists(folder + "/" + $0) } : [path])
            }
        }
        return (files.filter { !$0.isEmpty }, differing.isEmpty ? [] : unknown)
    }

    // MARK: - Asking git
    // `off` goes with every call in a folder a box has filled: even `git write-tree` may read files
    // through a filter.

    /// Also true for a link that leads nowhere.
    private static func exists(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }

    private static func list(_ arguments: [String], at folder: String, _ off: [String: String], or why: String) throws -> [String] {
        try MoveGit.run(arguments, at: folder, environment: off, or: why).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Git's id for what is read at each path on the disk.
    private static func contents(of paths: [String], in folder: String, _ off: [String: String], or why: String) throws -> [String] {
        var isFolder: ObjCBool = false
        let readable = paths.filter { FileManager.default.fileExists(atPath: folder + "/" + $0, isDirectory: &isFolder) && !isFolder.boolValue }
        var ids: [String: String] = [:]
        if !readable.isEmpty {
            let input = Data(readable.map { folder + "/" + $0 + "\n" }.joined().utf8)
            let said = try MoveGit.run(["hash-object", "--no-filters", "--stdin-paths"], at: folder, environment: off, input: input, or: why).split(separator: 10)
            guard said.count == readable.count else { throw MoveFailure(why) }
            for (path, id) in zip(readable, said) { ids[path] = String(decoding: id, as: UTF8.self) }
        }
        return paths.map { ids[$0] ?? "unreadable" }
    }

    /// The same for each path in a commit, links followed; nil where it has no such file.
    private static func contents(of paths: [String], at commit: String, in folder: String, _ off: [String: String], or why: String) throws -> [String?] {
        guard !paths.isEmpty else { return [] }
        let input = Data(paths.map { "\(commit):\($0)\n" }.joined().utf8)
        var lines = String(decoding: try MoveGit.run(["cat-file", "--batch-check", "--follow-symlinks"], at: folder, environment: off, input: input, or: why), as: UTF8.self)
            .components(separatedBy: "\n")[...]
        return try paths.map { path in
            guard let line = lines.popFirst() else { throw MoveFailure(why) }
            if line == "\(commit):\(path) missing" { return nil }
            let words = line.split(separator: " ")
            if words.count == 3, words[1] == "blob" { return String(words[0]) }
            // "dangling", "symlink", "loop" and "notdir" are followed by the place they lead to.
            if words.count == 2 { lines = lines.dropFirst() }
            return nil
        }
    }
}

/// What an agent had on this Mac when it moved to a box, for its way back.
struct MoveLeft: Codable, Equatable {
    var commit: String
    /// As its screen showed it; nil when Tako has no name for it.
    var mode: PermissionMode?
    var talk: String?
}

extension PermissionMode {
    /// The mode an agent goes on in on this Mac. A box is there to be broken, so agents often may do
    /// anything on one; that doesn't come home. Never more than it could do here before, or than the
    /// user's own new agents can. `box` is nil when Tako can't tell.
    ///
    /// Always one that is named: without one, Claude would go back to the mode the conversation was
    /// last in, on the box (https://code.claude.com/docs/en/sessions).
    static func home(from box: PermissionMode?, left: PermissionMode?, usual: PermissionMode?) -> PermissionMode {
        var most = usual ?? .supervised
        if let left, left.allowsMore(than: most) { most = left }
        guard let box, !box.allowsMore(than: most) else { return most }
        return box
    }
}
