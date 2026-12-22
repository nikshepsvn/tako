import Foundation

/// `ask_chrome`, the one tool that takes a cloud agent to the user's own Chrome, in words only
/// (ChromeHelpers). It is apart from BridgeScope.tools because it isn't a request about terminals:
/// the bridge answers it itself, for the session whose token made the call.
enum AskChrome {
    static let name = "ask_chrome"

    static let definition: [String: Any] = [
        "name": name,
        "description": "Ask for something in the user's own Chrome, where they are signed in: a helper on their Mac does it and answers in text. "
            + "Works only after the user turned it on for you, and they approve its actions, so it can take minutes. One task at a time.",
        "inputSchema": [
            "type": "object",
            "properties": ["task": ["type": "string", "description": "What to do and what to report back, in full (up to 2,000 characters)"]],
            "required": ["task"],
        ],
    ]

    /// The tool list with this one on it, while the user lets agents use their Chrome at all.
    static func offered(_ reply: [String: Any]) -> [String: Any] {
        guard AgentBrowser.agentsMayUseOutsideChrome, var result = reply["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else { return reply }
        result["tools"] = tools + [definition]
        var reply = reply
        reply["result"] = result
        return reply
    }

    static func isCall(_ message: [String: Any]) -> Bool {
        message["method"] as? String == "tools/call" && (message["params"] as? [String: Any])?["name"] as? String == name
    }

    @MainActor
    static func answer(_ message: [String: Any], from caller: TerminalSession, store: SessionStore, respond: @escaping ([String: Any]?) -> Void) {
        let arguments = (message["params"] as? [String: Any])?["arguments"] as? [String: Any]
        store.chromeHelpers.ask(caller, arguments?["task"] as? String ?? "") { outcome in
            let text: String
            var failed = false
            switch outcome {
            case .answered(let reply): text = reply
            case .failed(let why):
                text = "Not done: \(why)."
                failed = true
            }
            respond(["jsonrpc": "2.0", "id": message["id"] ?? NSNull(),
                     "result": ["content": [["type": "text", "text": text]], "isError": failed]])
        }
    }
}
