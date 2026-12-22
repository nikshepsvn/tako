import XCTest
@testable import Tako

/// A wait is answered by the turn it is about, and a delegated task's result comes back once.
@MainActor
final class TurnResultTests: XCTestCase {
    // MARK: - Which turn

    func testAWaitRightAfterAMessageIsNotAnsweredByTheTurnBefore() async throws {
        let f = MessagingFixture([("api", .working), ("web", .working)])
        f.hook("Stop", f["api"], ["last_assistant_message": "Old answer"])
        XCTAssertEqual(f["api"].state, .idle)
        let sent = f.send("add /orders", to: "api", from: f["web"])
        let wait = f.wait(for: "api", as: f["web"])
        XCTAssertNil(wait.response, "@api is still idle from the turn before")
        try await eventually("submitted") { sent.response != nil }
        XCTAssertNil(wait.response)
        f.hook("Stop", f["api"], ["last_assistant_message": "Added /orders"])
        XCTAssertTrue(wait.text?.contains("Added /orders") == true, wait.text ?? "no answer")
        let id = try XCTUnwrap(f.store.sentMessages.entries(for: f["web"].id).first?.messageID)
        XCTAssertEqual(f.store.turnResult(for: id, in: f["api"])?.reply, "Added /orders")
        XCTAssertEqual(f.store.turnResult(for: id, in: f["api"])?.status, .finished)
    }

    /// A channel event starts a turn with no prompt hook; without tools, Stop is all Tako sees.
    func testATurnTakoNeverSawWorkingStillAnswersItsMessage() {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        f.store.oweTurn(f["api"], for: "m1")
        let wait = f.wait(for: "api", as: f["web"])
        XCTAssertNil(wait.response)
        f.hook("Stop", f["api"], ["last_assistant_message": "Yes"])
        XCTAssertTrue(wait.text?.contains("Yes") == true, wait.text ?? "no answer")
        XCTAssertEqual(f["api"].turnLog.last?.messages, ["m1"])
    }

    func testAMessageGivenMidTurnWaitsForTheTurnItMayStart() {
        var turns = TurnTracker()
        turns.owe("m1")
        turns.began()
        turns.owe("m2")
        XCTAssertFalse(turns.ended(.finished, reason: nil, reply: "one", confirmed: true), "m2 may start a turn of its own")
        XCTAssertFalse(turns.isQuiet)
        turns.began()
        XCTAssertTrue(turns.ended(.finished, reason: nil, reply: "two", confirmed: true))
        _ = turns.settle()
        XCTAssertEqual(turns.result(for: "m1")?.reply, "one")
        XCTAssertEqual(turns.result(for: "m2")?.reply, "two")

        turns.began()
        turns.owe("m3")
        _ = turns.ended(.finished, reason: nil, reply: "three", confirmed: true)
        XCTAssertEqual(turns.settle()?.messages, ["m3"], "no other turn came: it was read in this one")
        XCTAssertTrue(turns.isQuiet)
    }

    func testAMessageThatStartsNoTurnEndsTheWaitAndSaysSo() {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        f.store.oweTurn(f["api"], for: "m1")
        let wait = f.wait(for: "api", as: f["web"])
        f.store.turnStartDue("m1", in: f["api"])
        XCTAssertTrue(wait.text?.contains("It never started on message m1") == true, wait.text ?? "no answer")
    }

    func testALimitIsNotAFailure() {
        let f = MessagingFixture([("api", .working)])
        f.hook("StopFailure", f["api"], ["error": "rate_limit"])
        XCTAssertEqual(f["api"].turnLog.last?.status, .limited)
        f["api"].apply(.processStarted, source: "test", force: .working)
        f.hook("StopFailure", f["api"], ["error": "server_error"])
        XCTAssertEqual(f["api"].turnLog.last?.status, .failed)
        XCTAssertEqual(f["api"].turnLog.last?.reason, "API server error")
    }

