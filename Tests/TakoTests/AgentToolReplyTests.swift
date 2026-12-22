import XCTest
@testable import Tako

/// What agents read back: server_logs, read_terminal, team_board, agent_changes, notify_user.
@MainActor
final class AgentToolReplyTests: XCTestCase {
    // MARK: - server_logs

    /// Health checks print the same lines over and over. A cursor made of the last lines alone was
    /// found again below the error, which then counted as already read.
    func testACursorCannotHideAnErrorBetweenRepeatedLines() {
        let session = UUID()
        var marks = LogMarks()
        let first = ["boot", "GET /health 200", "GET /health 200", "GET /health 200"]
        let cursor = marks.add(first, of: session)
        let later = first + ["Error: db down", "GET /health 200", "GET /health 200", "GET /health 200"]
        XCTAssertEqual(marks.newer(than: cursor, in: later, of: session), Array(later.dropFirst(first.count)))
    }

    func testACursorFollowsAMovingWindow() {
        let session = UUID()
        var marks = LogMarks()
        let lines = (1...50).map { "line \($0)" }
        let cursor = marks.add(lines, of: session)
        XCTAssertEqual(marks.newer(than: cursor, in: lines, of: session), [])
        XCTAssertEqual(marks.newer(than: cursor, in: Array(lines.dropFirst(20)) + ["new"], of: session), ["new"])
        let redrawn = Array(lines.dropLast()) + ["line 50, done", "new"]
        XCTAssertEqual(marks.newer(than: cursor, in: redrawn, of: session), ["line 50, done", "new"], "a progress line that changed is new")
        XCTAssertNil(marks.newer(than: cursor, in: ["cleared"], of: session))
        XCTAssertNil(marks.newer(than: cursor, in: lines, of: UUID()), "a cursor belongs to one terminal")
        XCTAssertNil(marks.newer(than: "gone-1", in: lines, of: session))
        for _ in 0...LogMarks.cap { _ = marks.add(["x"], of: session) }
        XCTAssertNil(marks.newer(than: cursor, in: lines, of: session), "only the newest are kept")
    }

    func testASlowPatternEndsInsteadOfFreezing() {
        let line = String(repeating: "a", count: 60) + "!"
        let slow = LogTail.regex("(a+)+$")!
        let began = Date()
        XCTAssertThrowsError(try LogTail.matching(slow, in: [line], budget: 0.05))
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        XCTAssertEqual(try LogTail.matching(LogTail.regex("get")!, in: ["GET /", "POST /"], budget: 1), ["GET /"])

        let fixture = AgentToolFixture()
        fixture.store.agentTools.outputReader = { _, _ in line }
        var request = ControlRequest(cmd: .logs)
        request.target = "api"
        request.pattern = "(a+)+$"
        XCTAssertEqual(fixture.reply(to: request)?.error, PatternTooSlow.advice)
    }

    func testAWaitOnASlowPatternEndsWithTheReason() {
        let fixture = AgentToolFixture()
        var output = "boot"
        fixture.store.agentTools.outputReader = { _, _ in output }
        var request = ControlRequest(cmd: .wait)
        request.target = "api"
        request.pattern = "(a+)+$"
        let replies = ReplyBox()
        fixture.handler.handle(request, reply: replies.add)
        output += "\n" + String(repeating: "a", count: 60) + "!"
        fixture.store.pollOutputWaits()
        XCTAssertEqual(replies.all.first?.error, PatternTooSlow.advice)
        XCTAssertTrue(fixture.store.agentTools.waits.isEmpty)
    }

    func testABrokenPatternSaysItWasTakenAsText() {
        let fixture = AgentToolFixture()
        fixture.store.agentTools.outputReader = { _, _ in "GET /api( 200\nPOST /" }
        var request = ControlRequest(cmd: .logs)
        request.target = "api"
        request.pattern = "/api("
        let text = fixture.reply(to: request)?.text ?? ""
        XCTAssertTrue(text.hasPrefix("(grep isn't a valid regular expression"), text)
        XCTAssertTrue(text.contains("\nGET /api( 200\n──"), text)
    }

