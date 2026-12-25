import Foundation

/// Signs cloud agents in as the account they were given, on any number of boxes: asks the user
/// once per account, sends what a box needs with each start, and renews it from this Mac before it
/// ends or when it changes here. Nothing goes to a box for an account the user hasn't agreed to;
/// its CLI then signs in on the box itself.
@MainActor
final class CloudSignIns: ObservableObject {
    static let shared = CloudSignIns()

    /// Where sign-ins come from. Blocking, so read off the main thread.
    struct Sources: Sendable {
        var codex: @Sendable (AgentAccount, _ refresh: Bool) -> CodexSignIn.Answer = { CodexSignIn.read($0, refresh: $1) }
        var changedAt: @Sendable (AgentAccount) -> Date? = { CodexSignIn.changedAt($0) }
        var claudeToken: @Sendable (AgentAccount) -> String? = { Vault.read(CloudSignIns.service($0)) }
        var hasClaudeToken: @Sendable (AgentAccount) -> Bool = { Vault.has(CloudSignIns.service($0)) }
        var removeClaudeToken: @Sendable (AgentAccount) throws -> Void = { try Vault.remove(CloudSignIns.service($0)) }
        var usesClaudeToken = CloudSettings.usesClaudeToken
        var now: @Sendable () -> Date = { Date() }
        var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    }

    typealias Ask = @MainActor (_ title: String, _ message: String) async -> Bool
    typealias Note = @MainActor (String) -> Void
    /// Runs a script on a running box with these variables; whether it went well.
    typealias Send = @MainActor (_ box: String, _ script: String, _ env: [String: String]) async -> Bool

    /// One agent on a box, and the sign-in it was given.
    struct Use: Equatable {
        var account: AgentAccount
        var box: String
        var way: BoxSignIn.Way
        var secret: Secret?
    }

    /// What is wrong with an account's sign-in on this Mac, by account key.
    @Published private(set) var trouble: [String: String] = [:]
    /// Claude accounts with a token in the Keychain, as of the last `refresh`.
    @Published private(set) var claudeTokens: Set<String> = []
    /// Sign-ins waiting for the user on a box, by session.
    @Published var logins: [UUID: BoxLogin] = [:]
    @Published var queue = SignInQueue()
    /// The box each of them waits on, which also names its project.
    var boxNames: [UUID: String] = [:]
    /// The account whose token field is open in Settings › Accounts.
    @Published var addingToken: String?

    var send: Send = { _, _, _ in false }
    let sources: Sources
    let grants: SignInGrants
    private(set) var uses: [UUID: Use] = [:]
    /// Why each agent's card shows a sign-in problem, where `look` found one.
    var flagged: [UUID: Problem] = [:]
    enum Problem: Equatable { case onMac, refused, waiting }
    /// The state change each agent's screen was last read for.
    var looked: [UUID: Date] = [:]
    /// Agents whose box asks for a new sign-in at their next start.
    var signingInAgain: Set<UUID> = []
    private var held: [String: Held] = [:]
    private var reading: [String: Task<Held, Never>] = [:]
    private var asking: [String: Task<Bool, Never>] = [:]
    /// By account key, then box: when a sign-in went there.
    private var onTheWay: [String: [String: Date]] = [:]
    /// Boxes about to stop, since when: nothing is renewed there for a minute.
    private var stopping: [String: Date] = [:]
    /// When every box still holding a sign-in nobody shares was last told, reachable or not.
    private var toldAll = Date.distantPast
    private var renewing = false
    private var usageAsked: [String: Date] = [:]

    init(sources: Sources = Sources(), grants: SignInGrants = SignInGrants()) {
        self.sources = sources
        self.grants = grants
    }

    /// The Keychain service of a Claude account's token; the default account's is the one Tako always had.
    nonisolated static func service(_ account: AgentAccount) -> String {
        account.isDefault ? Vault.claudeTokenService : Vault.claudeTokenService + "." + account.id
    }

    // MARK: - An agent starts

    /// Whether `signIn` may end in a question, which should come before a box starts.
    func decidesFirst(_ account: AgentAccount, attended: Bool) -> Bool { attended && grants[account] == nil }

