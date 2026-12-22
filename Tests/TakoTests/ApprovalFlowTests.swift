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
        store.setPhoneMode(true)
        let payload: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": "Edit",
                                      "tool_input": ["file_path": "/tmp/a.swift", "also_changes": ["/tmp/b.swift", "/etc/hosts"]]]
        store.registerApproval(for: api, source: "codex-app-server", payload: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)) { _ in }
        XCTAssertTrue(api.hasHookApproval, "one file outside the workspace holds the whole change")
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
        var answers: [String] = []
        queue.ask("First?", "a") { answers.append("first \($0)") }
        queue.ask("Second?", "b") { answers.append("second \($0)") }
        XCTAssertFalse(queue.waiting[1].panel.isVisible)
        try XCTUnwrap(queue.waiting.first?.buttons).deny.performClick(nil)
        XCTAssertEqual(answers, ["first false"])
        XCTAssertEqual(queue.waiting.map(\.title), ["Second?"])
        XCTAssertEqual(queue.waiting.first?.panel.isVisible, true)
        try XCTUnwrap(queue.waiting.first?.buttons).allow.performClick(nil)
        XCTAssertEqual(answers, ["first false", "second true"])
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
        let api = TerminalSession(spec: LaunchSpec(label: "api", kind: .claude, cwd: "/tmp"), resume: false)
        addTeardownBlock { @MainActor in api.terminate() }
        api.apply(.processStarted, source: "test", force: .working)
        let store = SessionStore(previewSessions: [api], previewLayout: .focus)
        api.store = store
        return (store, api)
    }

    private func bash(_ command: String) -> String {
        let payload: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": command]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), as: UTF8.self)
    }

    private func wait(until done: @escaping @MainActor () -> Bool) {
        let deadline = Date().addingTimeInterval(4)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
}