    /// After a restart, or for a turn a channel event started, the failing hook is all Tako sees.
    func testALimitThatEndsAnUnseenTurnStillHasAResult() {
        let f = MessagingFixture([("api", .idle), ("web", .idle)])
        f.hook("StopFailure", f["api"], ["error": "rate_limit"])
        XCTAssertEqual(f["api"].turnLog.last?.status, .limited)
        XCTAssertEqual(f["api"].turnLog.results.count, 1)

        // Claude's registry said idle a moment before the hook came.
        f["api"].apply(.processStarted, source: "test", force: .working)
        f["api"].apply(.processStarted, source: "claude registry", force: .idle)
        f.hook("StopFailure", f["api"], ["error": "rate_limit"])
        XCTAssertEqual(f["api"].turnLog.results.map(\.status), [.limited, .limited])

        f.store.oweTurn(f["web"], for: "m1")
        f.hook("StopFailure", f["web"], ["error": "rate_limit"])
        XCTAssertEqual(f["web"].turnLog.result(for: "m1")?.status, .limited)
        XCTAssertEqual(f["web"].turnLog.results.count, 1)
        f.store.oweTurn(f["web"], for: "m2")
        f.hook("StopFailure", f["web"], ["error": "rate_limit"])
        XCTAssertEqual(f["web"].turnLog.result(for: "m2")?.status, .limited, "failing again the same way is a result too")
    }

    // MARK: - Delegated results

    private func delegated(child state: AgentState = .working) -> MessagingFixture {
        let f = MessagingFixture([("parent", .working), ("child", state)])
        f["child"].spec.delegatedBy = Delegator(session: f["parent"].id, label: "parent")
        f["child"].spec.cwd = "/nonexistent-\(UUID().uuidString)"
        return f
    }

    private func results(_ f: MessagingFixture) -> [String] {
        (f.surface("parent").typed + f["parent"].pendingMessages).filter { $0.contains("the task you gave me") }
    }

    func testAChildsResultComesBackByItselfAndOnce() async throws {
        let f = delegated()
        f.hook("Stop", f["child"], ["last_assistant_message": "Added /orders.\nTests pass."])
        try await eventually("the parent hears") { !self.results(f).isEmpty }
        let text = results(f)[0]
        XCTAssertTrue(text.hasPrefix("Message from @child (Claude Code, via Tako): the task you gave me: finished."), text)
        XCTAssertTrue(text.contains("Added /orders. ⏎ Tests pass."), text)
        XCTAssertEqual(f["child"].spec.delegatedBy?.reported, true)

        f["child"].apply(.processStarted, source: "test", force: .working)
        f.hook("Stop", f["child"], ["last_assistant_message": "Anything else?"])
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(results(f).count, 1)
    }

    func testAParentsOpenWaitIsTheMessage() async throws {
        let f = delegated()
        let wait = f.wait(for: "child", as: f["parent"])
        f.hook("Stop", f["child"], ["last_assistant_message": "Added /orders"])
        try await eventually("the wait is answered") { wait.response != nil }
        XCTAssertTrue(wait.text?.contains("the task you gave me: finished.") == true, wait.text ?? "")
        XCTAssertTrue(wait.text?.contains("Added /orders") == true)
        XCTAssertTrue(results(f).isEmpty, "not said twice")
    }

    func testAResultTheChildSentItselfIsNotRepeated() async throws {
        let f = delegated()
        let sent = f.send("done, see orders.ts", to: "parent", from: f["child"])
        try await eventually("sent") { sent.response != nil }
        f.hook("Stop", f["child"], ["last_assistant_message": "I told @parent."])
        try await eventually("the facts follow") { !self.results(f).isEmpty }
        XCTAssertTrue(results(f)[0].contains("What I did is in my message m"), results(f)[0])
        XCTAssertFalse(results(f)[0].contains("I told @parent"), results(f)[0])
        // Work after the message means it wasn't the result.
        var report = DelegatedReport()
        report.messagedParent("m1")
        report.usedTool("mcp__tako__set_status")
        XCTAssertEqual(report.ownMessage, "m1")
        report.usedTool("Edit")
        XCTAssertNil(report.ownMessage)
    }

