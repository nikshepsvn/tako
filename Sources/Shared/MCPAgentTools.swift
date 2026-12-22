import Foundation

/// Worker agents' coordination tools, appended to the MCP server's tool list: wait on another
/// terminal, read another agent's changes, share a board of notes and file claims, read a
/// server's logs precisely, and get the user's attention. Every definition is sent to every
/// agent on every turn, so descriptions stay short and related actions share one tool.
/// Shared with the app so tests cover the argument mapping.
let agentToolDefinitions: [[String: Any]] = [
    [
        "name": "wait_for",
        "description": "Wait for another terminal instead of polling. until done (default): it has answered everything sent to it (idle, failed, exited) or waits on the user; at once if already at rest. pattern: instead wait for a new output line matching this regex (e.g. \"ready|error\"). Returns its state and final reply, or the line. terminals: several, until all (default) or any is done.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "terminal": ["type": "string", "description": "Label, e.g. \"@api\""],
                "terminals": ["type": "array", "items": ["type": "string"]],
                "mode": ["type": "string", "enum": ["all", "any"]],
                "until": ["type": "string", "enum": ["done", "needs-input", "exited"]],
                "pattern": ["type": "string"],
                "timeout": ["type": "integer", "description": "Seconds (default 600, max 1500)"],
            ],
        ],
    ],
    [
        "name": "agent_changes",
        "description": "An agent's work as Git sees it: folder, branch, commits since its base, changed files with +/− counts. scope uncommitted: only that. patch adds the diff (up to 12,000 characters); paths limits it. Omit terminal for your own.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "terminal": ["type": "string"],
                "scope": ["type": "string", "enum": ["branch", "uncommitted"]],
                "patch": ["type": "boolean"],
                "paths": ["type": "array", "items": ["type": "string"]],
            ],
        ],
    ],
    [
        "name": "team_board",
        "description": "Board shared by this repo's agents. read: file claims, then recent notes, shortened (since: all after that number, in full). note: post a decision or API contract (text, up to 1,000 characters). claim: reserve paths (files, folders, globs; repo-relative) before editing; ones another agent holds are refused, and it is asked to release them. release: drop claims (paths, or all). Claims end when you exit or after minutes (default 120).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["read", "note", "claim", "release"]],
                "text": ["type": "string"],
                "paths": ["type": "array", "items": ["type": "string"]],
                "minutes": ["type": "integer"],
                "since": ["type": "integer"],
            ],
            "required": ["action"],
        ],
    ],
    [
        "name": "server_logs",
        "description": "A server's recent output. grep: regex; errors: error lines with stack traces; since: cursor from a previous call, for newer lines only; lines: default 100, max 500. Ends with its state and the next cursor.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "terminal": ["type": "string"],
                "grep": ["type": "string"],
                "errors": ["type": "boolean"],
                "since": ["type": "string"],
                "lines": ["type": "integer"],
            ],
            "required": ["terminal"],
        ],
    ],
    [
        "name": "close_terminal",
        "description": "Close a cloud helper you started once you have its result; its files stay.",
        "inputSchema": ["type": "object", "properties": ["terminal": ["type": "string"]], "required": ["terminal"]],
    ],
    [
        "name": "notify_user",
        "description": "Notify the user now, without ending your turn: a result to check, a decision you're blocked on. Not for progress.",
        "inputSchema": [
            "type": "object",
            "properties": ["text": ["type": "string"]],
            "required": ["text"],
        ],
    ],
    [
        "name": "task_result",
        "description": "When a brief asks for it: say how your task ended, just before ending your turn. Tako adds branch and changed files.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "status": ["type": "string", "enum": ["done", "blocked", "question"]],
                "summary": ["type": "string", "description": "What you did, what blocks you, or the question"],
                "tests": ["type": "string", "description": "Checks run and their result"],
            ],
            "required": ["status", "summary"],
        ],
    ],
]

/// wait_for's timeout, in seconds. The cap stays under Claude Code's 30-minute idle limit for
/// a stdio tool call.
let agentWaitDefault = 600
let agentWaitMax = 1500

/// The control request behind one of these tools, or nil when `name` isn't one of them.
func agentToolRequest(_ name: String, _ arguments: [String: Any]) -> ControlRequest? {
    var req: ControlRequest
    switch name {
    case "wait_for":
        req = ControlRequest(cmd: .wait)
        req.target = arguments["terminal"] as? String
        req.targets = (arguments["terminals"] as? [String])
            ?? (arguments["terminals"] as? String).map { $0.split(separator: ",").map(String.init) }
        req.mode = arguments["mode"] as? String
        req.text = arguments["until"] as? String
        req.pattern = arguments["pattern"] as? String
        req.timeout = arguments["timeout"] as? Int
    case "agent_changes":
        req = ControlRequest(cmd: .changes)
        req.target = arguments["terminal"] as? String
        req.text = arguments["scope"] as? String
        req.flag = arguments["patch"] as? Bool
        req.paths = arguments["paths"] as? [String]
    case "team_board":
        req = ControlRequest(cmd: .board)
        req.text = arguments["action"] as? String
        req.label = arguments["text"] as? String
        req.paths = (arguments["paths"] as? [String]) ?? (arguments["paths"] as? String).map { [$0] }
        req.timeout = arguments["minutes"] as? Int
        req.since = (arguments["since"] as? Int).map(String.init)
    case "server_logs":
        req = ControlRequest(cmd: .logs)
        req.target = arguments["terminal"] as? String
        req.pattern = arguments["grep"] as? String
        req.flag = arguments["errors"] as? Bool
        req.since = arguments["since"] as? String
        req.lines = arguments["lines"] as? Int
    case "notify_user":
        req = ControlRequest(cmd: .notify)
        req.text = arguments["text"] as? String
    case "task_result":
        req = ControlRequest(cmd: .result)
        req.text = arguments["status"] as? String
        req.label = arguments["summary"] as? String
        req.note = arguments["tests"] as? String
    default:
        return nil
    }
    return req
}

/// How long the MCP server waits on Tako's reply, in seconds. Every request has a limit, so a call
/// Tako lost can't hold an agent for good; each is longer than what Tako itself allows the work.
func agentToolSocketTimeout(_ request: ControlRequest) -> Int {
    switch request.cmd {
    case .wait: return min(max(request.timeout ?? agentWaitDefault, 1), agentWaitMax) + 15
    // The user may be asked first, and Sumi may wait for agents to come up.
    case .new, .close: return agentWaitMax + 60
    case .act, .orphans: return 300
    case .changes, .sumi, .history, .doctor, .machine: return 120
    case .browser, .restart: return 60
    default: return 30
    }
}
