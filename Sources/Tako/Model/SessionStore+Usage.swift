import Foundation

/// Usage limits only arrive with an agent's turns (Claude's statusLine, Codex's session log, `agy usage`), so
/// the last reading is kept on disk and shown from launch instead of an empty footer.
extension SessionStore {
    private struct SavedUsage: Codable {
        var claude: RateLimits?
        var codex: RateLimits?
        var agy: RateLimits?
        var accounts: [String: RateLimits]
    }

    private static var usageFile: URL { ControlPaths.supportDirectory.appendingPathComponent("usage.json") }

    /// `accountLimits` key for the account `session` runs on: "claude/default", "codex/work".
    func limitsKey(for session: TerminalSession) -> String {
        "\(session.kind.rawValue)/\(session.spec.account ?? AgentAccount.defaultID)"
    }

    /// The limits of the account `session` runs on; nil until that account has reported. Another
    /// account's numbers are never shown for it. A box has its own sign-in, which may not be this
    /// Mac's, so a cloud agent has only what it said itself.
    func limits(for session: TerminalSession) -> RateLimits? {
        session.spec.isCloud ? session.usage.limits : reading(of: AccountStore.shared.given(session.spec.account, kind: session.kind))
    }

    /// An account's last reading, its own only.
    func reading(of account: AgentAccount) -> RateLimits? {
        accountLimits[account.key] ?? (account.isDefault ? onlyAccountsLimits(account.kind) : nil)
    }

    /// Another person's sign-in replaced the one these numbers were for.
    func forgetLimits(of account: AgentAccount) {
        accountLimits[account.key] = nil
        switch account.kind {
        case .claude: rateLimits = nil
        case .codex: codexRateLimits = nil
        case .agy: agyRateLimits = nil
        case .shell, .server, .browser: break
        }
        saveUsage()
    }

    /// The CLI's last reading, when it has one account, so there is no question whose it is.
    private func onlyAccountsLimits(_ kind: SessionKind) -> RateLimits? {
        guard AccountStore.shared.accounts(for: kind).count == 1 else { return nil }
        switch kind {
        case .claude: return rateLimits
        case .codex: return codexRateLimits
        case .agy: return agyRateLimits
        case .shell, .server, .browser: return nil
        }
    }

    /// The sidebar's meters: per CLI, the account new agents start on, named when there are several.
    var usageMeters: [(name: String, limits: RateLimits)] {
        FirstRun.agentKinds.compactMap { kind in
            let accounts = AccountStore.shared
            let account = accounts.given(accounts.preferredID(for: kind), kind: kind)
            guard let limits = reading(of: account) else { return nil }
            let name = kind == .agy ? "Antigravity" : kind == .codex ? "Codex" : "Claude"
            return (accounts.accounts(for: kind).count > 1 ? "\(name) · \(account.name)" : name, limits)
        }
    }

    func saveUsage() {
        guard persists else { return }
        let saved = SavedUsage(claude: rateLimits, codex: codexRateLimits, agy: agyRateLimits, accounts: accountLimits)
        let url = Self.usageFile
        Self.persistQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(saved) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// The saved reading as it was, with its age, then each Codex account's newest session log, which is
    /// usually fresher and needs no turn.
    func loadUsage() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: Self.usageFile), let saved = try? decoder.decode(SavedUsage.self, from: data) {
            if rateLimits == nil { rateLimits = saved.claude }
            if codexRateLimits == nil { codexRateLimits = saved.codex }
            if agyRateLimits == nil { agyRateLimits = saved.agy }
            for (key, limits) in saved.accounts where accountLimits[key] == nil { accountLimits[key] = limits }
        }
        let accounts = AccountStore.shared.accounts(for: .codex)
        DispatchQueue.global(qos: .utility).async {
            let readings: [(String, RateLimits)] = accounts.compactMap { account in
                guard let log = CodexUsage.newestLog(in: account.homeDirectory),
                      let limits = CodexUsage.tail(of: log).flatMap({ CodexUsage.latest(in: $0) })?.limits else { return nil }
                let written = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.modificationDate] as? Date
                return ("codex/\(account.id)", written.map(limits.read(at:)) ?? limits)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, !readings.isEmpty else { return }
                    // An agent may have asked its app-server meanwhile, which is newer than any log.
                    for (key, limits) in readings
                    where (self.accountLimits[key]?.readAt ?? .distantPast) < (limits.readAt ?? .distantPast) { self.accountLimits[key] = limits }
                    let preferred = "codex/\(AccountStore.shared.preferredID(for: .codex))"
                    if let limits = self.accountLimits[preferred] { self.codexRateLimits = limits }
                    self.saveUsage()
                }
            }
        }
    }
}
