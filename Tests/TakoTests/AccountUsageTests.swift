import XCTest
@testable import Tako

/// Every account's usage as one list, and asking the CLIs for it. The CLIs here are scripts in a
/// temporary folder; no real account is asked.
@MainActor
final class AccountUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let work = AgentAccount(id: "work", kind: .claude, name: "Work")

    private func script(_ body: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("cli")
        try ("#!/bin/sh\n" + body).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    private let environment = ["PATH": "/usr/bin:/bin"]

    // MARK: - The list's facts

    func testAnAccountShowsWhatIsUsedLeftAndWhenEachLimitResets() {
        let reset = now.addingTimeInterval(3600), read = now.addingTimeInterval(-120)
        var limits = RateLimits(fiveHourPercent: 30, fiveHourResets: reset, sevenDayPercent: 75, sevenDayResets: reset)
        limits.scoped = [ScopedLimit(name: "Opus", isWeekly: true, percent: 90, resets: reset)]
        let usage = AccountUsage(work, limits: limits.read(at: read), facts: .init(email: "me@example.com"), now: now)
        XCTAssertEqual(usage.signIn, .signedIn(as: "me@example.com"))
        XCTAssertEqual(usage.windows.map(\.name), ["5 hours", "Week", "Week, Opus"])
        XCTAssertEqual(usage.windows.map(\.left), [70, 25, 10])
        XCTAssertEqual(usage.windows.map(\.resetsAt), [reset, reset, reset])
        XCTAssertEqual(usage.readAt, read)
        XCTAssertEqual(usage.refresh, .ready)
        XCTAssertNil(usage.unknown)
    }

    func testWhatIsNotKnownSaysWhy() {
        func unknown(_ account: AgentAccount, _ facts: AccountUsage.Facts, limits: RateLimits? = nil) -> String? {
            AccountUsage(account, limits: limits, facts: facts, now: now).unknown
        }
        let codex = AgentAccount(id: "default", kind: .codex, name: "Default")
        XCTAssertEqual(unknown(work, .init(email: "me@example.com")), "Not read yet")
        XCTAssertEqual(unknown(work, .init(email: "me@example.com", problem: "It didn't answer")), "It didn't answer")
        XCTAssertEqual(unknown(work, .init(email: nil), limits: RateLimits(sevenDayPercent: 10)), "Not signed in", "whose numbers they were isn't known")
        XCTAssertEqual(unknown(work, .init(email: "me@example.com", isInstalled: false)), "Claude Code isn't installed")
        XCTAssertEqual(unknown(codex, .init(email: CodexAdapter.apiKeyIdentity)), "An API key has no plan limits")
        XCTAssertEqual(AccountUsage(codex, limits: nil, facts: .init(email: CodexAdapter.apiKeyIdentity)).refresh, .unavailable("An API key has no plan limits"))
        let agy = AccountUsage(AgentAccount(id: "default", kind: .agy, name: "Default"), limits: nil, facts: .init())
        XCTAssertEqual(agy.signIn, .unknown("Antigravity hasn't said who is signed in"))
        XCTAssertEqual(agy.refresh, .ready)
    }

    func testAWindowThatResetSinceIsUnknownNotUnused() {
        let limits = RateLimits(fiveHourPercent: 80, fiveHourResets: now.addingTimeInterval(-1), readAt: now.addingTimeInterval(-7200))
        let usage = AccountUsage(work, limits: limits, facts: .init(email: "me@example.com", problem: "It didn't answer"), now: now)
        XCTAssertEqual(usage.windows.map(\.use), [.unknown("Reset since it was read"), .unknown("Not in the last reading")])
        XCTAssertEqual(usage.problem, "It didn't answer", "an old reading stays, with why it is old")
    }

    // MARK: - Asking

    private func fixture(email: @escaping (AgentAccount) -> String? = { _ in "me@example.com" },
                         ask: @escaping AccountUsages.Ask) -> (SessionStore, AccountUsages) {
        let store = SessionStore(previewSessions: [], previewLayout: .focus)
        return (store, AccountUsages(store: store, ask: ask, identify: email, isInstalled: { _ in true }))
    }

    private func settle(_ usages: AccountUsages) async throws {
        for _ in 0..<100 where usages.all.contains(where: { $0.refresh == .running }) { try await Task.sleep(for: .milliseconds(20)) }
    }

    func testRefreshingFillsInEachAccountAndKeepsTheOldReadingWhenItFails() async throws {
        let (store, usages) = fixture(ask: { $0.kind == .codex ? .failure(.noAnswer) : .success(RateLimits(fiveHourPercent: 10, sevenDayPercent: 20)) })
        store.record(RateLimits(sevenDayPercent: 60).read(at: Date(timeIntervalSinceNow: -7200)), kind: .codex, key: "codex/default")
        usages.identifyAll()
        XCTAssertEqual(Set(usages.all.map(\.account.kind)), [.claude, .codex, .agy])
        usages.refreshStale()
        XCTAssertTrue(usages.all.contains { $0.refresh == .running })
        try await settle(usages)
        let claude = try XCTUnwrap(usages.accounts(.claude).first), codex = try XCTUnwrap(usages.accounts(.codex).first)
        XCTAssertEqual(claude.windows.map(\.used), [10, 20])
        XCTAssertNotNil(claude.readAt)
        XCTAssertEqual(codex.windows.last?.used, 60)
        XCTAssertNotNil(codex.problem)
    }

    func testNumbersOfWhoeverWasSignedInBeforeAreDropped() {
        final class Who: @unchecked Sendable { var email = "one@example.com" }
        let who = Who()
        let (store, usages) = fixture(email: { _ in who.email }, ask: { _ in .failure(.noAnswer) })
        store.record(RateLimits(sevenDayPercent: 60).read(at: Date()), kind: .claude, key: "claude/default")
        usages.identifyAll()
        XCTAssertEqual(usages.accounts(.claude).first?.windows.last?.used, 60)
        who.email = "two@example.com"
        usages.identifyAll()
        XCTAssertEqual(usages.accounts(.claude).first?.windows, [])
    }

    func testAStatusLineReadingKeepsTheModelLimitsItDoesNotMention() {
        let store = SessionStore(previewSessions: [], previewLayout: .focus)
        var whole = RateLimits(sevenDayPercent: 50)
        whole.scoped = [ScopedLimit(name: "Opus", isWeekly: true, percent: 90)]
        store.record(whole.read(at: now), kind: .claude, key: "claude/default")
        store.record(RateLimits(sevenDayPercent: 51).read(at: now.addingTimeInterval(600)), kind: .claude, key: "claude/default")
        XCTAssertEqual(store.accountLimits["claude/default"]?.scoped?.first?.readAt, now, "with the time it was read, not the newer one")
        XCTAssertEqual(store.accountLimits["claude/default"]?.sevenDayPercent, 51)
    }

    // MARK: - Claude

    func testClaudesUsageReportIsReadRowByRow() throws {
        let report = #"{"type":"system","subtype":"init"}"# + "\n"
            + #"{"type":"assistant","usage_report":{"session":{},"rate_limits":{"limits":[{"kind":"session","group":"session","percent":12,"resets_at":"2027-01-15T10:00:00.123456+00:00"},{"kind":"weekly_all","group":"weekly","percent":40,"resets_at":null},{"kind":"weekly_scoped","group":"weekly","percent":70,"resets_at":null,"scope":{"model":{"display_name":"Opus"}}}]}}}"#
        let limits = try AccountProbe.claudeLimits(from: report).get()
        XCTAssertEqual(limits.fiveHourPercent, 12)
        XCTAssertEqual(limits.fiveHourResets, LimitStop.timestamp("2027-01-15T10:00:00Z"))
        XCTAssertEqual(limits.sevenDayPercent, 40)
        XCTAssertEqual(limits.scoped, [ScopedLimit(name: "Opus", isWeekly: true, percent: 70)])
        XCTAssertEqual(AccountProbe.claudeLimits(from: #"{"type":"assistant","usage_report":{"rate_limits":null}}"#), .failure(.noPlanLimits))
        XCTAssertEqual(AccountProbe.claudeLimits(from: "not json"), .failure(.noAnswer))
    }

    func testAnOlderClaudeIsNeverSentThePrompt() throws {
        XCTAssertTrue(AccountProbe.reportsUsage(version: "2.1.273 (Claude Code)"))
        XCTAssertTrue(AccountProbe.reportsUsage(version: "2.2.0 (Claude Code)"))
        XCTAssertFalse(AccountProbe.reportsUsage(version: "2.1.99 (Claude Code)"))
        XCTAssertFalse(AccountProbe.reportsUsage(version: ""))
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: marker) }
        let old = try script("[ \"$1\" = --version ] && { echo '2.1.200 (Claude Code)'; exit 0; }\ntouch \"\(marker.path)\"\n")
        XCTAssertEqual(AccountProbe.claude(old, environment: environment), .failure(.tooOld))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "it could have been answered as a question, on the plan")
    }

    // MARK: - Codex

    func testCodexIsAskedOverItsAppServer() throws {
        let codex = try script("""
        read hello; echo '{"method":"note","params":{}}'; echo '{"id":1,"result":{}}'
        read ready; read ask
        case "$ask" in *rateLimits*read*) ;; *) exit 1 ;; esac
        echo '{"id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":5,"windowDurationMins":300},"secondary":{"usedPercent":50,"windowDurationMins":10080,"resetsAt":1800400000}},"rateLimitsByLimitId":{"codex":{"limitId":"codex"},"extra":{"limitId":"extra","limitName":"Mini","primary":{"usedPercent":7,"windowDurationMins":300}}}}}'

        """)
        let limits = try AccountProbe.codex(codex, environment: environment, timeout: 10).get()
        XCTAssertEqual(limits.fiveHourPercent, 5)
        XCTAssertEqual(limits.sevenDayPercent, 50)
        XCTAssertEqual(limits.scoped, [ScopedLimit(name: "Mini", isWeekly: false, percent: 7)])
    }

    func testACodexThatQuitsHangsOrRefusesIsAnAnswerToo() throws {
        XCTAssertEqual(AccountProbe.codex(try script("exit 1\n"), environment: environment, timeout: 5), .failure(.noAnswer))
        let started = Date()
        XCTAssertEqual(AccountProbe.codex(try script("exec sleep 30\n"), environment: environment, timeout: 1), .failure(.noAnswer))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(AccountProbe.codexLimits(from: ["error": ["message": "chatgpt authentication required to read rate limits"]]), .failure(.noPlanLimits))
    }

    func testACLIIsAskedOnTheAccountsOwnFolderOnly() {
        let environment = AccountProbe.environment(work, path: "/bin")
        XCTAssertEqual(environment["CLAUDE_CONFIG_DIR"], work.directory?.path)
        XCTAssertEqual(environment["PATH"], "/bin")
        XCTAssertNil(environment["HT_SESSION_ID"])
        XCTAssertNil(AccountProbe.environment(AgentAccount(id: "default", kind: .claude, name: "Default"), path: "/bin")["CLAUDE_CONFIG_DIR"])
    }
}
