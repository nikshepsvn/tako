import Foundation

/// The models one agent CLI offers, each with the effort levels it takes, read from the CLI
/// itself: Codex's own cache of its catalog, `agy models`, Claude Code's aliases. When a list
/// can't be read, `problem` says why and the list stays empty; a name can still be typed.
struct ModelCatalog: Equatable, Sendable {
    struct Model: Equatable, Identifiable, Sendable {
        /// What the CLI's model flag takes.
        var name: String
        var title: String
        var efforts: [ReasoningEffort] = []
        /// The level it runs at when nothing sets one, where the CLI says.
        var defaultEffort: ReasoningEffort?
        /// Shown by the CLI's own picker. The others only answer for a name typed by hand.
        var listed = true

        var id: String { name }
    }

    var kind: SessionKind
    var models: [Model] = []
    /// Why there is no list, in words for the menu.
    var problem: String?

    var listed: [Model] { models.filter(\.listed) }

    func model(_ name: String?) -> Model? { name.flatMap { name in models.first { $0.name == name } } }

    func title(_ name: String) -> String { model(name)?.title ?? AgentOptions.modelTitle(name) }

    /// The levels a model takes; none when that isn't known. Nil is the CLI's own default model.
    func efforts(for name: String?, fallback: CLIDefault = CLIDefault()) -> [ReasoningEffort] {
        if let model = model(name ?? fallback.model) { return model.efforts }
        guard kind == .claude else { return [] }
        // Every account's default model takes them all, and Claude Code lowers one it doesn't.
        return (name ?? fallback.model).map(ClaudeModels.efforts) ?? ClaudeModels.allEfforts
    }

    /// `choice` on another model, keeping its effort only where that model takes it.
    func moving(_ choice: ModelChoice, to name: String?, fallback: CLIDefault = CLIDefault()) -> ModelChoice {
        let kept = choice.effort.flatMap { efforts(for: name, fallback: fallback).contains($0) ? $0 : nil }
        return ModelChoice(model: name, effort: kept)
    }
}

// MARK: - Reading each CLI's list

extension ModelCatalog {
    /// Reads files or runs the CLI: call off the main thread.
    static func read(_ account: AgentAccount) -> ModelCatalog {
        switch account.kind {
        case .kumo: return kumo
        case .claude: return claude
        case .codex: return codex(cache: try? Data(contentsOf: account.homeDirectory.appendingPathComponent("models_cache.json")))
        case .agy: return agy(output: AgyCLI.modelList())
        case .shell, .server, .browser: return ModelCatalog(kind: account.kind)
        }
    }

    static let kumo = ModelCatalog(kind: .kumo, models: [
        Model(name: "auto", title: "Auto (4-Pool Perishable)", efforts: [.low, .medium, .high, .xhigh], defaultEffort: .high),
        Model(name: "astra", title: "GPT-6.3 Astra (Codex)", efforts: [.low, .medium, .high, .xhigh], defaultEffort: .xhigh),
        Model(name: "neon", title: "Gemini 4 Neon (AGY)", efforts: [.low, .medium, .high, .xhigh], defaultEffort: .xhigh),
        Model(name: "helium", title: "Gemini Helium (Fast)", efforts: [.low, .medium, .high], defaultEffort: .high),
        Model(name: "fable", title: "Claude Opus/Fable", efforts: [.low, .medium, .high, .xhigh], defaultEffort: .high),
        Model(name: "sonnet", title: "Claude Sonnet", efforts: [.low, .medium, .high], defaultEffort: .high),
        Model(name: "3p-opus", title: "AGY 3p Claude Opus 5.5", efforts: [.high], defaultEffort: .high),
    ])

    /// A cloud agent's CLI runs on its box, whose list Tako can't see from here. Claude's aliases
    /// mean the same everywhere.
    static func cloud(_ kind: SessionKind) -> ModelCatalog {
        kind == .claude ? claude : ModelCatalog(kind: kind, problem: "The cloud box has its own model list")
    }

