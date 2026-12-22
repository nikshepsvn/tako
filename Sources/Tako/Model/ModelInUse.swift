import Foundation

/// The model and effort an agent is really on, as its CLI reports it: Claude's status line,
/// Codex's app-server, hooks and log, agy's hooks. It differs from the launch choice after a
/// `/model` in the agent.
extension TerminalSession {
    /// "Opus 5.6 · High effort". Nil until the CLI has said.
    var modelInUse: String? {
        let title = usage.model ?? usage.modelID.map { ModelCatalogStore.shared.title($0, kind: kind) ?? AgentOptions.modelTitle($0) }
        return title.map { [$0, usage.effort.map { "\($0.title) effort" }].compactMap { $0 }.joined(separator: " · ") }
    }

    /// Its spec as a relaunch should have it: on the model and effort it is on now where Tako
    /// passes one, so restarting, waking or moving it never switches back. One launched on the
    /// CLI's default stays on that. Sumi's model is the one set for Sumi.
    var relaunchSpec: LaunchSpec {
        guard kind.isAgent, !isSumi, let options = spec.options else { return spec }
        var spec = spec
        spec.options = options.following(usage, kind: kind)
        return spec
    }
}

extension SessionStore {
    /// Codex and agy name the model in each hook. A subagent's may be another.
    func noteModel(inHook json: [String: Any], of session: TerminalSession) {
        guard json["agent_id"] == nil, let model = json["model"] as? String, !model.isEmpty else { return }
        var usage = session.usage
        usage.runs(on: model)
        setUsage(usage, of: session)
    }

    /// Saves the sessions too when the agent moved to another model than the one saved.
    func setUsage(_ usage: UsageSnapshot, of session: TerminalSession) {
        guard session.usage != usage else { return }
        let saved = session.relaunchSpec.options
        session.usage = usage
        if session.relaunchSpec.options != saved { persist() }
    }
}

extension AgentOptions {
    func following(_ usage: UsageSnapshot, kind: SessionKind) -> AgentOptions {
        var options = self
        if let model, let now = usage.modelID.flatMap(Self.validModel), !Self.isSame(model, as: now, kind: kind) { options.model = now }
        if effort != nil, let now = usage.effort, now.argument != nil { options.effort = now }
        return options
    }

    /// Whether a launch on `chosen` runs `id`. A Claude alias stays an alias, so it keeps meaning
    /// the newest model; the ones that pick a model themselves (Haiku plans with Sonnet) are
    /// never taken for a switch.
    static func isSame(_ chosen: String, as id: String, kind: SessionKind) -> Bool {
        if chosen == id { return true }
        guard kind == .claude else { return false }
        let alias = chosen.lowercased().replacingOccurrences(of: "[1m]", with: "")
        if ["best", "default", "opusplan"].contains(alias) { return true }
        guard let running = ClaudeModels.placed(id) else { return false }
        if ClaudeModels.aliases.contains(alias) { return running.family == alias || (alias == "haiku" && running.family == "sonnet") }
        return ClaudeModels.placed(alias).map { $0 == running } ?? false
    }
}
