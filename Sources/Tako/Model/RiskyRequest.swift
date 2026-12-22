import Foundation

/// Requests Sumi never approves on the user's behalf. The list lives here, in one
/// place, and the app checks it: Sumi's instructions alone are not the guard.
///
/// It names what is known to be risky; it is not a list of what is safe, so ordinary tests,
/// builds, local commits and reads pass without a question.
enum RiskyRequest {
    /// Each pattern (case-insensitive) with what it means: words that follow one another before a
    /// `|`, `;`, `&` or new line. They know no quotes and no programs, so they ask too often, and a
    /// shell line's harmless text is left out first (`RiskyCommand.Net`).
    static let patterns: [(words: [String], why: String)] = [
        ([#"\brm\b"#, #"\s(-[a-z]*r|--recursive)"#], "a recursive delete"),
        ([#"\bsudo\b"#], "sudo"),
        ([#"\bgit\b"#, #"\bpush\b"#], "a git push"),
        ([#"\bgit\b"#, #"\breset\b"#, #"--hard\b"#], "git reset --hard"),
        ([#"\bgit\b"#, #"\bclean\b"#], "git clean"),
        ([#"\bchmod\b"#, #"\s(-[a-z]*r|--recursive)"#], "a recursive chmod"),
        ([#"\b(curl|wget)\b"#, #"\|\s*(sudo\s+)?(ba|z|da|k)?sh\b"#], "piping a download into a shell"),
        ([#"\bdeploy"#], "a deploy"),
        ([#"\b(npm|pnpm|yarn|cargo)\s+publish\b"#], "publishing a package"),
        ([#"\bdrop\s+(table|database|schema)\b"#], "dropping a table or database"),
        ([#"(^|[^a-z0-9_])\.env\b|secret|credential|keychain|\.ssh/|\.aws/|\.netrc\b|\bid_(rsa|ed25519)\b"#], "secrets or credentials"),
        ([#"\bkill\s+(-9|-kill|-sigkill|-s\s+kill)\b|\bkillall\b|\bpkill\b"#], "force-killing processes"),
    ]

    static let fileWriteTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    private static let shellTools: Set<String> = ["Bash", "shell", "exec_command", "local_shell"]

    private static let compiled: [(words: [NSRegularExpression], separators: CharacterSet, why: String)] = patterns.map { entry in
        (entry.words.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) },
         // A download goes through a pipe to get to its shell.
         CharacterSet(charactersIn: entry.why.hasPrefix("piping") ? ";&\n" : "|;&\n"), entry.why)
    }

    /// Why Sumi must leave this request for the user, or nil when it may approve it.
    static func reason(tool: String?, request: String, workspace: String?) -> String? {
        guard let tool else { return screenReason(request, workspace: workspace) }
        if shellTools.contains(tool) { return RiskyCommand.reason(request, workspace: workspace) }
        // A path is judged by the file it names: reading or editing docs/deploy.md deploys nothing.
        if fileWriteTools.contains(tool) { return secretFileReason(request) ?? writeReason(request, workspace: workspace) }
        if tool == "Read" { return secretFileReason(request) }
        if let why = textReason(request) { return why }
        if tool.hasPrefix("mcp__") { return mcpReason(tool, request) }
        // A patch is text about files, not commands to read.
        if tool == "apply_patch" { return patchReason(request, workspace: workspace) }
        return proseReason(request, workspace: workspace)
    }

    /// Without a tool name the request is the screen's one-liner: "Bash: gh pr merge 5".
    private static func screenReason(_ request: String, workspace: String?) -> String? {
        let label = request.range(of: #"^[A-Za-z_]+: "#, options: .regularExpression)
        let command = label.map { String(request[$0.upperBound...]) } ?? request
        let isShell = label.map { shellTools.contains(String(request[$0].dropLast(2))) } ?? false
        // Cut short, or not a command at all: its words are all there is to go by.
        let isWhole = isShell && !request.contains("…") && !request.contains("(+")
        if !isWhole, let why = textReason(request) { return why }
        return isWhole ? RiskyCommand.reason(command, workspace: workspace) : proseReason(command, workspace: workspace)
    }

    /// For text that may be no command at all, or only part of one, so a quote left open means nothing.
    private static func proseReason(_ text: String, workspace: String?) -> String? {
        RiskyCommand.reason(text, workspace: workspace).flatMap { RiskyCommand.unread.contains($0) ? nil : $0 }
    }

    /// What the words of a text nobody can parse give away.
    static func textReason(_ text: String) -> String? {
        let text = text as NSString
        return compiled.first { finds($0.words, before: $0.separators, in: text) }?.why
    }

    /// Whether the words follow one another. Each stretch between separators is read once, so a long
    /// text takes no longer than its length.
    private static func finds(_ words: [NSRegularExpression], before separators: CharacterSet, in text: NSString) -> Bool {
        let options: NSRegularExpression.MatchingOptions = [.withTransparentBounds, .withoutAnchoringBounds]
        var at = 0
        while at < text.length {
            guard let first = words.first?.firstMatch(in: text as String, options: options, range: NSRange(location: at, length: text.length - at)) else { return false }
            guard words.count > 1 else { return true }
            var from = NSMaxRange(first.range)
            let stop = text.rangeOfCharacter(from: separators, range: NSRange(location: from, length: text.length - from))
            let end = stop.location == NSNotFound ? text.length : stop.location
            let isFollowed = words.dropFirst().allSatisfy { word in
                // The spaces in a pattern may run over the end of the line.
                let range = NSRange(location: from, length: min(text.length, end + 200) - from)
                guard let next = word.firstMatch(in: text as String, options: options, range: range), next.range.location <= end else { return false }
                from = NSMaxRange(next.range)
                return from <= text.length
            }
            if isFollowed { return true }
            at = max(end, NSMaxRange(first.range))
        }
        return false
    }

    private static func secretFileReason(_ path: String) -> String? {
        RiskyCommand.Secrets.isFile(path, isPath: true) ? RiskyCommand.Secrets.why : nil
    }

    /// The whole request a permission hook asks about, not the one-line summary: the full
    /// command, the absolute path, or the tool's input.
    static func text(tool: String, input: [String: Any]) -> String {
        if let command = input["command"] as? String { return command }
        if let parts = input["command"] as? [String] { return parts.joined(separator: " ") }
        if let path = (input["file_path"] ?? input["notebook_path"]) as? String { return path }
        let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return tool + " " + String(decoding: data, as: UTF8.self)
    }

    // MARK: - File writes

    private static func writeReason(_ path: String, workspace: String?) -> String? {
        if isShellStartupFile(path) { return "a write to a shell startup file" }
        guard let workspace, path.hasPrefix("/") || path.hasPrefix("~") else { return nil }
        let file = (expandTilde(path) as NSString).standardizingPath
        let root = (expandTilde(workspace) as NSString).standardizingPath
        return file == root || file.hasPrefix(root.hasSuffix("/") ? root : root + "/") ? nil : "a write outside its workspace"
    }

    private static func patchReason(_ patch: String, workspace: String?) -> String? {
        patch.split(separator: "\n").lazy.compactMap { line -> String? in
            guard line.hasPrefix("*** "), let mark = line.range(of: " File: ") else { return nil }
            return writeReason(String(line[mark.upperBound...]), workspace: workspace)
        }.first
    }

    private static let startupFiles: Set<String> = [
        ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login",
        ".bash_logout", ".bash_aliases", ".profile", "config.fish", "zshrc", "zprofile", "zshenv", "bashrc",
    ]

    /// What every new terminal runs: a line added there outlives the agent that wrote it.
    static func isShellStartupFile(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard startupFiles.contains(name) else { return path.contains("/fish/conf.d/") || path.hasPrefix("/etc/profile") }
        // The bare names are startup files only in /etc.
        return name.hasPrefix(".") || name == "config.fish" || path.hasPrefix("/etc/")
    }

    // MARK: - MCP tools

    /// Words that make an MCP tool a read when its name starts with one, and none of `changes` follows.
    private static let reads: Set<String> = [
        "get", "list", "read", "search", "find", "fetch", "view", "show", "describe", "query", "lookup", "resolve",
        "count", "inspect", "status", "check", "browse", "explain", "summarize", "whoami", "discover", "retrieve",
    ]
    private static let changes: Set<String> = [
        "create", "update", "delete", "remove", "write", "set", "send", "post", "add", "run", "execute", "exec", "merge",
        "publish", "deploy", "upload", "apply", "insert", "drop", "move", "rename", "edit", "patch", "put", "close",
        "cancel", "pay", "buy", "order", "invite", "share", "archive", "restore", "reset", "and", "replace", "clear",
        "purge", "start", "stop", "launch", "trigger", "submit", "approve", "reply", "comment", "assign", "install",
        "enable", "disable", "grant", "revoke", "transfer", "purchase", "book", "call", "register", "subscribe", "upsert",
        "import", "sync", "sign", "kill", "terminate", "generate", "transition",
    ]

    /// Tako's own tools check what they do themselves, and its browser is the agent's to use.
    /// Any other server's tool is the user's call unless its name says it only reads.
    private static func mcpReason(_ tool: String, _ request: String) -> String? {
        let parts = tool.components(separatedBy: "__")
        let server = parts.count > 1 ? parts[1] : "", name = parts.dropFirst(2).joined(separator: "_")
        if server == "tako" { return nil }
        if server == "browser" { return name.contains("upload") ? "an upload" : nil }
        if RiskyCommand.deletesData(request) { return "deleting data from a database" }
        let words = name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1_$2", options: .regularExpression)
            .lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // Servers often put their own name or a noun first: `linear_search`, `web_search`.
        let opening = words.filter { !server.lowercased().contains($0) }.prefix(2)
        if !reads.isDisjoint(with: opening), changes.isDisjoint(with: words) { return nil }
        return "a tool that may change something (\(server): \(name))"
    }
}
