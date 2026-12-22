import Foundation

/// A tool call an agent may be about to ask permission for. Every call passes through here and
/// few are ever asked about, so the whole request is only laid out when someone reads it.
final class PendingToolCall {
    /// The line describing it (`AgentText.describeTool`).
    let summary: String
    private let tool: String
    private let input: [String: Any]
    private let cwd: String?
    private let workspace: String?
    private let statedReason: String?
    private(set) lazy var detail = RequestDetail(tool: tool, input: input, cwd: cwd, workspace: workspace, statedReason: statedReason)

    init(tool: String, input: [String: Any], cwd: String?, workspace: String?, statedReason: String? = nil) {
        summary = AgentText.describeTool(name: tool, input: input, cwd: cwd)
        self.tool = tool
        self.input = input
        self.cwd = cwd
        self.workspace = workspace
        self.statedReason = statedReason
    }
}

/// "1 of 2": a request's place while one agent has several waiting.
struct ApprovalPlace: Equatable {
    var index = 1
    var total = 1
    /// Nil for a request on its own, which needs no counting.
    var text: String? { total > 1 ? "\(index) of \(total)" : nil }
}

/// The whole of what an agent asks permission for, ready to show: the full command, the edit's
/// text, every argument. Whoever is about to allow it reads this, not the one-line summary, and
/// anything a view leaves out is counted so the view can say so.
struct RequestDetail: Equatable, Identifiable {
    let id = UUID()
    /// One line ("Bash: cd app (+1 more line)"), for places that only name the request.
    let summary: String
    /// Every line of the request. Never empty.
    let lines: [String]
    /// False when part of it is missing: a command not given, or a file change that says where
    /// and not what, as Codex's do.
    let isComplete: Bool
    /// Set when the agent didn't say what it asks to run or which file to change.
    let unnamed: String?
    /// What `RiskyRequest` flags it for ("a recursive delete").
    let risk: String?
    /// The lines the flag is about, when it can be placed.
    let flagged: Set<Int>

    var text: String { lines.joined(separator: "\n") }

    /// `workspace`: the agent's folder, which a write outside of counts as risky. `statedReason`:
    /// why the agent says it needs this, for one that does.
    init(tool: String, input: [String: Any], cwd: String?, workspace: String?, statedReason: String? = nil) {
        summary = AgentText.describeTool(name: tool, input: input, cwd: cwd)
        unnamed = Self.unnamed(tool: tool, input: input)
        let missing = Self.missing(tool: tool, input: input)
        isComplete = missing.isEmpty
        let asked = Self.lines(tool: tool, input: input, cwd: cwd, statesReason: statedReason != nil)
        let why = Self.isBlank(statedReason) ? [] : statedReason.map(Self.split) ?? []
        lines = asked + missing + (why.first.map { ["Reason given: " + $0] + why.dropFirst().map { "  " + $0 } } ?? [])
        risk = unnamed ?? RiskyRequest.reason(tool: tool, request: Self.guarded(tool: tool, input: input, workspace: workspace), workspace: workspace)
        // For a file tool the flag is about the path, never the text being written.
        flagged = risk == nil ? [] : RiskyRequest.fileWriteTools.contains(tool)
            ? (input["also_changes"] == nil ? [0] : []) : Self.flaggedLines(asked, tool: tool, workspace: workspace)
    }

    /// A request known only by the line describing it.
    init(summary: String) {
        self.summary = summary
        lines = Self.split(summary)
        isComplete = true
        unnamed = nil
        risk = nil
        flagged = []
    }

    // MARK: - The whole request as lines

    /// Where a file tool carries what it writes.
    private static let contentArguments: Set<String> = ["old_string", "new_string", "edits", "content", "new_source"]

    private static func isBlank(_ value: Any?) -> Bool {
        let text = value as? String ?? (value as? [String])?.joined(separator: " ")
        return text?.allSatisfy(\.isWhitespace) ?? true
    }

    /// Why a call can't be judged at all: it doesn't say what it runs or which file it changes.
    static func unnamed(tool: String, input: [String: Any]) -> String? {
        if tool == "Bash" { return isBlank(input["command"]) ? "a command it didn't show" : nil }
        if tool == "apply_patch" { return input.values.allSatisfy { isBlank($0) } ? "a file change that doesn't say which file" : nil }
        guard RiskyRequest.fileWriteTools.contains(tool) else { return nil }
        return isBlank(input["file_path"]) && isBlank(input["notebook_path"]) ? "a file change that doesn't say which file" : nil
    }

