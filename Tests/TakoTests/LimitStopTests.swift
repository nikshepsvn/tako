import XCTest
@testable import Tako

/// Which limit stopped an agent and when it resets, and a continue scheduled for then. Stores are
/// previews; nothing is persisted.
@MainActor
final class LimitStopTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func agent(_ kind: SessionKind = .claude, account: String? = nil) -> (SessionStore, TerminalSession) {
        var spec = LaunchSpec(label: "api", kind: kind, cwd: "/tmp")
        spec.account = account
        let session = TerminalSession(spec: spec, resume: false)
        addTeardownBlock { @MainActor in session.terminate() }
        return (SessionStore(previewSessions: [session], previewLayout: .focus), session)
    }

    private func line(type: String, resets: Double, text: String, at date: Date) -> String {
        let stamp = ISO8601DateFormatter().string(from: date)
        return #"{"type":"assistant","error":"rate_limit","isApiErrorMessage":true,"timestamp":"\#(stamp)","quotaLimits":{"status":"rejected","resetsAt":\#(Int(resets)),"rateLimitType":"\#(type)"},"message":{"content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    // MARK: - Claude's stops

    func testAWeeklyStopTakesItsOwnResetNotTheFiveHourWindows() {
        let weekly = now.addingTimeInterval(4 * 86400)
        let limits = RateLimits(fiveHourPercent: 30, fiveHourResets: now.addingTimeInterval(3600), sevenDayPercent: 100, sevenDayResets: weekly)
        let message = "You've hit your weekly limit · resets Mon 12:00am"
        let fromRecord = LimitStop.claude(record: ["rateLimitType": "seven_day", "resetsAt": weekly.timeIntervalSince1970],
                                          message: message, limits: nil, now: now)
        XCTAssertEqual(fromRecord?.scope, .weekly)
        XCTAssertEqual(fromRecord?.resetsAt, weekly)
        XCTAssertEqual(LimitStop.claude(record: nil, message: message, limits: limits, now: now)?.resetsAt, weekly)
        XCTAssertEqual(LimitStop.claude(record: nil, message: nil, limits: limits, now: now)?.resetsAt, weekly, "older Claude: the full meter")
    }

    func testSessionModelAndSpendLimitsAreToldApart() {
        let reset = now.addingTimeInterval(3600)
        XCTAssertEqual(LimitStop.claude(record: ["rateLimitType": "five_hour", "resetsAt": reset.timeIntervalSince1970],
                                        message: "You've hit your session limit · resets 3:45pm", limits: nil, now: now)?.scope, .session)
        XCTAssertEqual(LimitStop.claude(record: ["rateLimitType": "seven_day_overage_included", "resetsAt": reset.timeIntervalSince1970],
                                        message: "You've hit your Fable limit · resets Dec 4 at 11:30pm", limits: nil, now: now)?.scope, .model("Fable"))
        XCTAssertEqual(LimitStop.scope(inMessage: "You've hit your org's monthly spend limit · visit settings"), .spend)
        XCTAssertEqual(LimitStop.scope(inMessage: "You've hit your team's shared budget · ask your admin"), .spend)
        // Only the words say when: they are shown rather than another window's time.
        let opus = LimitStop.claude(record: nil, message: "You've hit your Opus limit · resets 3:45pm",
                                    limits: RateLimits(fiveHourPercent: 10, fiveHourResets: reset), now: now)
        XCTAssertNil(opus?.resetsAt)
        XCTAssertEqual(opus?.text(now: now), "You've hit your Opus limit · resets 3:45pm")
        XCTAssertEqual(LimitStop(scope: .weekly, at: now).text(now: now), "Weekly limit reached · reset time unknown")
    }

    func testABusyServerIsNotAUsageLimit() {
        XCTAssertNil(LimitStop.claude(record: nil, message: "API Error: Server is temporarily limiting requests (not your usage limit)",
                                      limits: RateLimits(sevenDayPercent: 100), now: now))
        let (store, session) = agent()
        store.applyHook(source: "claude", session: session, json: [
            "hook_event_name": "StopFailure", "error": "invalid_request", "error_details": "could not generate the image",
        ], sentAt: nil)
        XCTAssertNil(session.limitStop, "\"generate\" contains \"rate\"")
    }

    func testTheResetShowsItsDateUnlessItIsToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now)!
        let later = noon.addingTimeInterval(3600), days = noon.addingTimeInterval(3 * 86400)
        XCTAssertEqual(LimitStop.when(later, now: noon, calendar: calendar), later.formatted(date: .omitted, time: .shortened))
        XCTAssertTrue(LimitStop.when(days, now: noon, calendar: calendar).contains(days.formatted(.dateTime.month(.abbreviated).day())))
    }

    func testTheTranscriptsNewestRecordIsReadAndAnOldOneIsNot() {
        let old = line(type: "five_hour", resets: 1, text: "old", at: now.addingTimeInterval(-7200))
        let fresh = line(type: "seven_day", resets: 1_800_400_000, text: "new", at: now)
        let both = [old, fresh, #"{"type":"system"}"#].joined(separator: "\n")
        XCTAssertEqual(LimitStop.record(inTranscript: both[...], now: now)?["rateLimitType"] as? String, "seven_day")
        XCTAssertNil(LimitStop.record(inTranscript: old[...], now: now), "an earlier stop's reset is not this one's")
    }

    func testOnlyTheConversationsOwnTranscriptIsOpened() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("abc-123.jsonl")
        try line(type: "seven_day", resets: 1_800_400_000, text: "x", at: now).write(to: file, atomically: true, encoding: .utf8)
        var hook: [String: Any] = ["hook_event_name": "StopFailure", "error": "rate_limit", "session_id": "abc-123", "transcript_path": file.path]
        XCTAssertNotNil(LimitStop.record(forHook: hook, now: now))
        hook["session_id"] = "another"
        XCTAssertNil(LimitStop.record(forHook: hook, now: now))
    }

    func testTheCardOffersTheResetOfTheLimitThatStoppedIt() {
        let (store, session) = agent()
        let soon = Date().addingTimeInterval(3600), weekly = Date().addingTimeInterval(4 * 86400)
        store.accountLimits["claude/default"] = RateLimits(fiveHourPercent: 20, fiveHourResets: soon, sevenDayPercent: 100, sevenDayResets: weekly)
        store.applyHook(source: "claude", session: session, json: [
            "hook_event_name": "StopFailure", "error": "rate_limit", "last_assistant_message": "You've hit your weekly limit · resets Mon 12:00am",
        ], sentAt: nil)
        XCTAssertEqual(store.rateLimitReset(for: session), weekly)
        guard case .failed(let reason) = session.state else { return XCTFail("\(session.state)") }
        XCTAssertTrue(reason.hasPrefix("Weekly limit reached · resets "), reason)
    }

    func testACloudAgentsResetIsItsBoxsNotThisMacs() {
        let (store, session) = agent()
        session.spec.cloud = true
        let macs = Date().addingTimeInterval(3600), boxs = Date().addingTimeInterval(4 * 86400)
        store.accountLimits["claude/default"] = RateLimits(sevenDayPercent: 100, sevenDayResets: macs)
        let stopped: [String: Any] = ["hook_event_name": "StopFailure", "error": "rate_limit", "last_assistant_message": "You've hit your weekly limit"]
        store.applyHook(source: "claude", session: session, json: stopped, sentAt: nil)
        XCTAssertEqual(session.limitStop?.scope, .weekly)
        XCTAssertNil(store.rateLimitReset(for: session), "no time rather than another account's")
        store.continueAtReset(session)
        XCTAssertNil(session.resumeAt)
        session.usage.limits = RateLimits(sevenDayPercent: 100, sevenDayResets: boxs)
        store.applyHook(source: "claude", session: session, json: stopped, sentAt: nil)
        XCTAssertEqual(store.rateLimitReset(for: session), boxs)
    }

    // MARK: - A scheduled continue

    func testAScheduledContinueIsSavedAndOldSpecsStillLoad() throws {
        let (_, session) = agent()
        session.resumeAt = Date(timeIntervalSince1970: 1_900_000_000)
        let data = try JSONEncoder().encode(session.spec)
        XCTAssertEqual(try JSONDecoder().decode(LaunchSpec.self, from: data).resumeAt, session.resumeAt)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["resumeAt"] = nil
        XCTAssertNil(try JSONDecoder().decode(LaunchSpec.self, from: JSONSerialization.data(withJSONObject: old)).resumeAt)
    }

    func testANewTurnDropsTheScheduledContinue() {
        let (store, session) = agent()
        session.limitStop = LimitStop(scope: .weekly, resetsAt: Date().addingTimeInterval(86400))
        store.continueAtReset(session)
        XCTAssertNotNil(session.resumeAt)
        session.apply(.registryStatus("busy"), source: "claude registry")
        XCTAssertNotNil(session.resumeAt, "Claude starting up again isn't a turn")
        store.applyHook(source: "claude", session: session, json: ["hook_event_name": "PreToolUse", "tool_name": "Read", "agent_id": "a1"], sentAt: nil)
        XCTAssertNotNil(session.resumeAt, "a background subagent isn't the turn that stopped")
        store.applyHook(source: "claude", session: session, json: ["hook_event_name": "UserPromptSubmit", "prompt": "try this instead"], sentAt: nil)
        XCTAssertNil(session.resumeAt)
        XCTAssertNil(session.limitStop)
    }

    func testAContinueIsNeverQueuedBehindWhatTheUserStarts() {
        let (store, session) = agent()
        session.resumeAt = Date().addingTimeInterval(-60)
        store.continueNow(session)
        XCTAssertEqual(session.pendingMessages, [], "not at its prompt yet: tried again later")
        XCTAssertNotNil(session.resumeAt)
        session.apply(.childExited(0), source: "process")
        store.continueNow(session)
        XCTAssertNil(session.resumeAt, "an agent that quit is not continued, and says so")
        XCTAssertEqual(session.timeline.last?.kind, .failure)
    }

    // MARK: - Codex

    func testCodexSnapshotsBecomeTheAccountsLimits() throws {
        let read = #"{"id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1800003600},"secondary":{"usedPercent":100,"windowDurationMins":10080,"resetsAt":1800400000}}}}"#
        guard case .limits(let limits, isUpdate: false) = CodexAppServer.parse(Data(read.utf8)) else { return XCTFail("not limits") }
        XCTAssertEqual(limits.fiveHourPercent, 12)
        XCTAssertEqual(limits.sevenDayResets, Date(timeIntervalSince1970: 1_800_400_000))
        XCTAssertEqual(LimitStop.reached(limits, now: now)?.scope, .weekly)
        let update = #"{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":15,"windowDurationMins":300},"secondary":null}}}"#
        guard case .limits(let changed, isUpdate: true) = CodexAppServer.parse(Data(update.utf8)) else { return XCTFail("not limits") }
        XCTAssertEqual(changed.filling(from: limits).sevenDayPercent, 100, "an update names only what changed")
        let other = #"{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex_other","primary":{"usedPercent":99,"windowDurationMins":300}}}}"#
        guard case .other = CodexAppServer.parse(Data(other.utf8)) else { return XCTFail("one model's limit isn't the account's") }
    }

    func testACodexTurnStoppedByItsLimitSaysSoWhateverItsHooksSay() {
        let failed = #"{"method":"turn/completed","params":{"threadId":"t-1234","turn":{"id":"1","status":"failed","error":{"message":"You've hit your usage limit.","codexErrorInfo":"usageLimitExceeded"}}}}"#
        guard case .turnFailed("t-1234", let kind, let message) = CodexAppServer.parse(Data(failed.utf8)) else { return XCTFail("not a failure") }
        let (store, session) = agent(.codex)
        let weekly = Date().addingTimeInterval(3 * 86400)
        store.accountLimits["codex/default"] = RateLimits(fiveHourPercent: 5, sevenDayPercent: 100, sevenDayResets: weekly)
        store.applyHook(source: "codex", session: session, json: ["hook_event_name": "UserPromptSubmit", "prompt": "go"], sentAt: nil)
        store.codexTurnFailed(session, kind: kind, message: message)
        store.applyHook(source: "codex", session: session, json: ["hook_event_name": "Stop"], sentAt: nil)
        guard case .failed = session.state else { return XCTFail("\(session.state)") }
        XCTAssertEqual(store.rateLimitReset(for: session), weekly)
        store.applyHook(source: "codex", session: session, json: ["hook_event_name": "UserPromptSubmit", "prompt": "again"], sentAt: nil)
        XCTAssertEqual(session.state, .working)
        XCTAssertNil(session.limitStop)
    }

    func testALostSignInOffersSigningIn() {
        let (store, session) = agent(.codex)
        store.codexTurnFailed(session, kind: "unauthorized", message: "")
        XCTAssertTrue(session.signInNeeded)
        let (claudeStore, claude) = agent()
        claudeStore.applyHook(source: "claude", session: claude, json: ["hook_event_name": "StopFailure", "error": "authentication_failed"], sentAt: nil)
        XCTAssertTrue(claude.signInNeeded)
        XCTAssertNil(claude.limitStop)
    }

    // MARK: - Readings and their age

    func testAReadingShowsItsAgeAndAWindowThatResetSinceIsNotZero() {
        let reading = RateLimits(fiveHourPercent: 80, fiveHourResets: now.addingTimeInterval(-60), sevenDayPercent: 40,
                                 sevenDayResets: now.addingTimeInterval(86400), readAt: now.addingTimeInterval(-3 * 3600))
        XCTAssertEqual(reading.summary(now: now), "5h reset since · week 40% · read 3 h ago")
        XCTAssertTrue(reading.isStale(now: now))
        XCTAssertFalse(reading.read(at: now).isStale(now: now))
        XCTAssertEqual(RateLimits(sevenDayPercent: 1).age(now: now), "age unknown")
        XCTAssertFalse(reading.read(at: now).isNews(over: reading.read(at: now.addingTimeInterval(-5))), "the status line repeats itself")
        XCTAssertTrue(reading.read(at: now).isNews(over: reading.read(at: now.addingTimeInterval(-90))))
    }

    func testReadingsSavedBeforeAgesStillLoad() throws {
        let old = try JSONDecoder().decode(RateLimits.self, from: Data(#"{"fiveHourPercent":12}"#.utf8))
        XCTAssertEqual(old.fiveHourPercent, 12)
        XCTAssertNil(old.readAt)
    }
}