    /// How an agent on `account` signs in on its box. `ask` is nil when the user isn't there: then
    /// nothing is sent that they haven't agreed to before.
    func signIn(_ account: AgentAccount, session: UUID? = nil, ask: Ask?, note: Note) async -> BoxSignIn {
        let again = session.map { signingInAgain.contains($0) } ?? false
        let onBox = BoxSignIn(kind: account.kind, account: account.id, way: .box, signInAgain: again)
        if again { return onBox }
        switch account.kind {
        case .codex: return await codex(account, ask: ask, note: note) ?? onBox
        case .claude: return await claude(account, ask: ask, note: note) ?? onBox
        default: return onBox
        }
    }

    /// Nil when Codex signs in on the box instead.
    private func codex(_ account: AgentAccount, ask: Ask?, note: Note) async -> BoxSignIn? {
        let choice = grants[account]
        if choice == .declined { return nil }
        if choice == nil, ask == nil {
            note("Codex signs in on the box itself: Tako sends this Mac's sign-in only once you have agreed to it, in Settings › Accounts.")
            return nil
        }
        let answer = await current(account).answer
        guard let found = Self.sendable(account, answer) else {
            guard choice != nil else {
                note("\(Self.problem(answer, account)) Codex signs in on the box itself.")
                return nil
            }
            // Agreed to, so the fix is on this Mac, once for all boxes; the card offers it.
            trouble[account.key] = Self.problem(answer, account)
            note(Self.problem(answer, account))
            return BoxSignIn(kind: .codex, account: account.id, way: .sent)
        }
        guard await agreed(account, owner: found.owner, question: found.question, ask: ask, note: note) else { return nil }
        trouble[account.key] = nil
        return found.signIn
    }

    /// Nil when Claude signs in on the box instead, each account in a folder of its own there.
    /// Never this Mac's own Claude login: Anthropic doesn't let other apps pass that on.
    private func claude(_ account: AgentAccount, ask: Ask?, note: Note) async -> BoxSignIn? {
        let sources = sources
        guard sources.usesClaudeToken else { return nil }
        let has = await Task.detached { sources.hasClaudeToken(account) }.value
        if has { claudeTokens.insert(account.key) } else { claudeTokens.remove(account.key) }
        var why = "it has no token for cloud boxes"
        if has {
            let owner = CodexSignIn.owner(account.key)
            if await agreed(account, owner: owner, question: SignInWords.claude(account), ask: ask, note: note) {
                if let token = await Task.detached(operation: { sources.claudeToken(account) }).value, Vault.isPlainToken(token) {
                    return BoxSignIn(kind: .claude, account: account.id, way: .sent, secret: Secret(token))
                }
                why = "macOS didn't let Tako read its token"
            } else {
                why = "you haven't agreed to send its token to boxes"
            }
        }
        note("Claude signs in on the box itself: \(why). See Settings › Accounts.")
        return nil
    }

    private func agreed(_ account: AgentAccount, owner: String, question: String, ask: Ask?, note: Note) async -> Bool {
        switch grants[account] {
        case .shared(owner)?: return true
        case .declined?: return false
        case .shared?: note(Self.somebodyElse(account))
        case nil: break
        }
        guard let ask else { return false }
        // One question, however many agents start together; an answer that comes late still counts.
        let open = asking[account.key] ?? Task {
            let yes = await ask(SignInWords.title, question)
            asking[account.key] = nil
            objectWillChange.send()
            grants[account] = yes ? .shared(owner: owner) : .declined
            return yes
        }
        asking[account.key] = open
        note(SignInWords.asking(account, Int(Self.patience)))
        let pause = sources.pause
        if let yes = await Patience.value(of: open, orAfter: { await pause(Self.patience) }) { return yes }
        note(SignInWords.unanswered(account))
        return false
    }

    /// Seconds an agent's start waits for the answer, as for the env files.
    nonisolated static let patience = 120.0

    func isAsking(_ account: AgentAccount) -> Bool { asking[account.key] != nil }

