import Foundation

/// The user's own instructions for their agents, as each CLI finds them under the home folder:
/// what makes an agent on a box behave like the one on this Mac. Only text written to be read by
/// an agent: never settings, hooks, sign-ins, history or sessions, which hold tokens and paths of
/// this Mac. Claude reads ~/.claude (https://code.claude.com/docs/en/skills), Codex
/// ~/.codex/AGENTS.md, ~/.codex/prompts and ~/.agents/skills
/// (https://learn.chatgpt.com/docs/build-skills), agy ~/.gemini and ~/.agents/skills
/// (https://antigravity.google/docs/skills).
struct AgentSetup: Equatable, Sendable {
    var files: [CarryFile] = []
    var leftOut: [LeftOut] = []

    struct Limits: Sendable {
        var file = 1_000_000
        var item = 3_000_000
        var total = 8_000_000
        var count = 2000
    }

    private static let instructions = [
        ".claude/CLAUDE.md", ".codex/AGENTS.override.md", ".codex/AGENTS.md",
        ".gemini/GEMINI.md", ".gemini/AGENTS.md", ".gemini/config/GEMINI.md", ".gemini/config/AGENTS.md",
    ]
    /// Folders of Markdown files, one agent, command or prompt each.
    private static let documents = [".claude/agents", ".claude/commands", ".codex/prompts"]
    /// Folders of skills, each a folder with a SKILL.md.
    private static let skills = [
        ".claude/skills", ".agents/skills", ".codex/skills", ".gemini/config/skills", ".gemini/skills", ".gemini/antigravity-cli/skills",
    ]
    private static let skippedNames: Set<String> = [".git", ".DS_Store", "node_modules", "__pycache__", ".venv", "venv"]

    /// Blocking: reads files. The small and most important first, so a limit costs a skill at worst.
    static func collect(home: String = NSHomeDirectory(), limits: Limits = Limits()) -> AgentSetup {
        var setup = AgentSetup()
        for path in instructions { setup.add(file: path, home: home, limits: limits) }
        setup.addImports(home: home, limits: limits)
        for folder in documents {
            guard let real = setup.folder(folder, home: home) else { continue }
            for name in names(in: real) {
                let item = Item(home: home, path: folder + "/" + name, real: real + "/" + name)
                setup.add(item, limits: limits) { ($0 as NSString).pathExtension.lowercased() == "md" }
            }
        }
        for folder in skills {
            guard let real = setup.folder(folder, home: home) else { continue }
            for name in names(in: real) {
                let item = Item(home: home, path: folder + "/" + name, real: real + "/" + name)
                guard FileManager.default.fileExists(atPath: item.real + "/SKILL.md") else {
                    // Loose files beside the skills are nobody's; a link that isn't a skill is named.
                    if item.isLink { setup.leftOut.append(LeftOut(path: item.shown, why: "a link that isn't a skill's folder")) }
                    continue
                }
                setup.add(item, limits: limits) { _ in true }
            }
        }
        return setup
    }

    // MARK: - Items

    /// One file, or one skill's folder: it goes whole, or its instructions don't go at all.
    private struct Item {
        var home: String
        /// Under the home folder, here and on the box.
        var path: String
        var real: String

        var shown: String { "~/" + path }
        var isLink: Bool { AgentSetup.type(of: real) == .typeSymbolicLink }
    }

    private static func type(of path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }

    private static func names(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { !skippedNames.contains($0) }.sorted()
    }

    /// The folder itself may be a link, to a dotfiles repository for instance.
    private mutating func folder(_ path: String, home: String) -> String? {
        let full = home + "/" + path
        guard let type = Self.type(of: full) else { return nil }
        let real = CloudTransport.realPath(full)
        guard type != .typeSymbolicLink || !CarrySecrets.isCredentialPlace(real, home: home) else {
            leftOut.append(LeftOut(path: "~/" + path, why: "a link into a folder of credentials"))
            return nil
        }
        return Self.type(of: real) == .typeDirectory ? real : nil
    }

    private mutating func add(file path: String, home: String, limits: Limits) {
        add(Item(home: home, path: path, real: home + "/" + path), limits: limits) { _ in true }
    }

    private mutating func add(_ item: Item, limits: Limits, where wanted: (String) -> Bool) {
        guard let type = Self.type(of: item.real) else { return }
        var real = item.real
        if type == .typeSymbolicLink {
            real = CloudTransport.realPath(real)
            guard Self.type(of: real) != nil, Self.type(of: real) != .typeSymbolicLink else {
                return leftOut.append(LeftOut(path: item.shown, why: "a broken link"))
            }
            guard !CarrySecrets.isCredentialPlace(real, home: item.home) else {
                return leftOut.append(LeftOut(path: item.shown, why: "a link into a folder of credentials"))
            }
        }
        let isFolder = Self.type(of: real) == .typeDirectory
        var entries: [Entry] = []
        if isFolder {
            guard Self.walk(real, as: item.path, limits: limits, where: wanted, into: &entries) else {
                return leftOut.append(LeftOut(path: item.shown, why: "too big"))
            }
        } else if wanted(real) {
            entries = [Entry(full: real, path: item.path, limits: limits)]
        }
        // By their sizes, before one is read: there can be any number of skills after the last that fits.
        let size = entries.reduce(0) { $0 + $1.size }
        guard files.reduce(size, { $0 + $1.contents.count }) <= limits.total, files.count + entries.count <= limits.count else {
            return leftOut.append(LeftOut(path: item.shown, why: "no room left"))
        }
        var found: [CarryFile] = []
        var kept: [LeftOut] = []
        for entry in entries { Self.read(entry, limits: limits, into: &found, leftOut: &kept) }
        if isFolder, kept.contains(where: { $0.path == item.shown + "/SKILL.md" }) { found = [] }
        files += found
        leftOut += kept
    }

