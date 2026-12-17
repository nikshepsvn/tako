import Foundation

/// Antigravity CLI (`agy`) hook payloads, turned into the Claude-shaped events Tako's hook
/// handling already reads (`hook_event_name`, `session_id`, `tool_name`, `tool_input`, …), so agy
/// rides the same path as Claude and Codex instead of a parallel one. Runs in `ht hook agy`.
///
/// agy sends camelCase JSON (`conversationId`, `toolCall`, `lastUserInput`) and fires
/// PreInvocation before every model call, not once per prompt; only the turn's first
/// (`invocationNum` 0) is the prompt. Verified on agy 1.5.32.
enum AgyHooks {
    /// What every agy hook prints. agy parses hook output strictly and treats empty output as an
    /// error (logged, then ignored); an empty object changes nothing. PreToolUse gets it too:
    /// agy's "allow" grants nothing (its own permission check still runs), so Tako never decides
    /// there and approvals are answered on agy's own card.
    static let reply = "{}"

    /// The Claude-shaped event for one agy payload, or nil when it says nothing Tako uses (a
    /// follow-up model call, PostInvocation, a subagent starting or stopping).
    /// `lastReply` reads the agent's last message from the transcript at the given path.
    static func translate(_ json: [String: Any], lastReply: (String) -> String? = AgyHooks.readLastReply) -> [String: Any]? {
        guard let event = json["hookEventName"] as? String else { return nil }
        let conversation = json["conversationId"] as? String
        let root = json["rootConversationId"] as? String ?? conversation
        // A subagent reports under its own conversation; only its tool calls are of interest.
        let subagent = conversation != nil && conversation != root ? conversation : nil
        var out: [String: Any] = [:]
        out["session_id"] = root
        out["cwd"] = json["cwd"]
        out["transcript_path"] = json["transcriptPath"]
        if let subagent { out["agent_id"] = subagent }
        switch event {
        case "SessionStart":
            guard subagent == nil else { return nil }
            out["hook_event_name"] = "SessionStart"
        case "PreInvocation":
            guard subagent == nil, (json["invocationNum"] as? Int ?? 0) == 0 else { return nil }
            out["hook_event_name"] = "UserPromptSubmit"
            out["prompt"] = json["lastUserInput"]
        case "PreToolUse", "PostToolUse":
            return toolEvent(event, json, into: out)
        case "Stop":
            guard subagent == nil else { return nil }
            return stopEvent(json, into: out, lastReply: lastReply)
        default:
            return nil
        }
        return out
    }

    private static func toolEvent(_ event: String, _ json: [String: Any], into base: [String: Any]) -> [String: Any] {
        var out = base
        let call = json["toolCall"] as? [String: Any] ?? [:]
        let (name, input) = claudeTool(name: call["name"] as? String ?? "tool", args: call["args"] as? [String: Any] ?? [:])
        out["tool_name"] = name
        out["tool_input"] = input
        out["tool_use_id"] = call["id"]
        guard event == "PostToolUse" else {
            out["hook_event_name"] = "PreToolUse"
            return out
        }
        let error = (json["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        out["hook_event_name"] = error == nil ? "PostToolUse" : "PostToolUseFailure"
        out["tool_response"] = json["result"] as? String ?? ""
        if let error { out["error"] = error }
        return out
    }

    private static func stopEvent(_ json: [String: Any], into base: [String: Any], lastReply: (String) -> String?) -> [String: Any] {
        var out = base
        let reason = json["terminationReason"] as? String ?? "NO_TOOL_CALL"
        switch reason {
        case "USER_CANCELED":
            // Esc mid-turn: Codex's name for it, which the reducer takes as idle.
            out["hook_event_name"] = "Interrupt"
        case "ERROR", "MAX_TOKEN_BUDGET_EXCEEDED":
            out["hook_event_name"] = "StopFailure"
            let detail = (json["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            out["error_details"] = detail ?? reason.lowercased().replacingOccurrences(of: "_", with: " ")
        default:
            out["hook_event_name"] = "Stop"
            if let path = json["transcriptPath"] as? String, let reply = lastReply(path) { out["last_assistant_message"] = reply }
        }
        return out
    }

    /// agy's tool names and arguments as Tako describes Claude's ("Bash: npm test",
    /// "Edit: src/app.ts"), so cards, timelines and test evidence read the same. Tools without a
    /// Claude counterpart keep their own name and arguments.
    static func claudeTool(name: String, args: [String: Any]) -> (name: String, input: [String: Any]) {
        func string(_ keys: String...) -> String? { keys.lazy.compactMap { args[$0] as? String }.first }
        switch name {
        case "run_command":
            var input: [String: Any] = ["command": string("CommandLine") ?? ""]
            if let cwd = string("Cwd") { input["cwd"] = cwd }
            return ("Bash", input)
        case "read_file", "view_file":
            return ("Read", ["file_path": string("AbsolutePath", "Path", "TargetFile", "FilePath") ?? ""])
        case "write_to_file":
            return ("Write", ["file_path": string("TargetFile", "AbsolutePath", "Path") ?? ""])
        case "replace_file_content", "multi_replace_file_content", "edit_file":
            return ("Edit", ["file_path": string("TargetFile", "AbsolutePath", "Path") ?? ""])
        case "grep_search":
            return ("Grep", ["pattern": string("Query", "Pattern") ?? ""])
        case "find_by_name", "list_dir":
            return ("Glob", ["pattern": string("Pattern", "DirectoryPath", "SearchPath") ?? ""])
        case "read_url_content":
            return ("WebFetch", ["url": string("Url", "URL") ?? ""])
        case "search_web":
            return ("WebSearch", ["query": string("query", "Query") ?? ""])
        case "call_mcp_tool":
            let server = string("ServerName") ?? "mcp"
            let tool = string("ToolName") ?? "tool"
            return ("mcp__\(server)__\(tool)", args["Arguments"] as? [String: Any] ?? [:])
        default:
            return (name, args)
        }
    }

    /// The last reply in an agy transcript (JSONL, one step per line): the newest model step
    /// with text. Reads only the file's tail.
    static func lastReply(transcript path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return lastReply(inTranscript: String(decoding: data, as: UTF8.self))
    }

    static func lastReply(inTranscript text: String) -> String? {
        for line in text.split(separator: "\n").reversed() {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  json["type"] as? String == "PLANNER_RESPONSE",
                  let content = json["content"] as? String, !content.isEmpty else { continue }
            return content
        }
        return nil
    }

    static func readLastReply(_ path: String) -> String? { lastReply(transcript: path) }
}