    /// The last look before `signIn` goes to `box`: it was read when the start began, and the user
    /// may have stopped sharing since. The box then gets nothing and its CLI signs in there.
    func lastCheck(_ signIn: BoxSignIn?, account: AgentAccount?, box: String, note: Note) -> BoxSignIn? {
        guard let signIn, let account, signIn.way == .sent else { return signIn }
        guard case .shared? = grants[account] else {
            note(SignInWords.stoppedMeanwhile(account))
            return BoxSignIn(kind: account.kind, account: account.id, way: .box)
        }
        onTheWay[account.key, default: [:]][box] = sources.now()
        hold(signIn, account, box)
        return signIn
    }

    /// The agent runs with it. If sharing ended while the setup did its work, the sign-in may have
    /// landed after it was taken off, so it is taken off again.
    func started(_ id: UUID, _ signIn: BoxSignIn, account: AgentAccount, box: String) {
        uses[id] = Use(account: account, box: box, way: signIn.way, secret: signIn.secret)
        signingInAgain.remove(id)
        guard signIn.way == .sent else { return }
        onTheWay[account.key]?[box] = nil
        hold(signIn, account, box)
        if case .shared? = grants[account] { return }
        Task { await takeOff(account, [box]) }
    }

    /// Claude's token goes with its agent; Codex's is in a file for the whole box.
    private func hold(_ signIn: BoxSignIn, _ account: AgentAccount, _ box: String) {
        guard account.kind == .codex, signIn.secret != nil else { return }
        grants.holding[account.key, default: [:]][box] = signIn.expires?.timeIntervalSince1970 ?? 0
    }

    /// Boxes that may have the account's sign-in, without those where it has ended by now.
    private func holders(_ key: String) -> Set<String> {
        let now = sources.now().timeIntervalSince1970
        guard let all = grants.holding[key] else { return [] }
        let live = all.filter { $0.value == 0 || $0.value > now }
        if live.count != all.count { grants.holding[key] = live }
        return Set(live.keys)
    }

    /// Boxes a sign-in was sent to in the last minutes with no word yet that the agent started: it
    /// may still arrive there, also when the start failed.
    private func pending(_ key: String) -> Set<String> {
        let now = sources.now()
        onTheWay[key] = onTheWay[key]?.filter { now.timeIntervalSince($0.value) < 10 * 60 }
        return Set((onTheWay[key] ?? [:]).keys)
    }

    func ended(_ id: UUID) {
        uses[id] = nil
        logins[id] = nil
        queue.drop(id)
        boxNames[id] = nil
        looked[id] = nil
        flagged[id] = nil
        signingInAgain.remove(id)
    }

    /// With the next renewal, also when nothing changed here.
    func sendAgainSoon(_ id: UUID) { uses[id]?.secret = nil }

    /// The agent runs on this Mac's sign-in, so what this Mac knows of the account holds for it.
    func isOnAccount(_ id: UUID) -> Bool { uses[id]?.way == .sent }

    // MARK: - Codex's token on this Mac

    private struct Held: Sendable {
        var answer: CodexSignIn.Answer
        var changedAt: Date?
        var readAt: Date
        /// Codex was asked for a new token and gave none; the old one works until it ends.
        var couldNotRenew = false

        /// Codex is a process: not asked again without a reason, nor every minute with one.
        func isCurrent(changedAt: Date?, now: Date) -> Bool {
            guard changedAt == self.changedAt else { return false }
            if case .access(let access) = answer, now < access.renewAt { return true }
            return now.timeIntervalSince(readAt) < 5 * 60
        }
    }

    private func current(_ account: AgentAccount, force: Bool = false) async -> Held {
        if let open = reading[account.key] { return await open.value }
        let known = force ? nil : held[account.key]
        let sources = sources
        let look = Task.detached { Self.look(account, known: known, sources: sources) }
        reading[account.key] = look
        let found = await look.value
        reading[account.key] = nil
        held[account.key] = found
        return found
    }

