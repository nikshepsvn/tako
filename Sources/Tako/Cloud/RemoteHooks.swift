import Foundation

/// Hook events and permission requests from agents on a cloud box. The box writes them, so only
/// the fields Tako shows are kept: no transcript path, no working folder, nothing that names a
/// file or a port, since a path here would be one on the Mac. agy's are translated first, as
/// `ht hook agy` does on the Mac (the box has no `ht`, only a shell script); its transcript isn't
/// readable from here, so a remote agy turn ends without its last reply.
enum RemoteHooks {
    /// The only kinds a box may send. `codex-app-server` is the Mac wrapper's alone: it names a
    /// token file and a port for Tako to open.
    static let hookKinds: Set<String> = ["claude", "codex", "codex-notify", "agy"]
    static let permissionKinds: Set<String> = ["claude", "codex"]

    static let keptFields: Set<String> = [
        "hook_event_name", "session_id", "prompt", "tool_name", "tool_input", "tool_response", "tool_use_id",
        "notification_type", "message", "title", "last_assistant_message", "error", "error_details",
        "task_id", "task_subject", "agent_id", "agent_type", "permission_suggestions",
        // codex-notify
        "type", "thread-id", "turn-id", "last-assistant-message",
    ]

    /// The event to hand the store, or nil when it says nothing Tako uses.
    static func normalize(source: String, body: Data) -> Data? {
        guard hookKinds.contains(source),
              var json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        if source == "agy" {
            guard let event = AgyHooks.translate(json, lastReply: { _ in nil }) else { return nil }
            json = event
        }
        return try? JSONSerialization.data(withJSONObject: kept(json))
    }

    static func normalizePermission(_ body: Data) -> Data {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        return (try? JSONSerialization.data(withJSONObject: kept(json))) ?? Data("{}".utf8)
    }

    private static func kept(_ json: [String: Any]) -> [String: Any] { json.filter { keptFields.contains($0.key) } }
}
