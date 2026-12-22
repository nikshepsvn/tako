import Foundation

/// Agents name a tool's target terminal however the last tool they used did: `label` for
/// read_terminal, `terminal` for send_message. A miss used to come back as "no terminal named
/// (none)", so every name an agent reaches for is read as the target.
let terminalArgumentAliases = ["terminal", "target", "to", "label", "name"]

/// Each tool that acts on one terminal, with the key its schema documents for it.
let terminalArgumentKey: [String: String] = {
    var keys = ["send_message": "to"]
    for tool in ["read_terminal", "restart_server", "stop_server", "close_terminal", "watch_terminal", "handle_waiting", "stop_handling",
                 "answer_prompt", "choose_option", "press_keys", "type_text", "set_mode", "restart_agent", "trust_folder",
                 "sign_in", "interrupt_agent", "wait_for", "agent_changes", "server_logs"] {
        keys[tool] = "terminal"
    }
    return keys
}()

/// Other arguments agents misname often enough to forgive: the new name for rename_terminal,
/// and a message's text.
private let otherAliases: [String: [String: [String]]] = [
    "rename_terminal": ["label": ["name", "new_label", "new_name", "to", "terminal"]],
    "send_message": ["message": ["text", "content", "body"]],
]

/// `arguments` with each documented key filled from an alias when the agent left it out. A key
/// that is present, even empty, is never overwritten. Tools without a target pass through,
/// since `label` or `name` mean something else there (start_agent's label, save_layout's name).
func normalizeToolArguments(_ tool: String, _ arguments: [String: Any]) -> [String: Any] {
    var result = arguments
    func fill(_ key: String, from aliases: [String]) {
        guard isBlank(result[key]) else { return }
        if let value = aliases.lazy.compactMap({ result[$0] }).first(where: { !isBlank($0) }) { result[key] = value }
    }
    if let key = terminalArgumentKey[tool] {
        fill(key, from: terminalArgumentAliases.filter { $0 != key })
    }
    for (key, aliases) in otherAliases[tool] ?? [:] { fill(key, from: aliases) }
    return result
}

// MARK: - Types

/// Each tool's argument schemas by name, workers' and Sumi's together (start_agent has both).
private let toolArgumentSchemas: [String: [String: [String: Any]]] = {
    var schemas: [String: [String: [String: Any]]] = [:]
    for tool in mcpToolList(isSumi: false) + mcpToolList(isSumi: true) {
        guard let name = tool["name"] as? String,
              let properties = (tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] else { continue }
        for (key, value) in properties { schemas[name, default: [:]][key] = value as? [String: Any] ?? [:] }
    }
    return schemas
}()

/// `arguments` with each value in its schema's type. Models send "50" for 50 and "true" for true:
/// those are converted. Anything else of the wrong type is refused by name; it used to be ignored,
/// so the call ran with the default as if nothing had been asked.
func typedToolArguments(_ tool: String, _ arguments: [String: Any]) -> Result<[String: Any], MCPToolError> {
    guard let schemas = toolArgumentSchemas[tool] else { return .success(arguments) }
    var result = arguments.filter { !($0.value is NSNull) }
    for (key, value) in result {
        guard let schema = schemas[key], let type = schema["type"] as? String else { continue }
        guard let typed = typedValue(value, type: type, key: key, items: schema["items"] as? [String: Any]) else {
            return .failure(MCPToolError(message: "\(key) must be \(typeNames[type] ?? type), not \(shortJSON(value))"))
        }
        result[key] = typed
    }
    return .success(result)
}

private let typeNames = ["integer": "a whole number", "number": "a number", "boolean": "true or false", "string": "text", "array": "a list"]

private func typedValue(_ value: Any, type: String, key: String, items: [String: Any]?) -> Any? {
    let isBool = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    let text = (value as? String)?.trimmingCharacters(in: .whitespaces)
    switch type {
    case "integer":
        let parsed: Int? = isBool ? nil : value as? Int ?? text.flatMap { Int($0) }
        return parsed
    case "number":
        let parsed: Double? = isBool ? nil : (value as? NSNumber)?.doubleValue ?? text.flatMap { Double($0.hasPrefix("$") ? String($0.dropFirst()) : $0) }
        return parsed
    case "boolean":
        if isBool { return value }
        // Typed, so that no match stays nil: inside an `Any` it would count as a value.
        let parsed: Bool? = text.flatMap { ["true": true, "false": false][$0.lowercased()] }
        return parsed
    case "string":
        return value as? String ?? (value as? NSNumber).map { isBool ? "\($0.boolValue)" : $0.stringValue }
    case "array":
        // One name where a list goes; labels never hold a comma, file paths may.
        if let text { return key == "terminals" ? text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } : [text] }
        guard let list = value as? [Any] else { return nil }
        guard let element = items?["type"] as? String, element != "object" else { return list }
        let typed = list.compactMap { typedValue($0, type: element, key: key, items: nil) }
        return typed.count == list.count ? typed : nil
    default:
        return value
    }
}

private func shortJSON(_ value: Any) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)) ?? Data()
    let text = String(decoding: data, as: UTF8.self)
    return text.count > 60 ? String(text.prefix(59)) + "…" : text
}

private func isBlank(_ value: Any?) -> Bool {
    guard let value else { return true }
    if let text = value as? String { return text.trimmingCharacters(in: .whitespaces).isEmpty }
    return false
}

/// Claude Code defers MCP tools behind ToolSearch; agents spent hundreds of calls loading the
/// handful they use every turn. `_meta["anthropic/alwaysLoad"]` asks it to load these up front.
let alwaysLoadedWorkerTools: Set<String> = ["list_terminals", "send_message", "read_terminal", "set_status"]
let alwaysLoadedSumiTools: Set<String> = ["standup", "list_terminals", "read_terminal", "send_message", "start_agent"]

/// Tools that only look: nothing they do changes a terminal, a file or what the user sees.
/// standup isn't here, since it moves the "last" its next call reads from.
let readOnlyTools: Set<String> = [
    "list_terminals", "read_terminal", "server_logs", "agent_changes", "wait_for",
    "machine_status", "session_history", "recall", "doctor",
]

/// Tools that change only the caller's own card, name or board notes, inside Tako.
let harmlessTools: Set<String> = ["set_status", "rename_terminal", "notify_user", "team_board"]

/// MCP's hints, which a client uses to decide what to ask the user about. Only what is true of a
/// tool is claimed: one that starts, stops, types into or messages a terminal gets no hint, which
/// clients read as "ask".
func annotatingTools(_ tools: [[String: Any]]) -> [[String: Any]] {
    tools.map { tool in
        guard let name = tool["name"] as? String else { return tool }
        var tool = tool
        if readOnlyTools.contains(name) {
            tool["annotations"] = ["readOnlyHint": true]
        } else if harmlessTools.contains(name) {
            tool["annotations"] = ["destructiveHint": false, "openWorldHint": false]
        }
        return tool
    }
}

func markingAlwaysLoaded(_ tools: [[String: Any]], _ names: Set<String>) -> [[String: Any]] {
    tools.map { tool in
        guard let name = tool["name"] as? String, names.contains(name) else { return tool }
        var marked = tool
        var meta = tool["_meta"] as? [String: Any] ?? [:]
        meta["anthropic/alwaysLoad"] = true
        marked["_meta"] = meta
        return marked
    }
}
