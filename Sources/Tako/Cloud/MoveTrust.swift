import Foundation

/// An agent that comes home from a box brings files Claude loads or runs by itself, with the user's
/// rights and without asking: settings with their hooks and helper commands, MCP servers, skills, and
/// the instructions it follows. On the box they could do little harm; here they could. So before anything starts they are
/// compared with what this Mac already has, and the user decides about the rest.
///
/// It sees the files themselves and those their commands name, not what such a script calls in turn;
/// both questions on the way back say so.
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

    /// The files in `folder` that Claude would load or run and that `known` doesn't have just like
    /// this, by path, and those missing that the agent started out with: they may have held it back.
    /// An older state of the default branch counts as known too. Blocking.
    static func changed(in folder: String, known: Known) throws -> [String] {
        let why = "git couldn't compare what Claude runs by itself"
        let older = known.main.flatMap { Git.run(["merge-base", "HEAD", $0], at: folder) }
        let commits = Array(Set([known.main, known.left, older].compactMap { $0 }))
        let here = try found(in: folder, or: why)
        let before = try (known.left ?? older ?? known.main).map {
            try list(["ls-tree", "-r", "-z", "--name-only", $0], at: folder, or: why).filter(isLoaded)
        } ?? []
        let removed = before.filter { !exists(folder + "/" + $0) }.map { $0 + " (removed)" }

        // Git takes these one to a line.
        let odd = here.filter { $0.contains("\n") }
        let paths = here.subtracting(odd).sorted()
        let now = try contents(of: paths, in: folder, or: why)
        var trusted = [Set<String>](repeating: [], count: paths.count)
        for commit in commits {
            for (index, id) in try contents(of: paths, at: commit, in: folder, or: why).enumerated() {
                if let id { trusted[index].insert(id) }
            }
        }
        return (paths.indices.filter { !trusted[$0].contains(now[$0]) }.map { paths[$0] } + odd + removed).sorted()
    }

    // MARK: - Which files

    /// By its name in git. This Mac's disk ignores case, so `.Claude` is `.claude` here.
    static func isLoaded(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        return parts.contains(".claude") || parts.last == ".mcp.json" || isInstructions(path)
    }

    /// What Claude reads as its instructions, in any folder. AGENTS.md is read where there is no
    /// CLAUDE.md, so it counts either way (https://code.claude.com/docs/en/memory).
    private static func isInstructions(_ path: String) -> Bool {
        let path = "/" + path.lowercased()
        return ["claude.md", "claude.local.md", "agents.md"].contains((path as NSString).lastPathComponent) || path.contains("/.claude/rules/")
    }

    private static func found(in folder: String, or why: String) throws -> Set<String> {
        var paths = Set(try list(["ls-files", "-z", "--cached", "--others"], at: folder, or: why).filter(isLoaded).filter { exists(folder + "/" + $0) })
        // As the disk has them, whatever git calls them, and through links to other folders.
        let real = CloudTransport.realPath(folder)
        var seen: Set<String> = []
        for path in paths.union([".claude", ".mcp.json"]) {
            paths.remove(path)
            walk(path, in: folder, real: real, seen: &seen, into: &paths)
        }
        for settings in [".claude/settings.json", ".claude/settings.local.json", ".mcp.json"] {
            guard let data = FileManager.default.contents(atPath: folder + "/" + settings) else { continue }
            for name in named(in: data) {
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: folder + "/" + name, isDirectory: &isFolder), !isFolder.boolValue { paths.insert(name) }
            }
        }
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

    /// Paths in the project that the commands in a settings file name. A settings file that changed
    /// is on the list already, so this only has to read ones the user has.
    static func named(in settings: Data) -> Set<String> {
        var strings: [String] = []
        func collect(_ value: Any) {
            if let text = value as? String { strings.append(text) }
            (value as? [Any])?.forEach(collect)
            (value as? [String: Any])?.values.forEach(collect)
        }
        if var object = (try? JSONSerialization.jsonObject(with: settings)) as? [String: Any] {
            // Rules name files too, but don't run them.
            object["permissions"] = nil
            collect(object)
        } else {
            strings = [String(decoding: settings, as: UTF8.self)]
        }
        let inPath = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/@+"))
        var names: Set<String> = []
        for word in strings.flatMap({ $0.components(separatedBy: inPath.inverted) }) where !word.isEmpty {
            if ["npm", "pnpm", "yarn", "bun"].contains(word) { names.insert("package.json") }
            if word == "make" { names.insert("Makefile") }
            var path = word.hasPrefix("CLAUDE_PROJECT_DIR/") ? String(word.dropFirst("CLAUDE_PROJECT_DIR/".count)) : word
            path = path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            if !path.isEmpty, !path.split(separator: "/").contains("..") { names.insert(path) }
        }
        return names
    }

    // MARK: - Asking git

    /// Also true for a link that leads nowhere.
    private static func exists(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }

    private static func list(_ arguments: [String], at folder: String, or why: String) throws -> [String] {
        try MoveGit.run(arguments, at: folder, or: why).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Git's id for what is read at each path on the disk.
    private static func contents(of paths: [String], in folder: String, or why: String) throws -> [String] {
        var isFolder: ObjCBool = false
        let readable = paths.filter { FileManager.default.fileExists(atPath: folder + "/" + $0, isDirectory: &isFolder) && !isFolder.boolValue }
        var ids: [String: String] = [:]
        if !readable.isEmpty {
            let input = Data(readable.map { folder + "/" + $0 + "\n" }.joined().utf8)
            let said = try MoveGit.run(["hash-object", "--no-filters", "--stdin-paths"], at: folder, input: input, or: why).split(separator: 10)
            guard said.count == readable.count else { throw MoveFailure(why) }
            for (path, id) in zip(readable, said) { ids[path] = String(decoding: id, as: UTF8.self) }
        }
        return paths.map { ids[$0] ?? "unreadable" }
    }

    /// The same for each path in a commit, links followed; nil where it has no such file.
    private static func contents(of paths: [String], at commit: String, in folder: String, or why: String) throws -> [String?] {
        guard !paths.isEmpty else { return [] }
        let input = Data(paths.map { "\(commit):\($0)\n" }.joined().utf8)
        var lines = String(decoding: try MoveGit.run(["cat-file", "--batch-check", "--follow-symlinks"], at: folder, input: input, or: why), as: UTF8.self)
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
