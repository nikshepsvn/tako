import XCTest
@testable import Tako

/// What Sumi holds outlives a restart of Tako, an agent waiting on its own job isn't finished,
/// and Sumi's conversation is cleared by size and only when the user is quiet.
@MainActor
final class SumiDeskTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    // MARK: - Restart

    func testARestartForgetsNothingAndSumiHearsOnce() throws {
        let api = agent("api"), web = agent("web"), db = agent("db"), sumi = agent("sumi", sumi: true)
        let before = store([api, web, db, sumi])
        let asked = Date().addingTimeInterval(-7200)
        api.facts.note(.prompt, "add /orders", at: asked)
        before.sumiWatches[api.id] = "tell @web"
        before.sumiBrain.repeatWatches[web.id] = "relay it"
        before.sumiWatches[web.id] = "relay it"
        _ = before.delegate(db, scope: .count(3), note: "prefer pnpm")
        _ = try before.planCommand(["action": "add", "tasks": [["id": "a", "title": "A", "owner": "api"]]]).get()
        before.setPhoneMode(true)
        let since = try XCTUnwrap(before.phoneModeSince)
        before.sumiDigest = SumiDigest()
        before.sumiDigest.add(SumiEvent(label: "web", kind: .finished("Page done.")), at: Date().addingTimeInterval(-600))
        api.apply(.processStarted, source: "test", force: .working)
        before.saveDesk(waiting: true)

        // The same sessions, new processes: nothing in memory is shared with the first store.
        let back = [api, web, db, sumi].map { TerminalSession(spec: $0.spec, resume: true) }
        back.forEach { $0.apply(.processStarted, source: "test", force: .idle) }
        let after = store(back)
        XCTAssertFalse(after.isPhoneModeOn)
        back.forEach { after.returnToDesk($0) }
        after.settleDesk()

        XCTAssertEqual(after.sumiWatches[api.id], "tell @web")
        XCTAssertEqual(after.sumiBrain.repeatWatches[web.id], "relay it")
        XCTAssertEqual(back[2].delegation?.scope, .count(3))
        XCTAssertEqual(back[2].delegation?.note, "prefer pnpm")
        XCTAssertEqual(back[0].delegation?.scope, .phoneMode)
        XCTAssertEqual(try XCTUnwrap(back[0].facts.prompt?.at).timeIntervalSince(asked), 0, accuracy: 1)
        XCTAssertTrue(after.isPhoneModeOn)
        XCTAssertTrue(after.phoneModeCameBack, "the sidebar says it is on")
        XCTAssertEqual(try XCTUnwrap(after.phoneModeSince).timeIntervalSince(since), 0, accuracy: 1)

        let notes = after.sumiDigest.events.filter { if case .restored = $0.kind { return true } else { return false } }.map(\.line)
        XCTAssertEqual(notes.count, 1)
        let note = notes.first ?? ""
        for part in ["Phone Mode is still on", "you still watch @api, @web", "you still handle @db", "cut off the current turn of @api",
                     "plan task a was running on @api", "1 update from before the restart"] {
            XCTAssertTrue(note.contains(part), "\(part) missing: \(note)")
        }
        let message = after.sumiDigest.take(at: Date()) ?? ""
        XCTAssertTrue(message.contains("(10m ago) @web finished: Page done."), message)

        after.setPhoneMode(false)
        XCTAssertFalse(after.phoneModeCameBack)
    }

    func testARestartWithNothingHeldDoesNotWakeSumi() {
        let api = agent("api"), sumi = agent("sumi", sumi: true)
        let before = store([api, sumi])
        api.facts.note(.done, "All done")
        before.saveDesk(waiting: true)
        let after = store([api, sumi])
        after.returnToDesk(api)
        after.returnToDesk(sumi)
        after.settleDesk()
        XCTAssertTrue(after.sumiDigest.isEmpty)
        XCTAssertNil(after.sumiBrain.returning)
    }

    func testAnAgentThatDoesNotComeBackIsNotForgottenSilently() {
        let api = agent("api"), sumi = agent("sumi", sumi: true)
        let before = store([api, sumi])
        before.sumiWatches[api.id] = "next"
        before.saveDesk(waiting: true)
        let after = store([sumi])
        after.returnToDesk(sumi)
        after.saveDesk(waiting: true)
        XCTAssertEqual(SumiBrain(directory: directory).returning?.seats?[api.id.uuidString]?.watch, "next", "kept until everyone is back")
        after.settleDesk()
        XCTAssertTrue(after.sumiDigest.events.last?.line.contains("1 agent you watched or handled did not come back") == true)
    }

    func testAnAgentHeldBackByItsOldCopyKeepsItsWatchUntilItReturns() {
        let api = agent("api"), sumi = agent("sumi", sumi: true)
        let before = store([api, sumi])
        before.sumiWatches[api.id] = "next"
        before.saveDesk(waiting: true)

        let after = store([sumi])
        after.restoration.load([api.spec], unreadable: [])
        after.restoration.isUnderWay = false
        after.returnToDesk(sumi)
        after.settleDesk()
        XCTAssertTrue(after.sumiDigest.isEmpty, "it isn't lost, so there is nothing to say yet")

        after.restoration.arrived(api.id)
        after.returnToDesk(api)
        after.settleDesk()
        XCTAssertEqual(after.sumiWatches[api.id], "next")
        XCTAssertTrue(after.sumiDigest.events.last?.line.contains("you still watch @api") == true)
        XCTAssertNil(after.sumiBrain.returning)
    }

    // MARK: - Digest

    func testUrgentNewsIsNeverDroppedForOrdinaryNews() {
        var digest = SumiDigest()
        digest.add(SumiEvent(label: "db", kind: .needsYou("Bash: ls", note: nil)))
        for index in 0..<(SumiDigest.cap + 5) { digest.add(SumiEvent(label: "a\(index)", kind: .finished("x")), pace: .gather) }
        XCTAssertEqual(digest.events.count, SumiDigest.cap)
        XCTAssertEqual(digest.events.first?.label, "db")
    }

    func testAFinishWaitsForItsDiffButNotForLong() {
        var digest = SumiDigest()
        let start = Date(), reading = UUID()
        digest.add(SumiEvent(label: "api", kind: .finished("Done.")), pace: .soon, reading: reading, at: start)
        XCTAssertFalse(digest.isDue(at: start.addingTimeInterval(1.5)))
        XCTAssertNil(digest.take(at: start.addingTimeInterval(1.5)))
        var late = digest
        XCTAssertTrue(late.take(at: start.addingTimeInterval(2.1))?.contains("diff not read (git was slow)") == true)
        digest.settle(reading, fact: "+3 −1 · 1 file")
        XCTAssertTrue(digest.isDue(at: start.addingTimeInterval(1.5)))
        XCTAssertEqual(digest.take(at: start.addingTimeInterval(1.5)), "Tako: @api finished: Done. [+3 −1 · 1 file]")
    }

    // MARK: - Watches

    func testAMessageSentMidTurnIsWatchedThroughTheTurnThatAnswersIt() {
        let api = agent("api"), sumi = agent("sumi", sumi: true)
        let store = store([api, sumi])
        api.apply(.processStarted, source: "test", force: .working)
        var request = ControlRequest(cmd: .send)
        request.target = "api"
        request.text = "also add paging"
        ControlHandler(store: store, caller: .session(sumi.id.uuidString)).handle(request) { _ in }

        api.lastReply = "Added /orders."
        store.reportToSumi(api, from: .working)
        XCTAssertTrue(store.sumiDigest.isEmpty, "still working")
        api.apply(.processStarted, source: "test", force: .idle)
        XCTAssertNotNil(store.sumiWatches[api.id], "that turn may not have been the answer")
        api.apply(.processStarted, source: "test", force: .working)
        api.lastReply = "Added paging."
        api.apply(.processStarted, source: "test", force: .idle)
        XCTAssertEqual(store.sumiDigest.events.map(\.line), ["@api finished: Added /orders.", "@api finished: Added paging."])
        XCTAssertNil(store.sumiWatches[api.id])
    }

    func testWatchingAnIdleAgentSaysItMayHaveFinishedAlready() {
        let api = agent("api")
        let store = store([api])
        api.facts.note(.done, "Added /orders")
        XCTAssertTrue(store.watchCaveat(api).contains("It isn't working now"))
        XCTAssertTrue(store.watchCaveat(api).contains("Added /orders"))
        api.apply(.processStarted, source: "test", force: .working)
        XCTAssertEqual(store.watchCaveat(api), "")
    }

    // MARK: - Its own background job

    func testAnAgentWaitingOnItsOwnJobIsNotFinished() throws {
        let api = agent("api"), sumi = agent("sumi", sumi: true)
        let store = store([api, sumi])
        _ = try store.planCommand(["action": "add", "tasks": [["id": "a", "title": "A", "owner": "api"]]]).get()
        store.sumiWatches[api.id] = "next"
        func hook(_ json: [String: Any]) { store.applyHook(source: "claude", session: api, json: json, sentAt: nil) }
        hook(["hook_event_name": "UserPromptSubmit", "prompt": "Message from @sumi (Claude Code, via Tako): run the suite"])
        hook(["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": ["command": "npm test", "run_in_background": true],
              "tool_response": ["stdout": "", "stderr": "", "backgroundTaskId": "b7"]])
        hook(["hook_event_name": "Stop", "last_assistant_message": "The suite is running; I'll report when it ends."])
        XCTAssertEqual(api.state, .idle)
        XCTAssertTrue(store.sumiDigest.isEmpty, "\(store.sumiDigest.events.map(\.line))")
        XCTAssertEqual(store.sumiWatches[api.id], "next")
        XCTAssertEqual(store.sumiBrain.plan.task("a")?.status, .running)

        api.backgroundShells = 1
        store.checkOwnJob(api, since: api.stateChangedAt, now: api.stateChangedAt.addingTimeInterval(600))
        XCTAssertTrue(store.sumiDigest.events.last?.line.contains("its turn ended 10 min ago, but a job it started in the background still runs: npm test") == true)
        store.sumiDigest = SumiDigest()

        hook(["hook_event_name": "UserPromptSubmit",
              "prompt": "<task-notification>\n<task-id>b7</task-id>\n<summary>Background command completed</summary>\n</task-notification>"])
        hook(["hook_event_name": "Stop", "last_assistant_message": "All 40 pass.\nTASK a: done"])
        XCTAssertEqual(store.sumiBrain.plan.task("a")?.status, .done)
        XCTAssertTrue(store.sumiDigest.events.contains { $0.line.hasPrefix("@api finished: All 40 pass.") })
    }

    func testADevServerIsNotAJobToWaitFor() {
        let api = agent("api")
        let store = store([api])
        api.backgroundJobs["b1"] = BackgroundJob(what: "npm run dev", startedAt: Date())
        XCTAssertNotNil(store.ownJob(api))
        api.ports = [5173]
        XCTAssertNil(store.ownJob(api))
        api.ports = []
        XCTAssertNil(store.ownJob(api, now: Date().addingTimeInterval(60)), "nothing of it runs any more")
    }

    // MARK: - A fresh conversation

    func testSumiStartsOverByConversationSizeAndOnlyWhenTheUserIsQuiet() {
        let sumi = agent("sumi", sumi: true)
        let store = store([sumi])
        let now = Date()
        sumi.usage.contextPercent = 13
        sumi.usage.contextTokens = 130_000
        XCTAssertTrue(store.sumiShouldStartOver(sumi, now: now), "13% of a million is still a long conversation")
        store.sumiBrain.userWords.spoke("is the build green?", at: now.addingTimeInterval(-60))
        XCTAssertFalse(store.sumiShouldStartOver(sumi, now: now), "they are talking")
        store.sumiBrain.userWords.answered("Yes, on @api's branch.")
        XCTAssertTrue(store.sumiShouldStartOver(sumi, now: now.addingTimeInterval(SessionStore.sumiQuietBeforeClear)))
        sumi.usage.contextTokens = 90_000
        XCTAssertFalse(store.sumiShouldStartOver(sumi, now: now.addingTimeInterval(3600)))

        let carried = store.sumiCarryOver()
        XCTAssertTrue(carried.contains("The user last wrote: \"is the build green?\"."), carried)
        XCTAssertTrue(carried.contains("You answered: \"Yes, on @api's branch.\"."), carried)
    }

    // MARK: - Fixture

    private func store(_ sessions: [TerminalSession]) -> SessionStore {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        store.sumiBrain = SumiBrain(directory: directory)
        store.readFinishDiff = { _ in nil }
        sessions.forEach { $0.store = store }
        return store
    }

    private func agent(_ label: String, sumi: Bool = false) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas")
        if sumi { spec.sumi = true }
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "test", force: .idle)
        return session
    }
}