    func testACancelledWaitStopsCounting() {
        let fixture = AgentToolFixture()
        fixture.api.apply(.processStarted, source: "test", force: .working)
        var request = ControlRequest(cmd: .wait)
        request.target = "api"
        request.call = "wait-1"
        let replies = ReplyBox()
        fixture.handler.handle(request, reply: replies.add)
        XCTAssertEqual(fixture.store.agentTools.waits.count, 1)
        HeldCalls.callerLeft("wait-1")
        XCTAssertTrue(fixture.store.agentTools.waits.isEmpty)
    }

    // MARK: - read_terminal

    func testLastReplyIsTheAnswerAloneOrSaysWhyNot() {
        let web = AgentToolFixture.session("web", .server, state: .running)
        let fixture = AgentToolFixture(extra: [web])
        func read(_ label: String) -> ControlResponse? {
            guard case .success(let request) = mcpToolRequest("read_terminal", ["terminal": label, "last_reply": true],
                                                              sessionID: nil, cwd: "/", selfKind: nil) else { return nil }
            return fixture.reply(to: request)
        }
        fixture.api.lastReply = "Added /orders; tests pass."
        XCTAssertEqual(read("api")?.text, "@api is idle\n\nAdded /orders; tests pass.")
        fixture.api.lastReply = nil
        fixture.api.apply(.processStarted, source: "test", force: .working)
        XCTAssertTrue(read("api")?.error?.contains("still working. wait_for it") == true)
        XCTAssertTrue(read("web")?.error?.contains("only agents have a last reply") == true)
    }

    func testTheScreenIsNotSentTwice() {
        let conversation = ["› add orders", "[Edit] orders.ts", "Added the route.", "", "All tests pass, and the migration ran."]
        let screen = "⏺ All tests pass, and the\n  migration ran.\n────"
        XCTAssertEqual(AgentTranscript.beyondScreen(conversation, screen: screen), Array(conversation.prefix(4)))
        XCTAssertEqual(AgentTranscript.beyondScreen(conversation, screen: "something else"), conversation)
    }

    func testLongReadsKeepTheEndAndRulesAreShort() {
        let text = (1...1000).map { "line \($0)" }.joined(separator: "\n")
        let cut = ControlHandler.tail(text, limit: 100, more: "how to see more")
        XCTAssertTrue(cut.hasPrefix("(only the last 100 characters; how to see more)\nline "), cut)
        XCTAssertTrue(cut.hasSuffix("line 1000"))
        XCTAssertEqual(ControlHandler.tail("short", limit: 100, more: ""), "short")
        XCTAssertEqual(ControlHandler.shortRule(String(repeating: "─", count: 120)), "────")
        XCTAssertEqual(ControlHandler.shortRule("---- a ----"), "---- a ----")
    }

    // MARK: - team_board

    private func note(_ text: String, _ date: Date = Date(), id: Int? = nil) -> BoardNote {
        BoardNote(author: "api", text: text, date: date, id: id)
    }

    func testNoteNumbersOutliveTheCap() {
        var board = TeamBoard()
        for index in 1...(TeamBoard.noteCap + 5) { board.add(note("n\(index)")) }
        XCTAssertEqual(board.notes.first?.id, 6)
        XCTAssertEqual(board.lastID, TeamBoard.noteCap + 5)
        XCTAssertTrue(board.newNotes(after: board.lastID - 1, project: "atlas").contains("\(board.lastID). @api"))
        XCTAssertTrue(board.newNotes(after: board.lastID, project: "atlas").hasPrefix("No notes after "))
    }

