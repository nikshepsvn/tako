import Foundation

/// A failure as the user reads it: a short headline and the explanation under it. Kept as two
/// parts from where it happens, so nothing has to guess where the headline ends.
struct UserFacingError: Equatable {
    let headline: String
    let detail: String

    init(headline: String, detail: String = "") {
        self.headline = headline
        self.detail = detail
    }

    /// Both parts as one line, for logs and for agents reading a tool's reply.
    var text: String { detail.isEmpty ? headline : headline + " " + detail }
}

/// A request Tako held for the user that ran out of time unanswered. The hook is released then,
/// so the agent's own prompt in its terminal is what is left to answer.
struct ExpiredRequest: Equatable {
    let summary: String
    let at: Date

    enum Event: Equatable {
        /// Tako let go of a held request that nobody answered.
        case expired(summary: String, at: Date)
        /// A new request is held, or this one was answered from Tako.
        case held, answered
        /// The agent's state moved; once it no longer waits, the expired request is behind it.
        case stateChanged(needsAttention: Bool)
    }

    static func reduce(_ current: ExpiredRequest?, _ event: Event) -> ExpiredRequest? {
        switch event {
        case .expired(let summary, let at): return ExpiredRequest(summary: summary, at: at)
        case .held, .answered: return nil
        case .stateChanged(let needsAttention): return needsAttention ? current : nil
        }
    }
}

/// Why an agent can't be started as chosen, and what fixes it.
enum LaunchBlock: Equatable {
    case notInstalled(SessionKind)
    case signedOut(SessionKind, account: String)
    /// Quick Ask starts agents in a folder Tako has seen; before the first agent there is none.
    case noFolderYet

    var reason: String {
        switch self {
        case .notInstalled(let kind): return "\(kind.displayName) isn't installed on this Mac."
        case .signedOut(_, let account): return "The \(account) account doesn't look signed in."
        case .noFolderYet: return "Quick Ask starts agents in a folder you've worked in. Start your first agent in Tako."
        }
    }

    var actionTitle: String {
        switch self {
        case .notInstalled: return "How to Install"
        case .signedOut: return "Sign In"
        case .noFolderYet: return "New Agent…"
        }
    }

    /// Whether the agent can't start at all. A sign-in Tako doesn't see only warns: the account may
    /// use an API key, a cloud provider or the Keychain, none of which is in the CLI's files.
    var preventsLaunch: Bool {
        if case .signedOut = self { return false }
        return true
    }

    /// The default account and agy never warn about sign-in: Tako can't tell for either.
    static func check(kind: SessionKind, installed: Bool, accountName: String, isDefaultAccount: Bool,
                      signedIn: Bool) -> LaunchBlock? {
        guard kind.isAgent else { return nil }
        if !installed { return .notInstalled(kind) }
        if !isDefaultAccount, kind.canTellSignIn, !signedIn { return .signedOut(kind, account: accountName) }
        return nil
    }

    /// Quick Ask: the kind must be installed, and there must be a folder to start in.
    static func quickAsk(kind: SessionKind, installed: Bool, hasFolder: Bool) -> LaunchBlock? {
        if !installed { return .notInstalled(kind) }
        return hasFolder ? nil : .noFolderYet
    }
}

extension SessionKind {
    /// Whether Tako can read this CLI's sign-in state from its files.
    var canTellSignIn: Bool { self == .claude || self == .codex }

    /// Where the CLI's own install instructions are.
    var installPage: URL? {
        switch self {
        case .claude: return URL(string: "https://docs.anthropic.com/en/docs/claude-code")
        case .codex: return URL(string: "https://github.com/openai/codex")
        case .agy: return URL(string: "https://antigravity.google")
        case .kumo, .shell, .server, .browser: return nil
        }
    }
}

/// The empty workspace's first-run checklist: an agent CLI installed, signed in, first agent started.
enum FirstRun {
    struct Facts: Equatable {
        /// nil until Tako has looked at the PATH.
        var installed: Set<SessionKind>?
        /// Kinds whose default account Tako can see is signed in.
        var signedIn: Set<SessionKind>
        var agentStarted: Bool
    }

    enum StepID: String { case install, signIn, start }

    struct Step: Equatable, Identifiable {
        let id: StepID
        let title: String
        let detail: String
        let done: Bool
    }

    static let agentKinds: [SessionKind] = [.claude, .codex, .agy]

    /// Set once any agent has run in Tako.
    static let startedKey = "firstRun.agentStarted"

    /// Someone upgrading has used Tako already: no checklist for them.
    static func settle(existingInstall: Bool, defaults: UserDefaults = .standard) {
        if existingInstall, defaults.object(forKey: startedKey) == nil { defaults.set(true, forKey: startedKey) }
    }

    static func noteAgentStarted(defaults: UserDefaults = .standard) {
        if !defaults.bool(forKey: startedKey) { defaults.set(true, forKey: startedKey) }
    }

    /// Done once the first agent has started: by then the rest evidently worked.
    static func isComplete(_ facts: Facts) -> Bool { facts.agentStarted }

    static func steps(_ facts: Facts) -> [Step] {
        let installed = agentKinds.filter { facts.installed?.contains($0) ?? false }
        let signedIn = facts.agentStarted || installed.contains { facts.signedIn.contains($0) || !$0.canTellSignIn }
        return [
            Step(id: .install, title: "Install an agent",
                 detail: installed.isEmpty
                    ? (facts.installed == nil ? "Looking for Claude Code, Codex and Antigravity…" : "Claude Code, Codex or Antigravity, from its own site.")
                    : installed.map(\.displayName).joined(separator: ", ") + " found.",
                 done: facts.agentStarted || !installed.isEmpty),
            Step(id: .signIn, title: "Sign in",
                 detail: signedIn ? "Signed in." : "Opens a terminal with the agent's own sign-in.",
                 done: signedIn),
            Step(id: .start, title: "Start your first agent",
                 detail: "It works in its own terminal; you answer when it asks.",
                 done: facts.agentStarted),
        ]
    }
}

extension SessionStore {
    /// A failure the user should hear about that has no view of its own to show it (a save that
    /// didn't land): logged, then shown once by the window.
    func report(_ error: UserFacingError) {
        EventLog.record("error", error.text)
        lastError = error
    }
}
