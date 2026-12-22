import Foundation
import XCTest
@testable import Tako

/// Who is asked, what is sent and when it is sent again, with made-up tokens, a fake Mac and
/// boxes that only write down what they were given.
@MainActor
final class CloudSignInsTests: XCTestCase {
    private let codex = AgentAccount(id: "default", kind: .codex, name: "Default")
    private let work = AgentAccount(id: "work", kind: .codex, name: "Work")

    /// This Mac's Codex accounts, changed by the test and read from another thread.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)
        private var _answers: [String: CodexSignIn.Answer] = [:]
        private var _next: [String: CodexSignIn.Answer] = [:]
        private var _changed: [String: Date] = [:]
        private var _asked: [Bool] = []

        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        /// Every question to Codex; true when it was for a new token.
        var asked: [Bool] { lock.withLock { _asked } }

        /// Signed in, or refreshed by Codex itself: the file changes.
        func has(_ answer: CodexSignIn.Answer, _ account: AgentAccount) {
            lock.withLock { _answers[account.key] = answer; _changed[account.key] = _now.addingTimeInterval(Double(_changed.count + _asked.count)) }
        }
        /// What a refresh gives.
        func willHave(_ answer: CodexSignIn.Answer, _ account: AgentAccount) { lock.withLock { _next[account.key] = answer } }

        func ask(_ account: AgentAccount, _ refresh: Bool) -> CodexSignIn.Answer {
            lock.withLock {
                _asked.append(refresh)
                if refresh, let next = _next.removeValue(forKey: account.key) { _answers[account.key] = next }
                return _answers[account.key] ?? .signedOut
            }
        }

