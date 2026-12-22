import XCTest
@testable import Tako

/// Nobody allows what they could not see: the whole request is there, and every cut is counted.
@MainActor
final class RequestDetailTests: XCTestCase {
    private func detail(_ tool: String, _ input: [String: Any]) -> RequestDetail {
        RequestDetail(tool: tool, input: input, cwd: "/repo", workspace: "/repo")
    }

    func testEveryLineOfACommandIsThere() {
        let request = detail("Bash", ["command": "cd app\n\nrm -rf /tmp/x", "description": "Tidy up", "run_in_background": true])
        XCTAssertEqual(request.lines, ["Bash: cd app", "", "rm -rf /tmp/x", "run_in_background: true"])
        XCTAssertEqual(request.summary, "Bash: cd app (+1 more line)")
        XCTAssertEqual(request.flagged, [2])
        XCTAssertNotNil(request.risk)
    }

    func testEditsWritesAndToolArgumentsShowWhatTheyDo() {
        XCTAssertEqual(detail("Edit", ["file_path": "/repo/a.ts", "old_string": "a\nb", "new_string": "c", "replace_all": true]).lines,
                       ["Edit: a.ts", "- a", "- b", "+ c", "(everywhere it appears in the file)"])
        XCTAssertEqual(detail("Write", ["file_path": "/repo/a.ts", "content": "one\ntwo"]).lines, ["Write: a.ts", "+ one", "+ two"])
        XCTAssertEqual(detail("mcp__mail__send", ["to": "team", "body": "hi\nthere"]).lines,
                       ["mail: send", "body: hi", "  there", "to: team"])
        XCTAssertEqual(detail("WebFetch", ["url": "https://example.com/a?b=c"]).lines, ["WebFetch: example.com", "url: https://example.com/a?b=c"])
    }

    func testAWriteOutsideTheWorkspaceFlagsThePath() {
        let request = detail("Write", ["file_path": "/etc/hosts", "content": "rm -rf /"])
        XCTAssertEqual(request.risk, "a write outside its workspace")
        XCTAssertEqual(request.flagged, [0])
        let several = detail("Edit", ["file_path": "/repo/a.ts", "also_changes": ["/etc/hosts"]])
        XCTAssertEqual(several.risk, "a write outside its workspace", "one yes covers every file")
        XCTAssertTrue(several.text.contains("/etc/hosts"))
    }

    func testCharactersThatDrawNothingAreSpelledOut() {
        XCTAssertEqual(RequestDetail.visible("echo \u{202E}hi\u{200B}"), "echo ⟨U+202E⟩hi⟨U+200B⟩")
        XCTAssertEqual(RequestDetail.visible("\tmake"), "    make")
    }

    func testPreviewCountsWhatItLeavesOut() {
        let command = (1...12).map { "echo \($0)" }.joined(separator: "\n")
        let request = detail("Bash", ["command": command + "\nrm -rf build"])
        let preview = request.preview(rows: 6, columns: 34)
        XCTAssertEqual(preview.lines.count, 6)
        XCTAssertEqual(preview.hiddenLines, 7)
        XCTAssertFalse(preview.isWhole)
        XCTAssertEqual(request.showAllTitle, "Show all (13 lines)")
        XCTAssertEqual(request.riskNote(preview)?.hasSuffix("on line 13, not shown yet"), true)
        XCTAssertEqual(request.riskNote(.init(lines: request.lines))?.contains("not shown"), false)
        XCTAssertTrue(detail("Bash", ["command": "pnpm test"]).preview(rows: 6, columns: 34).isWhole)
    }

    func testOneLongLineIsCutWithAMark() {
        let request = detail("Bash", ["command": String(repeating: "x", count: 500)])
        let preview = request.preview(rows: 3, columns: 40)
        XCTAssertEqual(preview.lines.first?.count, 120)
        XCTAssertEqual(preview.lines.first?.last, "…")
        XCTAssertEqual(preview.hiddenLines, 1)
        XCTAssertEqual(preview.hiddenCharacters, 506 - 119)
        XCTAssertEqual(request.showAllTitle, "Show all (506 characters)")
    }

    func testSumiGetsItAllOrIsTold() {
        let short = detail("Bash", ["command": "make\nmake install"]).forSumi
        XCTAssertEqual(short, .init(text: "Bash: make ⏎ make install", isWhole: true))
        let long = detail("Bash", ["command": String(repeating: "y", count: 9000)]).forSumi
        XCTAssertFalse(long.isWhole)
        XCTAssertTrue(long.text.contains("more characters, readable only in Tako"))
    }

    func testAFileChangeWithoutItsTextSaysSo() {
        let request = detail("Edit", ["file_path": "/repo/a.ts"])
        XCTAssertFalse(request.isComplete)
        XCTAssertEqual(request.lines, ["Edit: a.ts", "(what changes shows only in its terminal)"])
        XCTAssertEqual(banner(request, tool: "Edit").answers, .readOrDeny)
        XCTAssertTrue(detail("Write", ["file_path": "/repo/a.ts", "content": ""]).isComplete)
    }

    // MARK: - Banners

    private func banner(_ request: RequestDetail, tool: String = "Bash", question: PendingQuestion? = nil, plan: String? = nil) -> ApprovalBanner {
        ApprovalBanner(label: "api", tool: tool, request: request, question: question, plan: plan)
    }

    func testABannerOffersAllowOnlyWhenItShowsEverything() {
        let short = banner(detail("Bash", ["command": "pnpm test"]))
        XCTAssertEqual(short.answers, .allowOrDeny)
        XCTAssertEqual(short.body, "Bash: pnpm test")
        XCTAssertEqual(short.subtitle, "")
        let long = banner(detail("Bash", ["command": "cd app\nmake\nmake test\nmake install"]))
        XCTAssertEqual(long.answers, .readOrDeny)
        XCTAssertEqual(long.subtitle, ApprovalBanner.partial)
        let risky = banner(detail("Bash", ["command": "rm -rf build"]))
        XCTAssertTrue(risky.subtitle.hasPrefix("Careful: "))
    }

    func testQuestionsAndPlansHaveNoAllow() {
        let question = PendingQuestion(items: [.init(question: "Which?", header: nil, options: [.init(label: "Red", description: nil)], multiSelect: false)])
        let asked = banner(detail("AskUserQuestion", [:]), tool: "AskUserQuestion", question: question)
        XCTAssertEqual(asked.answers, .open)
        XCTAssertEqual(asked.title, "@api has a question")
        XCTAssertEqual(asked.body, "Which?\n1. Red")
        XCTAssertEqual(banner(detail("ExitPlanMode", [:]), tool: "ExitPlanMode", plan: "# Plan").answers, .open)
    }
}
