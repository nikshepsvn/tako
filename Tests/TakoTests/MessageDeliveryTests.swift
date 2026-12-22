import XCTest
@testable import Tako

/// Every message ends once, where it was meant to go, and its sender knows.
@MainActor
final class MessageDeliveryTests: XCTestCase {
    override func tearDown() {
        SessionStore.channelsEnabledOverride = nil
        super.tearDown()
    }

    // MARK: - Return is pressed only on the screen it was meant for

    func testADialogOpeningAfterThePasteIsNeverAnsweredAndTheMessageGoesInLater() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        XCTAssertEqual(f.surface("api").typed.count, 1)
        let text = f.surface("api").unsent
        f.surface("api").screen = FakeSurface.dialog

        try await eventually("the sender hears it is held") { answer.response != nil }
        XCTAssertTrue(answer.text?.contains("NOT delivered yet; a prompt opened in @api") == true, answer.text ?? answer.error ?? "")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.surface("api").returns, 0, "Return would have approved rm -rf build")

        f.surface("api").screen = nil
        XCTAssertEqual(f.surface("api").unsent, text)
        try await eventually("the message goes in") { f.surface("api").returns == 1 }
        XCTAssertEqual(f.surface("api").typed.count, 1, "not typed a second time")
        let receipts = f.store.messageReceipts.pending[f["web"].id] ?? []
        XCTAssertEqual(receipts.count, 1)
        XCTAssertTrue(receipts.first?.contains("reached @api") == true, "\(receipts)")
    }

    func testAMessageTheDialogSwallowedIsTypedAgain() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        _ = f.send("rebase please", to: "api", from: f["web"])
        f.surface("api").screen = FakeSurface.dialog
        try await Task.sleep(for: .milliseconds(400))
        f.surface("api").unsent = ""
        f.surface("api").screen = nil
        try await eventually("typed again and submitted") { f.surface("api").returns == 1 }
        XCTAssertEqual(f.surface("api").typed.count, 2)
        XCTAssertTrue(f["api"].queue.isEmpty)
    }

    func testTheUsersHalfWrittenWordsAreNotSent() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        f["api"].surfaceUserEdited(clearsDraft: false)
        try await eventually("held") { answer.response != nil }
        XCTAssertTrue(answer.text?.contains("the user is typing") == true, answer.text ?? "")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.surface("api").returns, 0)
        f["api"].surfaceUserSubmitted()
        XCTAssertFalse(f["api"].submitInFlight, "it went with the user's own Return")
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .delivered)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(f.surface("api").returns, 0, "and Tako adds none of its own")
    }

    func testAPromptTheUserClearsAtOnceStillAnswersTheSender() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        f.surface("api").unsent = ""
        f["api"].surfaceUserEdited(clearsDraft: true)
        try await eventually("answered") { answer.response != nil }
        XCTAssertTrue(answer.text?.contains("NOT delivered yet; it was cleared from @api's prompt") == true, answer.text ?? "")
        try await eventually("typed again and submitted") { f.surface("api").returns == 1 }
        XCTAssertEqual(f.surface("api").typed.count, 2)
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("reached @api") == true)
    }

    func testAnUndisturbedMessageIsDeliveredOnceReturnIsPressed() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        XCTAssertNil(answer.response, "not before Return")
        try await eventually("answered") { answer.response != nil }
        XCTAssertEqual(answer.text, "delivered to @api")
        XCTAssertEqual(f.surface("api").returns, 1)
        f.hook("UserPromptSubmit", f["api"], ["prompt": f.surface("api").typed[0]])
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .seen)
    }

    func testAMessageHeldBackByADialogMidTurnGoesInWhenItClears() async throws {
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("web", .working)])
        _ = f.send("the port changed", to: "api", from: f["web"])
        XCTAssertEqual(f["api"].queue.count, 1)
        f["api"].apply(.processStarted, source: "test", force: .working)
        try await eventually("steers the turn it was for") { f.surface("api").returns == 1 }
        XCTAssertTrue(f["api"].queue.isEmpty)
    }

    // MARK: - Messages follow the terminal, not its label

    func testReceiptsNeverGoToATerminalThatTookTheSendersLabel() {
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("web", .working), ("other", .needsInput("busy"))])
        _ = f.send("rebase please", to: "api", from: f["web"])
        let web = f["web"], other = f["other"]
        f.store.close(web)
        f.store.rename(other, to: "web")
        XCTAssertEqual(other.label, "web")
        f.store.messagesDropped(from: f["api"], reason: "@api was closed")
        XCTAssertTrue(f.store.messageReceipts.pending.isEmpty)
        XCTAssertTrue(f.store.sentMessages.entries(for: other.id).isEmpty)
    }

    func testALabelThatPassedToAnotherTerminalIsQuestionedOnce() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working), ("other", .idle)])
        _ = f.send("one", to: "api", from: f["web"])
        let api = f["api"], other = f["other"]
        f.store.close(api)
        f.store.rename(other, to: "api")
        let refused = f.send("two", to: "api", from: f["web"])
        XCTAssertTrue(refused.error?.contains("the terminal you knew as @api has closed") == true, refused.text ?? refused.error ?? "")
        XCTAssertTrue(f.surface("other").typed.isEmpty)
        _ = f.send("two", to: "api", from: f["web"])
        XCTAssertEqual(f.surface("other").typed.count, 1, "said again, it is meant")
    }

    func testAnAgentCantTakeANameAnotherTerminalHadButTheUserCan() {
        let f = MessagingFixture([("api", .idle), ("web", .idle)])
        f.store.rename(f["api"], to: "auth", source: .agent)
        XCTAssertEqual(f.store.rename(f["web"], to: "api", source: .agent), "api-2", "@api still leads to @auth")
        XCTAssertEqual(f.store.rename(f["web"], to: "api", source: .user), "api")
        XCTAssertEqual(f.store.find("api")?.id, f["web"].id)
        XCTAssertFalse(f["api"].spec.previousLabels?.contains("api") == true)
    }

    func testAnUnconfirmedChannelMessageKeepsItsIDAndSenderWhenTyped() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        var handed: ControlResponse?
        f.store.subscribeChannel(f["api"], acks: [], reply: { handed = $0 })
        _ = f.send("rebased", to: "api", from: f["web"])
        let id = try XCTUnwrap(handed?.messageIDs?.first)
        f["api"].apply(.processStarted, source: "test", force: .needsInput("Allow Bash?"))
        f.store.channelConfirmationDue(id)
        XCTAssertEqual(f["api"].queue.map(\.id), [id])
        XCTAssertEqual(f["api"].queue.first?.from?.id, f["web"].id)
        f.store.messagesDropped(from: f["api"], reason: "@api was closed")
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("\(id) to @api was NOT delivered") == true)
    }

    // MARK: - Exits, limits, refusals

    func testTheSenderHearsAtOnceWhenTheTargetExitsAndTheUsersOwnMessageStays() {
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("web", .working)])
        _ = f.send("rebase please", to: "api", from: f["web"])
        _ = f["api"].post("mine", from: nil)
        f["api"].apply(.childExited(0), source: "process")
        XCTAssertEqual(f["api"].queue.map(\.text), ["mine"])
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("NOT delivered (@api exited)") == true)
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .targetGone("@api exited"))
    }

    func testAMessageToAnExitedAgentIsRefusedAndTheCallerKeepsTheText() {
        let f = MessagingFixture([("api", .exited(0)), ("web", .working)])
        XCTAssertEqual(f["api"].sendFollowUp("review comments", now: false)?.accepted, false)
        let answer = f.send("rebase please", to: "api", from: f["web"])
        XCTAssertEqual(answer.error, "not delivered: @api has exited; restart it first")
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testATextOverTheLimitIsRefusedWithItsSizeAndNothingIsCut() {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let long = String(repeating: "a", count: MessageLimit.characters + 1)
        let answer = f.send(long, to: "api", from: f["web"])
        XCTAssertTrue(answer.error?.contains("8001 characters and the limit is 8000. Write it to a file") == true, answer.error ?? "")
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testOneAgentCantFloodAnother() {
        var book = AddressBook()
        let web = UUID(), api = UUID(), now = Date()
        for _ in 0..<AddressBook.perMinute { XCTAssertNil(book.secondsToWait(from: web, to: api, now: now)) }
        XCTAssertEqual(book.secondsToWait(from: web, to: api, now: now.addingTimeInterval(20)), 40)
        XCTAssertNil(book.secondsToWait(from: api, to: web, now: now), "the other way is its own count")
        XCTAssertNil(book.secondsToWait(from: web, to: api, now: now.addingTimeInterval(61)))
    }

    // MARK: - Restarts

    func testQueuedMessagesComeBackAfterARestartAndNothingIsSentTwice() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("chan", .idle), ("web", .working)])
        _ = f.send("still queued", to: "api", from: f["web"])
        f.store.subscribeChannel(f["chan"], acks: [], reply: { _ in })
        _ = f.send("handed over", to: "chan", from: f["web"])
        let data = try JSONEncoder().encode(f.store.messagesInFlight())
        let saved = try JSONDecoder().decode(SavedMessages.self, from: data)
        XCTAssertEqual(saved.items.map(\.handedOver).sorted { !$0 && $1 }, [false, true])

        // The next run: the same sessions, by id, with nothing queued.
        let api = f["api"], id = api.queue[0].id
        _ = api.takeQueue()
        f.store.applyRestored(saved)
        XCTAssertEqual(api.queue.map(\.id), [id])
        XCTAssertEqual(api.queue.first?.from?.id, f["web"].id)
        XCTAssertTrue(f["chan"].queue.isEmpty, "it may have arrived, so it isn't sent again")
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.contains { $0.contains("it may have arrived") } == true)
        XCTAssertGreaterThanOrEqual(AgentMessage.issued, saved.issued)
    }

    func testRestoredMessagesTooOldOrWithoutATerminalEndWithAReceipt() {
        let f = MessagingFixture([("api", .idle), ("web", .needsInput("busy"))])
        let sender = MessageSender(f["web"])
        let old = AgentMessage(text: "old", from: sender, queuedAt: Date().addingTimeInterval(-SessionStore.messageLifetime - 60))
        let lost = AgentMessage(text: "lost", from: sender)
        f.store.applyRestored(SavedMessages(issued: 0, items: [
            .init(target: f["api"].id, targetLabel: "api", message: old, handedOver: false),
            .init(target: UUID(), targetLabel: "gone", message: lost, handedOver: false),
        ]))
        XCTAssertTrue(f["api"].queue.isEmpty)
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("waited over 24 hours") == true)
        XCTAssertTrue(f["web"].pendingMessages.first?.contains("@gone didn't come back when Tako restarted") == true)
    }

    func testCodexWaitsForItsPromptBeforeAQueuedMessageGoesIn() {
        let f = MessagingFixture([("api", .starting)], kind: .codex)
        f["api"].agentProcessSeen = true
        f.surface("api").screen = "Sign in with ChatGPT\n"
        XCTAssertFalse(f["api"].atRest, "a running process alone isn't a prompt")
        f.surface("api").screen = "›  \n"
        XCTAssertTrue(f["api"].atRest)
    }
}