    /// A file of an item, before it is read.
    private struct Entry {
        var full: String
        /// Under the home folder, on the box.
        var path: String
        /// Why it stays, as far as its name and size tell.
        var stays: String?
        /// 0 for one that stays.
        var size = 0
        var runs = false

        init(full: String, path: String, limits: Limits) {
            (self.full, self.path) = (full, path)
            let attributes = try? FileManager.default.attributesOfItem(atPath: full)
            if attributes?[.type] as? FileAttributeType == .typeSymbolicLink { stays = "a link"; return }
            stays = CarryFile.isSafePath(path) ? CarrySecrets.name(path) : "a name Tako can't send"
            guard stays == nil else { return }
            guard let size = attributes?[.size] as? Int, size <= limits.file else { stays = "over \(LocalWork.size(limits.file))"; return }
            self.size = size
            runs = ((attributes?[.posixPermissions] as? Int) ?? 0) & 0o100 != 0
        }
    }

    /// False when the folder is over the limits. Links inside it are named, not followed: they can
    /// lead anywhere.
    private static func walk(_ folder: String, as path: String, limits: Limits, where wanted: (String) -> Bool, into entries: inout [Entry]) -> Bool {
        for name in names(in: folder) {
            let full = folder + "/" + name, inside = path + "/" + name
            switch type(of: full) {
            case .typeDirectory:
                guard walk(full, as: inside, limits: limits, where: wanted, into: &entries) else { return false }
            case .typeRegular where wanted(name), .typeSymbolicLink where wanted(name):
                entries.append(Entry(full: full, path: inside, limits: limits))
            default:
                break
            }
            guard entries.count <= limits.count, entries.reduce(0, { $0 + $1.size }) <= limits.item else { return false }
        }
        return true
    }

    private static func read(_ entry: Entry, limits: Limits, into found: inout [CarryFile], leftOut: inout [LeftOut]) {
        func leave(_ why: String) { leftOut.append(LeftOut(path: BoxText.printable("~/" + entry.path), why: why)) }
        if let why = entry.stays { return leave(why) }
        guard let contents = FileManager.default.contents(atPath: entry.full) else { return leave("can't be read") }
        // It may have grown since.
        guard contents.count <= limits.file else { return leave("over \(LocalWork.size(limits.file))") }
        if let what = CarrySecrets.added(contents) { return leave("holds \(what)") }
        if hasMacHooks(contents) { return leave("its hooks run programs of this Mac") }
        found.append(CarryFile(path: entry.path, contents: contents, mode: entry.runs ? 0o755 : 0o644))
    }

    /// Skills and agents can set hooks in their front matter; one that names a program here would
    /// fail on every tool call there.
    static func hasMacHooks(_ contents: Data) -> Bool {
        let lines = String(decoding: contents.prefix(64 * 1024), as: UTF8.self).components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return false }
        let front = lines.dropFirst().prefix { $0.trimmingCharacters(in: .whitespaces) != "---" }
        guard front.contains(where: { $0.hasPrefix("hooks:") }) else { return false }
        return front.contains { line in ["/Users/", "~/", "$HOME", "/opt/homebrew", "/Applications/", "/Library/"].contains { line.contains($0) } }
    }

    // MARK: - Imports

    /// CLAUDE.md can take in other files with `@path`. Those beside it in ~/.claude go along.
    private mutating func addImports(home: String, limits: Limits) {
        var waiting = files.filter { $0.path == ".claude/CLAUDE.md" }
        var seen: Set<String> = [".claude/CLAUDE.md"]
        while let file = waiting.popLast() {
            for name in Self.imports(in: String(decoding: file.contents, as: UTF8.self)) {
                let full = name.hasPrefix("~/") ? home + "/" + name.dropFirst(2)
                    : name.hasPrefix("/") ? name : home + "/" + (file.path as NSString).deletingLastPathComponent + "/" + name
                let plain = (full as NSString).standardizingPath
                guard FileManager.default.fileExists(atPath: plain), seen.insert(plain).inserted else { continue }
                let root = (home as NSString).standardizingPath + "/"
                guard plain.hasPrefix(root + ".claude/"), plain.hasSuffix(".md") else {
                    leftOut.append(LeftOut(path: BoxText.printable(abbreviateHome(plain)), why: "CLAUDE.md imports it from outside ~/.claude"))
                    continue
                }
                let path = String(plain.dropFirst(root.count))
                guard !files.contains(where: { $0.path == path }) else { continue }
                add(file: path, home: home, limits: limits)
                if let added = files.last, added.path == path { waiting.append(added) }
            }
        }
    }

    static func imports(in text: String) -> [String] {
        guard let pattern = try? NSRegularExpression(pattern: #"(?m)(?:^|\s)@((?:~/|/|\./)?[A-Za-z0-9._/-]+\.[A-Za-z0-9]+)"#) else { return [] }
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    // MARK: - Words

    /// Said once, the first time it happens.
    var firstNote: String {
        "Your own agent setup goes to your cloud boxes: \(files.count) file\(files.count == 1 ? "" : "s") from CLAUDE.md, AGENTS.md, GEMINI.md, "
            + "skills, agents, commands and prompts. Never your settings, hooks, sign-ins or history. "
            + "The Run menu turns this off (\(CloudSettings.setupTitle))."
    }

    var leftOutNote: String? {
        leftOut.isEmpty ? nil : "Of your agent setup, these stay on this Mac: \(LeftOut.list(leftOut))."
    }
}