    /// Claude Code lists no models outside its picker, but its aliases always name the newest
    /// model of each family.
    static let claude = ModelCatalog(kind: .claude, models: ClaudeModels.aliases.map {
        Model(name: $0, title: AgentOptions.modelTitle($0), efforts: ClaudeModels.allEfforts)
    })

    /// `models_cache.json` in the account's CODEX_HOME, which Codex refreshes itself.
    static func codex(cache data: Data?) -> ModelCatalog {
        guard let data else {
            return ModelCatalog(kind: .codex, problem: "Codex hasn't saved its model list on this account yet")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let entries = json?["models"] as? [[String: Any]] ?? []
        let ordered = entries.enumerated().sorted {
            let (left, right) = ($0.element["priority"] as? Int ?? Int.max, $1.element["priority"] as? Int ?? Int.max)
            return left == right ? $0.offset < $1.offset : left < right
        }
        let models = ordered.compactMap { codexModel($0.element) }
        guard models.contains(where: \.listed) else {
            return ModelCatalog(kind: .codex, models: models, problem: "Codex's model list couldn't be read")
        }
        return ModelCatalog(kind: .codex, models: models)
    }

    private static func codexModel(_ entry: [String: Any]) -> Model? {
        guard let slug = entry["slug"] as? String, AgentOptions.validModel(slug) == slug else { return nil }
        let levels = (entry["supported_reasoning_levels"] as? [Any] ?? [])
            .compactMap { $0 as? String ?? ($0 as? [String: Any])?["effort"] as? String }
            .map(ReasoningEffort.init(rawValue:)).filter { $0.argument != nil }
        return Model(name: slug, title: entry["display_name"] as? String ?? slug, efforts: levels,
                     defaultEffort: (entry["default_reasoning_level"] as? String).map(ReasoningEffort.init(rawValue:)),
                     listed: entry["visibility"] as? String == "list")
    }

    /// `agy models` prints "name<tab>title" lines. The effort is part of each name, so there are
    /// no separate levels to offer.
    static func agy(output: String?) -> ModelCatalog {
        let models = (output ?? "").split(whereSeparator: \.isNewline).compactMap { line -> Model? in
            let parts = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, AgentOptions.validModel(parts[0]) == parts[0] else { return nil }
            return Model(name: parts[0], title: parts[1])
        }
        return ModelCatalog(kind: .agy, models: models, problem: models.isEmpty ? "`agy models` didn't answer with a list" : nil)
    }
}

/// What Claude Code documents about its models (code.claude.com/docs/en/model-config, checked
/// with 2.1.355).
enum ClaudeModels {
    static let aliases = ["fable", "opus", "sonnet", "haiku"]
    static let allEfforts: [ReasoningEffort] = [.low, .medium, .high, .xhigh, .max]
    private static let withoutXHigh: [ReasoningEffort] = [.low, .medium, .high, .max]

    /// The levels a model takes, by alias or full name ("claude-opus-4-6"); none for one that
    /// takes no effort or that Tako can't place.
    static func efforts(for name: String) -> [ReasoningEffort] {
        let plain = name.lowercased().replacingOccurrences(of: "[1m]", with: "")
        if (aliases + ["best", "default", "opusplan"]).contains(plain) { return allEfforts }
        guard let (family, version) = placed(plain) else { return [] }
        switch family {
        case "fable": return allEfforts
        case "opus": return version >= 407 ? allEfforts : version == 406 ? withoutXHigh : []
        case "sonnet": return version >= 500 ? allEfforts : version == 406 ? withoutXHigh : []
        case "haiku": return version >= 505 ? allEfforts : []
        default: return []
        }
    }

    /// "claude-opus-4-6" → ("opus", 406). A date after the major version isn't a minor one.
    static func placed(_ name: String) -> (family: String, version: Int)? {
        let pattern = "claude-(fable|opus|sonnet|haiku)-([0-9]{1,2})(?:-([0-9]{1,2})(?![0-9]))?"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
        func group(_ index: Int) -> String? { Range(match.range(at: index), in: name).map { String(name[$0]) } }
        guard let family = group(1), let major = group(2).flatMap(Int.init) else { return nil }
        return (family, major * 100 + (group(3).flatMap(Int.init) ?? 0))
    }
}
