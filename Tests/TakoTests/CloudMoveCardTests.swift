import AppKit
import XCTest
@testable import Tako

/// What the card of a moving agent keeps: its messages, and after a crash its place.
@MainActor
final class CloudMoveCardTests: XCTestCase {
    func testMessagesWaitForTheMoveAndTheNoticeGoesFirst() async throws {
        let fixture = MessagingFixture([("alpha", .idle), ("bravo", .idle)])
        let alpha = fixture["alpha"], surface = fixture.surface("alpha")
        alpha.cloudMove = CloudMoveProgress(text: "Sending", holdsKeys: true)
        XCTAssertFalse(alpha.atRest)
        let answer = fixture.send("the build is green", to: "alpha", from: fixture["bravo"])
        XCTAssertEqual(answer.text?.contains("NOT delivered yet"), true, "\(answer.text ?? answer.error ?? "")")
        alpha.typeAsUser("mine", submit: true)
        alpha.retryPendingMessages()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(surface.typed, [], "nothing reaches the copy that is about to end")
        XCTAssertEqual(alpha.pendingMessages.count, 2)

        alpha.restoreQueue([AgentMessage(text: "Tako moved you", from: nil)])
        alpha.endCloudMove()
        try await eventually("the notice is typed") { surface.typed.first?.contains("Tako moved you") == true }
        XCTAssertTrue(alpha.pendingMessages.contains { $0.contains("the build is green") })
        XCTAssertTrue(alpha.pendingMessages.contains { $0.contains("mine") })
    }

    /// A paste used to go into the copy that was about to end, and was gone with it.
    func testPastedTextWaitsForTheMoveToo() async throws {
        let fixture = MessagingFixture([("alpha", .idle)])
        let alpha = fixture["alpha"], surface = fixture.surface("alpha")
        XCTAssertFalse(alpha.surfaceTakesText("before"), "without a move it goes to the agent")
        alpha.cloudMove = CloudMoveProgress(text: "Moving once this turn ends")
        XCTAssertFalse(alpha.surfaceTakesText("still here"), "and until it is packed")
        alpha.cloudMove = CloudMoveProgress(text: "Sending", holdsKeys: true)
        XCTAssertTrue(alpha.surfaceTakesText("two\nlines"))
        XCTAssertEqual(alpha.cloudMove?.line, "Sending. What you typed goes in after the move")
        XCTAssertTrue(alpha.surfaceTakesText(nil), "a picture is refused, not sent to the old copy")
        SessionMover(alpha, in: fixture.store).show("Starting it on the box", holdsKeys: true)
        XCTAssertEqual(alpha.cloudMove?.keepsText, true, "the next step still says so")
        XCTAssertEqual(surface.typed, [])
        alpha.endCloudMove()
        try await eventually("it is in the prompt, not submitted") { surface.typed == ["two\nlines"] }
        XCTAssertEqual(surface.returns, 0)
    }

    /// It used to be let go of 400 ms before it was typed.
    func testWhatWasTypedIsKeptUntilItIsInThePrompt() async throws {
        let fixture = MessagingFixture([("alpha", .idle)])
        let alpha = fixture["alpha"], surface = fixture.surface("alpha")
        alpha.cloudMove = CloudMoveProgress(text: "Sending", holdsKeys: true)
        XCTAssertTrue(alpha.surfaceTakesText("mine"))
        alpha.endCloudMove()
        // Its box is out of reach just then.
        alpha.spec.cloud = true
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(surface.typed, [])
        XCTAssertTrue(alpha.inputIsEmpty, "nothing is in the prompt, so messages needn't wait for it")
        alpha.spec.cloud = nil
        alpha.retryPendingMessages()
        try await eventually("it is typed once the box answers") { surface.typed == ["mine"] }
        alpha.retryPendingMessages()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(surface.typed, ["mine"], "and only once")
    }

    func testWhatWasTypedOutlivesARestart() async throws {
        let alpha = MessagingFixture([("alpha", .idle)])["alpha"]
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        alpha.cloudMove = CloudMoveProgress(text: "Sending", holdsKeys: true)
        XCTAssertTrue(alpha.surfaceTakesText("mine"))
        let old = try XCTUnwrap(alpha.surface as? FakeSurface)
        alpha.endCloudMove()
        alpha.restart()
        let new = try XCTUnwrap(alpha.surface as? FakeSurface)
        alpha.apply(.processStarted, source: "test", force: .idle)
        try await eventually("it is typed in the new terminal") { new.typed.contains("mine") }
        XCTAssertEqual(old.typed, [])
    }