    private nonisolated static func look(_ account: AgentAccount, known: Held?, sources: Sources) -> Held {
        let now = sources.now()
        if let known, known.isCurrent(changedAt: sources.changedAt(account), now: now) { return known }
        var held = Held(answer: sources.codex(account, false), readAt: now)
        if case .access(let access) = held.answer, access.renewAt <= now {
            let newer = sources.codex(account, true)
            if case .access(let next) = newer, next.expires > access.expires {
                held.answer = newer
            } else {
                held.couldNotRenew = true
                if access.expires <= now { held.answer = newer == held.answer ? .signedOut : newer }
            }
        }
        // A Codex too busy to answer says nothing about the token it gave before.
        if var known, held.answer == .noAnswer, case .access(let access) = known.answer, access.expires > now {
            known.couldNotRenew = access.renewAt <= now
            known.readAt = now
            return known
        }
        // After the refresh, which changes the file itself.
        held.changedAt = sources.changedAt(account)
        return held
    }

    private static func sendable(_ account: AgentAccount, _ answer: CodexSignIn.Answer) -> (signIn: BoxSignIn, owner: String, question: String)? {
        switch answer {
        case .access(let access):
            return (BoxSignIn(kind: .codex, account: account.id, way: .sent, secret: access.token, codexWorkspace: access.workspace,
                              expires: access.expires),
                    CodexSignIn.owner(access.workspace + (access.email ?? "")), SignInWords.codex(account, access))
        case .apiKey(let key):
            return (BoxSignIn(kind: .codex, account: account.id, way: .sent, secret: key), CodexSignIn.owner(key.value), SignInWords.codexKey(account))
        case .signedOut, .notShareable, .notInstalled, .noAnswer: return nil
        }
    }

    private static func problem(_ answer: CodexSignIn.Answer, _ account: AgentAccount) -> String {
        switch answer {
        case .notShareable: return "Codex doesn't hand out the kind of sign-in “\(account.name)” has."
        case .notInstalled: return "Codex isn't installed on this Mac, so there is no sign-in to send."
        case .noAnswer: return "This Mac's Codex didn't answer, so there was no sign-in to send."
        case .signedOut, .access, .apiKey: return "Codex's “\(account.name)” account is signed out on this Mac."
        }
    }

    private static func somebodyElse(_ account: AgentAccount) -> String {
        "\(account.kind.displayName)'s “\(account.name)” account is signed in as somebody else since you agreed to send it."
    }

    // MARK: - Renewing

    /// Once a minute while boxes run. A look at a file's date per account in use; Codex is asked,
    /// and boxes are written to, only when there is something new.
    func renew(reachable: Set<String>) async {
        guard !renewing else { return }
        renewing = true
        defer { renewing = false }
        await takeOffUnshared(reachable)
        let sent = uses.values.filter { $0.account.kind == .codex && $0.way == .sent && reachable.contains($0.box) }
        for account in Set(sent.map(\.account)) { await renew(account, reachable: reachable) }
    }

    /// Sends what the account has now to every box that has something older. False when there was
    /// nothing to send, or a box didn't take it.
    @discardableResult
    func renew(_ account: AgentAccount, reachable: Set<String>? = nil, force: Bool = false) async -> Bool {
        let now = await current(account, force: force)
        guard case .shared(let owner)? = grants[account] else { return false }
        guard let found = Self.sendable(account, now.answer) else {
            note(trouble: Self.problem(now.answer, account), of: account)
            return false
        }
        guard owner == found.owner else {
            note(trouble: Self.somebodyElse(account), of: account)
            return false
        }
        if now.couldNotRenew, case .access(let access) = now.answer {
            note(trouble: "This Mac's Codex can't renew its sign-in. Agents on boxes stop at \(SignInWords.date(access.expires)).", of: account)
        } else if trouble[account.key] != nil {
            trouble[account.key] = nil
        }
        let boxes = Set(uses.values.filter { $0.account == account && $0.way == .sent && (force || $0.secret != found.signIn.secret) }.map(\.box))
        var allTook = true
        for box in boxes where reachable?.contains(box) ?? true && !isStopping(box) {
            guard await send(box, BoxSignIn.renewScript, found.signIn.environment) else { allTook = false; continue }
            hold(found.signIn, account, box)
            for (id, use) in uses where use.box == box && use.account == account && use.way == .sent { uses[id]?.secret = found.signIn.secret }
        }
        return allTook
    }

