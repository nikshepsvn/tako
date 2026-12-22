import XCTest
@testable import Tako

/// A menu option or key that lets an agent do more than the one request waiting needs the user's
/// recorded yes, whichever of Sumi's tools presses it.
@MainActor
final class SumiMenuConsentTests: XCTestCase {
    private let dialog = """
     Bash command
       pnpm lint
     Do you want to proceed?
     ❯ 1. Yes
       2. Yes, and don't ask again for pnpm lint commands in /workspace/atlas
       3. No, and tell Claude what to do differently (esc)
    """

    func testOnlyAnOptionKnownToAllowOneRequestCountsAsThat() {
        let once: [(SessionKind, String)] = [(.claude, "Yes"), (.claude, "Yes, manually approve edits"), (.codex, "Yes, proceed (y)"),
                                             (.codex, "Yes, just this once"), (.agy, "Yes, allow tool call")]
        for (kind, text) in once {
            XCTAssertEqual(OptionGrant.of(text, kind: kind, ofRequest: true), .thisRequest, text)
            XCTAssertEqual(OptionGrant.of(text, kind: kind, ofRequest: false), .moreOrUnclear, "\(text), to who knows what")
        }
        let more: [(SessionKind, String)] = [
            (.claude, "Yes, and don't ask again for rm commands"), (.claude, "Yes, allow all edits during this session (shift+tab)"),
            (.claude, "Yes, and auto-accept edits"), (.claude, "Yes, and bypass permissions"), (.claude, "Yes, I accept"),
            (.codex, "Yes, and allow this host in the future"), (.codex, "Yes, continue anyway"), (.codex, "Full Access"),
            (.agy, "Yes, and use Auto mode until you exit"), (.claude, "No sandbox"), (.claude, "Something a later version adds"),
        ]
        for (kind, text) in more { XCTAssertEqual(OptionGrant.of(text, kind: kind, ofRequest: true), .moreOrUnclear, text) }
        for text in ["No", "No, exit", "No, and tell Codex what to do differently (esc)"] {
            XCTAssertEqual(OptionGrant.of(text, kind: .claude, ofRequest: false), .nothing, text)
        }
    }

    func testKeysAreFollowedToTheOptionTheyPick() {
        let menu = ScreenMenu("1. Yes, a reply above\n" + dialog, kind: .claude)
        XCTAssertEqual(menu.heading, "Do you want to proceed?")
        XCTAssertEqual(menu.effect(of: ["enter"]), .picks(1))
        XCTAssertEqual(menu.effect(of: ["down", "enter"]), .picks(2))
        XCTAssertEqual(menu.effect(of: ["2"]), .picks(2))
        XCTAssertEqual(menu.effect(of: ["down", "up", "esc"]), .nothing)
        for keys in [["up", "enter"], ["y"], ["9"], ["1", "2"], ["esc", "enter"], ["tab"], ["ctrl-m"]] {
            XCTAssertEqual(menu.effect(of: keys), .unclear, keys.joined(separator: " "))
        }
    }

    func testChoosingMoreThanThisRequestNeedsTheUsersYes() {
        let (store, api, surface) = fixture()
        waits(api, surface)
        let calls = Calls()
        store.chooseForSumi(api, options: [2], completion: calls.collect)
        XCTAssertTrue(calls.refused.last?.contains("don't ask again for pnpm lint") == true, "the user is told what it is")
        store.chooseForSumi(api, options: [2], userApproved: true, completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 2, "nobody has said yes")
        XCTAssertTrue(calls.refused.last?.contains("doesn't count yet") == true)

        store.sumiConsent.userTyped()
        store.chooseForSumi(api, options: [2], userApproved: true, completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 2, "told, then the user spoke")
        store.chooseForSumi(api, options: [2], userApproved: true, completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 3, "one yes, one choice")
    }

    func testAllowingOrDenyingJustThisRequestNeedsNoYes() {
        for option in [1, 3] {
            let (store, api, surface) = fixture()
            waits(api, surface)
            let calls = Calls()
            store.chooseForSumi(api, options: [option], completion: calls.collect)
            XCTAssertEqual(calls.refused, [], "option \(option)")
        }
    }

