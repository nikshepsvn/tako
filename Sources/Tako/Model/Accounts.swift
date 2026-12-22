import Foundation

/// A Claude Code or Codex sign-in. Each extra account runs from its own config root
/// (`CLAUDE_CONFIG_DIR` / `CODEX_HOME`), the way both CLIs isolate accounts natively: its own
/// login, settings copy, and conversation history. "default" is the CLI's own root (`~/.claude`,
/// `~/.codex`) and is never overridden, since pointing Claude at ~/.claude explicitly would
/// create a second, separate sign-in.
struct AgentAccount: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var kind: SessionKind
    var name: String

    static let defaultID = "default"
    var isDefault: Bool { id == Self.defaultID }
    /// "claude/work": its name in saved readings and settings.
    var key: String { "\(kind.rawValue)/\(id)" }

    /// The config root it runs with; nil for the default account.
    var directory: URL? {
        isDefault ? nil : AccountStore.root.appendingPathComponent("\(kind.rawValue)/\(id)", isDirectory: true)
    }

    /// The CLI's own root, where the default account and shared settings live.
    var homeDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return directory ?? home.appendingPathComponent(kind.adapter?.homeFolder ?? ".claude", isDirectory: true)
    }

    /// Environment an agent on this account runs with.
    var environment: [String: String] {
        guard let directory, let adapter = kind.adapter, !adapter.homeVariable.isEmpty else { return [:] }
        return [adapter.homeVariable: directory.path]
    }
}

@MainActor
final class AccountStore: ObservableObject {
    static let shared = AccountStore()
    nonisolated static var root: URL { ControlPaths.supportDirectory.appendingPathComponent("accounts", isDirectory: true) }
    private static var registry: URL { root.appendingPathComponent("accounts.json") }

    /// Extra accounts (defaults are implicit).
    @Published private(set) var custom: [AgentAccount] = []
    /// When each account's sign-in ends, by account key, where its CLI says (`SignInCheck`).
    @Published var signInEnds: [String: Date] = [:]

    private init() {
        if let data = try? Data(contentsOf: Self.registry),
           let saved = try? JSONDecoder().decode([AgentAccount].self, from: data) {
            custom = saved
        }
    }

    func accounts(for kind: SessionKind) -> [AgentAccount] {
        guard kind.isAgent else { return [] }
        return [AgentAccount(id: AgentAccount.defaultID, kind: kind, name: "Default")] + custom.filter { $0.kind == kind }
    }

    func account(_ id: String?, kind: SessionKind) -> AgentAccount? {
        accounts(for: kind).first { $0.id == (id ?? AgentAccount.defaultID) }
    }

    /// The account an agent was given, even one since removed from Tako: its folder is still on
    /// disk, and running it on another account instead would bill and sign it in elsewhere.
    func given(_ id: String?, kind: SessionKind) -> AgentAccount {
        if let account = account(id, kind: kind) { return account }
        let id = id ?? AgentAccount.defaultID
        // Ids become folder names, so only ones shaped like those Tako makes.
        guard normalizeLabel(id) == id else { return AgentAccount(id: AgentAccount.defaultID, kind: kind, name: "Default") }
        return AgentAccount(id: id, kind: kind, name: id)
    }

    /// The account a new agent starts on: the one chosen or inherited, else its project's, else
    /// the one picked for new agents. Always a real id, so "Default" is never read as "not chosen".
    func startingID(chosen: String?, project: String?, kind: SessionKind) -> String {
        if let chosen { return chosen }
        if let project, account(project, kind: kind) != nil { return project }
        return preferredID(for: kind)
    }

    /// Which account new agents of this kind start on.
    func preferredID(for kind: SessionKind) -> String {
        let id = UserDefaults.standard.string(forKey: "preferredAccount.\(kind.rawValue)") ?? AgentAccount.defaultID
        return account(id, kind: kind) == nil ? AgentAccount.defaultID : id
    }

    func setPreferred(_ account: AgentAccount) {
        UserDefaults.standard.set(account.id, forKey: "preferredAccount.\(account.kind.rawValue)")
        objectWillChange.send()
    }

    // MARK: - Adding and removing

    @discardableResult
    func add(kind: SessionKind, name raw: String) -> AgentAccount? {
        let name = raw.trimmingCharacters(in: .whitespaces)
        let slug = normalizeLabel(name)
        guard kind.isAgent, !slug.isEmpty, slug != AgentAccount.defaultID, account(slug, kind: kind) == nil else { return nil }
        let account = AgentAccount(id: slug, kind: kind, name: name)
        guard let directory = account.directory else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.seed(account)
        custom.append(account)
        save()
        return account
    }

    /// Removes the account from Tako. Its folder (and so its sign-in and history) stays on
    /// disk; deleting someone's credentials should never be one click.
    func remove(_ account: AgentAccount) {
        custom.removeAll { $0.id == account.id && $0.kind == account.kind }
        if preferredID(for: account.kind) == account.id {
            UserDefaults.standard.removeObject(forKey: "preferredAccount.\(account.kind.rawValue)")
        }
        ProjectAccounts.forget(account)
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(custom).write(to: Self.registry, options: .atomic)
    }

    /// A new account starts with your settings and skills, never your sign-in: shared pieces are
    /// linked to the default root, and identity files are left out.
    private static func seed(_ account: AgentAccount) {
        guard let directory = account.directory else { return }
        let home = AgentAccount(id: AgentAccount.defaultID, kind: account.kind, name: "Default").homeDirectory
        account.kind.adapter?.seed(directory, from: home)
    }

    nonisolated static func link(_ name: String, from source: URL, into directory: URL) {
        let target = source.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        let place = directory.appendingPathComponent(name)
        // Whatever the account has under that name is its own, a link of the user's included.
        guard (try? FileManager.default.attributesOfItem(atPath: place.path)) == nil else { return }
        try? FileManager.default.createSymbolicLink(at: place, withDestinationURL: target)
    }

    /// What an agent on `id` runs with: its config root, freshly linked to the shared settings.
    func launchEnvironment(_ id: String, kind: SessionKind) -> [String: String] {
        let account = given(id, kind: kind)
        guard !account.isDefault, let directory = account.directory else { return [:] }
        var environment = account.environment
        // Linked again at each launch: a skill folder or rules made since the account was added
        // would otherwise never reach it.
        if FileManager.default.fileExists(atPath: directory.path) {
            let home = AgentAccount(id: AgentAccount.defaultID, kind: kind, name: "Default").homeDirectory
            for item in kind.adapter?.sharedItems ?? [] { Self.link(item, from: home, into: directory) }
        }
        if kind == .claude, AccountSharing.isOn(.mcpServers, for: account) { environment["HT_MCP_SHARED"] = "1" }
        return environment
    }

    // MARK: - Identity

    /// The email an account is signed in as, read from the CLI's own files; nil when signed out.
    nonisolated static func signedInEmail(_ account: AgentAccount) -> String? {
        account.kind.adapter?.signedInEmail(home: account.homeDirectory, isDefault: account.isDefault)
    }

    nonisolated static func jwtEmail(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return claims["email"] as? String
    }
}