    func testBoardsSavedWithoutNumbersAreNumbered() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = #"[{"author":"api","text":"a","date":"2026-01-02T03:04:05Z"},{"author":"api","text":"b","date":"2026-01-02T03:04:05Z"}]"#
        var board = TeamBoard()
        board.notes = try decoder.decode([BoardNote].self, from: Data(saved.utf8))
        board.numberNotes()
        XCTAssertEqual(board.notes.map(\.id), [1, 2])
    }

    func testReadingTheBoardIsShortAndSaysHowToGetTheRest() {
        var board = TeamBoard()
        board.add(note("old decision", Date().addingTimeInterval(-5 * 86_400)))
        for index in 0..<60 { board.add(note("note \(index) " + String(repeating: "x", count: 900))) }
        let text = board.overview(project: "atlas", reader: "me")
        XCTAssertTrue(text.hasPrefix("No files claimed.\n"), "claims come first")
        XCTAssertLessThan(text.count, TeamBoard.overviewLimit + 400)
        XCTAssertTrue(text.contains("older: pass since 0)"), text)
        XCTAssertTrue(text.contains("61. @api"), "the newest is there")
        XCTAssertFalse(text.contains("old decision"))

        let full = board.newNotes(after: 0, project: "atlas")
        XCTAssertTrue(full.contains("old decision"))
        let next = full.components(separatedBy: "more: pass since ").last.flatMap { Int($0.dropLast()) } ?? -1
        XCTAssertTrue(full.contains("\n\(next). @api") && !full.contains("\n\(next + 1). @api"), "it goes on where it stopped")
    }

    func testARepeatedNoteIsPostedOnceAndALongOneRefusedWhole() {
        let fixture = AgentToolFixture()
        func post(_ text: String) -> ControlResponse? {
            var request = ControlRequest(cmd: .board)
            request.text = "note"
            request.label = text
            return fixture.reply(to: request)
        }
        XCTAssertEqual(post("use pnpm")?.text, "posted note 1 to the atlas board")
        XCTAssertEqual(post("use pnpm")?.text, "already posted, as note 1 on the atlas board")
        XCTAssertTrue(post(String(repeating: "x", count: 1001))?.error?.contains("Nothing was posted") == true)
    }

    // MARK: - agent_changes, notify_user

    func testPatchesAreCutBetweenFiles() {
        let files = [("a.swift", String(repeating: "a", count: 60)), ("b.swift", String(repeating: "b", count: 60)), ("c.swift", "c")]
        let text = AgentChanges.patchText(files.map { (path: $0.0, patch: $0.1) }, limit: 100)
        XCTAssertTrue(text.hasPrefix(files[0].1))
        XCTAssertFalse(text.contains("bbb"))
        XCTAssertTrue(text.hasSuffix("left out, over 100 characters: b.swift. Pass paths to see them."), text)
        let long = AgentChanges.patchText([(path: "a", patch: "one\ntwo\n" + String(repeating: "x", count: 200))], limit: 100)
        XCTAssertTrue(long.hasPrefix("one\ntwo\n… the rest of a is left out"), long)
    }

    func testChangesSayWhenTheFolderIsShared() {
        let fixture = AgentToolFixture(folder: "/workspace/none-\(UUID().uuidString)")
        var request = ControlRequest(cmd: .changes)
        request.target = "api"
        XCTAssertTrue(fixture.reply(to: request)?.text?.hasPrefix("@api: shares its folder with @me, so some of these") == true)
        request.text = "everything"
        XCTAssertEqual(fixture.reply(to: request)?.error, "scope must be branch or uncommitted")
        fixture.api.spec.cloud = true
        request.text = nil
        XCTAssertTrue(fixture.reply(to: request)?.error?.contains("runs in a cloud box") == true)
    }

    func testNotifyUserSaysWhatWasShownAndCut() {
        let fixture = AgentToolFixture()
        var request = ControlRequest(cmd: .notify)
        request.text = String(repeating: "y", count: 300)
        let text = fixture.reply(to: request)?.text ?? ""
        XCTAssertTrue(text.hasPrefix(BannerOutcome.cardOnly.report), text)
        XCTAssertTrue(text.contains("cut to 200 characters"), text)
    }

    func testListEndsWithHowBusyTheMacIs() {
        let response = AgentToolFixture().reply(to: ControlRequest(cmd: .list))
        XCTAssertTrue(response?.text?.hasPrefix("This Mac: memory pressure ") == true, response?.text ?? "")
        let (text, isError) = mcpToolResult("list_terminals", .success(response ?? .success()), selfID: nil)
        XCTAssertFalse(isError)
        XCTAssertTrue(text.contains("@api") && text.contains("heavy jobs"), text)
    }
}
