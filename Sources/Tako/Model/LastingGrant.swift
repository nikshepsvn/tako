import Foundation

/// What "always" would go on allowing, in words. A CLI suggests rules that can reach far past the
/// request it asked about (`git push:*` for one push), and may suggest several at once.
enum LastingGrant {
    /// Every change `updates` makes, one entry each. One Tako doesn't know is spelled out as sent,
    /// never left out.
    static func describe(_ updates: [[String: Any]]) -> [String] {
        updates.flatMap(words).map(RequestDetail.visible)
    }

    private static func words(_ update: [String: Any]) -> [String] {
        let place = place(update["destination"] as? String)
        switch update["type"] as? String {
        case "addRules", "replaceRules":
            let rules = update["rules"] as? [[String: Any]] ?? []
            let names = rules.compactMap(rule)
            guard !names.isEmpty, names.count == rules.count else { return [json(update)] }
            let behavior = update["behavior"] as? String ?? "allow"
            return names.map { (behavior == "allow" ? "" : behavior + " ") + $0 + place }
        case "setMode":
            guard let mode = update["mode"] as? String else { return [json(update)] }
            return ["everything \(mode) mode allows" + place]
        case "addDirectories":
            guard let folders = update["directories"] as? [String], !folders.isEmpty else { return [json(update)] }
            return folders.map { "working in \($0)" + place }
        case "codexDecision":
            if update["decision"] as? String == "acceptForSession" { return ["requests like this one until it quits"] }
            let amendment = (update["decision"] as? [String: Any])?["acceptWithExecpolicyAmendment"] as? [String: Any]
            guard let prefix = amendment?["execpolicy_amendment"] as? [String], !prefix.isEmpty else { return [json(update)] }
            return ["every command starting with \(prefix.joined(separator: " "))"]
        default:
            return [json(update)]
        }
    }

    /// "Bash(git push:*)", or "Bash" for all of a tool.
    private static func rule(_ rule: [String: Any]) -> String? {
        guard let tool = rule["toolName"] as? String else { return nil }
        return (rule["ruleContent"] as? String).map { "\(tool)(\($0))" } ?? tool
    }

    private static func place(_ destination: String?) -> String {
        switch destination {
        case "session": return " until it quits"
        case "userSettings": return " in every project"
        case "projectSettings", "localSettings": return " in this project"
        default: return ""
        }
    }

    private static func json(_ value: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }
}
