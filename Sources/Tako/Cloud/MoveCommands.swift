import Foundation

/// Which of the project's files a command in the settings runs or is given. This doesn't know what
/// programs do: a command counts as followed only when it is one plain call of a script by its full
/// name, and everything it says about the project leads to files that can be compared. For all others
/// the answer is nil, and the user is asked.
struct MoveCommands {
    /// The agent's folder, where these commands start, and the same with its links resolved.
    let folder: String
    let real: String
    /// The project's files that this Mac doesn't have like this, by path.
    let differing: Set<String>
    var home = NSHomeDirectory()

    /// They run the file that comes first after their name.
    private static let interpreters: Set = ["sh", "bash", "zsh", "node", "python", "python3", "ruby", "perl"]
    /// They run nothing and read no settings from the folder they are in.
    private static let plain: Set = ["echo", "printf", "true", "cat", "afplay", "say", "osascript", "curl", "jq"]

    struct Command {
        /// As the user is shown it.
        var text: String
        /// nil when a shell would do more with it than split it.
        var words: [String]?
        var place: String?
        var environment: [String] = []
    }

    /// The project's files behind a command, or nil when that can't be told.
    func files(of command: Command) -> [String]? {
        guard var rest = command.words?[...], let program = rest.popFirst(), !program.isEmpty else { return nil }
        guard let place = command.place.map({ full($0, in: folder) }) ?? folder else { return nil }
        var found: [String] = []
        let name = (program as NSString).lastPathComponent
        if program.contains("/"), !isTool(program) {
            guard let files = script(program, in: place) else { return nil }
            found += files
        } else if Self.interpreters.contains(name) {
            guard let first = rest.popFirst(), !first.hasPrefix("-"), let files = script(first, in: place) else { return nil }
            found += files
        } else if !Self.plain.contains(name) { return nil }
        for value in command.environment {
            guard let value = Self.expand(value, folder: folder, home: home) else { return nil }
            rest += value.split(separator: " ").map(String.init)
        }
        for word in rest {
            // "--config=path", "a:b", "x,y"
            for part in Set([word] + word.split { "=:,;".contains($0) }.map(String.init)) {
                guard let files = named(part, in: place) else { return nil }
                found += files
            }
        }
        return found
    }

    /// An installed program, which is known by its name, unlike a script of the user's own.
    private func isTool(_ program: String) -> Bool {
        guard program.hasPrefix("/"), !program.hasPrefix(home + "/.tako/") else { return false }
        return ["bin", "sbin"].contains(((program as NSString).deletingLastPathComponent as NSString).lastPathComponent)
    }

    private func full(_ word: String, in place: String) -> String? {
        guard !word.split(separator: "/").contains("..") else { return nil }
        return word.hasPrefix("/") ? word : place + "/" + word
    }

    private func script(_ word: String, in place: String) -> [String]? {
        var isFolder: ObjCBool = false
        guard let path = full(word, in: place), FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        return inProject(path)
    }