        func changedAt(_ account: AgentAccount) -> Date? { lock.withLock { _changed[account.key] } }
    }

    private struct Sent: Equatable { var box: String; var token: String?; var forgets = false; var clears = false }

    private var mac: Mac!
    private var defaults: UserDefaults!
    private nonisolated let suite = "signin-tests-\(UUID().uuidString)"
    private var sent: [Sent] = []
    /// Boxes that don't answer.
    private var silent: Set<String> = []
    /// Ends every wait for an answer at once when the test says so.
    private actor Clock {
        private var isOver = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !isOver { await withCheckedContinuation { waiting.append($0) } } }
        func end() { isOver = true; waiting.forEach { $0.resume() }; waiting = [] }
    }
    private let clock = Clock()
    private var notes: [String] = []
    private var questions: [String] = []

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            mac = Mac()
            defaults = UserDefaults(suiteName: suite)
        }
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func make(claude tokens: [String: String] = [:], usesClaudeToken: Bool = true) -> CloudSignIns {
        let mac = mac!
        let signIns = CloudSignIns(sources: CloudSignIns.Sources(
            codex: { mac.ask($0, $1) }, changedAt: { mac.changedAt($0) }, claudeToken: { tokens[$0.id] },
            hasClaudeToken: { tokens[$0.id] != nil },
            removeClaudeToken: { _ in throw CocoaError(.fileWriteNoPermission) }, usesClaudeToken: usesClaudeToken, now: { mac.now },
            pause: { [clock] _ in await clock.wait() }), grants: SignInGrants(defaults: defaults))
        signIns.send = { [weak self] box, script, env in
            guard self?.silent.contains(box) == false else { return false }
            self?.sent.append(Sent(box: box, token: env["TAKO_CODEX_TOKEN"], forgets: script == BoxSignIn.forgetScript, clears: script == BoxSignIn.clearScript))
            return true
        }
        return signIns
    }

    private func answer(_ yes: Bool) -> CloudSignIns.Ask { { [weak self] _, text in self?.questions.append(text); return yes } }

    private func signIn(_ signIns: CloudSignIns, _ account: AgentAccount, _ ask: CloudSignIns.Ask?) async -> BoxSignIn {
        await signIns.signIn(account, ask: ask, note: { [weak self] in self?.notes.append($0) })
    }

    private func token(_ id: String, hours: Double, who: String = "a@example.com") -> String {
        func part(_ json: [String: Any]) -> String {
            (try! JSONSerialization.data(withJSONObject: json, options: .sortedKeys)).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let end = mac.now.timeIntervalSince1970 + hours * 3600
        return part(["alg": "none"]) + "." + part(["jti": id, "iat": mac.now.timeIntervalSince1970, "exp": end,
            "https://api.openai.com/auth": ["chatgpt_account_id": "ws-1"], "https://api.openai.com/profile": ["email": who]]) + ".sig"
    }

    private func access(_ token: String) throws -> CodexSignIn.Answer { .access(try XCTUnwrap(CodexAccess(token))) }

    // MARK: - Asking

    func testTheUserIsAskedOncePerAccountAndToldWhatABoxCanDo() async throws {
        let first = token("a", hours: 240)
        mac.has(try access(first), codex)
        mac.has(try access(token("w", hours: 240)), work)
        let signIns = make()
        XCTAssertTrue(signIns.decidesFirst(codex, attended: true), "before a box starts and costs money")
        // Several agents started together.
        async let one = signIn(signIns, codex, answer(true))
        async let two = signIn(signIns, codex, answer(true))
        let both = await [one, two]
        XCTAssertEqual(both.map(\.secret), [Secret(first), Secret(first)])
        XCTAssertEqual(both.map(\.way), [.sent, .sent])
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(questions[0].contains("Any code that runs on a box can use the account"), questions[0])
        XCTAssertFalse(questions[0].contains(first))
        XCTAssertFalse(signIns.decidesFirst(codex, attended: true))
        _ = await signIn(signIns, codex, answer(false))
        XCTAssertEqual(questions.count, 1)
        _ = await signIn(signIns, work, answer(false))
        XCTAssertEqual(questions.count, 2, "each account on its own")
        let declined = await signIn(signIns, work, answer(true))
        XCTAssertEqual(declined.way, .box, "a no is kept")
        XCTAssertNil(declined.secret)
        XCTAssertEqual(questions.count, 2)
    }

    func testNothingGoesForAgentsTheUserDidNotStartUnlessTheyAgreedBefore() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        let unasked = await signIn(signIns, codex, nil)
        XCTAssertEqual(unasked.way, .box)
        XCTAssertNil(unasked.secret)
        XCTAssertEqual(mac.asked, [], "the sign-in isn't even read")
        XCTAssertEqual(notes.count, 1)
        XCTAssertNil(signIns.grants[codex], "nobody said no either")
        _ = await signIn(signIns, codex, answer(true))
        let later = await signIn(signIns, codex, nil)
        XCTAssertEqual(later.way, .sent)
    }

    func testSomebodyElsesSignInIsAskedAboutAgain() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        _ = await signIn(signIns, codex, answer(true))
        mac.has(try access(token("b", hours: 240, who: "b@example.com")), codex)
        let unasked = await signIn(signIns, codex, nil)
        XCTAssertNil(unasked.secret)
        let asked = await signIn(signIns, codex, answer(true))
        XCTAssertNotNil(asked.secret)
        XCTAssertEqual(questions.count, 2)
    }

    func testAnAPIKeyIsNamedAsBilledApart() async {
        mac.has(.apiKey(Secret("sk-made-up")), codex)
        let given = await signIn(make(), codex, answer(true))
        XCTAssertTrue(questions[0].contains("billed to that key by use"), questions[0])
        XCTAssertEqual(given.environment["TAKO_CODEX_KEY"], "sk-made-up")
    }

    // MARK: - Renewing

    func testANewTokenGoesToEachBoxBeforeTheOldOneEndsAndOnlyThen() async throws {
        let first = token("a", hours: 24)
        mac.has(try access(first), codex)
        let signIns = make()
        for (box, session) in [("box-1", UUID()), ("box-1", UUID()), ("box-2", UUID())] {
            let given = await signIn(signIns, codex, answer(true))
            signIns.started(session, given, account: codex, box: box)
        }
        XCTAssertEqual(mac.asked, [false], "Codex is asked once for all agents")
        await signIns.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent, [])
        XCTAssertEqual(mac.asked, [false])

        mac.now += 21 * 3600
        let second = token("b", hours: 24)
        mac.willHave(try access(second), codex)
        await signIns.renew(reachable: ["box-1"])
        XCTAssertEqual(sent, [Sent(box: "box-1", token: second)], "one per box, not per agent")
        await signIns.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent, [Sent(box: "box-1", token: second), Sent(box: "box-2", token: second)], "a box out of reach gets it later")
        await signIns.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(mac.asked.filter { $0 }.count, 1)
    }

    func testAChangeOnTheMacIsSentAtOnceToThatAccountsBoxOnly() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        mac.has(try access(token("w", hours: 240)), work)
        let signIns = make()
        signIns.started(UUID(), await signIn(signIns, codex, answer(true)), account: codex, box: "box-1")
        signIns.started(UUID(), await signIn(signIns, work, answer(true)), account: work, box: "box-2")
        mac.now += 60
        let newer = token("w2", hours: 240)
        mac.has(try access(newer), work)
        await signIns.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent, [Sent(box: "box-2", token: newer)])
    }

    func testAMacThatCantRenewSaysSoWhileTheOldTokenStillWorks() async throws {
        mac.has(try access(token("a", hours: 24)), codex)
        let signIns = make()
        let id = UUID()
        signIns.started(id, await signIn(signIns, codex, answer(true)), account: codex, box: "box-1")
        mac.now += 21 * 3600
        await signIns.renew(reachable: ["box-1"])
        XCTAssertTrue(signIns.trouble[codex.key]?.contains("can't renew") == true, "\(signIns.trouble)")
        XCTAssertEqual(signIns.fix(for: id, kind: .codex, account: codex), .signInOnMac)
        let asked = mac.asked.count
        await signIns.renew(reachable: ["box-1"])
        XCTAssertEqual(mac.asked.count, asked, "not asked every minute")
        mac.has(try access(token("b", hours: 24)), codex)
        await signIns.renew(reachable: ["box-1"])
        XCTAssertNil(signIns.trouble[codex.key])
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(signIns.fix(for: id, kind: .codex, account: codex), .sendAgain)
    }

    func testACodexTooBusyToAnswerIsNoLostSignIn() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        signIns.started(UUID(), await signIn(signIns, codex, answer(true)), account: codex, box: "box-1")
        mac.now += 60
        mac.has(.noAnswer, codex)
        await signIns.renew(reachable: ["box-1"])
        XCTAssertNil(signIns.trouble[codex.key])
        mac.has(.signedOut, codex)
        await signIns.renew(reachable: ["box-1"])
        XCTAssertNotNil(signIns.trouble[codex.key])
        XCTAssertEqual(sent, [])
    }

    func testStoppingTakesItOffTheBoxesAndSendsNoMore() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        signIns.started(UUID(), await signIn(signIns, codex, answer(true)), account: codex, box: "box-1")
        await signIns.stopSharing(codex)
        XCTAssertEqual(sent, [Sent(box: "box-1", token: nil, forgets: true)])
        mac.has(try access(token("b", hours: 240)), codex)
        await signIns.renew(reachable: ["box-1"])
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(signIns.trouble[codex.key])
        let next = await signIn(signIns, codex, answer(true))
        XCTAssertEqual(next.way, .box)
    }

    func testABoxThatDidntAnswerIsSaidAndToldLater() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        for box in ["box-1", "box-2"] { signIns.started(UUID(), await signIn(signIns, codex, answer(true)), account: codex, box: box) }
        silent = ["box-2"]
        let problem = await signIns.stopSharing(codex)
        XCTAssertTrue(problem?.contains("1 box may still have the token") == true, problem ?? "nothing said")
        // Also after Tako was started again.
        let later = make()
        await later.renew(reachable: ["box-1"])
        XCTAssertEqual(sent.map(\.box), ["box-1"])
        silent = []
        await later.renew(reachable: ["box-1", "box-2"])
        await later.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent, [Sent(box: "box-1", token: nil, forgets: true), Sent(box: "box-2", token: nil, forgets: true)])
    }

    func testATokenTheKeychainKeepsIsSaidAndNotSent() async {
        let main = AgentAccount(id: "default", kind: .claude, name: "Default")
        let signIns = make(claude: ["default": "sk-ant-oat01-main"])
        _ = await signIn(signIns, main, answer(true))
        let problem = await signIns.stopSharing(main)
        XCTAssertTrue(problem?.contains(CloudSignIns.service(main)) == true, problem ?? "nothing said")
        let next = await signIn(signIns, main, answer(true))
        XCTAssertNil(next.secret)
    }

    func testSharingStoppedWhileABoxStartsSendsNothing() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        let read = await signIn(signIns, codex, answer(true))
        await signIns.stopSharing(codex)
        let checked = signIns.lastCheck(read, account: codex, box: "box-1", note: { self.notes.append($0) })
        XCTAssertEqual(checked, BoxSignIn(kind: .codex, account: "default", way: .box))
        XCTAssertTrue(notes.last?.contains("stopped sharing") == true)
        XCTAssertEqual(sent, [])
    }

    /// The user says stop while the setup script, with the token, is under way.
    func testSharingStoppedDuringTheSetupTakesTheTokenOffAgain() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make(), off = Sent(box: "box-1", token: nil, forgets: true)
        let read = await signIn(signIns, codex, answer(true))
        let checked = try XCTUnwrap(signIns.lastCheck(read, account: codex, box: "box-1", note: { _ in }))
        XCTAssertEqual(checked, read)
        let problem = await signIns.stopSharing(codex)
        XCTAssertNil(problem)
        XCTAssertEqual(sent, [off], "it may be there already")
        XCTAssertEqual(signIns.grants.holding[codex.key]?.keys.sorted(), ["box-1"], "or arrive yet")
        signIns.started(UUID(), checked, account: codex, box: "box-1")
        for _ in 0..<200 where signIns.grants.holding[codex.key] != nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(sent, [off, off])
        XCTAssertNil(signIns.grants.holding[codex.key])
    }

    func testAStartThatFailedAfterTheTokenWentIsClearedToo() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        _ = signIns.lastCheck(await signIn(signIns, codex, answer(true)), account: codex, box: "box-1", note: { _ in })
        await signIns.stopSharing(codex)
        mac.now += 11 * 60
        await signIns.renew(reachable: ["box-1"])
        XCTAssertEqual(sent.count, 2)
        XCTAssertNil(signIns.grants.holding[codex.key])
    }

    /// boat keeps a stopped box's memory for a while, so the token goes first.
    func testABoxTakoStopsIsClearedFirstAndItsAgentGetsTheTokenAgain() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make()
        await signIns.beforeStop("box-1")
        XCTAssertEqual(sent, [Sent(box: "box-1", token: nil, clears: true)], "also one Tako knows of no sign-in on")
        sent = []
        for box in ["box-1", "box-2"] { signIns.started(UUID(), await signIn(signIns, codex, answer(true)), account: codex, box: box) }
        await signIns.beforeStop("box-1")
        XCTAssertEqual(sent, [Sent(box: "box-1", token: nil, clears: true)])
        XCTAssertEqual(signIns.grants.holding[codex.key]?.keys.sorted(), ["box-2"])
        await signIns.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent.count, 1, "not again while it stops")
        mac.now += 90
        await signIns.renew(reachable: ["box-1", "box-2"])
        XCTAssertEqual(sent.map(\.box), ["box-1", "box-1"])
        XCTAssertNotNil(sent.last?.token)
    }

    func testABoxThatDoesntAnswerIsStoppedAllTheSame() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make(), box = Clock()
        signIns.started(UUID(), await signIn(signIns, codex, answer(true)), account: codex, box: "box-1")
        signIns.send = { _, _, _ in await box.wait(); return true }
        await clock.end()
        await signIns.beforeStop("box-1")
        XCTAssertEqual(signIns.grants.holding[codex.key]?.keys.sorted(), ["box-1"], "it may still have it")
        await box.end()
    }

    /// Stopped by boat with the token in memory: no command wakes it, and it is cleared once it runs.
    func testAStoppedBoxIsToldWhenItRunsAgainOrTheTokenHasEnded() async throws {
        mac.has(try access(token("a", hours: 24)), codex)
        let first = make()
        signInsStarted(first, await signIn(first, codex, answer(true)))
        silent = ["box-1"]
        // Tako was started again since, and no pane of that box is open.
        let later = make()
        let problem = await later.stopSharing(codex)
        XCTAssertNotNil(problem)
        XCTAssertTrue(later.status(codex).detail.contains("1 box may still have the token"), later.status(codex).detail)
        // It runs again, with no pane here: told within ten minutes.
        silent = []
        sent = []
        await later.renew(reachable: [])
        XCTAssertEqual(sent, [Sent(box: "box-1", token: nil, forgets: true)])
        XCTAssertNil(later.grants.holding[codex.key])
    }

    func testATokenThatEndedIsOnNoBox() async throws {
        mac.has(try access(token("a", hours: 24)), codex)
        let later = make()
        signInsStarted(later, await signIn(later, codex, answer(true)))
        silent = ["box-1"]
        _ = await later.stopSharing(codex)
        XCTAssertTrue(later.status(codex).detail.contains("may still have"))
        mac.now += 25 * 3600
        XCTAssertFalse(later.status(codex).detail.contains("may still have"), "it has ended")
    }

    private func signInsStarted(_ signIns: CloudSignIns, _ given: BoxSignIn) { signIns.started(UUID(), given, account: codex, box: "box-1") }

    func testAQuestionNobodyAnswersHoldsNoBox() async throws {
        mac.has(try access(token("a", hours: 240)), codex)
        let signIns = make(), user = Clock()
        let start = Task { await signIn(signIns, codex, { _, _ in await user.wait(); return true }) }
        while !signIns.isAsking(codex) { await Task.yield() }
        await clock.end()
        let given = await start.value
        XCTAssertEqual(given.way, .box)
        XCTAssertNil(given.secret)
        XCTAssertTrue(notes.last?.contains("Nobody has answered") == true, "\(notes)")
        // The question is still open, and its answer counts from then on.
        await user.end()
        while signIns.isAsking(codex) { await Task.yield() }
        let next = await signIn(signIns, codex, nil)
        XCTAssertEqual(next.way, .sent)
    }

    // MARK: - Claude

    func testWithoutTheTokenPathClaudeAlwaysSignsInOnTheBox() async {
        let main = AgentAccount(id: "default", kind: .claude, name: "Default")
        let signIns = make(claude: ["default": "sk-ant-oat01-main"], usesClaudeToken: false)
        let own = await signIn(signIns, main, answer(true))
        XCTAssertEqual(own.environment, ["TAKO_LOGIN": "claude"])
        XCTAssertEqual(questions, [])
        XCTAssertEqual(signIns.fix(for: UUID(), kind: .claude, account: main), .signInOnBox)
        XCTAssertEqual(signIns.status(main).title, "Signs in on each box")
    }

    func testBoxesThatStartTogetherAskOneAfterAnother() {
        let (a, b, c) = (UUID(), UUID(), UUID())
        var queue = SignInQueue()
        XCTAssertEqual([a, a, b, c].map { queue.add($0) }, [.first, .known, .second, .more])
        XCTAssertEqual(queue.others(than: b), 2)
        queue.opened(b)
        XCTAssertNil(queue.done(c), "signed in without the button")
        XCTAssertEqual(queue.done(b), a, "the next page follows")
        queue.opened(a)
        queue.drop(a)
        XCTAssertEqual(queue.waiting, [])
        queue.want(a)
        XCTAssertTrue(queue.isWanted(a))
        XCTAssertFalse(queue.isWanted(a), "opened once")
    }

    func testAClaudeAccountRunsOnItsOwnTokenOrSignsInOnTheBox() async {
        let main = AgentAccount(id: "default", kind: .claude, name: "Default"), other = AgentAccount(id: "work", kind: .claude, name: "Work")
        let signIns = make(claude: ["default": "sk-ant-oat01-main"])
        let given = await signIn(signIns, main, answer(true))
        XCTAssertEqual(given.environment["CLAUDE_CODE_OAUTH_TOKEN"], "sk-ant-oat01-main")
        let own = await signIn(signIns, other, answer(true))
        XCTAssertNil(own.secret, "never another account's")
        XCTAssertEqual(own.environment, ["TAKO_CLAUDE_HOME": ".tako/accounts/claude-box/work", "TAKO_LOGIN": "claude"])
        XCTAssertEqual(questions.count, 1, "nothing of it is sent, so nothing is asked")
        let id = UUID()
        signIns.started(id, own, account: other, box: "box-1")
        XCTAssertEqual(signIns.fix(for: id, kind: .claude, account: other), .signInOnBox)
        let without = await signIn(make(), main, answer(true))
        XCTAssertEqual(without.way, .box)
        XCTAssertNotEqual(CloudSignIns.service(main), CloudSignIns.service(other))
    }

    // MARK: - What Codex answers, and what a pane shows

    func testCodexsAnswerIsReadWithoutARefreshToken() throws {
        let given = token("a", hours: 24)
        XCTAssertEqual(CodexSignIn.answer(from: ["result": ["authMethod": "chatgpt", "authToken": given]]), try access(given))
        XCTAssertEqual(CodexSignIn.answer(from: ["result": ["authMethod": "chatgpt", "authToken": NSNull()]]), .signedOut)
        XCTAssertEqual(CodexSignIn.answer(from: ["result": ["authMethod": NSNull()]]), .signedOut)
        XCTAssertEqual(CodexSignIn.answer(from: ["result": ["authMethod": "apikey", "authToken": "sk-x"]]), .apiKey(Secret("sk-x")))
        XCTAssertEqual(CodexSignIn.answer(from: ["result": ["authMethod": "agentIdentity"]]), .notShareable)
        XCTAssertEqual(CodexSignIn.answer(from: ["error": ["message": "no"]]), .noAnswer)
        XCTAssertEqual(CodexSignIn.answer(from: nil), .noAnswer)
        let access = try XCTUnwrap(CodexAccess(given))
        XCTAssertEqual(access.expires.timeIntervalSince(access.renewAt), CodexAccess.renewAhead)
        let short = try XCTUnwrap(CodexAccess(token("s", hours: 1)))
        XCTAssertEqual(short.expires.timeIntervalSince(short.renewAt), 1800, "half the life of a short one")
    }

    func testTheSignInAPaneWaitsForIsFoundWhole() {
        let device = """
        \(BoxSignIn.loginMarker)
        It is asked for once.
        1. Open this link in your browser and sign in to your account
           https://auth.openai.com/codex/device
        2. Enter this one-time code (expires in 15 minutes)
           ABCD-EF123
        """
        XCTAssertEqual(BoxLogin(device)?.page.absoluteString, "https://auth.openai.com/codex/device")
        XCTAssertEqual(BoxLogin(device)?.code, "ABCD-EF123")
        let wrapped = "\(BoxSignIn.loginMarker)\n\nhttps://accounts.google.com/o/oau\nth2/auth?client_id=1&scope=openid\n%20email\n\nPaste the code:"
        XCTAssertEqual(BoxLogin(wrapped)?.page.absoluteString, "https://accounts.google.com/o/oauth2/auth?client_id=1&scope=openid%20email")
        let claude = "\(BoxSignIn.loginMarker)\n\nIf the browser didn't open, visit:\nhttps://claude.ai/oauth/authorize?code=true&state=x\nPaste code here if prompted > "
        XCTAssertEqual(BoxLogin(claude)?.page.absoluteString, "https://claude.ai/oauth/authorize?code=true&state=x")
        XCTAssertNil(BoxLogin(claude)?.code)
        XCTAssertNil(BoxLogin("\(BoxSignIn.loginMarker)\nhttps://openai.com.example.org/device"), "only the services' own pages")
        XCTAssertNil(BoxLogin("https://auth.openai.com/codex/device"), "words in a conversation aren't a sign-in")
    }

    func testARefusedSignInIsReadFromTheEndOfTheScreen() {
        XCTAssertTrue(SignInWords.refused("› hi\n\n■ Your access token could not be refreshed because your refresh token\nwas revoked. Please log out and sign in again.\n\n›"))
        XCTAssertFalse(SignInWords.refused("401 Unauthorized\n" + String(repeating: "more\n", count: 20)))
        XCTAssertFalse(SignInWords.refused("• Done.\n›"))
    }
}
