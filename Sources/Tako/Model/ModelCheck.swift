import Foundation

/// A model or effort a command asked for that can't be started, in words that name what can.
struct ModelRefusal: Error, Equatable, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension ModelCatalog {
    /// Checks a model and effort named in a command, not picked from a menu. `current` is the
    /// model the agent runs on when none is named. A list that couldn't be read refuses nothing
    /// it can't judge: the CLI has the last word there.
    func check(model: String?, effort: String?, current: String? = nil) -> Result<ModelChoice, ModelRefusal> {
        var choice = ModelChoice()
        if let model {
            guard let name = AgentOptions.validModel(model) else {
                return .failure(ModelRefusal("\"\(model.prefix(40))\" isn't a model name. " + namesOffered))
            }
            guard problem != nil || offers(name) else {
                return .failure(ModelRefusal("\(kind.displayName) has no model \(name). " + namesOffered))
            }
            choice.model = name
        }
        if let effort {
            let level = ReasoningEffort(rawValue: effort.trimmingCharacters(in: .whitespaces).lowercased())
            if let refusal = refusal(of: level, on: choice.model ?? current) { return .failure(refusal) }
            choice.effort = level
        }
        return .success(choice)
    }

    private func offers(_ name: String) -> Bool {
        if listed.contains(where: { $0.name == name }) { return true }
        // Its list is only aliases; a full name is as good.
        guard kind == .claude else { return false }
        let plain = name.lowercased().replacingOccurrences(of: "[1m]", with: "")
        return (ClaudeModels.aliases + ["best", "default", "opusplan"]).contains(plain) || ClaudeModels.placed(plain) != nil
    }

    private var namesOffered: String {
        if let problem { return problem + ", so leave the model out or use a name you know." }
        return "Use one of: " + listed.map(\.name).joined(separator: ", ") + (kind == .claude ? ", or a full name like claude-opus-4-6." : ".")
    }

    /// `name` nil: the CLI's default model, which can't be told for sure here.
    private func refusal(of level: ReasoningEffort, on name: String?) -> ModelRefusal? {
        guard kind != .agy else {
            return ModelRefusal("\(kind.displayName) has no separate effort: it is part of the model's name. " + namesOffered)
        }
        let known = name.map { model($0) != nil || (kind == .claude && offers($0)) } ?? false
        let levels = known ? efforts(for: name) : kind == .claude ? ClaudeModels.allEfforts : Self.union(listed.map(\.efforts))
        if levels.contains(level) { return nil }
        if known, levels.isEmpty { return ModelRefusal("\(name ?? "") takes no effort level. Leave the effort out.") }
        if levels.isEmpty, level.argument != nil { return nil }
        let on = known ? " on \(name ?? "")" : ""
        guard !levels.isEmpty else { return ModelRefusal("\"\(level.rawValue.prefix(40))\" isn't an effort level.") }
        return ModelRefusal("no effort level \"\(level.rawValue.prefix(40))\"\(on). Use one of: \(levels.map(\.rawValue).joined(separator: ", ")).")
    }

    private static func union(_ lists: [[ReasoningEffort]]) -> [ReasoningEffort] {
        lists.joined().reduce(into: []) { all, level in if !all.contains(level) { all.append(level) } }
    }
}
