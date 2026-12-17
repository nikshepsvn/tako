import Foundation

/// Hook events from agents on a cloud box arrive at HookServer as their CLI sent them. Claude's
/// and Codex's need nothing more; agy's are translated here, as `ht hook agy` does on the Mac
/// (the box has no `ht`, only a shell script). The box's transcript isn't readable from here,
/// so a remote agy turn ends without its last reply.
enum RemoteHooks {
    /// The event to hand the store, or nil when it says nothing Tako uses.
    static func normalize(source: String, body: Data) -> Data? {
        guard source == "agy" else { return body }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let event = AgyHooks.translate(json, lastReply: { _ in nil }) else { return nil }
        return try? JSONSerialization.data(withJSONObject: event)
    }
}