    private func note(trouble text: String, of account: AgentAccount) {
        if trouble[account.key] != text { trouble[account.key] = text }
    }

    // MARK: - Sharing, by the user's click

    /// The user agreed in so many words, on a screen that says what a box can do with it.
    func share(_ account: AgentAccount) async {
        let owner: String?
        if account.kind == .claude {
            owner = CodexSignIn.owner(account.key)
        } else {
            owner = Self.sendable(account, await current(account, force: true).answer)?.owner
        }
        if let owner { grants[account] = .shared(owner: owner) }
        await refresh()
    }

    /// From Settings: asks what a cloud agent's first start would.
    func offer(_ account: AgentAccount, ask: @escaping Ask) async {
        grants[account] = nil
        _ = await signIn(account, ask: ask, note: { _ in })
        await refresh()
    }

    /// What didn't work of it, in words for the user; from here on nothing is sent either way.
    @discardableResult
    func stopSharing(_ account: AgentAccount) async -> String? {
        grants[account] = .declined
        var problem: String?
        if account.kind == .claude {
            let sources = sources
            if await Task.detached(operation: { (try? sources.removeClaudeToken(account)) != nil }).value { grants[account] = nil } else {
                problem = SignInWords.notRemoved(account, Self.service(account))
            }
        } else {
            // A stopped box refuses at once: boat starts none for a command.
            await takeOff(account, holders(account.key))
            let left = holders(account.key).subtracting(pending(account.key))
            if !left.isEmpty { problem = SignInWords.notTaken(from: left.count) }
        }
        trouble[account.key] = nil
        held[account.key] = nil
        await refresh()
        return problem
    }

    /// A box that did it holds the sign-in no more, unless a start may still bring it there.
    private func takeOff(_ account: AgentAccount, _ boxes: Set<String>) async {
        let env = BoxSignIn(kind: account.kind, account: account.id, way: .sent).environment
        for box in boxes.sorted() where await send(box, BoxSignIn.forgetScript, env) {
            if !pending(account.key).contains(box) { grants.holding[account.key]?[box] = nil }
        }
    }

    /// Boxes that were stopped or out of reach when sharing ended, now that they answer. The others
    /// are tried every ten minutes: one may run without a pane here, or be gone.
    private func takeOffUnshared(_ reachable: Set<String>) async {
        let all = sources.now().timeIntervalSince(toldAll) >= 10 * 60
        if all { toldAll = sources.now() }
        for key in grants.holding.keys {
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let kind = SessionKind(rawValue: parts[0]) else { continue }
            let account = AgentAccount(id: parts[1], kind: kind, name: parts[1])
            if case .shared? = grants[account] { continue }
            await takeOff(account, all ? holders(key) : holders(key).intersection(reachable))
        }
    }

    // MARK: - A box stops

    /// Seconds a stop waits for its box to be cleared. It then goes on either way.
    nonisolated static let clearing = 12.0

    /// Tako is about to stop `box`: what was sent goes first, since the box may keep its memory. An
    /// agent that outlives the stop gets the newest token when its pane attaches, or with the next renewal.
    /// Also without a link, which ends with the last pane, before the box does; and whatever Tako
    /// remembers of the box, since its list may be lost.
    @discardableResult
    func beforeStop(_ box: String) async -> Bool {
        let keys = grants.holding.filter { $0.value[box] != nil }.map(\.key)
        stopping[box] = sources.now()
        for (id, use) in uses where use.box == box && use.way == .sent { uses[id]?.secret = nil }
        let (send, pause) = (send, sources.pause)
        let cleared = Task { await send(box, BoxSignIn.clearScript, [:]) }
        guard await Patience.value(of: cleared, orAfter: { await pause(Self.clearing) }) == true else {
            cleared.cancel()
            return false
        }
        for key in keys { grants.holding[key]?[box] = nil }
        return true
    }

