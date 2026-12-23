import Foundation

/// Which of Chromium's targets the gate asks to be told of. Never workers: a page chooses their
/// name, and one longer than a message may be would end the connection of every agent, whoever
/// the page belongs to. A page's own workers are found through its session.
enum TargetFilter {
    static let listed = ["browser", "tab", "page", "iframe", "service_worker"]
    /// What Chromium takes when no filter is given.
    static let standard: [[String: Any]] = [["type": "browser", "exclude": true], ["type": "tab", "exclude": true], [:]]

    /// Whether Chromium would tell of this kind: the first entry that fits decides.
    static func includes(_ type: String, _ filter: [[String: Any]]) -> Bool {
        let entry = filter.first { ($0["type"] as? String).map { $0 == type } ?? true }
        return entry.map { $0["exclude"] as? Bool != true } ?? false
    }

    /// The command with its filter kept to the listed kinds.
    static func narrowed(_ message: [String: Any]) -> [String: Any] {
        var message = message, params = message["params"] as? [String: Any] ?? [:]
        let wanted = params["filter"] as? [[String: Any]] ?? standard
        params["filter"] = listed.filter { includes($0, wanted) }.map { ["type": $0] }
        message["params"] = params
        return message
    }
}
