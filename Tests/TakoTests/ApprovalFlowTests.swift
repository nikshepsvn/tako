import AppKit
import UserNotifications
import XCTest
@testable import Tako

/// Requests held in Tako: none lost, one banner each, and an answer only ever for the one shown.
@MainActor
final class ApprovalFlowTests: XCTestCase {
    private final class Replies: @unchecked Sendable { var texts: [String?] = [] }

    func testTheNextRequestIsHeldOnceTheFirstIsAnswered() {
        let (store, api) = fixture()
        let first = Replies(), second = Replies()
        store.registerApproval(for: api, source: "claude", payload: bash("make one")) { first.texts.append($0.text) }
        XCTAssertNil(api.approvalPlace?.text, "one request needs no counting")
        store.registerApproval(for: api, source: "claude", payload: bash("make two")) { second.texts.append($0.text) }
        XCTAssertEqual(api.approvalPlace?.text, "1 of 2")
        _ = store.answer(api, .approve)
        XCTAssertEqual(first.texts.count, 1)
        wait(until: { api.hasHookApproval })
        XCTAssertEqual(api.pendingRequest, "Bash: make two")
        XCTAssertEqual(api.approvalPlace?.text, "2 of 2")

        // The first command ends while the second waits: that says nothing about the second.
        store.applyHook(source: "claude", session: api, json: ["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": ["command": "make one"]], sentAt: nil)
        XCTAssertTrue(api.hasHookApproval)
        XCTAssertTrue(second.texts.isEmpty)
        _ = store.answer(api, .deny)
        XCTAssertTrue(second.texts.first??.contains("deny") == true)
        XCTAssertNil(api.approvalPlace)
    }

    func testARequestAnsweredInTheTerminalLeavesTheLine() throws {
        let (store, api) = fixture()
        let second = Replies()
        store.registerApproval(for: api, source: "codex-app-server", payload: bash("make one")) { _ in }
        let id = try XCTUnwrap(store.registerApproval(for: api, source: "codex-app-server", payload: bash("make two")) { second.texts.append($0.text) })
        store.approvalSettledInTerminal(id, for: api)
        XCTAssertEqual(second.texts.count, 1)
        XCTAssertTrue(api.hasHookApproval, "the first is still held")
        XCTAssertNil(api.approvalPlace?.text)
    }

    func testOneRequestMakesOneBannerWithItsButtons() {
        let (store, api, sink) = notifying()
        store.registerApproval(for: api, source: "claude", payload: bash("make")) { _ in }
        XCTAssertEqual(sink.requests.map(\.content.title), ["@api wants to run"])
        XCTAssertEqual(sink.requests.first?.content.body, "Bash: make")
    }

    func testALeftoverBannerCannotAnswerTheNextRequest() throws {
        let (store, api, sink) = notifying()
        var answers: [PromptAnswer] = []
        store.notifier.onApprovalAction = { _, answer in answers.append(answer) }
        store.registerApproval(for: api, source: "claude", payload: bash("make one")) { _ in }
        let old = try XCTUnwrap(request(sink.requests.last))
        store.dropApproval(for: api)
        store.registerApproval(for: api, source: "claude", payload: bash("rm -rf build")) { _ in }
        XCTAssertFalse(store.notifier.answer(.approve, session: api.id, request: old))
        XCTAssertTrue(answers.isEmpty)
        XCTAssertTrue(store.notifier.answer(.approve, session: api.id, request: request(sink.requests.last)))
        XCTAssertEqual(answers, [.approve])
    }

    func testVoiceOverHearsTheWholeRequest() {
        let (store, api) = fixture()
        store.registerApproval(for: api, source: "claude", payload: bash("cd app\nrm -rf build")) { _ in }
        XCTAssertTrue(api.spokenReadout.hasPrefix("api, "))
        XCTAssertTrue(api.spokenReadout.contains("careful, "))
        XCTAssertTrue(api.spokenReadout.contains("rm -rf build"))
    }

