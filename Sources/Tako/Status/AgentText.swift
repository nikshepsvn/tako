import Foundation

/// Human-readable lines from agent hook payloads and terminal screens.
enum AgentText {
    /// "Bash: pnpm test", "Edit: src/auth/refresh.ts", "tako: send_message". One line: what it
    /// leaves out it says ("+2 more lines"), and `RequestDetail` holds the whole.
    static func describeTool(name: String, input: [String: Any], cwd: String?) -> String {
        let label = toolLabel(name)
        guard let detail = toolSubject(name: name, input: input, cwd: cwd), !detail.isEmpty else { return label }
        let lines = detail.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return label }
        let more = lines.count - 1
        return "\(label): \(first.count > 120 ? String(first.prefix(119)) + "…" : first)"
            + (more > 0 ? " (+\(more) more line\(more == 1 ? "" : "s"))" : "")
    }

    /// "Bash", or "tako: send_message" for an MCP tool.
    static func toolLabel(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        let parts = name.split(separator: "_", omittingEmptySubsequences: true)
        return parts.count >= 3 ? "\(parts[1]): \(parts.dropFirst(2).joined(separator: "_"))" : name
    }

    /// What a tool call is about, uncut: the command, the file, the search.
    static func toolSubject(name: String, input: [String: Any], cwd: String?) -> String? {
        func path(_ key: String) -> String? {
            guard let raw = input[key] as? String else { return nil }
            if let cwd, raw.hasPrefix(cwd + "/") { return String(raw.dropFirst(cwd.count + 1)) }
            return abbreviateHome(raw)
        }
        switch name {
        case "Bash": return input["command"] as? String ?? (input["command"] as? [String])?.joined(separator: " ")
        case "Edit", "MultiEdit", "Write", "Read", "NotebookEdit": return path("file_path") ?? path("notebook_path")
        case "Grep", "Glob": return input["pattern"] as? String
        case "WebFetch": return (input["url"] as? String).flatMap { URL(string: $0)?.host }
        case "WebSearch": return input["query"] as? String
        case "Task", "Agent": return input["description"] as? String
        default: return nil
        }
    }

    private static let chromeMarkers = [
        "? for shortcuts", "shift+tab", "auto mode", "manual mode", "bypass permissions", "accept edits",
        "/effort", "ctx ", "esc to interrupt", "Tip:", "← ", "context left", "⏵⏵", "⏸",
        "needs authentication", "Claude Code v", "Claude Max", "Claude Pro", "Try \"",
    ]

    /// The last few meaningful lines of an agent's screen, skipping its input box and footer.
    static func preview(from screen: String, limit: Int = 3) -> [String] {
        var lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        // Claude draws its prompt between two ─── rules; everything below the upper rule is chrome.
        let rules = lines.indices.filter { isRule(lines[$0]) }
        if rules.count >= 2 { lines = Array(lines[..<rules[rules.count - 2]]) }
        let kept = lines.filter { line in
            guard !line.isEmpty, !isRule(line) else { return false }
            if line.hasPrefix("❯") || line.hasPrefix("›") && line.count < 3 { return false }
            if isArt(line) { return false }
            return !chromeMarkers.contains { line.contains($0) }
        }
        return Array(kept.suffix(limit)).map { $0.count > 160 ? String($0.prefix(159)) + "…" : $0 }
    }

    /// Logo art made of block elements (U+2580–259F).
    private static func isArt(_ line: String) -> Bool {
        let blocks = line.unicodeScalars.filter { (0x2580...0x259F).contains($0.value) }.count
        return blocks >= 3
    }

    private static func isRule(_ line: String) -> Bool {
        let boxChars = line.filter { "─━═╌┄-".contains($0) }.count
        return boxChars >= 20 && Double(boxChars) / Double(max(line.count, 1)) > 0.6
    }
}
