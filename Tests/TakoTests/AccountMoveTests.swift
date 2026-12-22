import XCTest
@testable import Tako

/// An agent stays on the account it was given, and a move takes its whole conversation. Accounts
/// here are folders under a temporary HT_HOME: no real sign-in or history is read.
@MainActor
final class AccountMoveTests: XCTestCase {
    private let fm = FileManager.default
    private var base = URL(fileURLWithPath: "/")
    private var oldHome: String?
    private let id = "3f0c2a7e-1111-4222-8333-444455556666"
    private let folder = "projects/-tmp-app"

    override func setUp() async throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        oldHome = ProcessInfo.processInfo.environment["HT_HOME"]
        setenv("HT_HOME", base.path, 1)
        let suite = "tako-tests-\(UUID().uuidString)"
        AccountSharing.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        ProjectAccounts.defaults = AccountSharing.defaults
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    }

    override func tearDown() async throws {
        if let oldHome { setenv("HT_HOME", oldHome, 1) } else { unsetenv("HT_HOME") }
        AccountSharing.defaults = .standard
        ProjectAccounts.defaults = .standard
        try? fm.removeItem(at: base)
    }

    private func write(_ text: String, _ path: String, in root: URL, age: TimeInterval = 0) throws {
        let file = root.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
    }

    private func read(_ path: String, in root: URL) -> String? { try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

    private func session(account: String?) -> TerminalSession {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/tmp/app")
        spec.account = account
        spec.agentSessionId = id
        let session = TerminalSession(spec: spec, resume: false)
        addTeardownBlock { @MainActor in session.terminate() }
        return session
    }

    private func conversation(in root: URL) throws {
        try write("one\ntwo\n", "\(folder)/\(id).jsonl", in: root)
        try write("helper", "\(folder)/\(id)/subagents/agent-1.jsonl", in: root)
        try write("big", "\(folder)/\(id)/tool-results/1.txt", in: root)
        try write("before", "file-history/\(id)/a@v1", in: root)
        try write("todo", "tasks/\(id)/1.json", in: root)
        try write("a note", "\(folder)/memory/MEMORY.md", in: root)
        try write("someone else's", "\(folder)/other-id.jsonl", in: root)
    }

    // MARK: - The account it was given

    func testDefaultIsAChoiceNotTheAbsenceOfOne() {
        let store = AccountStore.shared
        XCTAssertEqual(store.startingID(chosen: "default", project: "work", kind: .claude), "default")
        XCTAssertEqual(store.startingID(chosen: "work", project: nil, kind: .claude), "work")
        XCTAssertEqual(store.startingID(chosen: nil, project: "default", kind: .claude), "default")
        XCTAssertEqual(store.startingID(chosen: nil, project: "removed-account", kind: .claude), store.preferredID(for: .claude))
    }

    func testARemovedAccountsAgentsKeepItsFolder() {
        let account = AccountStore.shared.given("gone", kind: .claude)
        XCTAssertEqual(account.id, "gone")
        XCTAssertEqual(AccountStore.shared.launchEnvironment("gone", kind: .claude)["CLAUDE_CONFIG_DIR"], account.directory?.path)
        XCTAssertTrue(AccountStore.shared.given("../../etc", kind: .claude).isDefault, "ids become folder names")
        XCTAssertEqual(AccountStore.shared.launchEnvironment("default", kind: .claude), [:])
    }

    func testAProjectsAccountIsKeptByRepositoryAndForgottenWithTheAccount() {
        ProjectAccounts.set("work", root: "/repo", kind: .claude)
        XCTAssertEqual(ProjectAccounts.account(root: "/repo", kind: .claude), "work")
        XCTAssertNil(ProjectAccounts.account(root: "/repo", kind: .codex))
        ProjectAccounts.forget(AgentAccount(id: "work", kind: .claude, name: "Work"))
        XCTAssertNil(ProjectAccounts.account(root: "/repo", kind: .claude))
    }

    // MARK: - What a move carries

    func testAMoveTakesTheWholeConversationAndNothingElse() throws {
        let a = base.appendingPathComponent("a"), b = base.appendingPathComponent("b")
        try conversation(in: a)
        let agent = session(account: "a")
        let plan = MovePlan(agent, from: AgentAccount(id: "a", kind: .claude, name: "A"), to: AgentAccount(id: "b", kind: .claude, name: "B"))
        let outcome = try plan.run(from: a, to: b).get()
        XCTAssertTrue(outcome.carried)
        XCTAssertEqual(read("\(folder)/\(id).jsonl", in: b), "one\ntwo\n")
        XCTAssertEqual(read("\(folder)/\(id)/subagents/agent-1.jsonl", in: b), "helper")
        XCTAssertEqual(read("\(folder)/\(id)/tool-results/1.txt", in: b), "big")
        XCTAssertEqual(read("file-history/\(id)/a@v1", in: b), "before")
        XCTAssertEqual(read("tasks/\(id)/1.json", in: b), "todo")
        XCTAssertNil(read("\(folder)/other-id.jsonl", in: b))
        XCTAssertNil(read("\(folder)/memory/MEMORY.md", in: b), "memory stays unless this account takes it")
        XCTAssertTrue(outcome.lost.contains { $0.contains("project memory") })
        XCTAssertEqual(read("\(folder)/\(id).jsonl", in: a), "one\ntwo\n", "the first account keeps its history")
    }

    func testMemoryGoesOnlyWhereTheUserTurnedItOnAndNeverOverwrites() throws {
        let a = base.appendingPathComponent("a"), b = base.appendingPathComponent("b")
        try conversation(in: a)
        try write("more", "\(folder)/memory/topic.md", in: a)
        try write("b's own", "\(folder)/memory/MEMORY.md", in: b, age: 9999)
        let destination = AgentAccount(id: "b", kind: .claude, name: "B")
        AccountSharing.set(true, .memory, for: destination)
        let plan = MovePlan(session(account: "a"), from: AgentAccount(id: "a", kind: .claude, name: "A"), to: destination)
        _ = try plan.run(from: a, to: b).get()
        XCTAssertEqual(read("\(folder)/memory/topic.md", in: b), "more")
        XCTAssertEqual(read("\(folder)/memory/MEMORY.md", in: b), "b's own")
    }

    func testThereAndBackKeepsTheLaterConversation() throws {
        let a = base.appendingPathComponent("a"), b = base.appendingPathComponent("b"), file = "\(folder)/\(id).jsonl"
        try write("one\n", file, in: a, age: 100)
        XCTAssertNoThrow(try ConversationCopy.copy([file], from: a, to: b).get())
        try write("one\ntwo\n", file, in: b)
        XCTAssertNoThrow(try ConversationCopy.copy([file], from: b, to: a).get())
        XCTAssertEqual(read(file, in: a), "one\ntwo\n")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: a.appendingPathComponent(folder).path), ["\(id).jsonl"], "nothing left over")
    }

    func testANewerCopyThereStopsTheMoveAndAnOlderOneIsKeptAside() throws {
        let a = base.appendingPathComponent("a"), b = base.appendingPathComponent("b"), file = "\(folder)/\(id).jsonl"
        try write("one\nmine\n", file, in: a, age: 100)
        try write("one\ntheirs, later\n", file, in: b)
        guard case .failure(.newerThere) = ConversationCopy.copy([file], from: a, to: b) else { return XCTFail("overwrote a newer copy") }
        XCTAssertEqual(read(file, in: b), "one\ntheirs, later\n")
        try write("one\ntheirs, earlier\n", file, in: b, age: 500)
        XCTAssertNoThrow(try ConversationCopy.copy([file], from: a, to: b).get())
        XCTAssertEqual(read(file, in: b), "one\nmine\n")
        let aside = try fm.contentsOfDirectory(atPath: b.appendingPathComponent(folder).path).first { $0.contains(".replaced-") }
        XCTAssertEqual(aside.flatMap { read("\(folder)/\($0)", in: b) }, "one\ntheirs, earlier\n")
    }

    func testACopyThatFailsLeavesTheOtherAccountAsItWas() throws {
        let a = base.appendingPathComponent("a"), b = base.appendingPathComponent("b"), file = "\(folder)/\(id).jsonl"
        try conversation(in: a)
        try write("one\n", file, in: b, age: 100)
        // A file where the conversation's folder should go.
        try write("in the way", "\(folder)/\(id)", in: b)
        guard case .failure(.io) = ConversationCopy.copy(ClaudeAdapter().conversationItems(id: id, cwds: ["/tmp/app"], root: a), from: a, to: b) else {
            return XCTFail("reported success")
        }
        XCTAssertEqual(read(file, in: b), "one\n")
    }

    func testMovingEndsTheAgentCopiesThenCarriesOn() async throws {
        let a = AccountStore.root.appendingPathComponent("claude/a"), b = AccountStore.root.appendingPathComponent("claude/b")
        try conversation(in: a)
        let agent = session(account: "a")
        let store = SessionStore(previewSessions: [agent], previewLayout: .focus)
        agent.limitStop = LimitStop(scope: .weekly, resetsAt: Date().addingTimeInterval(86400))
        store.continueAtReset(agent)
        XCTAssertTrue(store.move(agent, to: AgentAccount(id: "b", kind: .claude, name: "B")))
        XCTAssertFalse(store.move(agent, to: AgentAccount(id: "b", kind: .claude, name: "B")), "one move at a time")
        for _ in 0..<150 where agent.isMoving { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(agent.spec.account, "b")
        XCTAssertEqual(read("\(folder)/\(id).jsonl", in: b), "one\ntwo\n")
        XCTAssertEqual(agent.pendingMessages, [SessionStore.continueAfterMove])
        XCTAssertNil(agent.resumeAt, "the wait belonged to the other account")
        XCTAssertNil(agent.limitStop)
        XCTAssertEqual(agent.lastHookAt, .distantPast, "its trust and account questions are looked for")
    }

    func testAMovedCodexLogSaysNothingAboutTheNewAccount() async throws {
        func tokens(_ percent: Int, at date: Date) -> String {
            #"{"timestamp":"\#(ISO8601DateFormatter().string(from: date))","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":\#(percent),"window_minutes":10080}}}}"# + "\n"
        }
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let log = String(format: "sessions/%04d/%02d/%02d/rollout-\(id).jsonl", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let old = AgentAccount(id: "a", kind: .codex, name: "A"), new = AgentAccount(id: "b", kind: .codex, name: "B")
        let before = tokens(97, at: Date(timeIntervalSinceNow: -5))
        try write(before, log, in: old.homeDirectory)
        var spec = LaunchSpec(label: "api", kind: .codex, cwd: "/tmp/app")
        spec.account = old.id
        spec.agentSessionId = id
        let agent = TerminalSession(spec: spec, resume: false)
        addTeardownBlock { @MainActor in agent.terminate() }
        let store = SessionStore(previewSessions: [agent], previewLayout: .focus)
        agent.usage.limits = RateLimits(sevenDayPercent: 97)
        XCTAssertTrue(store.move(agent, to: new))
        for _ in 0..<150 where agent.isMoving { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(read(log, in: new.homeDirectory), before)
        XCTAssertNil(agent.usage.limits)

        // Tako starts again, and Codex has written to the copy without a turn.
        let data = try XCTUnwrap(store.savedUsage.data())
        let next = SessionStore(previewSessions: [], previewLayout: .focus)
        next.restore(try XCTUnwrap(SessionStore.SavedUsage.read(data)), signedIn: [:])
        try write(before + #"{"type":"session_meta","payload":{}}"# + "\n", log, in: new.homeDirectory)
        next.takeLogs([(new, try XCTUnwrap(CodexUsage.newestReading(in: new.homeDirectory)))])
        XCTAssertNil(next.reading(of: new))
        try write(before + tokens(12, at: Date(timeIntervalSinceNow: 5)), log, in: new.homeDirectory)
        next.takeLogs([(new, try XCTUnwrap(CodexUsage.newestReading(in: new.homeDirectory)))])
        XCTAssertEqual(next.reading(of: new)?.sevenDayPercent, 12, "its first turn there counts")
    }

    func testTheFirstLookAfterAMoveIsNotTheOldAccountsLimit() async throws {
        var spec = LaunchSpec(label: "api", kind: .codex, cwd: "/tmp/app")
        spec.account = "b"
        spec.agentSessionId = id
        let agent = TerminalSession(spec: spec, resume: false)
        addTeardownBlock { @MainActor in agent.terminate() }
        let store = SessionStore(previewSessions: [agent], previewLayout: .focus)
        let account = AgentAccount(id: "b", kind: .codex, name: "B")
        store.usageOwners.startLogs(of: account)
        let whole = SessionStore.readUsage
        defer { SessionStore.readUsage = whole }
        let old = Date(timeIntervalSinceNow: -60)
        SessionStore.readUsage = { _, _, _ in
            CodexUsage.Reading(contextPercent: 40, limits: RateLimits(sevenDayPercent: 100), limitReached: true, at: old)
        }
        store.refreshUsage(agent)
        for _ in 0..<100 where agent.usage.contextPercent == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(agent.usage.contextPercent, 40, "the conversation is the same one")
        XCTAssertNil(store.reading(of: account))
        XCTAssertNil(agent.limitStop)
    }

    func testAFailedMoveLeavesTheAgentWhereItWas() async throws {
        let a = AccountStore.root.appendingPathComponent("claude/a"), b = AccountStore.root.appendingPathComponent("claude/b")
        let file = "\(folder)/\(id).jsonl"
        try write("one\nmine\n", file, in: a, age: 100)
        try write("one\ntheirs\n", file, in: b)
        let agent = session(account: "a")
        let store = SessionStore(previewSessions: [agent], previewLayout: .focus)
        store.move(agent, to: AgentAccount(id: "b", kind: .claude, name: "B"))
        for _ in 0..<150 where agent.isMoving { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(agent.spec.account, "a")
        XCTAssertNotNil(store.lastError, "the user hears why")
        XCTAssertEqual(read(file, in: b), "one\ntheirs\n")
    }

    // MARK: - Claude's own account question

    func testClaudesAccountQuestionIsNeverAnsweredByAllowOrDeny() {
        let screen = """
        This session belongs to another account
        ❯ 1. Exit Claude Code
          2. Continue in a copy
        """
        XCTAssertTrue(PromptScreen.hasAccountDialog(screen))
        XCTAssertNil(PromptScreen.keys(for: .approve, screen: screen, kind: .claude))
        XCTAssertNil(PromptScreen.keys(for: .deny, screen: screen, kind: .claude))
        XCTAssertTrue(TerminalSession.isUsersOwn(TerminalSession.accountReason))
        XCTAssertEqual(PendingQuestion.fromScreen(screen, question: "?").items[0].options.map(\.label), ["Exit Claude Code", "Continue in a copy"])
    }

    // MARK: - Settings and sign-ins

    func testSharedSettingsMadeLaterReachTheAccountAndItsOwnAreLeft() throws {
        let home = base.appendingPathComponent("home"), account = base.appendingPathComponent("work")
        try fm.createDirectory(at: account, withIntermediateDirectories: true)
        try write("rule", "rules/a.md", in: home)
        try write("theirs", "CLAUDE.md", in: home)
        try write("own", "CLAUDE.md", in: account)
        ClaudeAdapter().seed(account, from: home)
        XCTAssertEqual(read("rules/a.md", in: account), "rule")
        XCTAssertEqual(read("CLAUDE.md", in: account), "own")
    }

    func testSharedMCPServersFillOnlyGaps() {
        let mine: [String: Any] = ["mcpServers": ["db": ["command": "db-mcp"], "off": ["command": "x"], "same": ["command": "default"], "web": ["type": "http", "url": "https://example.com"]]]
        let work: [String: Any] = ["mcpServers": ["same": ["command": "work"]], "projects": ["/repo": ["disabledMcpServers": ["off"]]]]
        XCTAssertEqual(Set(LazyMCP.sharedClaudeServers(from: mine, to: work, places: ["/repo"], ht: "/ht").keys), ["db"])
        XCTAssertNil(AccountStore.shared.launchEnvironment("work", kind: .claude)["HT_MCP_SHARED"], "off until turned on")
        AccountSharing.set(true, .mcpServers, for: AgentAccount(id: "work", kind: .claude, name: "Work"))
        XCTAssertEqual(AccountStore.shared.launchEnvironment("work", kind: .claude)["HT_MCP_SHARED"], "1")
    }

    func testASignInAboutToEndIsReadFromTheCLIAndWarnedAbout() throws {
        let now = try XCTUnwrap(LimitStop.timestamp("2026-12-22T00:00:00Z"))
        let status = SignInCheck.status(from: Data(#"{"loggedIn":true,"authMethod":"claude.ai","loginExpiresAt":"2026-12-24T00:00:00.000Z"}"#.utf8))
        XCTAssertEqual(status, SignInCheck.Status(loggedIn: true, endsAt: now.addingTimeInterval(2 * 86400)))
        XCTAssertNotNil(SignInCheck.warning(endsAt: status?.endsAt, now: now))
        XCTAssertNil(SignInCheck.warning(endsAt: now.addingTimeInterval(9 * 86400), now: now))
        XCTAssertNil(SignInCheck.warning(endsAt: SignInCheck.status(from: Data(#"{"loggedIn":true,"loginExpiresAt":null}"#.utf8))?.endsAt, now: now))
    }

    func testTheCheckRunsOnTheAccountsOwnFolder() throws {
        let cli = base.appendingPathComponent("claude")
        try "#!/bin/sh\n[ \"$1 $2\" = \"auth status\" ] && printf '{\"loggedIn\":true,\"loginExpiresAt\":1800000000,\"configDirectory\":\"%s\"}' \"$CLAUDE_CONFIG_DIR\" | tee \"\(base.path)/seen\"\n"
            .write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let work = AgentAccount(id: "work", kind: .claude, name: "Work")
        XCTAssertEqual(SignInCheck.run(work, executable: cli.path, path: "/usr/bin:/bin")?.endsAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(read("seen", in: base)?.contains(try XCTUnwrap(work.directory).path), true)
        XCTAssertTrue(ClaudeAdapter.wrapperScript().contains(#"[ "$1" = "auth" ] && exec claude "$@""#), "signing in takes no launch flags")
    }
}
