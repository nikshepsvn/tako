import AppKit
import Combine

/// One account as an accounts screen reads it: who it is, how much of each limit is used, when
/// that was read, and why anything is unknown. No views and no wording left to work out: a screen
/// draws `AccountUsages.all` as it is.
struct AccountUsage: Identifiable, Equatable {
    enum SignIn: Equatable {
        case signedIn(as: String)
        case signedOut
        /// The CLI hasn't said, and why.
        case unknown(String)
    }

    /// One limit: "5 hours", "Week", or a week of one model ("Week, Opus").
    struct Window: Identifiable, Equatable {
        enum Use: Equatable {
            /// Percent used, 0 to 100.
            case known(Double)
            case unknown(String)
        }

        let name: String
        let use: Use
        /// Still ahead; nil when the CLI gave none or it has passed.
        let resetsAt: Date?
        /// One model's limit may have been read earlier than the rest.
        let readAt: Date?

        var id: String { name }
        var used: Double? { if case .known(let percent) = use { return percent } else { return nil } }
        var left: Double? { used.map { 100 - $0 } }
    }

    enum Refresh: Equatable {
        case ready
        case running
        /// Asking wouldn't answer, and why.
        case unavailable(String)
    }

    let account: AgentAccount
    let signIn: SignIn
    /// When the sign-in ends, where the CLI says.
    let signInEnds: Date?
    /// New agents of its kind start on it.
    let isPreferred: Bool
    /// Empty when nothing is known, and then `unknown` says why.
    let windows: [Window]
    let unknown: String?
    /// When the account last reported anything.
    let readAt: Date?
    let refresh: Refresh
    /// Why the last refresh failed, while an older reading is still shown.
    let problem: String?

    var id: String { account.key }

    /// What was found out about an account, apart from its usage.
    struct Facts {
        var email: String?
        var isInstalled = true
        var isRefreshing = false
        var problem: String?
        var signInEnds: Date?
        var isPreferred = false
    }

    init(_ account: AgentAccount, limits: RateLimits?, facts: Facts, now: Date = Date()) {
        self.account = account
        signInEnds = facts.signInEnds
        isPreferred = facts.isPreferred
        if let email = facts.email {
            signIn = .signedIn(as: email)
        } else {
            signIn = account.kind.canTellSignIn ? .signedOut : .unknown("\(account.kind.displayName) hasn't said who is signed in")
        }
        let blocked = Self.blocked(account.kind, signIn: signIn, facts: facts)
        refresh = blocked.map(Refresh.unavailable) ?? (facts.isRefreshing ? .running : .ready)
        // Signed out, an old reading may be of whoever was signed in before.
        let shown = blocked == nil ? limits : nil
        windows = shown.map { Self.windows($0, kind: account.kind, now: now) } ?? []
        readAt = windows.isEmpty ? nil : windows.compactMap(\.readAt).max()
        unknown = windows.isEmpty ? blocked ?? facts.problem ?? (facts.isRefreshing ? "Reading it now" : "Not read yet") : nil
        problem = windows.isEmpty ? nil : facts.problem
    }

    /// Why there can be no usage to read, if so.
    private static func blocked(_ kind: SessionKind, signIn: SignIn, facts: Facts) -> String? {
        if !facts.isInstalled { return "\(kind.displayName) isn't installed" }
        if signIn == .signedOut { return "Not signed in" }
        if kind == .codex, facts.email == CodexAdapter.apiKeyIdentity { return "An API key has no plan limits" }
        return nil
    }

    private static func windows(_ limits: RateLimits, kind: SessionKind, now: Date) -> [Window] {
        func window(_ name: String, _ percent: Double?, _ reset: Date?, _ readAt: Date?) -> Window {
            let use: Window.Use
            if let reset, reset <= now {
                use = .unknown("Reset since it was read")
            } else {
                use = percent.map(Window.Use.known) ?? .unknown("Not in the last reading")
            }
            return Window(name: name, use: use, resetsAt: reset.flatMap { $0 > now ? $0 : nil }, readAt: readAt)
        }
        let scoped = (limits.scoped ?? []).map {
            window("\($0.isWeekly ? "Week" : "5 hours"), \($0.name)", $0.percent, $0.resets, $0.readAt ?? limits.readAt)
        }
        // agy has no account-wide windows, only its model groups; the pair is the tighter group's.
        if kind == .agy, !scoped.isEmpty { return scoped }
        guard limits.fiveHourPercent != nil || limits.sevenDayPercent != nil else { return scoped }
        return [window("5 hours", limits.fiveHourPercent, limits.fiveHourResets, limits.readAt),
                window("Week", limits.sevenDayPercent, limits.sevenDayResets, limits.readAt)] + scoped
    }
}