    func testSumiCannotApproveWhatItWasNotShownWhole() {
        let (store, api) = fixture()
        _ = store.delegate(api, scope: .turn, note: nil)
        store.registerApproval(for: api, source: "claude", payload: bash("echo " + String(repeating: "a", count: 9000))) { _ in }
        guard case .failure(let error) = store.answerForSumi(api, .approve, reason: nil) else { return XCTFail("approved unread") }
        XCTAssertTrue(error.description.hasPrefix("left for the user"))
        XCTAssertTrue(api.hasHookApproval)
    }

    func testPhoneModeHoldsAChangeWhenAnyOfItsFilesIsOutside() throws {
        let (store, api) = fixture()
        store.phoneModeSince = Date()
        _ = store.adoptIntoPhoneMode(api)
        let payload: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": "Edit",
                                      "tool_input": ["file_path": "/tmp/a.swift", "also_changes": ["/tmp/b.swift", "/etc/hosts"]]]
        store.registerApproval(for: api, source: "codex-app-server", payload: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)) { _ in }
        XCTAssertTrue(api.hasHookApproval, "one file outside the workspace holds the whole change")
    }

    func testPhoneModeAndSumiNeverAllowAChangeThatNamesNoFile() {
        let (store, api) = fixture()
        store.phoneModeSince = Date()
        _ = store.adoptIntoPhoneMode(api)
        store.registerApproval(for: api, source: "codex-app-server", payload: payload("Edit", [:])) { _ in }
        XCTAssertTrue(api.hasHookApproval, "held, not allowed")
        guard case .failure(let error) = store.answerForSumi(api, .approve, reason: nil) else { return XCTFail("allowed blind") }
        XCTAssertTrue(error.description.contains("doesn't say which file"), error.description)
    }

    func testSumiCannotApproveAChangeWithoutItsText() {
        let (store, api) = fixture()
        _ = store.delegate(api, scope: .count(5), note: nil)
        store.registerApproval(for: api, source: "codex-app-server", payload: payload("Edit", ["file_path": "/tmp/a.swift"])) { _ in }
        for claimsYes in [false, true] {
            guard case .failure(let error) = store.answerForSumi(api, .approve, reason: nil, userApproved: claimsYes) else { return XCTFail("approved unread") }
            XCTAssertTrue(error.description.contains("didn't say what it would change"), error.description)
        }
        XCTAssertTrue(api.hasHookApproval)
    }

    // MARK: - Pressing Allow

    func testAllowOpensARequestThatHidesItsRiskAndOnlyALaterPressAllowsIt() {
        let (store, api) = fixture()
        let replies = Replies()
        let start = Date()
        let command = (1...8).map { "echo \($0)" }.joined(separator: "\n") + "\nrm -rf build"
        store.registerApproval(for: api, source: "claude", payload: bash(command)) { replies.texts.append($0.text) }
        XCTAssertEqual(press(store, api, .approve, start), .readFirst)
        XCTAssertEqual(api.openedRequest?.id, api.pendingDetail?.id, "the card opens")
        XCTAssertEqual(press(store, api, .approve, start + 0.2), .readFirst, "a double-click is one press")
        XCTAssertTrue(replies.texts.isEmpty)
        XCTAssertEqual(press(store, api, .approve, start + 2), .answered)
        XCTAssertEqual(replies.texts.count, 1)
    }

    func testAlwaysAndAClosedCardAreHeldBackToo() {
        let (store, api) = fixture()
        let start = Date()
        let command = (1...8).map { "echo \($0)" }.joined(separator: "\n") + "\nrm -rf build"
        store.registerApproval(for: api, source: "claude", payload: bash(command)) { _ in }
        XCTAssertEqual(press(store, api, .always, start), .readFirst)
        api.openedRequest = nil
        XCTAssertEqual(press(store, api, .approve, start + 2), .readFirst, "closed again")
        XCTAssertEqual(press(store, api, .deny, start + 2), .answered, "denying needs no reading")
    }

    func testAnOrdinaryRequestIsAllowedAtOnce() {
        let (store, api) = fixture()
        store.registerApproval(for: api, source: "claude", payload: bash((1...12).map { "echo \($0)" }.joined(separator: "\n"))) { _ in }
        XCTAssertEqual(press(store, api, .approve, Date()), .answered)
    }

    func testASecondPressNeverAnswersAnotherAgent() {
        let start = Date(timeIntervalSince1970: 0)
        func item(_ waiting: Bool, _ at: TimeInterval, more: Bool = false) -> AnswerTarget.Item {
            .init(id: UUID(), isWaiting: waiting, since: start + at, hasMoreInLine: more)
        }
        let old = item(true, 1), late = item(true, 5), between = item(false, 9, more: true), done = item(false, 9)
        XCTAssertNil(AnswerTarget.choose([late, old, between], selected: between.id), "its next request is on its way")
        XCTAssertEqual(AnswerTarget.choose([late, old, done], selected: done.id), old.id)
        XCTAssertEqual(AnswerTarget.choose([late, old], selected: late.id), late.id)
        XCTAssertNil(AnswerTarget.choose([done], selected: done.id))
    }

    func testTheShortcutWaitsForTheSelectedAgentsNextRequest() {
        let api = agent("api"), web = agent("web")
        let store = SessionStore(previewSessions: [api, web], previewLayout: .focus)
        [api, web].forEach { $0.store = store }
        store.registerApproval(for: web, source: "claude", payload: bash("make web")) { _ in }
        store.registerApproval(for: api, source: "claude", payload: bash("make one")) { _ in }
        store.registerApproval(for: api, source: "claude", payload: bash("make two")) { _ in }
        store.selectedID = api.id
        XCTAssertTrue(store.answerTarget === api)
        _ = store.answer(api, .approve)
        XCTAssertNil(store.answerTarget, "not web, which the user hasn't looked at")
        wait(until: { api.hasHookApproval })
        XCTAssertTrue(store.answerTarget === api)
    }

    // MARK: - ⌘J

    func testAttentionGoesToTheBlockedThenTheFailedThenTheUnread() {
        let start = Date(timeIntervalSince1970: 0)
        func item(_ rank: AttentionOrder.Rank?, _ at: TimeInterval) -> AttentionOrder.Item { .init(id: UUID(), rank: rank, since: start + at) }
        let unread = item(.unread, 0), failed = item(.failed, 1), late = item(.blocked, 9), early = item(.blocked, 5), quiet = item(nil, 0)
        let items = [unread, failed, late, quiet, early]
        XCTAssertEqual(AttentionOrder.sorted(items), [early, late, failed, unread])
        XCTAssertEqual(AttentionOrder.next(items, after: quiet.id), early.id)
        XCTAssertEqual(AttentionOrder.next(items, after: early.id), late.id)
        XCTAssertEqual(AttentionOrder.next(items, after: late.id), failed.id)
        XCTAssertEqual(AttentionOrder.next(items, after: unread.id), early.id)
        XCTAssertNil(AttentionOrder.next([quiet], after: nil))
    }

    // MARK: - What an agent asks Tako itself

    /// A question may name its answers; which one is a yes stays the same.
    @MainActor
    func testAQuestionCanNameItsAnswers() throws {
        var answers: [Bool] = []
        for press in [true, false] {
            let confirmation = AgentConfirmation(title: "Use it?", message: "web", buttons: ("Use My GitHub Sign-In", "Not Now")) { answers.append($0) }
            let buttons = try XCTUnwrap(confirmation.buttons)
            XCTAssertEqual([buttons.allow.title, buttons.deny.title], ["Use My GitHub Sign-In", "Not Now"])
            XCTAssertEqual([buttons.allow.keyEquivalent, buttons.deny.keyEquivalent], ["", ""], "no key means yes")
            (press ? buttons.allow : buttons.deny).performClick(nil)
        }
        XCTAssertEqual(answers, [true, false])
    }

    func testAnAgentsConfirmationTakesNeitherTheKeyboardNorReturn() throws {
        var answer: Bool?
        let confirmation = AgentConfirmation(title: "Start a server?", message: "pnpm dev") { answer = $0 }
        confirmation.show(over: nil)
        let buttons = try XCTUnwrap(confirmation.buttons)
        XCTAssertEqual(buttons.allow.keyEquivalent, "")
        XCTAssertEqual(buttons.deny.keyEquivalent, "")
        XCTAssertNil(confirmation.panel.defaultButtonCell)
        XCTAssertFalse(confirmation.panel.isKeyWindow)
        XCTAssertNil(answer)
        buttons.allow.performClick(nil)
        XCTAssertEqual(answer, true)
        XCTAssertFalse(confirmation.panel.isVisible)
    }

    func testConfirmationsWaitTheirTurn() throws {
        let queue = AgentConfirmations(notifier: AttentionNotifier(sink: RecordingNotificationSink())) { nil }
        var answers: [String] = [], now: TimeInterval = 100
        queue.clock = { now }
        _ = queue.ask("First?", "a") { answers.append("first \($0)") }
        _ = queue.ask("Second?", "b") { answers.append("second \($0)") }
        XCTAssertFalse(queue.waiting[1].panel.isVisible)
        try XCTUnwrap(queue.waiting.first?.buttons).deny.performClick(nil)
        XCTAssertEqual(answers, ["first false"])
        XCTAssertEqual(queue.waiting.map(\.title), ["Second?"])
        XCTAssertEqual(queue.waiting.first?.panel.isVisible, true)
        now += 1
        try XCTUnwrap(queue.waiting.first?.buttons).allow.performClick(nil)
        XCTAssertEqual(answers, ["first false", "second true"])
    }

    /// A press under way when an agent takes its question back must not allow the one that follows.
    func testAllowIsIgnoredForAMomentWhenAQuestionTakesAnothersPlace() throws {
        let queue = AgentConfirmations(notifier: AttentionNotifier(sink: RecordingNotificationSink())) { nil }
        var answers: [String] = [], now: TimeInterval = 100
        queue.clock = { now }
        let takeBack = queue.ask("First?", "a") { answers.append("first \($0)") }
        _ = queue.ask("Second?", "b") { answers.append("second \($0)") }
        _ = queue.ask("Third?", "c") { answers.append("third \($0)") }
        takeBack()
        now += 0.2
        try XCTUnwrap(queue.waiting.first?.buttons).allow.performClick(nil)
        XCTAssertEqual(answers, ["first false"], "too soon to be meant for the second")
        now += 0.4
        try XCTUnwrap(queue.waiting.first?.buttons).allow.performClick(nil)
        try XCTUnwrap(queue.waiting.first?.buttons).deny.performClick(nil)
        XCTAssertEqual(answers, ["first false", "second true", "third false"], "a no counts at once")

        now += 0.1
        _ = queue.ask("Asked again?", "d") { answers.append("again \($0)") }
        try XCTUnwrap(queue.waiting.first?.buttons).allow.performClick(nil)
        XCTAssertEqual(answers.count, 3, "it came up right where the last one was")
        now += 0.6
        try XCTUnwrap(queue.waiting.first?.buttons).allow.performClick(nil)
        XCTAssertEqual(answers.last, "again true")
    }

    // MARK: - Fixtures

    private func request(_ posted: UNNotificationRequest?) -> UUID? {
        (posted?.content.userInfo["request"] as? String).flatMap(UUID.init(uuidString:))
    }

    private func notifying() -> (SessionStore, TerminalSession, RecordingNotificationSink) {
        let (store, api) = fixture()
        let sink = store.notifier.sink as! RecordingNotificationSink
        return (store, api, sink)
    }

    private func fixture() -> (SessionStore, TerminalSession) {
        let api = agent("api")
        let store = SessionStore(previewSessions: [api], previewLayout: .focus)
        api.store = store
        return (store, api)
    }

    private func agent(_ label: String) -> TerminalSession {
        let session = TerminalSession(spec: LaunchSpec(label: label, kind: .claude, cwd: "/tmp"), resume: false)
        addTeardownBlock { @MainActor in session.terminate() }
        session.apply(.processStarted, source: "test", force: .working)
        return session
    }

    private func press(_ store: SessionStore, _ session: TerminalSession, _ answer: PromptAnswer, _ now: Date) -> AnswerPress? {
        try? store.pressAnswer(session, answer, now: now).get()
    }

    private func bash(_ command: String) -> String { payload("Bash", ["command": command]) }

    private func payload(_ tool: String, _ input: [String: Any]) -> String {
        let payload: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": tool, "tool_input": input]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), as: UTF8.self)
    }

    private func wait(until done: @escaping @MainActor () -> Bool) {
        let deadline = Date().addingTimeInterval(4)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
}
