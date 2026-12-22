import Foundation

/// The model and effort last picked for each project and CLI, by repository root (a folder that is
/// no repository stands for itself). Nothing is kept until the user picks something, and picking
/// Default forgets it.
enum ModelMemory {
    static let key = "projectModels"
    /// Tests swap in their own suite.
    nonisolated(unsafe) static var defaults = UserDefaults.standard

    /// Project → CLI → "model" and "effort".
    private static var saved: [String: [String: [String: String]]] {
        get { defaults.dictionary(forKey: key) as? [String: [String: [String: String]]] ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    /// Asks Git, so call it off the main thread.
    static func project(of folder: String) -> String {
        GitInspector.query(expandTilde(folder))?.mainRoot ?? expandTilde(folder)
    }

    static func choices(project: String) -> [SessionKind: ModelChoice] {
        var choices: [SessionKind: ModelChoice] = [:]
        for (raw, values) in saved[project] ?? [:] {
            guard let kind = SessionKind(rawValue: raw) else { continue }
            choices[kind] = ModelChoice(model: values["model"].flatMap(AgentOptions.validModel),
                                        effort: values["effort"].map(ReasoningEffort.init(rawValue:)))
        }
        return choices
    }

    /// What agents started in `folder` run on, for a view with no model menu. Off the main thread.
    static func choices(folder: String) -> [SessionKind: ModelChoice] {
        saved.isEmpty ? [:] : choices(project: project(of: folder))
    }

    static func remember(_ choice: ModelChoice, project: String, kind: SessionKind) {
        var values: [String: String] = [:]
        values["model"] = choice.model
        values["effort"] = choice.effort?.rawValue
        var all = saved
        all[project, default: [:]][kind.rawValue] = values.isEmpty ? nil : values
        if all[project]?.isEmpty == true { all[project] = nil }
        saved = all
    }
}