    func testAMenuTakoCannotPlaceNeedsAYesEvenForAPlainYes() {
        let (store, api, surface) = fixture()
        surface.screen = " WARNING: Bypass Permissions mode\n ❯ 1. No, exit\n   2. Yes, I accept\n"
        api.apply(.processStarted, source: "test", force: .needsInput(TerminalSession.startupScreenReason))
        api.pendingQuestion = PendingQuestion.fromScreen(surface.readViewport(), question: TerminalSession.startupScreenReason)
        let calls = Calls()
        store.chooseForSumi(api, options: [2], completion: calls.collect)
        XCTAssertTrue(calls.refused.last?.contains("Bypass Permissions mode") == true)

        let (other, web, screen) = fixture()
        screen.screen = " Turn on the new thing?\n ❯ 1. Yes\n   2. No\n"
        other.chooseForSumi(web, options: [1], completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 2)
    }

    func testTheAgentsOwnQuestionIsAnsweredWithoutAYes() {
        let (store, api, surface) = fixture()
        surface.screen = " Which checks?\n ❯ 1. Always run lint\n   2. Always run both\n"
        api.apply(.processStarted, source: "test", force: .needsInput("Which checks?"))
        let options = [["label": "Always run lint"], ["label": "Always run both"]]
        api.pendingQuestion = PendingQuestion.parse(toolInput: ["questions": [
            ["question": "Which checks?", "options": options], ["question": "When?", "options": options],
        ]])
        let calls = Calls()
        store.chooseForSumi(api, options: [1, 2], completion: calls.collect)
        XCTAssertEqual(calls.refused, [])
        store.chooseForSumi(api, options: [1, 2, 2], completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 1, "the third lands on whatever comes next")
    }

    func testShiftTabNeedsTheUsersYesInEveryAgent() {
        for kind in [SessionKind.claude, .codex, .agy] {
            let (store, api, _) = fixture(kind)
            let calls = Calls()
            for name in ["shift-tab", "Shift+Tab", "backtab", "ctrl-shift-tab"] {
                store.pressKeysForSumi(api, keys: [name], userApproved: true, completion: calls.collect)
                XCTAssertTrue(calls.refused.last?.contains("Full Access") == true, "\(kind) \(name)")
            }
            XCTAssertEqual(calls.refused.count, 4)
            store.sumiConsent.userTyped()
            store.pressKeysForSumi(api, keys: ["shift-tab", "enter"], userApproved: true, completion: calls.collect)
            XCTAssertEqual(calls.refused.count, 5, "a yes to the mode is none to the rest")
            store.pressKeysForSumi(api, keys: ["shift-tab"], userApproved: true, completion: calls.collect)
            XCTAssertEqual(calls.refused.count, 5)
            store.pressKeysForSumi(api, keys: ["shift-tab"], userApproved: true, completion: calls.collect)
            XCTAssertEqual(calls.refused.count, 6, "one yes, one press")
        }
    }

    func testKeysAndTextCannotPickWhatChooseOptionWouldAskAbout() {
        let (store, api, surface) = fixture()
        waits(api, surface)
        let calls = Calls()
        for keys in [["2"], ["down", "enter"], ["up", "enter"]] {
            store.pressKeysForSumi(api, keys: keys, userApproved: false, completion: calls.collect)
        }
        XCTAssertEqual(calls.refused.count, 3)
        store.typeForSumi(api, text: "2", submit: true, completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 4)
        store.pressKeysForSumi(api, keys: ["down"], userApproved: false, completion: calls.collect)
        store.pressKeysForSumi(api, keys: ["esc"], userApproved: false, completion: calls.collect)
        XCTAssertEqual(calls.refused.count, 4, "moving and leaving allow nothing")
    }

    func testKeysAtThePromptStayFree() {
        let (store, api, _) = fixture()
        let calls = Calls()
        store.pressKeysForSumi(api, keys: ["y", "enter"], userApproved: false, completion: calls.collect)
        store.typeForSumi(api, text: "/compact", submit: true, completion: calls.collect)
        XCTAssertEqual(calls.refused, [])
    }

    // MARK: - After a held hook is let go

