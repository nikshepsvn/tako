import Foundation

/// The model and effort a CLI starts on when Tako passes neither, read from the account's own
/// settings. Left empty unless it is really known: a project's settings, a profile or a variable
/// can decide instead, and then the menu says only "Default".
struct CLIDefault: Equatable, Sendable {
    /// The name in the CLI's settings, which may be an alias or (agy) a title.
    var model: String?
    var effort: ReasoningEffort?
    /// Nothing Tako can see overrides the account's settings.
    var isKnown = false

    /// "Opus": what "Default" stands for. Nil when not known.
    func modelTitle(in catalog: ModelCatalog?) -> String? {
        guard isKnown, let model else { return nil }
        return catalog?.title(model) ?? AgentOptions.modelTitle(model)
    }

    /// The level an agent runs at on `name` (nil: the default model) when none is picked.
    func effort(on name: String?, in catalog: ModelCatalog?) -> ReasoningEffort? {
        guard isKnown, let catalog, let model = catalog.model(name ?? model) else { return nil }
        guard let effort else { return model.defaultEffort }
        return model.efforts.contains(effort) ? effort : nil
    }

    // MARK: - Reading

    /// Reads settings files: call off the main thread.
    static func read(_ account: AgentAccount, folder: String,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> CLIDefault {
        read(account.kind, home: account.homeDirectory, folder: folder, environment: environment)
    }

    static func read(_ kind: SessionKind, home: URL, folder: String, environment: [String: String] = [:],
                     managed: URL = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode")) -> CLIDefault {
        switch kind {
        case .claude:
            let overridden = modelVariables.contains { environment[$0] != nil } || FileManager.default.fileExists(atPath: managed.path)
                || projectFiles(folder, [".claude/settings.json", ".claude/settings.local.json"], home: home)
                    .contains { setsClaudeModel(json(at: $0)) }
            return overridden ? CLIDefault() : claude(settings: json(at: home.appendingPathComponent("settings.json")))
        case .codex:
            let overridden = projectFiles(folder, [".codex/config.toml"], home: home).contains {
                !tomlStrings(text(at: $0), keys: codexKeys).isEmpty
            }
            return overridden ? CLIDefault() : codex(config: text(at: home.appendingPathComponent("config.toml")))
        case .kumo:
            return CLIDefault(model: "auto", effort: .high, isKnown: true)
        case .agy:
            let model = json(at: home.appendingPathComponent("antigravity-cli/settings.json"))["model"] as? String
            return CLIDefault(model: model, isKnown: model != nil)
        case .shell, .server, .browser:
            return CLIDefault()
        }
    }

    private static let modelVariables = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL"]
    private static let codexKeys: Set<String> = ["model", "model_reasoning_effort", "profile"]

    /// Its effort isn't read: Claude Code saves one per model version, and an alias doesn't say which.
    static func claude(settings: [String: Any]) -> CLIDefault {
        let variables = settings["env"] as? [String: Any] ?? [:]
        guard !modelVariables.contains(where: { variables[$0] != nil }), let model = settings["model"] as? String else { return CLIDefault() }
        return CLIDefault(model: model, isKnown: true)
    }

    private static func setsClaudeModel(_ settings: [String: Any]) -> Bool {
        let variables = settings["env"] as? [String: Any] ?? [:]
        return settings["model"] != nil || modelVariables.contains { variables[$0] != nil }
    }

    static func codex(config: String) -> CLIDefault {
        let values = tomlStrings(config, keys: codexKeys)
        guard values["profile"] == nil else { return CLIDefault() }
        return CLIDefault(model: values["model"], effort: values["model_reasoning_effort"].map(ReasoningEffort.init(rawValue:)), isKnown: true)
    }

    /// The string values of `keys` at the top of a TOML file, before its first table.
    static func tomlStrings(_ text: String, keys: Set<String>) -> [String: String] {
        var values: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard keys.contains(key), let quote = value.first, quote == "\"" || quote == "'" else { continue }
            values[key] = String(value.dropFirst().prefix { $0 != quote })
        }
        return values
    }

    /// Settings a project may keep, in `folder` or above it. The home folder's are the account's own.
    private static func projectFiles(_ folder: String, _ names: [String], home: URL) -> [URL] {
        let stop = [home.deletingLastPathComponent().standardizedFileURL.path,
                    FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path, "/"]
        var directory = URL(fileURLWithPath: expandTilde(folder)).standardizedFileURL
        var files: [URL] = []
        while !stop.contains(directory.path) {
            files += names.map { directory.appendingPathComponent($0) }
            directory.deleteLastPathComponent()
        }
        return files
    }

    private static func text(at url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    private static func json(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