    private func isStopping(_ box: String) -> Bool {
        stopping[box].map { sources.now().timeIntervalSince($0) < 60 } ?? false
    }

    /// The account was removed from Tako: another by its name must not find its sign-in here.
    func accountRemoved(_ account: AgentAccount) async -> String? {
        let problem = await stopSharing(account)
        grants[account] = nil
        return problem
    }

    /// Its token went from the Keychain: the next one is agreed to when it is saved.
    func tokenRemoved(_ account: AgentAccount) async {
        grants[account] = nil
        await refresh()
    }

    func saveClaudeToken(_ token: String, for account: AgentAccount) async throws {
        let service = Self.service(account)
        try await Task.detached { try Vault.save(token, service: service) }.value
        await share(account)
    }

    /// When a token that was sent ends, for the words about stopping.
    func ends(_ account: AgentAccount) -> Date? {
        if case .access(let access)? = held[account.key]?.answer { return access.expires }
        return nil
    }

    // MARK: - Status

    func refresh() async {
        let accounts = AccountStore.shared.accounts(for: .claude), sources = sources
        let found = await Task.detached { Set(accounts.filter(sources.hasClaudeToken).map(\.key)) }.value
        objectWillChange.send()
        claudeTokens = found
    }

    func status(_ account: AgentAccount) -> CloudSignInStatus {
        let name = account.kind.displayName
        guard account.kind != .agy else {
            return CloudSignInStatus(title: "Signs in on each box", detail: "agy keeps its sign-in in the Mac's Keychain and has no way to pass it on. You may need to sign in again after a box stops.")
        }
        if account.kind == .claude, !sources.usesClaudeToken {
            return CloudSignInStatus(title: "Signs in on each box", detail: "Its card opens the login page. You may need to sign in again after a box stops."
                + (claudeTokens.contains(account.key) ? " " + SignInWords.oldToken : ""))
        }
        if account.kind == .claude, !claudeTokens.contains(account.key) {
            return CloudSignInStatus(title: "Signs in on each box", detail: "You may need to sign in again after a box stops. With a token from claude setup-token no box asks, for up to a year; it takes a Claude subscription.")
        }
        if let trouble = trouble[account.key] { return CloudSignInStatus(title: "Needs a sign-in on this Mac", detail: trouble, isTrouble: true) }
        switch grants[account] {
        case .shared?:
            let detail = account.kind == .codex ? "Boxes get a short-lived access token, never the sign-in itself. This Mac renews it." : "Its token goes to each cloud agent as it starts. Code on a box can use it."
            return CloudSignInStatus(title: "Signed in on your boxes", detail: detail, isReady: true)
        case .declined?:
            let left = holders(account.key).count
            return CloudSignInStatus(title: "Not sent", detail: "\(name) signs in on each box and may ask again after a stop." + (left == 0 ? "" : " " + SignInWords.notTaken(from: left)))
        case nil: return CloudSignInStatus(title: "Asks at the first start", detail: "Nothing has been sent. Tako asks when you first start a cloud agent on this account.")
        }
    }

    // MARK: - Usage

    /// Codex says how much of the plan is used only where it runs, so this Mac asks for the
    /// accounts cloud agents work on: at most every ten minutes, and not again for a silent CLI.
    func accountsToMeter(working: [UUID], readAt: (AgentAccount) -> Date?) -> [AgentAccount] {
        let now = sources.now()
        let accounts = Set(working.compactMap { uses[$0] }.filter { $0.way == .sent && $0.account.kind == .codex }.map(\.account))
        let due = accounts.filter {
            now.timeIntervalSince(max(readAt($0) ?? .distantPast, usageAsked[$0.key] ?? .distantPast)) > 10 * 60
        }
        for account in due { usageAsked[account.key] = now }
        return due.sorted { $0.key < $1.key }
    }
}

/// How an account's sign-in stands with cloud boxes, for Settings.
struct CloudSignInStatus: Equatable {
    var title: String
    var detail: String
    var isReady = false
    var isTrouble = false
}