    /// The hook expires after nine minutes and the request stays on screen: the whole call is
    /// judged as before, not the one line that names it.
    func testARequestKeepsItsRiskOnceItsHookIsLetGo() {
        let risky: [(String, [String: Any], String)] = [
            ("Bash", ["command": "cd app\nrm -rf build"], "cd app"),
            ("Bash", ["command": "echo " + String(repeating: "a", count: 130) + " && git push"], "echo " + String(repeating: "a", count: 130)),
            ("mcp__github__merge_pull_request", ["number": 5], "github - merge_pull_request(number: 5) (MCP)"),
            ("Write", ["file_path": "/etc/hosts", "content": "x"], "/etc/hosts"),
        ]
        for (tool, input, shown) in risky {
            let (store, api, surface) = fixture()
            letGo(store, api, surface, tool, input, shown: shown)
            guard case .failure(let error) = store.answerForSumi(api, .approve, reason: nil) else { XCTFail("approved \(tool)"); continue }
            XCTAssertTrue(error.description.contains("Ask the user"), error.description)
            let calls = Calls()
            store.chooseForSumi(api, options: [1], completion: calls.collect)
            store.pressKeysForSumi(api, keys: ["enter"], userApproved: false, completion: calls.collect)
            XCTAssertEqual(calls.refused.count, 2, tool)

            store.sumiConsent.userTyped()
            guard case .success = store.answerForSumi(api, .approve, reason: nil, userApproved: true) else { XCTFail("the yes counts: \(tool)"); continue }
        }
    }

    func testAnOrdinaryRequestLetGoNeedsAYesOnlyWhenTheScreenShowsAnother() {
        let (store, api, surface) = fixture()
        letGo(store, api, surface, "Bash", ["command": "pnpm lint --filter api"], shown: "pnpm lint\n   --filter api")
        guard case .success = store.answerForSumi(api, .approve, reason: nil) else { return XCTFail("asked about an ordinary request") }

        let (other, web, screen) = fixture()
        letGo(other, web, screen, "Bash", ["command": "pnpm lint"], shown: "make release")
        guard case .failure(let error) = other.answerForSumi(web, .approve, reason: nil) else { return XCTFail("approved another request") }
        XCTAssertTrue(error.description.contains("may not be what its screen shows"), error.description)
    }

    // MARK: - Helpers

    /// `tool` was asked about, its hook expired, and the agent's own dialog showing `shown` is what is left.
    private func letGo(_ store: SessionStore, _ api: TerminalSession, _ surface: FakeSurface, _ tool: String, _ input: [String: Any], shown: String) {
        // Asked before Phone Mode, or an ordinary one would have been allowed at once.
        let since = store.phoneModeSince
        store.phoneModeSince = nil
        let payload: [String: Any] = ["tool_name": tool, "tool_input": input, "cwd": "/workspace/atlas"]
        store.registerApproval(for: api, source: "claude", payload: String(decoding: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), as: UTF8.self)) { _ in }
        store.phoneModeSince = since
        store.dropApproval(for: api)
        surface.screen = " \(shown)\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n"
    }

    private final class Calls {
        var refused: [String] = []
        func collect(_ result: Result<String, DelegationError>) {
            if case .failure(let error) = result { refused.append(error.description) }
        }
    }

    private func waits(_ api: TerminalSession, _ surface: FakeSurface) {
        surface.screen = dialog
        api.apply(.processStarted, source: "test", force: .needsInput("Bash: pnpm lint"))
        api.pendingRequest = "Bash: pnpm lint"
    }

    /// Phone Mode on, one agent on a terminal the test scripts, and Sumi.
    private func fixture(_ kind: SessionKind = .claude) -> (SessionStore, TerminalSession, FakeSurface) {
        let surface = FakeSurface()
        if kind != .claude { surface.screen = "\(kind.adapter?.promptMarker ?? "") " }
        TerminalSessionFactory.surfaceOverride = { $0.sumi == true ? nil : surface }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let api = TerminalSession(spec: LaunchSpec(label: "api", kind: kind, cwd: "/workspace/atlas"), resume: false)
        api.apply(.processStarted, source: "test", force: .idle)
        var spec = LaunchSpec(label: "sumi", kind: .claude, cwd: "/workspace")
        spec.sumi = true
        let sumi = TerminalSession(spec: spec, resume: false)
        sumi.apply(.processStarted, source: "test", force: .working)
        let store = SessionStore(previewSessions: [api, sumi], previewLayout: .grid)
        [api, sumi].forEach { $0.store = store }
        store.setPhoneMode(true)
        return (store, api, surface)
    }
}