/// Every Claude, Codex and agy account with its usage, kept current, and asked again on request.
/// Asking runs the CLI's own report (`AccountProbe`), never a turn.
@MainActor
final class AccountUsages: ObservableObject {
    @Published private(set) var all: [AccountUsage] = []

    typealias Ask = @Sendable (AgentAccount) -> Result<RateLimits, AccountProbe.Problem>
    typealias Identify = (AgentAccount) -> String?
    typealias IsInstalled = @MainActor (SessionKind) -> Bool

    /// Opening the screen asks again only about readings older than this.
    static let freshFor: TimeInterval = 5 * 60
    /// One at a time: each question starts a whole CLI.
    private static let queue = DispatchQueue(label: "dev.tako.accounts.usage", qos: .userInitiated)

    private weak var store: SessionStore?
    private let ask: Ask
    private let identify: Identify
    private let isInstalled: IsInstalled
    private var emails: [String: String] = [:]
    private var running: Set<String> = []
    private var problems: [String: String] = [:]
    private var subscriptions: Set<AnyCancellable> = []

    init(store: SessionStore, ask: @escaping Ask = { AccountProbe.read($0) },
         identify: @escaping Identify = { AccountStore.signedInEmail($0) },
         isInstalled: @escaping IsInstalled = { InstalledAgents.shared.isInstalled($0) }) {
        self.store = store
        self.ask = ask
        self.identify = identify
        self.isInstalled = isInstalled
        identifyAll()
        // After the change, not during it: @Published and objectWillChange both speak first.
        store.$accountLimits.map { _ in () }
            .merge(with: AccountStore.shared.objectWillChange, InstalledAgents.shared.$kinds.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.update() } }
            .store(in: &subscriptions)
    }

    /// The accounts of one CLI, the default first.
    func accounts(_ kind: SessionKind) -> [AccountUsage] { all.filter { $0.account.kind == kind } }

    /// Reads again who is signed in: that changes in a sign-in terminal, in another window.
    func identifyAll() {
        for account in Self.known() {
            let email = identify(account)
            // Somebody else signed in: the old numbers are not theirs.
            if let before = emails[account.key], let email, before != email { store?.forgetLimits(of: account) }
            if let email { emails[account.key] = email } else { emails[account.key] = nil }
        }
        update()
    }

    /// Asks again about every account with no reading, or an old one.
    func refreshStale(now: Date = Date()) {
        for usage in all where usage.readAt.map({ now.timeIntervalSince($0) > Self.freshFor }) ?? true { refresh(usage.account) }
    }

    func refreshAll() { all.forEach { refresh($0.account) } }

    func refresh(_ account: AgentAccount) {
        guard all.first(where: { $0.account == account })?.refresh == .ready else { return }
        running.insert(account.key)
        update()
        let ask = self.ask
        Self.queue.async {
            let answer = ask(account)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in self?.finish(account, answer) }
            }
        }
    }

    private func finish(_ account: AgentAccount, _ answer: Result<RateLimits, AccountProbe.Problem>) {
        running.remove(account.key)
        switch answer {
        case .success(let limits):
            problems[account.key] = nil
            store?.record(limits.read(at: Date()), kind: account.kind, key: account.key)
        case .failure(let problem):
            problems[account.key] = problem.words(account.kind)
        }
        identifyAll()
    }

    private static func known() -> [AgentAccount] { FirstRun.agentKinds.flatMap { AccountStore.shared.accounts(for: $0) } }

    private func update() {
        let accounts = AccountStore.shared
        let latest = Self.known().map { account in
            AccountUsage(account, limits: store?.reading(of: account), facts: AccountUsage.Facts(
                email: emails[account.key], isInstalled: isInstalled(account.kind),
                isRefreshing: running.contains(account.key), problem: problems[account.key],
                signInEnds: accounts.signInEnds[account.key], isPreferred: accounts.preferredID(for: account.kind) == account.id))
        }
        if latest != all { all = latest }
    }
}
