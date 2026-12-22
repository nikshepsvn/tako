import Foundation

/// Gets Tako's heads-up ("this file is claimed") to agy. agy's PreToolUse output has no field the
/// model reads, and an unknown one voids the whole reply; PreInvocation, which runs before the
/// next model call, takes `injectSteps` (agy 1.6.1's own hook reference). So `ht hook agy` keeps
/// the advice from the edit in a small file, and the next model call's hook hands it over: right
/// after the edit instead of before it.
struct AgyAdvice {
    let file: URL

    init(session: String, folder: URL = FileManager.default.temporaryDirectory) {
        file = folder.appendingPathComponent("tako-agy-advice-\(session.filter { $0.isLetter || $0.isNumber || $0 == "-" })")
    }

    /// Keeps the text of a PreToolUse reply (`EditHook.reply`'s JSON) for the next model call.
    func keep(reply: String) {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any],
              let text = (json["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String else { return }
        let kept = (try? String(contentsOf: file, encoding: .utf8)).map { $0 + "\n" } ?? ""
        _ = FileManager.default.createFile(atPath: file.path, contents: Data((kept + text).utf8), attributes: [.posixPermissions: 0o600])
    }

    /// The PreInvocation output that hands the kept advice to the model, once; nil without any.
    func take() -> String? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: file)
        let output = ["injectSteps": [["systemMessage": ["systemMessage": text]]]]
        return (try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
    }
}
