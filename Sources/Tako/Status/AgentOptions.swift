import Foundation

/// How much an agent may do without asking. One vocabulary for both CLIs, translated to each
/// one's own flags.
enum PermissionMode: String, Codable, CaseIterable, Identifiable {
    /// Asks before commands and edits.
    case supervised
    /// Edits files freely; still asks before commands.
    case acceptEdits
    /// Reads and plans; changes nothing until you approve the plan.
    case plan
    /// Never asks. For sandboxes and throwaway worktrees.
    case fullAccess

    var id: String { rawValue }

    var title: String {
        switch self {
        case .supervised: return "Ask First"
        case .acceptEdits: return "Accept Edits"
        case .plan: return "Plan"
        case .fullAccess: return "Full Access"
        }
    }

    var detail: String {
        switch self {
        case .supervised: return "Asks before running commands or editing files."
        case .acceptEdits: return "Edits files freely; asks before running commands."
        case .plan: return "Explores and proposes a plan; changes nothing until you approve it."
        case .fullAccess: return "Never asks. Use in worktrees you can throw away."
        }
    }

    /// Whether it lets an agent do more than `other` does before it has to ask.
    func allowsMore(than other: PermissionMode) -> Bool {
        let fromStrictest: [PermissionMode] = [.plan, .supervised, .acceptEdits, .fullAccess]
        guard let mine = fromStrictest.firstIndex(of: self), let theirs = fromStrictest.firstIndex(of: other) else { return true }
        return mine > theirs
    }

    var symbol: String {
        switch self {
        case .supervised: return "hand.raised"
        case .acceptEdits: return "pencil"
        case .plan: return "list.bullet.clipboard"
        case .fullAccess: return "bolt"
        }
    }
}

/// How hard a model thinks before it answers, in its CLI's own word ("high", "xhigh",
/// "persistent"). Not a fixed list: each model says which levels it takes (`ModelCatalog`), and a
/// saved level this build has never heard of stays as it was.
struct ReasoningEffort: RawRepresentable, Hashable, Identifiable, Sendable {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }

    static let low = ReasoningEffort(rawValue: "low")
    static let medium = ReasoningEffort(rawValue: "medium")
    static let high = ReasoningEffort(rawValue: "high")
    static let xhigh = ReasoningEffort(rawValue: "xhigh")
    static let max = ReasoningEffort(rawValue: "max")

    var id: String { rawValue }
    var title: String { self == .xhigh ? "Extra High" : rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// Levels are typed into a shell like model names, so only a plain word is passed on.
    var argument: String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        return (1...32).contains(rawValue.count) && rawValue.unicodeScalars.allSatisfy(allowed.contains) ? rawValue : nil
    }
}

/// A model and effort picked for one agent. Nil fields leave the CLI's own default.
struct ModelChoice: Equatable, Sendable {
    var model: String?
    var effort: ReasoningEffort?

    var isDefault: Bool { model == nil && effort == nil }
}

/// Per-agent launch choices. Nil fields leave the CLI's own configuration in charge.
struct AgentOptions: Equatable {
    var mode: PermissionMode?
    var model: String?
    var effort: ReasoningEffort?

    var isEmpty: Bool { mode == nil && (model ?? "").isEmpty && effort == nil }

    /// `options` with a model and effort picked for this agent; nil when nothing at all is chosen.
    /// Another model doesn't take on the effort chosen for the one before.
    static func adding(_ choice: ModelChoice?, to options: AgentOptions?) -> AgentOptions? {
        guard let choice, !choice.isDefault else { return options }
        var options = options ?? AgentOptions()
        if let model = choice.model { (options.model, options.effort) = (model, nil) }
        if let effort = choice.effort { options.effort = effort }
        return options
    }

    /// CLI arguments for these choices. Every value is a fixed flag or passes the model check,
    /// so nothing here needs shell quoting beyond what `shellQuote` already adds to the model.
    func arguments(for kind: SessionKind) -> [String] {
        kind.adapter?.arguments(for: self) ?? []
    }

    /// Model names are typed into a shell, so only plain identifiers are accepted:
    /// letters, digits, dot, dash, underscore, colon, slash, brackets ("opus[1m]").
    static func validModel(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:/[]"))
        guard (1...80).contains(value.count), value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }

    /// One short line for a card or the inspector: "Opus · Plan".
    var summary: String? {
        let parts = [model.flatMap(Self.validModel).map(Self.modelTitle),
                     effort.map { "\($0.title) effort" }, mode?.title].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    /// A model's name for display when no catalog names it: an alias as a word ("Opus"), a full
    /// name as it is.
    static func modelTitle(_ name: String) -> String {
        name.allSatisfy(\.isLetter) ? name.prefix(1).uppercased() + name.dropFirst() : name
    }
}

extension AgentOptions: Codable {
    private enum CodingKeys: String, CodingKey { case mode, model, effort, effortLevel }

    /// The levels every build can read under `effort`. One that knows only these can't read a
    /// session with another there, so any other goes under `effortLevel`, which it ignores.
    private static let firstLevels: Set<ReasoningEffort> = [.low, .medium, .high]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decodeIfPresent(PermissionMode.self, forKey: .mode)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        let level = try values.decodeIfPresent(String.self, forKey: .effortLevel) ?? values.decodeIfPresent(String.self, forKey: .effort)
        effort = level.map(ReasoningEffort.init(rawValue:))
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(mode, forKey: .mode)
        try values.encodeIfPresent(model, forKey: .model)
        guard let effort else { return }
        try values.encode(effort.rawValue, forKey: Self.firstLevels.contains(effort) ? .effort : .effortLevel)
    }
}