    /// Tako crashes in the middle of a move: the next run types it, and only then lets go of it.
    func testWhatWasTypedOutlivesACrash() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let spec = LaunchSpec(label: "alpha", kind: .claude, cwd: folder.path), file = folder.appendingPathComponent("typed/\(spec.id.uuidString).txt")
        try SavedListFile.encode([spec], unreadable: [], pretty: true).write(to: folder.appendingPathComponent("sessions.json"))
        SessionLaunchPreparation.loadConfig = { _ in nil }
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer {
            SessionLaunchPreparation.loadConfig = { ProjectConfig.load(for: $0) }
            TerminalSessionFactory.surfaceOverride = nil
        }
        func run() async throws -> (SessionStore, TerminalSession) {
            let store = SessionStore(savedIn: folder)
            store.loadSavedState()
            await store.restoreSessions()
            return (store, try XCTUnwrap(store.sessions.first))
        }
        let (first, alpha) = try await run()
        alpha.cloudMove = CloudMoveProgress(text: "Sending", holdsKeys: true)
        XCTAssertTrue(alpha.surfaceTakesText("mi"))
        XCTAssertTrue(alpha.surfaceTakesText("ne"))
        SessionStore.persistQueue.sync {}
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "mine")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        // The first run just ends here, without a word.
        let (second, again) = try await run(), surface = try XCTUnwrap(again.surface as? FakeSurface)
        XCTAssertFalse(again === alpha)
        XCTAssertFalse(surface.typed.contains("mine"), "not into a shell that starts Claude")
        again.apply(.processStarted, source: "test", force: .idle)
        again.retryPendingMessages()
        try await eventually("it is in the prompt") { surface.typed.contains("mine") }
        SessionStore.persistQueue.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual([first, second].map(\.sessions.count), [1, 1])
    }

    /// Pasted text in the prompt is a draft: a move that starts now would lose it.
    func testAMoveWaitsForPastedText() throws {
        let fixture = MessagingFixture([("alpha", .idle)])
        let alpha = fixture["alpha"], mover = SessionMover(alpha, in: fixture.store)
        XCTAssertTrue(try mover.isResting())
        alpha.surface.sendText("pasted")
        alpha.surfaceUserEdited(clearsDraft: false)
        XCTAssertFalse(try mover.isResting())
    }

    /// Claude reads the clipboard by itself at Control-V, so its prompt is blank for a moment longer.
    func testAPastedPictureIsADraftBeforeItShows() throws {
        let fixture = MessagingFixture([("alpha", .idle), ("bravo", .idle)])
        let alpha = fixture["alpha"], mover = SessionMover(alpha, in: fixture.store)
        alpha.surfaceUserPastedPicture()
        XCTAssertFalse(try mover.isResting(), "a move would lose it")
        _ = fixture.send("the build is green", to: "alpha", from: fixture["bravo"])
        XCTAssertEqual(fixture.surface("alpha").typed, [], "a message would join it")
        alpha.surfaceUserEdited(clearsDraft: true)
        XCTAssertTrue(alpha.inputIsEmpty)
    }

    func testAPictureOnTheClipboardIsTold() {
        let board = NSPasteboard(name: NSPasteboard.Name("tako-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("text", forType: .string)
        XCTAssertFalse(board.holdsPicture)
        board.clearContents()
        board.setData(Data([0]), forType: .png)
        XCTAssertTrue(board.holdsPicture)
    }

    /// The turn took longer than the yes holds, and nobody is at the Mac to give another.
    func testAYesThatIsTooOldIsntTakenForOneInPhoneMode() async throws {
        let fixture = MessagingFixture([("alpha", .idle)]), alpha = fixture["alpha"]
        alpha.spec.cloud = true
        fixture.store.setPhoneMode(true)
        let project = CloudProject(root: NSTemporaryDirectory(), name: "p")
        let old = SessionMover(alpha, in: fixture.store, yes: MoveYes(cost: nil, at: .distantPast, placed: .distantPast))
        do {
            _ = try await old.settle(project)
            XCTFail("it goes on")
        } catch { XCTAssertTrue("\(error)".contains("10 minutes ago, and in Phone Mode"), "\(error)") }
        let without = try await SessionMover(alpha, in: fixture.store).settle(project)
        XCTAssertEqual(without, MoveSettled(project: project), "nothing was agreed to, so only a box that runs is used")
    }

    private func makeSumi() -> (store: SessionStore, sumi: TerminalSession, surface: FakeSurface) {
        let surface = FakeSurface()
        TerminalSessionFactory.surfaceOverride = { _ in surface }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        var spec = LaunchSpec(label: "sumi", kind: .claude, cwd: "/workspace")
        spec.sumi = true
        let sumi = TerminalSession(spec: spec, resume: false), store = SessionStore(previewSessions: [sumi], previewLayout: .grid)
        sumi.store = store
        sumi.apply(.processStarted, source: "test", force: .idle)
        return (store, sumi, surface)
    }

    /// Such a Return counted as the user's own words, and so as a yes to what Sumi had asked.
    func testAnEmptyReturnInSumisPaneIsNoConsent() {
        // The last ones are a suggestion, drawn like typed text, and a menu of the CLI's.
        for screen in [nil, "────\n❯ Try \"fix the build\"\n────", "────\n❯ yes, push it\n────", "Pick one\n❯ 1. Yes\n  2. No"] as [String?] {
            let (store, sumi, surface) = makeSumi()
            surface.screen = screen
            sumi.surfaceUserSubmitted()
            XCTAssertNil(store.sumiBrain.userWords.last, "nothing was touched")
            // An arrow key, or a middle click that the program took.
            sumi.surfaceUserEdited(clearsDraft: false)
            sumi.surfaceUserSubmitted()
            XCTAssertNil(store.sumiBrain.userWords.last, "the prompt is as empty as before")
        }
        // A number typed at the menu went to the menu.
        let (menu, picking, screen) = makeSumi()
        screen.screen = "Pick one\n❯ 1. Yes\n  2. No"
        put("1", in: picking)
        screen.screen = "────\n❯ yes, push it\n────"
        picking.surfaceUserSubmitted()
        XCTAssertNil(menu.sumiBrain.userWords.last)

        let (store, sumi, _) = makeSumi()
        sumi.surface.sendText("yes, do it")
        put("yes, do it", in: sumi)
        sumi.surfaceUserSubmitted()
        XCTAssertNotNil(store.sumiBrain.userWords.last)
        sumi.surface.sendText("more")
        sumi.surfaceUserEdited(clearsDraft: false)
        store.sumiBrain.userWords = UserWords()
        sumi.surfaceUserSubmitted()
        XCTAssertNil(store.sumiBrain.userWords.last, "words count for one Return")
    }

    private func put(_ text: String, in session: TerminalSession) {
        session.surfaceUserPut(.put(text))
        session.surfaceUserEdited(clearsDraft: false)
    }

    /// Return on Claude's own suggestion sends that, and the hook reports it like a typed prompt.
    func testASuggestionSentWithReturnIsNoConsentEither() async throws {
        let (store, sumi, surface) = makeSumi()
        surface.screen = "────\n❯ yes, push it\n────"
        sumi.surfaceUserEdited(clearsDraft: false)
        sumi.surfaceUserSubmitted()
        store.handleHook(source: "claude", session: sumi, payload: #"{"hook_event_name":"UserPromptSubmit","prompt":"yes, push it"}"#, sentAt: nil)
        try await eventually("the hook is heard") { sumi.summary?.contains("push it") == true }
        XCTAssertNil(store.sumiConsent.userSpokeAt)
        XCTAssertFalse(sumi.turnFromUser)
        // From the phone, with no key pressed here.
        store.handleHook(source: "claude", session: sumi, payload: #"{"hook_event_name":"UserPromptSubmit","prompt":"yes"}"#, sentAt: nil)
        try await eventually("that is the user") { store.sumiConsent.userSpokeAt != nil }
        XCTAssertTrue(sumi.turnFromUser)
    }

    func testOnlyTheMoveStartsItsTerminalAgain() {
        let fixture = MessagingFixture([("alpha", .idle)])
        let alpha = fixture["alpha"], surface = alpha.surface
        alpha.cloudMove = CloudMoveProgress(text: "Sending")
        alpha.restart()
        XCTAssertTrue(alpha.surface === surface)
    }

    /// Its card said "working" for good after a move, for what it had been asked before, and
    /// everything queued waited with it.
    func testAMovedAgentIsAtRestWhateverItWasAskedBefore() {
        let alpha = MessagingFixture([("alpha", .idle)])["alpha"]
        alpha.record(.prompt, "fix the build")
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        XCTAssertEqual(alpha.stateOnceUp, .working, "one started with a task is at it")
        alpha.cloudMove = CloudMoveProgress(text: "Moving", holdsPane: false)
        alpha.restart()
        XCTAssertEqual(alpha.stateOnceUp, .idle)
        alpha.cloudMove = nil
        alpha.restart()
        XCTAssertEqual(alpha.stateOnceUp, .working, "only the start that the move made")
    }

    func testWhichAgentsCanMove() {
        let fixture = MessagingFixture([("alpha", .idle)]), alpha = fixture["alpha"]
        alpha.spec.agentSessionId = "11111111-2222-3333-4444-555555555555"
        XCTAssertTrue(SessionStore.mayMoveNow(alpha))
        alpha.apply(.processStarted, source: "test", force: .needsInput("Allow Bash?"))
        XCTAssertFalse(SessionStore.mayMoveNow(alpha), "it waits for an answer")
        let codex = MessagingFixture([("bravo", .idle)], kind: .codex)["bravo"]
        codex.spec.agentSessionId = "11111111-2222-3333-4444-555555555555"
        XCTAssertFalse(SessionStore.canMoveBetweenMachines(codex))
        var spec = alpha.spec
        spec.id = UUID()
        spec.chromeHelperFor = alpha.id
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        XCTAssertFalse(SessionStore.canMoveBetweenMachines(TerminalSession(spec: spec, resume: false)), "it is there for this Mac's Chrome")
    }

    /// Tako stopped before or after the move counted: the agent comes back in one place.
    func testACutOffMoveIsSettledBeforeAnythingStarts() async throws {
        for step in MoveRecord.Step.allCases {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var old = LaunchSpec(label: "alpha", kind: .claude, cwd: folder.path)
            old.agentSessionId = "11111111-2222-3333-4444-555555555555"
            try SavedListFile.encode([old], unreadable: [], pretty: true).write(to: folder.appendingPathComponent("sessions.json"))
            let new = CloudMove.onBox(old, project: CloudProject(root: folder.path, name: "p"), branch: "main", taken: [])
            let journal = MoveJournal(directory: folder.appendingPathComponent("cloud"))
            try journal.write(MoveRecord(session: old.id, direction: .toBox, step: step, old: old, new: new, projectRoot: folder.path, projectName: "p", notice: "Tako moved you"))

            let store = SessionStore(savedIn: folder)
            store.loadSavedState()
            XCTAssertEqual(store.restoration.waiting[old.id]?.isCloud ?? false, step == .switched, "\(step)")
            XCTAssertEqual(store.movesCutOff.count, 1)
            guard step == .switched else { continue }
            store.finishMovesCutOff()
            XCTAssertEqual(store.messagesHeld.map(\.message.text), ["Tako moved you"])
            try await eventually("the record is gone") { journal.unfinished().records.isEmpty }
            let saved = SavedListFile.read(folder.appendingPathComponent("sessions.json"), as: LaunchSpec.self).entries
            XCTAssertEqual(saved.first?.isCloud, true, "and only once that is saved")
        }
    }

    /// A list this build can't read says nothing of the agent, so the record of its move must outlive
    /// this run: without it a readable list would later bring back the copy that has ended.
    func testTheRecordOfAnAgentThatCouldntBeReadStays() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var old = LaunchSpec(label: "alpha", kind: .claude, cwd: folder.path)
        old.agentSessionId = "11111111-2222-3333-4444-555555555555"
        let new = CloudMove.onBox(old, project: CloudProject(root: folder.path, name: "p"), branch: "main", taken: [])
        let journal = MoveJournal(directory: folder.appendingPathComponent("cloud"))
        let record = MoveRecord(session: old.id, direction: .toBox, step: .switched, old: old, new: new, projectRoot: folder.path, projectName: "p", notice: "Tako moved you")
        try journal.write(record)
        try Data(#"[{"kind":"from-the-future"}]"#.utf8).write(to: folder.appendingPathComponent("sessions.json"))

        let store = SessionStore(savedIn: folder)
        store.loadSavedState()
        XCTAssertTrue(store.restoration.hidesSessions)
        store.finishMovesCutOff()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(journal.unfinished().records, [record])
    }
}