    private func report(_ f: MessagingFixture, _ status: TaskReport.Status, _ summary: String, tests: String? = nil) {
        _ = f.store.recordTaskReport(TaskReport(status: status, summary: summary, tests: tests), by: f["child"])
    }

    func testABlockedTaskStaysOpenUntilTheAgentSaysItIsDone() async throws {
        let f = delegated()
        report(f, .blocked, "The staging key is missing")
        f.hook("Stop", f["child"], ["last_assistant_message": "I can't go on."])
        try await eventually("the parent hears it is blocked") { self.results(f).count == 1 }
        XCTAssertTrue(results(f)[0].contains("the task you gave me: blocked."), results(f)[0])
        XCTAssertTrue(results(f)[0].contains("The staging key is missing"), results(f)[0])
        XCTAssertNil(f["child"].spec.delegatedBy?.reported, "an answer brings more work")

        f["child"].apply(.processStarted, source: "test", force: .working)
        XCTAssertNil(f["child"].turnLog.taskReport, "a new turn starts without the old word")
        report(f, .done, "Deployed", tests: "12 passed")
        f.hook("Stop", f["child"], ["last_assistant_message": "All set."])
        XCTAssertEqual(f["child"].turnLog.last?.report?.status, .done)
        try await eventually("and that it is done") { self.results(f).count == 2 }
        let done = try XCTUnwrap(results(f).first { $0.contains("the task you gave me: done.") })
        XCTAssertTrue(done.contains("Deployed ⏎ Tests: 12 passed"), done)
        XCTAssertEqual(f["child"].spec.delegatedBy?.reported, true)
    }

    /// The agent's word survives a turn Tako never saw working.
    func testAReportFromAnUnseenTurnIsKeptWithItsResult() {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        f["api"].turnLog.report = TaskReport(status: .question, summary: "Which port?", tests: nil)
        f.hook("Stop", f["api"], ["last_assistant_message": "Which port?"])
        XCTAssertEqual(f["api"].turnLog.last?.report?.status, .question)
        XCTAssertNil(f["api"].turnLog.report)
        let wait = f.wait(for: "api", as: f["web"])
        XCTAssertTrue(wait.text?.contains("It says of its task: question. Which port?") == true, wait.text ?? "no answer")
    }

    func testAFailureIsReportedAndTheResultStillComes() async throws {
        let f = delegated()
        f.hook("StopFailure", f["child"], ["error": "rate_limit"])
        try await eventually("the limit is reported") { self.results(f).count == 1 }
        XCTAssertTrue(results(f)[0].contains("stopped by a limit"), results(f)[0])
        f["child"].apply(.processStarted, source: "test", force: .working)
        f.hook("Stop", f["child"], ["last_assistant_message": "Done after all"])
        try await eventually("so is the end") { self.results(f).count == 2 }
        XCTAssertTrue(results(f)[1].contains("Done after all") || results(f)[0].contains("Done after all"))
    }

    func testAChildThatExitsOrIsClosedIsReportedAtOnce() {
        let f = delegated()
        f["child"].apply(.childExited(1), source: "process")
        XCTAssertEqual(results(f).count, 1)
        XCTAssertTrue(results(f)[0].contains("exited (exit code 1)"), results(f)[0])
        f.store.delegatedChildGone(f["child"], .closed)
        XCTAssertEqual(results(f).count, 1, "it was already said to be gone")
    }

    func testALongReplyIsKeptWholeInAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tako-long-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = String(repeating: "line\n", count: 5000)
        let path = try XCTUnwrap(LongText.save(text, name: "result", in: folder))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), text)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testSpecsSavedBeforeDelegationStillLoad() throws {
        let spec = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace")
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(spec)) as? [String: Any])
        object["delegatedBy"] = nil
        XCTAssertNil(try decoder.decode(LaunchSpec.self, from: JSONSerialization.data(withJSONObject: object)).delegatedBy)
    }
}