    private func named(_ word: String, in place: String) -> [String]? {
        guard !word.isEmpty else { return [] }
        var isFolder: ObjCBool = false
        guard let path = full(word, in: place) else {
            // Up and maybe back down into the project.
            return FileManager.default.fileExists(atPath: word.hasPrefix("/") ? word : place + "/" + word) ? nil : []
        }
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return [] }
        let inside = inProject(path)
        guard isFolder.boolValue else { return inside }
        return inside.contains { !Self.beneath($0, in: differing).isEmpty } ? nil : []
    }

    /// The path in the project, as it is written and as its links lead to it.
    private func inProject(_ path: String) -> [String] {
        func steps(_ path: String) -> [Substring] { path.split(separator: "/").filter { $0 != "." } }
        return [(path, folder), (path, real), (CloudTransport.realPath(path), real)].reduce(into: []) { found, pair in
            let path = steps(pair.0), root = steps(pair.1)
            guard path.starts(with: root, by: { Self.key(String($0)) == Self.key(String($1)) }) else { return }
            let name = path.dropFirst(root.count).joined(separator: "/")
            if !found.contains(name) { found.append(name) }
        }
    }

    /// This Mac's disk ignores case, and how an accent is written.
    private static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    static func beneath(_ path: String, in files: Set<String>) -> [String] {
        let start = path.isEmpty ? "" : key(path) + "/"
        return files.filter { key($0).hasPrefix(start) }
    }

    // MARK: - Reading settings

    /// The commands anywhere in a settings file, and every other text in it.
    static func read(_ settings: Any, folder: String, home: String = NSHomeDirectory()) -> (commands: [Command], texts: [String]) {
        var commands: [Command] = [], texts: [String] = []
        func shell(_ text: String) -> Command { Command(text: text, words: words(text, folder: folder, home: home)) }
        func read(_ value: Any, _ key: String) {
            if let text = value as? String {
                // apiKeyHelper, awsAuthRefresh, awsCredentialExport: https://code.claude.com/docs/en/settings
                if ["Helper", "Refresh", "Export"].contains(where: key.hasSuffix) { commands.append(shell(text)) } else { texts.append(text) }
            }
            (value as? [Any])?.forEach { read($0, key) }
            guard var object = value as? [String: Any] else { return }
            if let text = object["command"] as? String {
                var command = shell(text)
                if let list = object["args"] as? [Any] {
                    let all = [text] + list.map { $0 as? String ?? "\($0)" }, expanded = all.compactMap { expand($0, folder: folder, home: home) }
                    command.text = all.joined(separator: " ")
                    command.words = expanded.count == all.count ? expanded : nil
                }
                command.place = object["cwd"] as? String
                command.environment = ((object["env"] as? [String: Any]) ?? [:]).sorted { $0.key < $1.key }.compactMap { $0.value as? String }
                commands.append(command)
                for key in ["command", "args", "cwd", "env"] { object[key] = nil }
            }
            for (key, value) in object.sorted(by: { $0.key < $1.key }) { read(value, key) }
        }
        read(settings, "")
        return (commands, texts)
    }

    private static func variables(_ folder: String, _ home: String) -> [(String, String)] {
        [("${CLAUDE_PROJECT_DIR}", folder), ("$CLAUDE_PROJECT_DIR", folder), ("${HOME}", home), ("$HOME", home)]
    }

    /// The text with these two variables filled in. Others are the user's own and may hold a key;
    /// one that is part of a path could lead anywhere, and gives nil.
    static func expand(_ text: String, folder: String, home: String) -> String? {
        let text = variables(folder, home).reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        return text.contains("$") && text.contains("/") ? nil : text
    }

    /// The words of one plain call; nil when a shell would do anything else with it.
    static func words(_ command: String, folder: String, home: String) -> [String]? {
        var words: [String] = [], word: String?, quote: Character?
        var rest = command[...]
        while let next = rest.first {
            if next == "$", quote != "'" {
                guard let (name, value) = variables(folder, home).first(where: { rest.hasPrefix($0.0) }) else { return nil }
                rest = rest.dropFirst(name.count)
                if !name.hasSuffix("}"), let after = rest.first, after.isLetter || after.isNumber || after == "_" { return nil }
                word = (word ?? "") + value
                continue
            }
            rest = rest.dropFirst()
            if let open = quote {
                if next == open { quote = nil } else if open == "\"", "\\`".contains(next) { return nil } else { word = (word ?? "") + String(next) }
            } else if next == "\"" || next == "'" {
                quote = next
                word = word ?? ""
            } else if next == " " || next == "\t" {
                if let word { words.append(word) }
                word = nil
            } else if next == "~", word == nil {
                guard rest.isEmpty || rest.first == "/" else { return nil }
                word = home
            } else if next.isNewline || "|&;<>()`\\*?[]{}!#".contains(next) { return nil } else { word = (word ?? "") + String(next) }
        }
        guard quote == nil else { return nil }
        if let word { words.append(word) }
        return words
    }
}