    /// What the call leaves out, said in its place.
    private static func missing(tool: String, input: [String: Any]) -> [String] {
        if tool == "Bash" { return unnamed(tool: tool, input: input) == nil ? [] : ["(the command shows only in its terminal)"] }
        guard RiskyRequest.fileWriteTools.contains(tool) else { return [] }
        return (unnamed(tool: tool, input: input) == nil ? [] : ["(which file shows only in its terminal)"])
            + (input.keys.contains { contentArguments.contains($0) } ? [] : ["(what changes shows only in its terminal)"])
    }

    private static func lines(tool: String, input: [String: Any], cwd: String?, statesReason: Bool) -> [String] {
        let label = AgentText.toolLabel(tool)
        var shown: Set<String> = statesReason ? ["description"] : []
        var body = AgentText.toolSubject(name: tool, input: input, cwd: cwd).flatMap { isBlank($0) ? nil : split($0) } ?? []
        let hasSubject = !body.isEmpty
        func change(_ edit: [String: Any]) {
            body += marked("- ", edit["old_string"]) + marked("+ ", edit["new_string"])
            if edit["replace_all"] as? Bool == true { body.append("(everywhere it appears in the file)") }
        }
        switch tool {
        case "Bash":
            // The agent's own words about the command, and how long it may run, allow nothing more.
            shown.formUnion(["command", "description", "timeout"])
        case "Edit":
            change(input)
            shown.formUnion(["file_path", "old_string", "new_string", "replace_all"])
        case "MultiEdit":
            (input["edits"] as? [[String: Any]] ?? []).forEach(change)
            shown.formUnion(["file_path", "edits"])
        case "Write":
            body += (input["content"] as? String)?.isEmpty == true ? ["(empties the file)"] : marked("+ ", input["content"])
            shown.formUnion(["file_path", "content"])
        case "NotebookEdit":
            let empties = (input["new_source"] as? String)?.isEmpty == true && input["edit_mode"] as? String != "delete"
            body += empties ? ["(empties the cell)"] : marked("+ ", input["new_source"])
            shown.formUnion(["notebook_path", "new_source"])
        case "Read":
            shown.insert("file_path")
        case "Grep", "Glob":
            shown.insert("pattern")
        case "WebSearch":
            shown.insert("query")
        case "Task", "Agent":
            shown.insert("description")
        default:
            break
        }
        // Whatever else the call carries is part of what is being allowed.
        for key in input.keys.sorted() where !shown.contains(key) { body += argument(key, input[key]) }
        guard hasSubject, let first = body.first else { return [label] + body }
        return ["\(label): \(first)"] + body.dropFirst()
    }

    private static func marked(_ mark: String, _ value: Any?) -> [String] {
        guard let text = value as? String, !text.isEmpty else { return [] }
        return split(text).map { mark + $0 }
    }

