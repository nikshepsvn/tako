import Foundation
import SQLite3

/// The previous cloud copy can be archived on the next trip only if it still matches.
struct ReturnedConversation: Codable, Equatable {
    let session: UUID
    let conversation: String
    let kind: SessionKind
    let box: String
    let talk: String
    let rollout: String?
}

/// Only the selected conversation leaves the account. agy's human-readable transcript
/// isn't resumable. Snapshot the live database including committed WAL pages.
enum MoveConversation {
    static let verification = "Tako is verifying a cloud handoff. Reply only OK. Do not use tools or change files."

    static func resumed(_ spec: LaunchSpec, event: [String: Any]) -> Bool {
        guard let id = spec.agentSessionId, event["session_id"] as? String == id else { return false }
        let name = event["hook_event_name"] as? String
        return name == "SessionStart" || (spec.kind == .agy && name == "UserPromptSubmit" && event["prompt"] as? String == verification)
    }

    static func supports(_ spec: LaunchSpec) -> Bool {
        guard let id = spec.agentSessionId, isSafeIdentifier(id) else { return false }
        switch spec.kind {
        case .claude: return true
        case .codex, .agy: return UUID(uuidString: id) != nil
        default: return false
        }
    }

    static func history(_ spec: LaunchSpec, root: URL, cwds: [String]) -> MoveHistory {
        guard let id = spec.agentSessionId, isSafeIdentifier(id) else { return MoveHistory(root: root, items: []) }
        if spec.kind == .agy {
            return MoveHistory(root: root, items: ["antigravity-cli/conversations/\(id).db"], database: true)
        }
        return MoveHistory(root: root, items: spec.kind.adapter?.conversationItems(id: id, cwds: cwds, root: root) ?? [])
    }

    /// Only a verified closed file without sidecars may be read as immutable.
    /// A normal read-only connection to a closed WAL database can create new
    /// sidecars, which would make our own rollback think the CLI was running.
    static func snapshot(_ file: URL, immutable: Bool = false) throws -> Data {
        let failed = MoveFailure("Antigravity's saved conversation couldn't be read. Wait until the turn ends and try again")
        var source: OpaquePointer?, target: OpaquePointer?
        defer { sqlite3_close(source); sqlite3_close(target) }
        let name = immutable ? file.absoluteString + "?immutable=1" : file.path
        let flags = immutable ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(name, &source, flags, nil) == SQLITE_OK,
              sqlite3_open(":memory:", &target) == SQLITE_OK,
              let backup = sqlite3_backup_init(target, "main", source, "main") else { throw failed }
        let status = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        var count: sqlite3_int64 = 0
        guard status == SQLITE_DONE, finished == SQLITE_OK,
              let bytes = sqlite3_serialize(target, "main", &count, 0) else { throw failed }
        defer { sqlite3_free(bytes) }
        guard count > 0 else { throw failed }
        return Data(bytes: bytes, count: Int(count))
    }
}
