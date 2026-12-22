import XCTest
@testable import Tako

/// start_server, restart_server and stop_server: the folder they use, the one question they ask,
/// and a reply that says what became of the command.
@MainActor
final class AgentServerToolTests: XCTestCase {
    private var folder = ""

    override func setUpWithError() throws {
        folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("agent-servers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: folder + "/web", withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    private func start(_ command: String = "npm run dev", in cwd: String? = nil) -> ControlRequest {
        var request = ControlRequest(cmd: .new)
        request.kind = "server"
        request.command = command
        request.cwd = cwd
        return request
    }

    func testAnAgentInAWorktreeStartsServersAndIsListedThere() {
        var spec = LaunchSpec(label: "fix", kind: .claude, cwd: "/workspace/atlas")
        spec.worktreeName = "fix"
        let agent = TerminalSession(spec: spec, resume: false)
        let worktree = "/workspace/atlas/.claude/worktrees/fix"
        XCTAssertEqual(ControlHandler.serverFolder(nil, of: agent), worktree)
        XCTAssertEqual(ControlHandler.serverFolder("apps/web", of: agent), worktree + "/apps/web")
        XCTAssertEqual(ControlHandler.serverFolder("/srv/x", of: agent), "/srv/x")
        XCTAssertEqual(agent.info().cwd, worktree, "list_terminals names the folder it works in, not the main checkout")
    }

    func testAMissingFolderIsRefusedBeforeTheUserIsAsked() {
        let fixture = AgentToolFixture(folder: folder)
        var asked = 0
        fixture.store.confirmHandler = { _, _, _ in asked += 1 }
        let error = fixture.reply(to: start(in: "nope"))?.error ?? ""
        XCTAssertTrue(error.hasPrefix("no folder at "), error)
        XCTAssertEqual(asked, 0)
    }

    func testARetryJoinsTheOpenQuestionAndBothHearTheAnswer() {
        let fixture = AgentToolFixture(folder: folder)
        var answers: [(Bool) -> Void] = [], messages: [String] = []
        fixture.store.confirmHandler = { _, message, done in
            messages.append(message)
            answers.append(done)
        }
        let replies = ReplyBox()
        fixture.handler.handle(start(), reply: replies.add)
        fixture.handler.handle(start(), reply: replies.add)
        XCTAssertEqual(answers.count, 1, "the user is asked once")
        XCTAssertTrue(messages[0].contains("agent-servers-"), "and told the folder")
        fixture.handler.handle(start("npm test"), reply: replies.add)
        XCTAssertEqual(answers.count, 2, "another command is another question")
        answers[0](false)
        XCTAssertEqual(replies.all.compactMap(\.error), Array(repeating: "the user declined to start that server", count: 2))
    }

    func testACancelledCallTakesItsQuestionDownAndALateYesStartsNothing() {
        let fixture = AgentToolFixture(folder: folder)
        var answer: ((Bool) -> Void)?, dismissed = 0
        fixture.store.confirmHandler = { [store = fixture.store] _, _, done in
            answer = done
            store.agentTools.dismissQuestion = { dismissed += 1 }
        }
        var request = start()
        request.call = "call-1"
        let replies = ReplyBox()
        fixture.handler.handle(request, reply: replies.add)
        HeldCalls.callerLeft("call-1")
        XCTAssertEqual(dismissed, 1)
        XCTAssertEqual(replies.all.count, 1, "the connection is still answered, so it gets closed")
        answer?(true)
        XCTAssertEqual(fixture.store.sessions.count, 2, "nobody waits for that server any more")
        XCTAssertTrue(fixture.store.agentTools.questions.isEmpty)
    }

    func testAQuestionIsTakenDownAfterItsLimit() {
        let fixture = AgentToolFixture(folder: folder)
        var asked = 0
        fixture.store.confirmHandler = { _, _, _ in asked += 1 }
        let answered = expectation(description: "answered")
        fixture.store.askUser("t", "m", key: "k", call: nil, declined: "no", limit: 0.05, reply: { response in
            XCTAssertTrue(response.error?.contains("took the question down") == true, response.error ?? "")
            answered.fulfill()
        }, action: { _ in XCTFail("nothing was allowed") })
        wait(for: [answered], timeout: 3)
        XCTAssertEqual(asked, 1)
    }

    func testACommandAlreadyRunningThereIsNotStartedTwice() {
        let web = AgentToolFixture.session("web", .server, folder: folder, command: "npm run dev", state: .running)
        web.ports = [3000]
        let fixture = AgentToolFixture(folder: folder, extra: [web])
        fixture.store.confirmHandler = { _, _, _ in XCTFail("nothing to ask") }
        let text = fixture.reply(to: start())?.text ?? ""
        XCTAssertTrue(text.hasPrefix("@web already runs that command and listens on http://localhost:3000"), text)
    }

    func testTheReplySaysWhatBecameOfTheCommand() {
        let web = AgentToolFixture.session("web", .server, folder: folder, command: "npm run dev", state: .running)
        let fixture = AgentToolFixture(folder: folder, extra: [web])
        let store = fixture.store
        XCTAssertNil(store.serverOutcome(web, did: "started", portsCount: true, waited: nil), "still coming up")
        let quiet = store.serverOutcome(web, did: "started", portsCount: true, waited: 15)
        XCTAssertEqual(quiet?.ok, true)
        XCTAssertTrue(quiet?.text?.contains("opened no port after 15 s") == true, quiet?.text ?? "")

        web.ports = [5173]
        XCTAssertNil(store.serverOutcome(web, did: "restarted", portsCount: false, waited: nil), "the old process's port")
        XCTAssertTrue(store.serverOutcome(web, did: "started", portsCount: true, waited: nil)?.text?.contains("http://localhost:5173") == true)

        store.agentTools.outputReader = { _, _ in "> dev\nError: listen EADDRINUSE :5173\n\n" }
        web.apply(.processStarted, source: "test", force: .exited(1))
        let failed = store.serverOutcome(web, did: "started", portsCount: true, waited: nil)
        XCTAssertEqual(failed?.ok, false)
        XCTAssertTrue(failed?.error?.contains("exited (1)") == true && failed?.error?.contains("EADDRINUSE") == true, failed?.error ?? "")
    }

    func testAgentsStopOnlyServersTheyStarted() {
        let mine = AgentToolFixture.session("mine", .server, state: .running)
        let theirs = AgentToolFixture.session("theirs", .server, state: .running)
        let fixture = AgentToolFixture(extra: [mine, theirs])
        mine.spec.startedBy = fixture.me.id
        theirs.spec.startedBy = fixture.api.id
        func stop(_ label: String) -> ControlResponse? {
            guard case .success(let request) = mcpToolRequest("stop_server", ["terminal": label], sessionID: nil, cwd: "/", selfKind: nil) else { return nil }
            return fixture.reply(to: request)
        }
        XCTAssertTrue(stop("theirs")?.error?.hasPrefix("you didn't start @theirs") == true)
        XCTAssertTrue(stop("api")?.error?.hasSuffix("not a server") == true)
        XCTAssertEqual(stop("mine")?.text, "stopped @mine and closed its terminal")
        XCTAssertEqual(fixture.store.sessions.map(\.label), ["me", "api", "theirs"])
    }

    func testWhoStartedAServerIsSavedAndOldFilesStillLoad() throws {
        var spec = LaunchSpec(label: "web", kind: .server, cwd: "/workspace/atlas")
        let old = try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(spec))
        XCTAssertNil(old.startedBy)
        spec.startedBy = UUID()
        XCTAssertEqual(try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(spec)).startedBy, spec.startedBy)
    }
}
