import AppKit
import Combine

/// Usage limits only arrive with an agent's turns (Claude's statusLine, Codex's session log, `agy usage`), so
/// the last reading is kept on disk and shown from launch instead of an empty footer.
extension SessionStore {
    struct SavedUsage: Codable {
        var claude: RateLimits?
        var codex: RateLimits?
        var agy: RateLimits?
        var accounts: [String: RateLimits]
        /// Nil in files from before Tako kept it.
        var owners: UsageOwners?

        static func read(_ data: Data) -> SavedUsage? {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(SavedUsage.self, from: data)
        }

        func data() -> Data? {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return try? encoder.encode(self)
        }
    }

    private static var usageFile: URL { ControlPaths.supportDirectory.appendingPathComponent("usage.json") }

    /// The limits of the account `session` runs on; nil until that account has reported. Another
    /// account's numbers are never shown for it. A cloud agent has what it said itself, or else its
    /// account's when it runs on this Mac's sign-in: the box's own may be anybody's.
    func limits(for session: TerminalSession) -> RateLimits? {
        let account = AccountStore.shared.given(session.spec.account, kind: session.kind)
        guard session.spec.isCloud else { return reading(of: account) }
        return session.usage.limits ?? (CloudSessions.active?.signIns.isOnAccount(session.id) == true ? reading(of: account) : nil)
    }

    /// An account's last reading, its own only.
    func reading(of account: AgentAccount) -> RateLimits? {
        accountLimits[account.key] ?? (account.isDefault ? onlyAccountsLimits(account.kind) : nil)
    }

    // MARK: - Whose they are

    /// Drops `account`'s numbers when `email` is not who they are from.
    func checkOwner(of account: AgentAccount, email: String?) {
        // Signed out, or agy has yet to answer: the numbers may still be theirs.
        guard let email else { return }
        switch usageOwners.meet(email, of: account) {
        case .same: return
        // Also readings saved before Tako kept whose they are.
        case .first: break
        case .another: forgetLimits(of: account)
        }
        saveUsage()
    }

    private func forgetLimits(of account: AgentAccount) {
        guard let forgotten = reading(of: account) else { return }
        accountLimits[account.key] = nil
        // The CLI's last reading may be another account's.
        switch account.kind {
        case .claude: if forgotten.matches(rateLimits) { rateLimits = nil }
        case .codex: if forgotten.matches(codexRateLimits) { codexRateLimits = nil }
        case .agy: if forgotten.matches(agyRateLimits) { agyRateLimits = nil }
        case .kumo, .shell, .server, .browser: break
        }
    }

    /// Looks up again who is signed in, off the main thread: Claude's file is a large one.
    func checkOwners(of accounts: [AgentAccount]? = nil) {
        // Every look at agy runs it, so only while there are numbers that could be someone else's.
        let asked = (accounts ?? AccountUsages.known()).filter { $0.kind != .agy || agyRateLimits != nil }
        let who = whoIsSignedIn
        DispatchQueue.global(qos: .utility).async {
            let emails = Self.signedIn(asked, who)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    asked.forEach { self?.checkOwner(of: $0, email: emails[$0.key]) }
                }
            }
        }
    }

    private nonisolated static func signedIn(_ accounts: [AgentAccount], _ who: (AgentAccount) -> String?) -> [String: String] {
        Dictionary(accounts.compactMap { account in who(account).map { (account.key, $0) } }) { first, _ in first }
    }

    /// Signing in happens in a browser or another terminal: coming back to Tako looks again, and
    /// so does agy's answer, which arrives later than the question.
    private func watchOwners() {
        let center = NotificationCenter.default
        ownerWatch = center.publisher(for: NSApplication.didBecomeActiveNotification)
            .merge(with: center.publisher(for: AgyCLI.signInChanged))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.checkOwners() } }
    }

    /// The CLI's last reading, when it has one account, so there is no question whose it is.
    private func onlyAccountsLimits(_ kind: SessionKind) -> RateLimits? {
        guard AccountStore.shared.accounts(for: kind).count == 1 else { return nil }
        switch kind {
        case .claude: return rateLimits
        case .codex: return codexRateLimits
        case .agy: return agyRateLimits
        case .kumo, .shell, .server, .browser: return nil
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

    // MARK: - On disk

    var savedUsage: SavedUsage {
        SavedUsage(claude: rateLimits, codex: codexRateLimits, agy: agyRateLimits, accounts: accountLimits, owners: usageOwners)
    }

    func saveUsage() {
        guard persists else { return }
        let saved = savedUsage, url = Self.usageFile
        Self.persistQueue.async { try? saved.data()?.write(to: url, options: .atomic) }
    }

    /// The saved reading as it was, with its age, then each Codex account's newest session log, which is
    /// usually fresher and needs no turn. Nothing shows before it is known whose it is.
    func loadUsage() {
        let saved = (try? Data(contentsOf: Self.usageFile)).flatMap(SavedUsage.read) ?? SavedUsage(accounts: [:])
        let accounts = AccountUsages.known().filter { $0.kind != .agy || saved.agy != nil }
        let who = whoIsSignedIn
        DispatchQueue.global(qos: .userInitiated).async {
            let emails = Self.signedIn(accounts, who)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    self?.restore(saved, signedIn: emails)
                    self?.watchOwners()
                }
            }
            let logs = accounts.filter { $0.kind == .codex }.compactMap { account in
                CodexUsage.newestReading(in: account.homeDirectory).map { (account, $0) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in self?.takeLogs(logs) }
            }
        }
    }

    /// Puts back what was saved, less the numbers of anyone who isn't signed in any more because
    /// somebody else is. `signedIn` is by account key.
    func restore(_ saved: SavedUsage, signedIn: [String: String]) {
        if rateLimits == nil { rateLimits = saved.claude }
        if codexRateLimits == nil { codexRateLimits = saved.codex }
        if agyRateLimits == nil { agyRateLimits = saved.agy }
        accountLimits.merge(saved.accounts) { current, _ in current }
        if let owners = saved.owners { usageOwners.restore(owners) }
        for account in AccountUsages.known() { checkOwner(of: account, email: signedIn[account.key]) }
    }

    /// The last reading in each Codex account's logs, where it is the account's own.
    func takeLogs(_ logs: [(AgentAccount, CodexUsage.Reading)]) {
        for (account, reading) in logs {
            // An agent may have asked its app-server meanwhile, which is newer than any log.
            guard let limits = reading.limits, let at = reading.at, usageOwners.counts(logAt: at, for: account),
                  (accountLimits[account.key]?.readAt ?? .distantPast) < at else { continue }
            record(limits.read(at: at), of: account)
        }
        let preferred = "codex/\(AccountStore.shared.preferredID(for: .codex))"
        guard !logs.isEmpty, let limits = accountLimits[preferred] else { return }
        codexRateLimits = limits
        saveUsage()
    }
}
