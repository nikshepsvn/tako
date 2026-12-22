import Foundation

/// Requests Sumi never approves on the user's behalf. The list lives here, in one
/// place, and the app checks it: Sumi's instructions alone are not the guard.
///
/// It names what is known to be risky; it is not a list of what is safe, so ordinary tests,
/// builds, local commits and reads pass without a question.
enum RiskyRequest {
    /// Each pattern (case-insensitive) with what it means. They read words, not commands, so they
    /// are for text nothing better can read: a tool's input, code, or a shell line that doesn't
    /// parse. A shell line that does is `RiskyCommand`'s.
    static let patterns: [(pattern: String, why: String)] = [
        (#"\brm\b[^|;&\n]*\s(-[a-z]*r|--recursive)"#, "a recursive delete"),
        (#"\bsudo\b"#, "sudo"),
        (#"\bgit\b[^|;&\n]*\bpush\b"#, "a git push"),
        (#"\bgit\b[^|;&\n]*\breset\b[^|;&\n]*--hard\b"#, "git reset --hard"),
        (#"\bgit\b[^|;&\n]*\bclean\b"#, "git clean"),
        (#"\bchmod\b[^|;&\n]*\s(-[a-z]*r|--recursive)"#, "a recursive chmod"),
        (#"\b(curl|wget)\b[^;&\n]*\|\s*(sudo\s+)?(ba|z|da|k)?sh\b"#, "piping a download into a shell"),
        (#"\bdeploy"#, "a deploy"),
        (#"\b(npm|pnpm|yarn|cargo)\s+publish\b"#, "publishing a package"),
        (#"\bdrop\s+(table|database|schema)\b"#, "dropping a table or database"),
        (#"(^|[^a-z0-9_])\.env\b|secret|credential|keychain|\.ssh/|\.aws/|\.netrc\b|\bid_(rsa|ed25519)\b"#, "secrets or credentials"),
        (#"\bkill\s+(-9|-kill|-sigkill|-s\s+kill)\b|\bkillall\b|\bpkill\b"#, "force-killing processes"),
    ]

    static let fileWriteTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    private static let shellTools: Set<String> = ["Bash", "shell", "exec_command", "local_shell"]

    private static let compiled: [(NSRegularExpression, String)] = patterns.compactMap { entry in
        (try? NSRegularExpression(pattern: entry.pattern, options: [.caseInsensitive])).map { ($0, entry.why) }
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
        return RiskyCommand.reason(request, workspace: workspace)
    }

    /// Without a tool name the request is the screen's one-liner: "Bash: gh pr merge 5".
    private static func screenReason(_ request: String, workspace: String?) -> String? {
        let label = request.range(of: #"^[A-Za-z_]+: "#, options: .regularExpression)
        let command = label.map { String(request[$0.upperBound...]) } ?? request
        let isShell = label.map { shellTools.contains(String(request[$0].dropLast(2))) } ?? false
        // Cut short, or not a command at all: its words are all there is to go by.
        if !isShell || request.contains("…") || request.contains("(+"), let why = textReason(request) { return why }
        return RiskyCommand.reason(command, workspace: workspace)
    }

    /// What the words of a text nobody can parse give away.
    static func textReason(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        return compiled.first { $0.0.firstMatch(in: text, range: range) != nil }?.1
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
