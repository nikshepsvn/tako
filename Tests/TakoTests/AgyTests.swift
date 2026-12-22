import XCTest
@testable import Tako

/// Antigravity CLI (agy) 1.5.32 against what Tako expects of it. Payloads and screens below were
/// captured from a real `agy` run with a logging hook and a pty. Nothing here writes outside a
/// temporary folder.
@MainActor
final class AgyTests: XCTestCase {
    private let common: [String: Any] = [
        "conversationId": "868fb50d-aa66-4254-a91d-7ca4c19cff40",
        "rootConversationId": "868fb50d-aa66-4254-a91d-7ca4c19cff40",
        "cwd": "/tmp/ws",
        "transcriptPath": "/tmp/brain/868fb50d/.system_generated/logs/transcript_full.jsonl",
        "lastUserInput": "Run the shell command: echo hello-spike. Then reply DONE.",
        "modelName": "gemini-4-neon-xhigh",
    ]

    private func payload(_ event: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        common.merging(extra) { _, new in new }.merging(["hookEventName": event]) { _, new in new }
    }

    /// agy reads no context from PreToolUse; the hook of its next model call hands it over, once.
    func testAgyGetsTheHeadsUpWithItsNextModelCall() throws {
        let folder = FileManager.default.temporaryDirectory
        let advice = AgyAdvice(session: UUID().uuidString, folder: folder)
        XCTAssertNil(advice.take())
        advice.keep(reply: String(decoding: EditHook.reply("src/a.ts is claimed"), as: UTF8.self))
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(advice.take()).utf8)) as? [String: Any])
        XCTAssertEqual(Array(output.keys), ["injectSteps"], "agy drops the whole reply over an unknown key")
        let steps = try XCTUnwrap(output["injectSteps"] as? [[String: [String: String]]])
        XCTAssertEqual(steps, [["systemMessage": ["systemMessage": "src/a.ts is claimed"]]])
        XCTAssertNil(advice.take(), "said once")
    }

    // MARK: - Hook payloads → Tako's events

    func testSessionStartAndTheTurnsFirstModelCallAreStartAndPrompt() throws {
        let start = try XCTUnwrap(AgyHooks.translate(payload("SessionStart")))
        XCTAssertEqual(start["hook_event_name"] as? String, "SessionStart")
        XCTAssertEqual(start["session_id"] as? String, "868fb50d-aa66-4254-a91d-7ca4c19cff40")
        XCTAssertEqual(start["cwd"] as? String, "/tmp/ws")

        let prompt = try XCTUnwrap(AgyHooks.translate(payload("PreInvocation", ["invocationNum": 0, "initialNumSteps": 1])))
        XCTAssertEqual(prompt["hook_event_name"] as? String, "UserPromptSubmit")
        XCTAssertEqual(prompt["prompt"] as? String, "Run the shell command: echo hello-spike. Then reply DONE.")
        // Later model calls in the same turn, and PostInvocation, say nothing new.
        XCTAssertNil(AgyHooks.translate(payload("PreInvocation", ["invocationNum": 1])))
        XCTAssertNil(AgyHooks.translate(payload("PostInvocation", ["invocationNum": 0])))
    }

    func testToolCallsReadAsClaudesTools() throws {
        let call: [String: Any] = ["id": "call_708", "name": "run_command",
                                   "args": ["CommandLine": "npm test", "WaitMsBeforeAsync": 5000, "toolSummary": "Run tests"]]
        let pre = try XCTUnwrap(AgyHooks.translate(payload("PreToolUse", ["toolCall": call, "stepIdx": 2])))
        XCTAssertEqual(pre["hook_event_name"] as? String, "PreToolUse")
        XCTAssertEqual(pre["tool_name"] as? String, "Bash")
        XCTAssertEqual((pre["tool_input"] as? [String: Any])?["command"] as? String, "npm test")
        XCTAssertEqual(pre["tool_use_id"] as? String, "call_708")
        XCTAssertEqual(AgentText.describeTool(name: "Bash", input: pre["tool_input"] as? [String: Any] ?? [:], cwd: nil), "Bash: npm test")

        let post = try XCTUnwrap(AgyHooks.translate(payload("PostToolUse", ["toolCall": call, "error": "", "result": "1 passed"])))
        XCTAssertEqual(post["hook_event_name"] as? String, "PostToolUse")
        XCTAssertEqual(post["tool_response"] as? String, "1 passed")
        let failed = try XCTUnwrap(AgyHooks.translate(payload("PostToolUse", ["toolCall": call, "error": "exit status 1"])))
        XCTAssertEqual(failed["hook_event_name"] as? String, "PostToolUseFailure")
        XCTAssertEqual(failed["error"] as? String, "exit status 1")
    }

    func testMCPAndFileToolsAreNamedAsTakoDescribesThem() {
        let mcp = AgyHooks.claudeTool(name: "call_mcp_tool",
                                      args: ["ServerName": "tako", "ToolName": "send_message", "Arguments": ["terminal": "@api"]])
        XCTAssertEqual(mcp.name, "mcp__tako__send_message")
        XCTAssertEqual(mcp.input["terminal"] as? String, "@api")
        XCTAssertEqual(AgentText.describeTool(name: mcp.name, input: mcp.input, cwd: nil), "tako: send_message")
        let read = AgyHooks.claudeTool(name: "read_file", args: ["Path": "/repo/src/app.ts"])
        XCTAssertEqual(AgentText.describeTool(name: read.name, input: read.input, cwd: "/repo"), "Read: src/app.ts")
        // Names and keys as agy 1.5.32 sent them (it has no list, grep or find tools of its own).
        let edit = AgyHooks.claudeTool(name: "edit_file", args: ["Path": "/repo/a.swift", "Target": "apple", "Replacement": "pear"])
        XCTAssertEqual(edit.name, "Edit")
        XCTAssertEqual(edit.input["file_path"] as? String, "/repo/a.swift")
        XCTAssertEqual(edit.input["old_string"] as? String, "apple")
        XCTAssertEqual(edit.input["new_string"] as? String, "pear")
        let write = AgyHooks.claudeTool(name: "write_file", args: ["Path": "/repo/new.txt", "Content": "hi", "Append": true])
        XCTAssertEqual(write.name, "Write")
        XCTAssertEqual(AgentText.describeTool(name: write.name, input: write.input, cwd: "/repo"), "Write: new.txt")
        let search = AgyHooks.claudeTool(name: "search_web", args: ["query": "antigravity cli release notes"])
        XCTAssertEqual(search.name, "WebSearch")
        XCTAssertEqual(search.input["query"] as? String, "antigravity cli release notes")
        // Unknown tools keep their own name and arguments.
        let other = AgyHooks.claudeTool(name: "browser_subagent", args: ["Task": "x"])
        XCTAssertEqual(other.name, "browser_subagent")
        XCTAssertEqual(other.input["Task"] as? String, "x")
    }

    func testStopCarriesTheLastReplyAndEndingsMapToTakosEvents() throws {
        var asked: String?
        let stop = try XCTUnwrap(AgyHooks.translate(payload("Stop", ["terminationReason": "NO_TOOL_CALL", "fullyIdle": true])) { path in
            asked = path
            return "DONE"
        })
        XCTAssertEqual(stop["hook_event_name"] as? String, "Stop")
        XCTAssertEqual(stop["last_assistant_message"] as? String, "DONE")
        XCTAssertEqual(asked, common["transcriptPath"] as? String)
        let cancel = try XCTUnwrap(AgyHooks.translate(payload("Stop", ["terminationReason": "USER_CANCELED"])) { _ in nil })
        XCTAssertEqual(cancel["hook_event_name"] as? String, "Interrupt")
        let error = try XCTUnwrap(AgyHooks.translate(payload("Stop", ["terminationReason": "ERROR", "error": "quota exceeded"])) { _ in nil })
        XCTAssertEqual(error["hook_event_name"] as? String, "StopFailure")
        XCTAssertEqual(error["error_details"] as? String, "quota exceeded")
        // Tako's reducer takes each as it takes Claude's and Codex's.
        XCTAssertEqual(reduceState(.working, kind: .agy, event: .claudeHook(event: "Stop", notificationType: nil, message: nil)), .idle)
        XCTAssertEqual(reduceState(.working, kind: .agy, event: .claudeHook(event: "Interrupt", notificationType: nil, message: nil)), .idle)
    }

    func testASubagentsToolsCountAsItsOwnAndItsStartsAndStopsAreIgnored() throws {
        let sub: [String: Any] = ["conversationId": "sub-1234", "rootConversationId": "868fb50d-aa66-4254-a91d-7ca4c19cff40"]
        let call: [String: Any] = ["id": "c1", "name": "read_file", "args": ["Path": "/tmp/a"]]
        let tool = try XCTUnwrap(AgyHooks.translate(payload("PreToolUse", sub.merging(["toolCall": call]) { _, new in new })))
        XCTAssertEqual(tool["agent_id"] as? String, "sub-1234")
        XCTAssertEqual(tool["session_id"] as? String, "868fb50d-aa66-4254-a91d-7ca4c19cff40")
        XCTAssertNil(AgyHooks.translate(payload("Stop", sub)) { _ in "x" })
        XCTAssertNil(AgyHooks.translate(payload("SessionStart", sub)))
        XCTAssertNil(AgyHooks.translate(payload("PreInvocation", sub.merging(["invocationNum": 0]) { _, new in new })))
    }

    func testTheLastReplyIsTheNewestModelStepWithText() {
        let transcript = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\nhi\\n</USER_REQUEST>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"First answer"}
        {"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls"}}]}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Command exited with code 0."}
        {"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"DONE"}
        """
        XCTAssertEqual(AgyHooks.lastReply(inTranscript: transcript), "DONE")
        XCTAssertEqual(AgentTranscript.renderAgy(Substring(transcript)), ["› hi", "First answer", "[tool] Bash: ls", "DONE"])
    }

    /// agy parses hook output strictly; `{}` is the one reply that changes nothing, PreToolUse
    /// included (its "allow" grants nothing, so Tako never decides there).
    func testEveryHookRepliesWithAnEmptyObject() throws {
        let reply = try JSONSerialization.jsonObject(with: Data(AgyHooks.reply.utf8)) as? [String: Any]
        XCTAssertEqual(reply?.count, 0)
    }

    // MARK: - Plugin, wrapper and MCP

    func testThePluginHooksEveryEventTakoReadsThroughHt() throws {
        let json = try JSONSerialization.jsonObject(with: Data(AgyAdapter.hooks(ht: "/Users/me/.tako/bin/ht").utf8)) as? [String: Any]
        let events = try XCTUnwrap(json?["tako"] as? [String: Any])
        XCTAssertEqual(Set(events.keys), ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"])
        for name in ["SessionStart", "PreInvocation", "Stop"] {
            // Flat events: a list of handlers.
            let handler = try XCTUnwrap((events[name] as? [[String: Any]])?.first, name)
            XCTAssertEqual(handler["command"] as? String, "'/Users/me/.tako/bin/ht' hook agy", name)
            XCTAssertEqual(handler["type"] as? String, "command")
            XCTAssertEqual(handler["timeout"] as? Int, 10)
        }
        for name in ["PreToolUse", "PostToolUse"] {
            // Tool events: groups with a matcher.
            let group = try XCTUnwrap((events[name] as? [[String: Any]])?.first, name)
            XCTAssertEqual(group["matcher"] as? String, "*")
            XCTAssertEqual(((group["hooks"] as? [[String: Any]])?.first)?["command"] as? String, "'/Users/me/.tako/bin/ht' hook agy")
        }
        let root = URL(fileURLWithPath: "/Users/me/.tako")
        XCTAssertEqual(AgyAdapter.pluginDirectory(root: root).path, "/Users/me/.tako/agy/.agents/plugins/tako")
    }

    func testTheWrapperAttachesThePluginOnlyInsideTako() {
        let script = AgyAdapter.wrapperScript(ht: "/Users/me/.tako/bin/ht")
        XCTAssertTrue(script.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(script.contains(#"[ -n "$HT_SESSION_ID" ] || exec agy "$@""#), script)
        XCTAssertTrue(script.contains(#"exec '/Users/me/.tako/bin/ht' agy-launch "$HT_DIR/agy" "$@""#), script)
    }

    // MARK: - Settings merged into the user's

    private func settings(_ arguments: [String]) throws -> [String: Any] {
        let index = try XCTUnwrap(arguments.firstIndex(of: "--settings"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(arguments[index + 1].utf8)) as? [String: Any])
    }

    func testTakosSettingsJoinTheUsersInsteadOfReplacingThem() throws {
        // agy keeps only the last --settings, so the user's (inline, a file, or `=` form) are read and merged.
        let files = ["/tmp/mine.json": Data(#"{"theme":"dark","notifications":false}"#.utf8)]
        let args = try AgyLaunch.arguments(["--model", "m", "--settings", #"{"trustedWorkspaces":["/w"]}"#, "-settings=/tmp/mine.json", "-i", "go"],
                                           addDirectory: "/Users/me/.tako/agy", trust: nil, savedTrusted: [], read: { files[$0] })
        XCTAssertEqual(Array(args.prefix(2)), ["--add-dir", "/Users/me/.tako/agy"])
        XCTAssertEqual(args.filter { $0 == "--settings" }.count, 1)
        XCTAssertEqual(Array(args.suffix(4)), ["--model", "m", "-i", "go"], "the user's other arguments keep their order")
        let merged = try settings(args)
        XCTAssertEqual(merged["trustedWorkspaces"] as? [String], ["/w"])
        XCTAssertEqual(merged["theme"] as? String, "dark")
        XCTAssertEqual(merged["notifications"] as? Bool, true, "Tako needs agy's notifications to see its cards")
        // Without any, Tako's own.
        let plain = try AgyLaunch.arguments([], addDirectory: "/a", trust: nil, savedTrusted: ["/saved"])
        XCTAssertEqual(try settings(plain).count, 1)
        XCTAssertNil(try settings(plain)["trustedWorkspaces"], "the saved list is left alone when nothing is added to it")
    }

    func testSumisFolderIsTrustedAlongsideTheUsersOwn() throws {
        let args = try AgyLaunch.arguments(["--settings", #"{"trustedWorkspaces":["/w"]}"#], addDirectory: "/a",
                                           trust: "/Users/me/.tako/organizer", savedTrusted: ["/Users/me/Code", "/w"])
        XCTAssertEqual(try settings(args)["trustedWorkspaces"] as? [String], ["/Users/me/Code", "/w", "/Users/me/.tako/organizer"])
    }

    func testBadSettingsFailLoudly() {
        XCTAssertThrowsError(try AgyLaunch.arguments(["--settings"], addDirectory: "/a", trust: nil, savedTrusted: [])) {
            XCTAssertEqual($0 as? AgyLaunch.Failure, .missingValue)
        }
        XCTAssertThrowsError(try AgyLaunch.arguments(["--settings", "/nope.json"], addDirectory: "/a", trust: nil, savedTrusted: [], read: { _ in nil })) {
            XCTAssertEqual($0 as? AgyLaunch.Failure, .unreadable("/nope.json"))
        }
        // After `--` nothing is a flag.
        XCTAssertEqual(try AgyLaunch.splitSettings(["--", "--settings", "x"]).rest, ["--", "--settings", "x"])
    }

    // MARK: - agy's own subcommands

    func testTheSignedInEmailComesFromLoginStatus() {
        XCTAssertEqual(AgyCLI.email(fromStatus: "Signed in as someone@example.com (Google OAuth).\n"), "someone@example.com")
        XCTAssertNil(AgyCLI.email(fromStatus: "Error: not signed in; run 'agy login' to sign in"))
    }

    func testQuotaShowsTheGroupClosestToItsLimit() throws {
        // `agy usage --json`, agy 1.5.32 (descriptions trimmed).
        let json = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.25,"reset_time":"2026-12-21T15:07:02Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-17T13:37:14Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1},
            {"id":"3p-5h","window":"5h","remaining_fraction":1}]}]}}}
        """
        let limits = try XCTUnwrap(AgyCLI.limits(fromUsage: Data(json.utf8)))
        XCTAssertEqual(limits.sevenDayPercent, 75)
        XCTAssertEqual(limits.fiveHourPercent, 25)
        XCTAssertEqual(limits.sevenDayResets, ISO8601DateFormatter().date(from: "2026-12-21T15:07:02Z"))
        XCTAssertEqual(limits.scoped?.map(\.name), ["Gemini Models", "Gemini Models", "Claude and GPT models", "Claude and GPT models"])
        XCTAssertNil(AgyCLI.limits(fromUsage: Data("Error: Please sign in to view account usage.".utf8)))
    }

    func testAgysLimitsAreItsOwn() {
        let session = TerminalSession(spec: LaunchSpec(label: "g", kind: .agy, cwd: "/tmp"), resume: false)
        addTeardownBlock { @MainActor in session.terminate() }
        let store = SessionStore(previewSessions: [session], previewLayout: .focus)
        store.codexRateLimits = RateLimits(fiveHourPercent: 10)
        XCTAssertNil(store.limits(for: session))
        store.agyRateLimits = RateLimits(fiveHourPercent: 40)
        XCTAssertEqual(store.limits(for: session)?.fiveHourPercent, 40)
    }

    func testTheSignedOutLoginMenuIsASignInScreen() {
        // A signed-out agy, captured in a pty.
        let screen = """
         Welcome to the Antigravity CLI. You are currently not signed in.
         Select login method:
         > 1. Continue with Google
           2. Use enterprise SSO
           ↑/↓ Navigate · enter Select
        """
        XCTAssertTrue(PromptScreen.hasSignIn(screen, kind: .agy))
        // Its banner says "not signed in" even when it is; only the menu counts.
        XCTAssertFalse(PromptScreen.hasSignIn("Welcome to the Antigravity CLI. You are currently not signed in.\n>", kind: .agy))
    }

    func testTakosServersJoinAgysGlobalConfigWithoutTouchingTheUsers() throws {
        let ht = "/Users/me/.tako/bin/ht"
        // An empty file (as agy leaves it) gets both servers.
        let fresh = try XCTUnwrap(AgyAdapter.mergedMCPConfig(existing: Data(), ht: ht, browserPort: 9339))
        let servers = try XCTUnwrap((try JSONSerialization.jsonObject(with: fresh) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertEqual((servers["tako"] as? [String: Any])?["args"] as? [String], ["mcp", "--only-in-tako"])
        XCTAssertEqual((servers["browser"] as? [String: Any])?["args"] as? [String], ["browser-mcp", "9339", "--only-in-tako"])
        XCTAssertEqual((servers["tako"] as? [String: Any])?["command"] as? String, ht)
        // Already there: nothing to write, so running agy sessions aren't made to reload.
        XCTAssertNil(AgyAdapter.mergedMCPConfig(existing: fresh, ht: ht, browserPort: 9339))
        // The browser moved to another port: only ours is rewritten.
        let moved = try XCTUnwrap(AgyAdapter.mergedMCPConfig(existing: fresh, ht: ht, browserPort: 9400))
        let movedServers = (try JSONSerialization.jsonObject(with: moved) as? [String: Any])?["mcpServers"] as? [String: Any]
        XCTAssertEqual((movedServers?["browser"] as? [String: Any])?["args"] as? [String], ["browser-mcp", "9400", "--only-in-tako"])
        // The user's own servers stay, and a server of theirs named "browser" is never replaced.
        let users = Data(#"{"mcpServers":{"sqlite":{"command":"sqlite-mcp"},"browser":{"command":"npx","args":["their-browser"]}},"other":1}"#.utf8)
        let merged = try XCTUnwrap(AgyAdapter.mergedMCPConfig(existing: users, ht: ht, browserPort: 9339))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let mergedServers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        XCTAssertEqual((mergedServers["sqlite"] as? [String: Any])?["command"] as? String, "sqlite-mcp")
        XCTAssertEqual((mergedServers["browser"] as? [String: Any])?["command"] as? String, "npx")
        XCTAssertNotNil(mergedServers["tako"])
        XCTAssertEqual(object["other"] as? Int, 1)
        // A file Tako can't read is left alone.
        XCTAssertNil(AgyAdapter.mergedMCPConfig(existing: Data("{not json".utf8), ht: ht, browserPort: 9339))
    }

    func testRegisteringWritesOnlyWhereAgyIsSetUp() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("config/mcp_config.json")
        AgyAdapter.registerMCP(ht: "/x/ht", browserPort: 9339, file: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "no ~/.gemini/config: agy isn't set up, nothing is written")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        AgyAdapter.registerMCP(ht: "/x/ht", browserPort: 9339, file: file)
        let servers = (try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["mcpServers"] as? [String: Any]
        XCTAssertEqual(Set(servers?.keys.map { $0 } ?? []), ["tako", "browser"])
    }

    func testAConfigTakoCannotReadOrDoesNotOwnIsNeverReplaced() throws {
        let odd = Data(#"{"mcpServers":["not","an","object"]}"#.utf8)
        XCTAssertNil(AgyAdapter.mergedMCPConfig(existing: odd, ht: "/x/ht", browserPort: 9339))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let users = Data(#"{"mcpServers":{"sqlite":{"command":"sqlite-mcp"}}}"#.utf8)

        // Unreadable is not the same as absent.
        let locked = folder.appendingPathComponent("locked.json")
        try users.write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        AgyAdapter.registerMCP(ht: "/x/ht", browserPort: 9339, file: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        XCTAssertEqual(try Data(contentsOf: locked), users)

        // A symlink into a dotfiles folder stays one, and its target gets the servers.
        let target = folder.appendingPathComponent("dotfiles.json"), link = folder.appendingPathComponent("link.json")
        try users.write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        AgyAdapter.registerMCP(ht: "/x/ht", browserPort: 9339, file: link)
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertTrue(String(decoding: try Data(contentsOf: target), as: UTF8.self).contains("only-in-tako"))
    }

    // MARK: - Kind, launch and processes

    func testTheKindRoundTrips() throws {
        XCTAssertEqual(SessionKind(rawValue: "agy"), .agy)
        XCTAssertTrue(SessionKind.agy.isAgent)
        XCTAssertTrue(SessionKind.agy.adapter is AgyAdapter)
        XCTAssertEqual(SessionKind.agy.badge, "agy")
        XCTAssertEqual(SessionKind.agy.displayName, "Antigravity")
        let decoded = try JSONDecoder().decode([SessionKind].self, from: JSONEncoder().encode([SessionKind.agy]))
        XCTAssertEqual(decoded, [.agy])
        XCTAssertTrue(ControlHandler.isAgentKind("agy"))
        XCTAssertTrue(SessionStore.sumiChoices.contains(.agy))
        XCTAssertTrue(SessionKind.agentAdapters.contains { $0.command == "agy" })
    }

    func testLaunchResumeAndATask() {
        let adapter = AgyAdapter()
        var spec = LaunchSpec(label: "api", kind: .agy, cwd: "/tmp")
        let fresh = adapter.launchCommand(for: spec, resume: false, options: "", extra: "", prompt: " -- 'fix the build'")
        XCTAssertTrue(fresh.hasSuffix("/agy' -i 'fix the build'\n"), fresh)
        spec.agentSessionId = "868fb50d-aa66-4254-a91d-7ca4c19cff40"
        let resumed = adapter.launchCommand(for: spec, resume: true, options: "", extra: "", prompt: "")
        XCTAssertTrue(resumed.hasSuffix("/agy' --conversation '868fb50d-aa66-4254-a91d-7ca4c19cff40'\n"), resumed)
        XCTAssertEqual(adapter.arguments(for: AgentOptions(mode: .acceptEdits, model: nil, effort: .high)), ["--effort", "high", "--mode", "accept-edits"])
        XCTAssertEqual(adapter.arguments(for: AgentOptions(mode: .fullAccess)), ["--dangerously-skip-permissions"])
        XCTAssertTrue(adapter.isCLIProcess(name: "agy", path: "/Users/me/.local/bin/agy", script: nil))
        XCTAssertFalse(adapter.isCLIProcess(name: "node", path: nil, script: nil))
    }

    func testTrustIsReadFromAgysSettings() {
        let home = "/Users/me"
        let settings: [String: Any] = ["trustedWorkspaces": ["/Users/me/Code", "/Users/me"]]
        XCTAssertTrue(FolderTrust.agyTrusts("/Users/me/Code/app", settings: settings, home: home))
        // Home's own entry doesn't count for folders under it (Tako asks rather than guess).
        XCTAssertFalse(FolderTrust.agyTrusts("/Users/me/Other/app", settings: settings, home: home))
        XCTAssertFalse(FolderTrust.agyTrusts("/Users/me/Code/app", settings: [:], home: home))
    }

    // MARK: - Screens and notifications

    private let approvalCard = """
    ● Called 1 MCP tool (spikeglobal/spike_ping) (ctrl+o to expand)
    MCP
    ────────────────────────────────────────────────────────────
    spikeglobal/spike_ping
    Allow calling this tool?
    > 1. Yes, allow tool call
      2. Yes, and always allow tool 'spikeglobal/spike_ping' in this conversation
      3. Yes, and always allow tool 'spikeglobal/spike_ping' (Persist to settings.json)
      4. No, deny tool call
      5. No, and always deny tool 'spikeglobal/spike_ping' in this conversation
      6. No, and always deny tool 'spikeglobal/spike_ping' (Persist to settings.json)
      ↑/↓ Navigate · tab Amend
    esc to cancel                                                     auto · Gemini 4 Neon · xhigh
    """

    func testAgysApprovalCardIsAnsweredByItsNumber() {
        XCTAssertTrue(PromptScreen.hasDialog(approvalCard, kind: .agy))
        XCTAssertEqual(PromptScreen.menu(approvalCard, kind: .agy).count, 6)
        XCTAssertEqual(PromptScreen.keys(for: .approve, screen: approvalCard, kind: .agy), ["1"])
        XCTAssertEqual(PromptScreen.keys(for: .always, screen: approvalCard, kind: .agy), ["2"])
        XCTAssertEqual(PromptScreen.keys(for: .deny, screen: approvalCard, kind: .agy), ["4"])
    }

    func testAPlainAngleBracketIsACursorOnlyForAgy() {
        // Claude quotes the user's messages with ">"; one starting "1." isn't a menu there.
        let claude = "> 1. Do you want the first thing\n  2. or the second\n❯ "
        XCTAssertTrue(PromptScreen.menu(claude, kind: .claude).isEmpty)
        XCTAssertFalse(PromptScreen.hasDialog(claude, kind: .claude))
        XCTAssertFalse(PromptScreen.hasDialog(claude))
    }

    func testAgysTrustPromptIsKnownAndAnsweredWithEnter() {
        let trust = """
        Accessing workspace:

        /private/tmp/ws3

        Do you trust the contents of this project?

        Antigravity CLI requires permission to read, edit, and execute files here.

        > Yes, I trust this folder
          No, exit

          ↑/↓ Navigate · enter Confirm
        """
        XCTAssertTrue(PromptScreen.hasTrustDialog(trust))
        XCTAssertEqual(PromptScreen.keys(for: .approve, screen: trust, kind: .agy), ["enter"])
        XCTAssertEqual(PromptScreen.keys(for: .deny, screen: trust, kind: .agy), ["esc"])
    }

    func testTheEmptyPromptAndItsModePlaceholderCountAsEmpty() {
        let placeholder = "────\n> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\n────\n? for shortcuts"
        XCTAssertTrue(PromptScreen.promptLineIsBlank(placeholder, kind: .agy))
        XCTAssertTrue(PromptScreen.promptLineIsBlank("────\n>\n────", kind: .agy))
        XCTAssertFalse(PromptScreen.promptLineIsBlank("────\n> fix the tests\n────", kind: .agy))
    }

    func testAgysNotificationsSayWhenItWaitsAndWhenItsDone() {
        let asks = reduceState(.working, kind: .agy, event: .terminalNotification(title: "", body: "Antigravity CLI needs tool confirmation"))
        XCTAssertEqual(asks, .needsInput("Antigravity CLI needs tool confirmation"))
        let done = reduceState(.working, kind: .agy, event: .terminalNotification(title: "", body: "Antigravity CLI is ready for input"))
        XCTAssertEqual(done, .idle)
        // Codex's notifications carry its reply, so agy's wording means nothing there.
        XCTAssertEqual(reduceState(.working, kind: .codex, event: .terminalNotification(title: "", body: "It needs approval from the team")), .idle)
    }
}
