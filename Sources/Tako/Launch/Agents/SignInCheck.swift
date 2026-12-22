import Foundation

/// When an account's sign-in ends, asked of the CLI itself (`claude auth status`, which prints it
/// since 2.1.318). Tako never opens the sign-in. Codex and agy don't say, so only their failures do.
enum SignInCheck {
    struct Status: Equatable {
        var loggedIn: Bool
        /// The latest it can end; it may end sooner. Nil when no date is known (an API key).
        var endsAt: Date?
    }

    /// Days ahead the user is told.
    static let warningDays: Double = 3

    static func status(from output: Data) -> Status? {
        guard let json = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
              let loggedIn = json["loggedIn"] as? Bool else { return nil }
        return Status(loggedIn: loggedIn, endsAt: date(json["loginExpiresAt"]))
    }

    private static func date(_ value: Any?) -> Date? {
        if let text = value as? String { return LimitStop.timestamp(text) }
        // Seconds or milliseconds since 1970.
        return (value as? Double).map { Date(timeIntervalSince1970: $0 > 100_000_000_000 ? $0 / 1000 : $0) }
    }

    /// "Sign-in ends Fri, Dec 25 at 9:00 AM" in its last days; nil before that.
    static func warning(endsAt: Date?, now: Date = Date()) -> String? {
        guard let endsAt, endsAt.timeIntervalSince(now) < warningDays * 86400 else { return nil }
        return endsAt > now ? "Sign-in ends \(LimitStop.when(endsAt, now: now))" : "Sign-in may have ended"
    }

    /// Runs the CLI for one account. Blocks; call off the main thread. Nil when it couldn't say.
    static func run(_ account: AgentAccount, executable: String) -> Status? {
        var environment = ProcessInfo.processInfo.environment
        // The account's own folder, or none at all: naming the default one would be another sign-in.
        environment["CLAUDE_CONFIG_DIR"] = nil
        environment.merge(account.environment) { _, new in new }
        // Signed out it exits 1, which reads as nil here: there is no end date to warn about.
        return runProcess(executable, ["auth", "status"], timeout: 15, environment: environment).flatMap { status(from: Data($0.utf8)) }
    }

    /// The real `command` on the login shell's PATH, not Tako's wrapper.
    static func executable(_ command: String) -> String? {
        let path = InstalledAgents.loginPATH() ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        let skipped = Set([AgentIntegration.binDirectory.path, ControlPaths.legacySupportDirectory.appendingPathComponent("bin").path]
            .map { ($0 as NSString).standardizingPath })
        return path.split(separator: ":").map { (String($0) as NSString).standardizingPath }
            .filter { !skipped.contains($0) }
            .map { ($0 as NSString).appendingPathComponent(command) }
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }
}

extension SessionStore {
    /// At launch and once a day: asks each Claude account when its sign-in ends, and says so while
    /// there is still time to sign in without an agent stopping first.
    func watchSignIns() {
        guard persists else { return }
        checkSignIns()
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + 86400) { [weak self] in self?.watchSignIns() }
    }

    private func checkSignIns() {
        let accounts = AccountStore.shared.accounts(for: .claude)
        DispatchQueue.global(qos: .utility).async {
            guard let claude = SignInCheck.executable("claude") else { return }
            let ends = accounts.map { ($0, SignInCheck.run($0, executable: claude)?.endsAt) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    for (account, date) in ends { AccountStore.shared.signInEnds[account.key] = date }
                    let soon = ends.compactMap { account, date in SignInCheck.warning(endsAt: date).map { "\(account.name): \($0)." } }
                    // Once a day, however often Tako starts.
                    let today = Calendar.current.startOfDay(for: Date()), key = "signInWarnedOn"
                    guard !soon.isEmpty, UserDefaults.standard.object(forKey: key) as? Date != today else { return }
                    UserDefaults.standard.set(today, forKey: key)
                    self.report(UserFacingError(headline: "A Claude sign-in is about to end.",
                                                detail: soon.joined(separator: " ") + " Sign in again in Settings › Accounts before agents on it stop."))
                }
            }
        }
    }
}