    private static func argument(_ key: String, _ value: Any?) -> [String] {
        guard let value else { return [] }
        let text: String
        if let string = value as? String {
            text = string
        } else if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
            text = String(decoding: data, as: UTF8.self)
        } else {
            text = String(describing: value)
        }
        let parts = split(text)
        return ["\(key): \(parts.first ?? "")"] + parts.dropFirst().map { "  " + $0 }
    }

    /// Lines without the blank ones at either end. Always at least one.
    private static func split(_ text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { visible(String($0)) }
        while lines.count > 1, lines[0].allSatisfy(\.isWhitespace) { lines.removeFirst() }
        while lines.count > 1, lines[lines.count - 1].allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines
    }

    /// Characters that draw nothing or reorder what is around them can make a command read as
    /// another one, so they are spelled out.
    static func visible(_ line: String) -> String {
        guard line.unicodeScalars.contains(where: { hides($0) || $0 == "\t" }) else { return line }
        var result = ""
        for scalar in line.unicodeScalars {
            if scalar == "\t" { result += "    " }
            else if hides(scalar) { result += "⟨U+" + String(format: "%04X", scalar.value) + "⟩" }
            else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    private static func hides(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar != "\t" else { return false }
        return scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format
    }

    // MARK: - What is flagged

    /// The text the risk check reads for a call. A Codex change can cover several files with one
    /// yes, and the check takes one path, so a file it objects to stands for the whole change.
    static func guarded(tool: String, input: [String: Any], workspace: String?) -> String {
        let others = input["also_changes"] as? [String] ?? []
        return others.first { RiskyRequest.reason(tool: tool, request: $0, workspace: workspace) != nil }
            ?? RiskyRequest.text(tool: tool, input: input)
    }

    /// The lines the check objects to when it reads them one at a time. Empty when the risk is
    /// only in the request as a whole.
    private static func flaggedLines(_ lines: [String], tool: String, workspace: String?) -> Set<Int> {
        let label = AgentText.toolLabel(tool) + ": "
        return Set(lines.indices.filter { index in
            let line = index == 0 && lines[0].hasPrefix(label) ? String(lines[0].dropFirst(label.count)) : lines[index]
            return RiskyRequest.reason(tool: tool, request: line, workspace: workspace) != nil
        })
    }

    // MARK: - A few lines of it

    /// The first part of the request, and how much is left out.
    struct Preview: Equatable {
        var lines: [String]
        /// Lines not shown, or shown only in part.
        var hiddenLines = 0
        var hiddenCharacters = 0
        var isWhole: Bool { hiddenLines == 0 }
    }

    /// As much as fits `rows` rows of about `columns` characters, counting wrapped lines. It is an
    /// estimate of the space, never of what is hidden: a view shows all of `lines` it gets.
    func preview(rows: Int, columns: Int) -> Preview {
        var left = max(rows, 1), result = Preview(lines: [])
        for (index, line) in lines.enumerated() {
            let needed = max(1, (line.count + columns - 1) / columns)
            if needed <= left {
                result.lines.append(line)
                left -= needed
                continue
            }
            if left > 0 {
                let kept = left * columns - 1
                result.lines.append(String(line.prefix(kept)) + "…")
                result.hiddenCharacters += line.count - kept
                left = 0
            } else {
                result.hiddenCharacters += line.count
            }
            result.hiddenLines = lines.count - index
            result.hiddenCharacters += lines[(index + 1)...].reduce(0) { $0 + $1.count }
            break
        }
        return result
    }

    /// What fits the card before it is opened, at the sidebar's usual width.
    static let cardRows = 6, cardColumns = 34
    var cardPreview: Preview { preview(rows: Self.cardRows, columns: Self.cardColumns) }

    /// The first flagged line `preview` leaves out, or cuts.
    private func hiddenFlag(_ preview: Preview) -> Int? {
        flagged.filter { $0 >= lines.count - preview.hiddenLines }.min()
    }

    /// Whether the closed card leaves out what the request is flagged for, or may: a flag that
    /// can't be placed could be about any line.
    var hidesRisk: Bool {
        guard risk != nil else { return false }
        let preview = cardPreview
        return hiddenFlag(preview) != nil || (flagged.isEmpty && !preview.isWhole)
    }

    /// The warning over a request, saying so when a flagged line isn't among those shown.
    func riskNote(_ preview: Preview) -> String? {
        guard let risk else { return nil }
        if let line = hiddenFlag(preview) { return "Careful: \(risk) on line \(line + 1), not shown yet" }
        return "Careful: \(risk)" + (flagged.isEmpty && !preview.isWhole ? ". Not all of it is shown yet" : "")
    }

    /// "Show all (12 lines)", or the length when it is one long line.
    var showAllTitle: String {
        lines.count > 1 ? "Show all (\(lines.count) lines)" : "Show all (\(text.count.formatted()) characters)"
    }

    // MARK: - All of it as one string

    /// Longer than this and a request is cut wherever it travels as text, with the cut spelled out.
    static let textLimit = 4000

    struct Excerpt: Equatable {
        var text: String
        var isWhole: Bool
    }

    /// The request as text for a reader that isn't the card: Sumi, VoiceOver, a tooltip.
    func excerpt(limit: Int = textLimit, separator: String = "\n") -> Excerpt {
        let all = lines.joined(separator: separator)
        guard all.count > limit else { return Excerpt(text: all, isWhole: true) }
        return Excerpt(text: String(all.prefix(limit)) + "… (cut here: \((all.count - limit).formatted()) more characters, readable only in Tako)", isWhole: false)
    }

    /// On one line, since a typed newline would submit the message to Sumi early.
    var forSumi: Excerpt { excerpt(separator: " ⏎ ") }
}
