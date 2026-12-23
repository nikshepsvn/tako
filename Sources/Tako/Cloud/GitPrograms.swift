import Foundation

/// The programs git is set up to run: filters such as Git LFS, text converters, diff and merge
/// drivers. Which files go through them is in the project's `.gitattributes`, and the programs can be
/// files of the project too, so in a folder a box has filled they are the box's.
struct GitPrograms: Sendable {
    /// What runs by itself on the project's files.
    private(set) var onFiles: [String] = []
    /// What runs when git needs an editor, a password or the like.
    private(set) var others: [String] = []
    /// The names of the filters that make files as they are put on the disk.
    private var filters: Set<String> = []
    /// For the environment of a git that is to run none of those on files.
    private(set) var off: [String: String] = [:]

    /// As set up for `folder`, by whatever file. Blocking: asks git.
    init(at folder: String) throws {
        let said = try MoveGit.run(["config", "--list", "-z"], at: folder, or: "git couldn't say which programs it runs")
        var set: [(String, String)] = []
        for entry in said.split(separator: 0) {
            let parts = String(decoding: entry, as: UTF8.self).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, !parts[1].isEmpty, let key = Key(parts[0]) else { continue }
            switch key.kind {
            case .filter:
                set += [(parts[0], ""), (key.start + ".required", "false")]
                if key.name != "clean", let driver = key.driver { filters.insert(driver) }
            case .converter, .merge: set.append((parts[0], "false"))
            // Git asks this one what has changed; MoveGit turns it off itself.
            case .monitor: if Self.isYesOrNo(parts[1]) { continue }
            case .diff: break
            case .other:
                if parts[1].hasPrefix("!") || !key.isCommandByMark { others.append(parts[1]) }
                continue
            }
            onFiles.append(parts[1])
        }
        let first = ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"].flatMap(Int.init) ?? 0
        off = set.enumerated().reduce(into: ["GIT_CONFIG_COUNT": String(first + set.count)]) { environment, entry in
            environment["GIT_CONFIG_KEY_\(first + entry.offset)"] = entry.element.0
            environment["GIT_CONFIG_VALUE_\(first + entry.offset)"] = entry.element.1
        }
    }

    private static func isYesOrNo(_ value: String) -> Bool { ["true", "false", "yes", "no", "on", "off", "1", "0"].contains(value.lowercased()) }

    private struct Key {
        enum Kind { case filter, converter, diff, merge, monitor, other }
        var kind: Kind
        var name: String
        /// "filter.lfs"
        var start: String
        /// Any text, also an empty one or one with dots at its end. Nil for "core.editor".
        var driver: String?
        /// Only a value that begins with "!" is a command.
        var isCommandByMark: Bool

        init?(_ key: String) {
            guard let opens = key.firstIndex(of: "."), let closes = key.lastIndex(of: ".") else { return nil }
            let first = String(key[..<opens]), last = String(key[key.index(after: closes)...])
            (name, start) = (last, String(key[..<closes]))
            driver = opens < closes ? String(key[key.index(after: opens)..<closes]) : nil
            isCommandByMark = ["alias", "submodule", "credential"].contains(first)
            switch (first, last) {
            case ("filter", "clean"), ("filter", "smudge"), ("filter", "process"): kind = .filter
            case ("diff", "textconv"): kind = .converter
            case ("diff", "command"), ("diff", "external"): kind = .diff
            case ("merge", "driver"): kind = .merge
            case ("core", "fsmonitor"): kind = .monitor
            case ("core", "editor"), ("core", "pager"), ("core", "sshcommand"), ("core", "askpass"), ("core", "gitproxy"), ("core", "alternaterefscommand"),
                 ("sequence", "editor"), ("interactive", "difffilter"), ("pager", _), ("gpg", _), ("alias", _), ("credential", "helper"), ("submodule", "update"),
                 ("difftool", "cmd"), ("difftool", "path"), ("mergetool", "cmd"), ("mergetool", "path"), ("trailer", "command"), ("trailer", "cmd"): kind = .other
            default: return nil
            }
        }
    }

    /// Gives the files in `folder` that go through a filter the form it makes of them; they were put
    /// there with all of them `off`. Runs the filters, so only once they may. Blocking.
    func filter(_ folder: String) throws {
        guard !filters.isEmpty else { return }
        let why = "git couldn't make the files that go through a filter"
        func list(_ arguments: [String], input: Data? = nil) throws -> [String] {
            // `filter=` in .gitattributes is an answer that is empty.
            try MoveGit.run(arguments, at: folder, environment: off, input: input, or: why)
                .split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        }
        // "100644 <id> 0<tab><path>". Links and submodules go through none.
        let files = try list(["ls-files", "-s", "-z"]).filter { $0.hasPrefix("100") }.compactMap { $0.split(separator: "\t", maxSplits: 1).last }
        guard !files.isEmpty else { return }
        // The path, "filter", its name.
        let said = try list(["check-attr", "-z", "--stdin", "filter"], input: Data(files.joined(separator: "\0").utf8))
        guard said.count == files.count * 3 else { throw MoveFailure(why) }
        // One the agent has changed stays as it is.
        let changed = Set(try list(["diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", "--no-textconv"]))
        let paths = stride(from: 0, to: said.count, by: 3).filter { filters.contains(said[$0 + 2]) && !changed.contains(said[$0]) }.map { said[$0] }
            // A sparse checkout leaves files out on purpose.
            .filter { (try? FileManager.default.attributesOfItem(atPath: folder + "/" + $0)) != nil }
        guard !paths.isEmpty else { return }
        // Git writes only what isn't there. None of these is behind a link: git has them by this path.
        for path in paths { try FileManager.default.removeItem(atPath: folder + "/" + path) }
        _ = try MoveGit.run(["checkout", "-q", "--ignore-skip-worktree-bits", "--pathspec-from-file=-", "--pathspec-file-nul"], at: folder, input: Data(paths.joined(separator: "\0").utf8), timeout: 600, or: why)
    }
}
