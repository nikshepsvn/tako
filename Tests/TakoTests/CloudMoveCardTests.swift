import AppKit
import XCTest
@testable import Tako

/// What the card of a moving agent keeps: its messages, and after a crash its place.
@MainActor
final class CloudMoveCardTests: XCTestCase {
    func testCloudLoginTargetsOneAccountAndUsesOnlyInteractiveCommands() throws {
        let shell = BoxShell(configPath: "/tmp/config", socketPath: "/tmp/socket", aliases: ["primary", "fallback"])
        for kind in [SessionKind.claude, .codex, .agy] {
            let spec = try MoveLogin(box: "box", kind: kind, account: "work").pane(shell)
            let command = try XCTUnwrap(AgentIntegration.surfaceLaunch(for: spec).environment["TAKO_CLOUD_LOGIN"])
            let restored = try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(spec))
            XCTAssertNil(AgentIntegration.initialInput(for: restored, resume: true))
            let input = try XCTUnwrap(AgentIntegration.initialInput(for: spec, resume: false))
            XCTAssertTrue(input.utf8.count < 256, "A long command can be truncated before the shell is ready")
            XCTAssertTrue(command.contains("Retry Move"))
            XCTAssertTrue(command.contains("fallback"))
            XCTAssertFalse(command.contains("TOKEN"))
            if kind != .agy { XCTAssertTrue(command.contains("-box/work")) }
            XCTAssertFalse(command.contains("\n"))
            XCTAssertThrowsError(try MoveLogin(box: "box", kind: kind, account: "../other").pane(shell))
        }
    }

    func testLoginFallsBackOnlyForTransportFailureAndReusesTheBoxLogin() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root.appendingPathComponent(".tako/bin"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func executable(_ name: String, _ script: String) throws {
            let file = root.appendingPathComponent(name)
            try ("#!/bin/sh\n" + script).write(to: file, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        try executable("ssh", #"""
        while [ "$#" -gt 2 ]; do shift; done
        echo "$1" >> "$HOME/routes"
        [ "$1" = primary ] && exit 255
        exec /bin/sh -c "$2"
        """#)
        try executable("flock", "exit 0")
        let shell = BoxShell(configPath: "test", socketPath: "socket", aliases: ["primary", "fallback"], ssh: root.appendingPathComponent("ssh").path)
        for kind in [SessionKind.claude, .codex, .agy] {
            try executable(".tako/bin/" + kind.rawValue, #"""
            case "$*" in
              *status*) test -e "$0.done";;
              *) echo login >> "$HOME/logins"; touch "$0.done";;
            esac
            """#)
            let spec = try MoveLogin(box: "box", kind: kind, account: "work").pane(shell)
            let command = try XCTUnwrap(AgentIntegration.initialInput(for: spec, resume: false))
            let script = try XCTUnwrap(AgentIntegration.surfaceLaunch(for: spec).environment["TAKO_CLOUD_LOGIN"])
                .replacingOccurrences(of: "/dev/shm", with: root.path)
            for _ in 0..<2 {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/zsh")
                task.arguments = ["-f", "-c", command]
                task.environment = ["TAKO_CLOUD_LOGIN": script, "HOME": root.path, "PATH": root.path + ":/usr/bin:/bin", "TERM": "xterm"]
                let pipe = Pipe()
                task.standardInput = FileHandle.nullDevice
                task.standardOutput = pipe
                try task.run()
                let reply = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                XCTAssertTrue(String(decoding: reply, as: UTF8.self).contains("Signed in."))
            }
        }
        let logins = try String(contentsOf: root.appendingPathComponent("logins"), encoding: .utf8)
        XCTAssertEqual(logins, String(repeating: "login\n", count: 3))
        let routes = try String(contentsOf: root.appendingPathComponent("routes"), encoding: .utf8)
        XCTAssertEqual(routes, String(repeating: "primary\nfallback\n", count: 6))
    }

    func testOnlyThisProvidersSignInPageOpens() {
        let marker = BoxSignIn.loginMarker + "\n"
        let providers: [(SessionKind, String)] = [
            (.claude, "https://claude.ai/oauth/authorize?state=test"),
            (.codex, "https://auth.openai.com/codex/device\nEnter this one-time code\nABCD-EF123"),
            (.agy, "https://accounts.google.com/o/oauth2/auth?client_id=test")
        ]
        for (kind, link) in providers {
            let login = MoveLogin(box: "test", kind: kind, account: "default")
            XCTAssertNotNil(login.page(in: marker + link))
            XCTAssertNil(login.page(in: link))
            XCTAssertNil(login.page(in: marker + "https://docs.google.com/o/oauth2/auth"))
            for (other, wrong) in providers where kind != other { XCTAssertNil(login.page(in: marker + wrong)) }
        }
    }

    func testLoginCompletionOnlyUpdatesTheOriginalRow() {
        let fixture = MessagingFixture([("alpha", .idle), ("bravo", .idle)])
        let source = fixture["alpha"], pane = fixture["bravo"]
        let login = MoveLogin(box: "test", kind: .claude, account: "default")
        source.cloudMoveIssue = CloudMoveIssue(message: "Waiting", login: login, loginPane: pane.id)
        pane.spec.cloudLoginScript = "test"
        pane.surfaceTitleChanged("tako-login-\(UUID().uuidString)-ok")
        XCTAssertEqual(source.cloudMoveIssue?.signedIn, false)
        pane.surfaceTitleChanged("tako-login-\(pane.id.uuidString)-ok")
        XCTAssertEqual(TileHeaderSnapshot(session: source).moveIssue?.signedIn, true)
        XCTAssertNil(source.cloudMoveIssue?.loginPane)
        XCTAssertFalse(source.spec.isCloud)
        pane.surfaceTitleChanged("tako-login-\(pane.id.uuidString)-failed")
        XCTAssertEqual(source.cloudMoveIssue?.signedIn, true)
    }

    func testCloudBadgeTracksPreparationTransferAndReturn() {
        let fixture = MessagingFixture([("alpha", .idle), ("bravo", .idle)])
        let session = fixture["alpha"]
        XCTAssertNil(session.cloudBadge)
        session.cloudMoveTarget = .toBox
        XCTAssertEqual(session.cloudBadge, .toCloud)
        XCTAssertNotNil(session.cloudMoveStep)
        XCTAssertNil(fixture["bravo"].cloudBadge)
        session.cloudMoveTarget = nil
        XCTAssertNil(session.cloudBadge)
        session.cloudMoveTarget = .toBox
        session.cloudMove = CloudMoveProgress(text: "Sending work")
        session.spec.cloud = true
        let sending = TileHeaderSnapshot(session: session)
        XCTAssertEqual(sending.cloudBadge, .toCloud)
        XCTAssertEqual(sending.summary, "Sending work")
        session.endCloudMove()
        XCTAssertEqual(session.cloudBadge, .cloud)
        XCTAssertNil(session.cloudMoveStep)
        session.cloudMoveTarget = .toMac
        XCTAssertEqual(session.cloudBadge, .toMac)
        session.endCloudMove()
        XCTAssertEqual(session.cloudBadge, .cloud, "failed return keeps the cloud badge")
        session.cloudMoveTarget = .toMac
        session.spec.cloud = false
        session.endCloudMove()
        XCTAssertNil(TileHeaderSnapshot(session: session).cloudBadge)
    }

    func testTerminalMenuIncludesCloudMoveBeforeOpeningSettings() throws {
        let previous = NSApp.windowsMenu
        defer { NSApp.windowsMenu = previous }
        let delegate = AppDelegate()
        let menu = MainMenu.build(target: delegate)
        let terminal = try XCTUnwrap(menu.items.compactMap(\.submenu).first { $0.title == "Terminal" })
        let item = try XCTUnwrap(terminal.item(withTitle: "Move to Cloud…"))
        XCTAssertTrue(item.target === delegate)
        XCTAssertEqual(item.action, #selector(AppDelegate.moveSelectedToCloud(_:)))
        XCTAssertFalse(delegate.validateMenuItem(item), "no agent is selected")
        let back = try XCTUnwrap(terminal.item(withTitle: "Move to This Mac…"))
        XCTAssertEqual(back.action, #selector(AppDelegate.moveSelectedToMac(_:)))
        XCTAssertFalse(delegate.validateMenuItem(back))
    }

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
        XCTAssertFalse(SessionStore.canOfferMove(alpha, toCloud: true, connected: false))
        XCTAssertFalse(SessionStore.canOfferMove(alpha, toCloud: false, connected: false))
        XCTAssertTrue(SessionStore.canOfferMove(alpha, toCloud: true, connected: true))
        XCTAssertFalse(SessionStore.canOfferMove(alpha, toCloud: false, connected: true))
        alpha.apply(.processStarted, source: "test", force: .needsInput("Allow Bash?"))
        XCTAssertFalse(SessionStore.mayMoveNow(alpha), "it waits for an answer")
        let codex = MessagingFixture([("bravo", .idle)], kind: .codex)["bravo"]
        codex.spec.agentSessionId = "11111111-2222-3333-4444-555555555555"
        XCTAssertTrue(SessionStore.canMoveBetweenMachines(codex))
        let agy = MessagingFixture([("charlie", .idle)], kind: .agy)["charlie"]
        agy.spec.agentSessionId = codex.spec.agentSessionId
        XCTAssertTrue(SessionStore.canMoveBetweenMachines(agy))
        for session in [codex, agy] {
            session.spec.cloud = true
            XCTAssertTrue(SessionStore.canMoveBetweenMachines(session))
            session.spec.agentSessionId = nil
            XCTAssertFalse(SessionStore.canMoveBetweenMachines(session))
            session.spec.cloud = false
            XCTAssertFalse(SessionStore.canMoveBetweenMachines(session))
        }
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
