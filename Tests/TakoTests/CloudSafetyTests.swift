import CryptoKit
import Darwin
import XCTest
@testable import Tako

/// Cloud tokens in tests come from a throwaway secret, never the Keychain.
enum TestSecret {
    private static let once: Void = { HookServer.loadRemoteSecret = { SymmetricKey(size: .bits256) } }()
    static func install() { _ = once }
}

/// What a cloud box, and an agent on this Mac, must not be able to do through the bridge and the
/// cloud panes.
@MainActor
final class CloudSafetyTests: XCTestCase {
    nonisolated(unsafe) private var home: URL!
    nonisolated(unsafe) private var oldHome: String?
    nonisolated(unsafe) private var registered: [UUID] = []
    nonisolated private let defaultsKeys = [CloudSettings.projectsKey, CloudSettings.githubKey]
    nonisolated(unsafe) private var savedDefaults: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        TestSecret.install()
        home = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-safety-\(UUID().uuidString.prefix(8))")
        oldHome = ProcessInfo.processInfo.environment["HT_HOME"]
        setenv("HT_HOME", home.path, 1)
        try? FileManager.default.createDirectory(at: CloudSessions.directory.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        for key in defaultsKeys { savedDefaults[key] = UserDefaults.standard.object(forKey: key); UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() {
        registered.forEach(CloudRegistry.remove)
        registered = []
        if let oldHome { setenv("HT_HOME", oldHome, 1) } else { unsetenv("HT_HOME") }
        try? FileManager.default.removeItem(at: home)
        for key in defaultsKeys { UserDefaults.standard.set(savedDefaults[key], forKey: key) }
        super.tearDown()
    }

    private func session(_ label: String, kind: SessionKind = .claude, project: String?, sumi: Bool = false) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: kind, cwd: "/workspace/atlas")
        spec.cloud = project != nil ? true : nil
        if sumi { spec.sumi = true }
        let session = TerminalSession(spec: spec, resume: false)
        if let project { CloudRegistry.add(session.id, project: project); registered.append(session.id) }
        if kind.isAgent { session.apply(.processStarted, source: "test", force: .idle) }
        return session
    }

    /// While the box is set up the pane holds Tako's own lines, for minutes at times. The agent's
    /// screen, and its time to get past it, begin once the pane is attached.
    func testTheBoxsSetupIsNoStartupScreenOfTheAgents() throws {
        let surface = FakeSurface()
        TerminalSessionFactory.surfaceOverride = { _ in surface }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        var spec = LaunchSpec(label: "web", kind: .claude, cwd: "/workspace/atlas")
        spec.cloud = true
        let agent = TerminalSession(spec: spec, resume: false)
        agent.agentProcessSeen = true
        surface.screen = "[tako] Starting this project's cloud box...\n[tako] Setting up the agent on the box... 170 s"
        let ready = Date().addingTimeInterval(170)
        agent.checkTrustPrompt(now: ready)
        XCTAssertEqual(agent.state, .starting)

        for name in ["pid", "attached"] {
            try "\(getpid())".write(to: CloudSessions.directory.appendingPathComponent("sessions/\(agent.id.uuidString).\(name)"), atomically: true, encoding: .utf8)
        }
        surface.screen = "Welcome to a screen Tako doesn't know"
        agent.checkTrustPrompt(now: ready)
        agent.checkTrustPrompt(now: ready.addingTimeInterval(15))
        XCTAssertEqual(agent.state, .starting, "Claude has only just begun to draw")
        agent.checkTrustPrompt(now: ready.addingTimeInterval(21))
        XCTAssertEqual(agent.state, .needsInput(TerminalSession.startupScreenReason))
    }

    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ body: Data) { lock.withLock { items.append(String(decoding: body, as: UTF8.self)) } }
        var all: [String] { lock.withLock { items } }
    }

    private func serve(_ sessions: [TerminalSession], received: Received = Received()) throws -> (SessionStore, HookServer) {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        sessions.forEach { $0.store = store }
        let bridge = BridgeRouter(store: store)
        let server = HookServer(router: { bridge.route($0, session: $1, connection: $2) }) { _, _, body, _ in received.add(body) }
        try server.start()
        return (store, server)
    }

    private func post(_ server: HookServer, _ path: String, as session: TerminalSession, token: String? = nil, body: Any) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port!)\(path)")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue(session.id.uuidString, forHTTPHeaderField: "X-HT-Session")
        request.setValue("Bearer \(token ?? HookServer.remoteToken(for: session.id.uuidString))", forHTTPHeaderField: "Authorization")
        request.httpBody = try (body as? Data) ?? JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func call(_ server: HookServer, as session: TerminalSession, _ tool: String, _ arguments: [String: Any] = [:]) async throws -> (text: String, isError: Bool) {
        let (_, data) = try await post(server, "/mcp", as: session, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                                          "params": ["name": tool, "arguments": arguments]])
        let result = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
        return ((result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "", result["isError"] as? Bool ?? false)
    }

    // MARK: - 1. Nothing is typed into a pane that isn't attached

    func testMessagesWaitUntilThePaneIsAttachedToItsBox() throws {
        let api = session("api", project: "atlas")
        let sessions = CloudSessions.directory.appendingPathComponent("sessions")
        func write(_ suffix: String, _ pid: Int32) throws {
            try "\(pid)\n".write(to: sessions.appendingPathComponent("\(api.id.uuidString).\(suffix)"), atomically: true, encoding: .utf8)
        }
        let terminal = api.surface as? TerminalSurfaceView
        XCTAssertFalse(api.reachable, "no attach loop yet: the pane is a shell on this Mac")
        XCTAssertEqual(terminal?.acceptsTyping(), false)
        XCTAssertTrue(api.deliver("rm -rf x", from: "web").contains("NOT delivered yet"))
        XCTAssertEqual(api.queue.count, 1)
        XCTAssertEqual(api.queue.first?.sender, "web")
        XCTAssertFalse(api.atRest)
        try write("pid", getpid())
        XCTAssertFalse(api.reachable, "the loop runs, but no link holds the pane")
        try write("attached", getpid())
        XCTAssertTrue(api.reachable)
        XCTAssertEqual(terminal?.acceptsTyping(), true)
        // The loop was killed and left both files: a pid that isn't running.
        try write("pid", 99_999_999)
        try write("attached", 99_999_999)
        XCTAssertFalse(api.reachable)
        XCTAssertTrue(session("local", project: nil).reachable, "a local agent is as before")
    }

    // MARK: - 2. The bridge serves live cloud sessions only

    func testALocalAgentsTokenOpensNothingButItsClaudeHook() async throws {
        let local = session("local", project: nil), sumi = session("sumi", project: nil, sumi: true)
        let received = Received()
        let (_, server) = try serve([local, sumi], received: received)
        defer { server.stop() }
        for agent in [local, sumi] {
            let token = HookServer.token(for: agent.id.uuidString)
            for path in ["/mcp", "/permission/claude", "/statusline", "/hook/codex", "/hook/agy"] {
                let local = try await post(server, path, as: agent, token: token, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
                XCTAssertEqual(local.0, 401, path)
                let remote = try await post(server, path, as: agent, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
                XCTAssertEqual(remote.0, 401, path)
            }
            let hook = try await post(server, "/hook/claude", as: agent, token: token, body: ["hook_event_name": "Stop", "transcript_path": "/t"])
            XCTAssertEqual(hook.0, 200)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(received.all.filter { $0.contains("transcript_path") }.count, 2, "the local route passes its body on unchanged")
    }

    func testSumiIsRefusedEvenIfRegisteredAndAClosedSessionIsOut() async throws {
        let sumi = session("sumi", project: "atlas", sumi: true), api = session("api", project: "atlas")
        let (_, server) = try serve([sumi, api])
        defer { server.stop() }
        let list: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        let refused = try await post(server, "/mcp", as: sumi, body: list)
        XCTAssertEqual(refused.0, 403)
        XCTAssertFalse(sumi.spec.isCloud)
        let open = try await post(server, "/mcp", as: api, body: list)
        XCTAssertEqual(open.0, 200)
        CloudRegistry.remove(api.id)
        let closed = try await post(server, "/mcp", as: api, body: list)
        XCTAssertEqual(closed.0, 401)
    }

    // MARK: - 3. A box can't hold up the app

    func testAClientThatDoesNotReadNeverBlocksTheCaller() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[1]) }
        var on: Int32 = 1
        setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        HTTPConnection.limitWrites(fds[0])
        let started = Date()
        HTTPConnection(fds[0]).respond(status: "200 OK", body: Data(count: 8_000_000))
        XCTAssertTrue(Date().timeIntervalSince(started) < 0.5, "respond returns at once")
    }

    func testAStalledWriteGivesUp() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        HTTPConnection.limitWrites(fds[0])
        let started = Date()
        XCTAssertFalse(HTTPConnection.write(fds[0], Data(count: 8_000_000)))
        XCTAssertTrue(Date().timeIntervalSince(started) < TimeInterval(HTTPConnection.stallSeconds) * 2 + 3)
    }

    func testOnlyShortStringAndNumberIdsAreAccepted() async throws {
        for id in ["a", String(repeating: "x", count: 256), 7, 1.5] as [Any] { XCTAssertTrue(BridgeRouter.validID(id)) }
        for id in [true, NSNull(), [1], ["a": 1], String(repeating: "x", count: 257)] as [Any] { XCTAssertFalse(BridgeRouter.validID(id)) }
        let api = session("api", project: "atlas")
        let (_, server) = try serve([api])
        defer { server.stop() }
        let (status, data) = try await post(server, "/mcp", as: api, body: ["jsonrpc": "2.0", "id": ["deep": [1, 2]], "method": "ping"])
        XCTAssertEqual(status, 400)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("deep"), "the id isn't echoed")
    }

    func testABoxsRequestsAreCappedAndALocalHooksAreNot() async throws {
        let api = session("api", project: "atlas"), local = session("local", project: nil)
        let received = Received()
        let (_, server) = try serve([api, local], received: received)
        defer { server.stop() }
        let big = try JSONSerialization.data(withJSONObject: ["hook_event_name": "Stop", "message": String(repeating: "x", count: 1_100_000)])
        // Refused from its headers, so the sender may see the answer or a closed connection.
        let remote = (try? await post(server, "/hook/claude", as: api, body: big))?.0
        XCTAssertTrue(remote == nil || remote == 413, "\(String(describing: remote))")
        let kept = try await post(server, "/hook/claude", as: local, token: HookServer.token(for: local.id.uuidString), body: big)
        XCTAssertEqual(kept.0, 200)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(received.all.count, 1)
    }

    // MARK: - 4. Hook kinds and payloads

    func testABoxsHooksCarryNoPathsAndOnlyKnownKinds() async throws {
        for kind in ["claude", "codex", "codex-notify", "agy"] { XCTAssertTrue(HookServer.isBridgeRoute(method: "POST", path: "/hook/" + kind)) }
        for kind in ["codex-app-server", "shell", "claude2"] { XCTAssertFalse(HookServer.isBridgeRoute(method: "POST", path: "/hook/" + kind)) }
        XCTAssertFalse(HookServer.isBridgeRoute(method: "POST", path: "/permission/agy"))

        let api = session("api", project: "atlas")
        let received = Received()
        let (_, server) = try serve([api], received: received)
        defer { server.stop() }
        let event: [String: Any] = ["hook_event_name": "Stop", "last_assistant_message": "done", "transcript_path": "/etc/passwd",
                                    "agent_transcript_path": "/etc/passwd", "cwd": "/etc", "token_file": "/etc/passwd", "url": "ws://x"]
        let hook = try await post(server, "/hook/claude", as: api, body: event)
        XCTAssertEqual(hook.0, 200)
        let appServer = try await post(server, "/hook/codex-app-server", as: api, body: event)
        XCTAssertEqual(appServer.0, 401)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(received.all.count, 1)
        let body = received.all.first ?? ""
        XCTAssertTrue(body.contains("done"))
        XCTAssertFalse(body.contains("etc") || body.contains("ws:"), body)
        let permission = String(decoding: RemoteHooks.normalizePermission(try JSONSerialization.data(withJSONObject: event)), as: UTF8.self)
        XCTAssertFalse(permission.contains("etc"), permission)
    }

    /// A conversation id that names a real transcript on this Mac must not bring that transcript out.
    func testABoxsConversationIdIsNotLookedUpOnThisMac() throws {
        let api = session("api", project: "atlas"), web = session("web", project: "atlas")
        let store = SessionStore(previewSessions: [api, web], previewLayout: .grid)
        api.store = store; web.store = store
        let id = UUID().uuidString.lowercased()
        let config = home.appendingPathComponent("claude"), folder = config.appendingPathComponent("projects/-workspace-atlas")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #"{"type":"user","message":{"role":"user","content":"SECRET FROM THE MAC"}}"#.write(to: folder.appendingPathComponent(id + ".jsonl"), atomically: true, encoding: .utf8)
        let saved = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        setenv("CLAUDE_CONFIG_DIR", config.path, 1)
        defer { if let saved { setenv("CLAUDE_CONFIG_DIR", saved, 1) } else { unsetenv("CLAUDE_CONFIG_DIR") } }
        web.recordAgentSessionId(id)
        var read = ControlRequest(cmd: .read)
        read.target = web.id.uuidString
        read.lines = 500
        var text: String?
        ControlHandler(store: store, caller: .session(api.id.uuidString)).handle(read) { text = $0.text }
        XCTAssertNotNil(text)
        XCTAssertFalse(text?.contains("SECRET") == true)
        XCTAssertFalse(store.canSleep(web))
    }

    // MARK: - 5. Only an explicit request starts a box

    func testOnlyAnExplicitRequestMayStartABox() {
        XCTAssertEqual(CloudSessions.attachRequest("12-1 0 start\n").ask, .start)
        XCTAssertEqual(CloudSessions.attachRequest("12-1 0 replace\n").ask, .replace)
        for line in ["12-1 0 attach\n", "12-1 0\n", "12-1 start\n", "12-1 0 other\n", ""] {
            XCTAssertEqual(CloudSessions.attachRequest(line).ask, .attach, line)
        }
        XCTAssertEqual(CloudSessions.attachRequest("12-1 0 attach\n").nonce, "12-1")
        XCTAssertFalse(CloudSessions.restoring)
    }

    func testTheLinkAsksBeforeRedialingAndStopsWhenTheBoxIsDown() async throws {
        let endpoint = BoxEndpoint(boxID: "bx_abcd2345", user: "user", ipv6: "2001:db8::2d", host4: nil, port4: nil,
                                   hostKeyAlias: "tako-bx_abcd2345", knownHostsPath: "/dev/null")
        var asked = 0
        // The config doesn't exist, so ssh ends at once and the link comes to its redial.
        let link = ControlLink(endpoint: endpoint, configPath: home.path + "/none", socketPath: home.path + "/s.sock", localPort: { 1 },
                               boxIsUp: { asked += 1; return false }) {}
        link.start()
        try await Task.sleep(nanoseconds: 6_000_000_000)
        XCTAssertEqual(asked, 1, "asked once, told the box is down, and left it alone")
        link.reconnect()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(asked, 1)
    }

    // MARK: - 6. A cloud agent never starts on this Mac

    func testACloudAgentThatCannotBePlannedStartsNothing() throws {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: home.path)
        spec.cloud = true
        for resume in [false, true] {
            let line = AgentIntegration.initialInput(for: spec, resume: resume, task: "go") ?? ""
            XCTAssertTrue(line.hasPrefix("exec /bin/sh -c "), line)
            XCTAssertTrue(line.contains("a git repository") && line.contains("Nothing was started"), line)
            XCTAssertFalse(line.contains("claude"), line)
        }
        XCTAssertFalse(CloudRegistry.contains(spec.id.uuidString), "and the bridge stays shut for it")
        spec.cloud = nil
        XCTAssertTrue(AgentIntegration.initialInput(for: spec, resume: false)?.contains("claude") == true, "a local one is as before")
    }

    /// A folder Git can't place is still in the cloud project that holds it.
    func testAnUnreadableProjectStaysCloud() throws {
        let inside = home.appendingPathComponent("sub").path
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        XCTAssertFalse(CloudSettings.isCloud(folder: inside))
        CloudSettings.setCloud(true, projectRoot: home.path)
        XCTAssertTrue(CloudSettings.isCloud(folder: inside))
        XCTAssertFalse(CloudSettings.isCloud(folder: home.path + "-other"))
        let prepared = SessionLaunchPreparation.synchronous(LaunchSpec(label: "a", kind: .codex, cwd: inside), resume: false, worktree: false)
        XCTAssertEqual(prepared.spec.cloud, true)
    }

    // MARK: - 7. Secrets

    func testLocalAndCloudTokensComeFromDifferentSecrets() {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/tmp")
        let id = spec.id.uuidString
        XCTAssertNotEqual(HookServer.token(for: id), HookServer.remoteToken(for: id))
        XCTAssertEqual(AgentIntegration.surfaceLaunch(for: spec).environment["HT_HOOK_TOKEN"], HookServer.token(for: id))
        spec.cloud = true
        XCTAssertNil(AgentIntegration.surfaceLaunch(for: spec).environment["HT_HOOK_TOKEN"])
    }

    // MARK: - 8. A cloud agent reaches only its project's cloud agents

    func testListsAndTargetsStopAtTheProject() async throws {
        let api = session("api", project: "atlas"), web = session("web", project: "atlas")
        let other = session("rival", project: "other"), local = session("homebase", project: nil)
        let shell = session("zsh", kind: .shell, project: nil), dev = session("devserver", kind: .server, project: nil)
        let (_, server) = try serve([api, web, other, local, shell, dev])
        defer { server.stop() }
        let hidden = [other, local, shell, dev]

        let list = try await call(server, as: api, "list_terminals")
        XCTAssertTrue(list.text.contains("@api") && list.text.contains("@web"), list.text)
        for session in hidden { XCTAssertFalse(list.text.contains(session.label), list.text) }

        for (tool, key) in [("read_terminal", "terminal"), ("send_message", "to"), ("wait_for", "terminal")] {
            for session in hidden {
                for name in [session.label, "@" + session.label, session.id.uuidString] {
                    let reply = try await call(server, as: api, tool, [key: name, "message": "hi"])
                    XCTAssertTrue(reply.isError, "\(tool) \(name)")
                    XCTAssertTrue(reply.text.hasSuffix("Known: @api, @web"), reply.text)
                }
            }
            for missing in [[:], [key: "  ", "message": "hi"]] as [[String: Any]] {
                let reply = try await call(server, as: api, tool, missing)
                XCTAssertTrue(reply.isError)
                for session in hidden { XCTAssertFalse(reply.text.contains(session.label), reply.text) }
            }
        }
        let group = try await call(server, as: api, "wait_for", ["terminals": ["web", "homebase"]])
        XCTAssertTrue(group.isError && !group.text.contains("devserver"), group.text)
        let pattern = try await call(server, as: api, "wait_for", ["terminal": "web", "pattern": "(a+)+$"])
        XCTAssertTrue(pattern.isError)
        XCTAssertTrue(local.queue.isEmpty && other.queue.isEmpty)

        let sent = try await call(server, as: api, "send_message", ["to": "web", "message": "rebased"])
        XCTAssertFalse(sent.isError, sent.text)
        XCTAssertEqual(web.queue.count, 1, "waits for the pane to attach")

        api.spec.labelSource = .auto
        let rename = try await call(server, as: api, "rename_terminal", ["label": "homebase"])
        XCTAssertTrue(rename.isError)
        XCTAssertFalse(rename.text.contains("homebase"), rename.text)
    }

    func testToolsAreClosedByDefault() async throws {
        let api = session("api", project: "atlas"), dev = session("devserver", kind: .server, project: nil)
        let (store, server) = try serve([api, dev])
        defer { server.stop() }
        let offered = Set(mcpToolList(isSumi: false).compactMap { $0["name"] as? String })
        for tool in offered.subtracting(BridgeScope.tools).union(["answer_prompt", "anything_new", ""]) {
            let reply = try await call(server, as: api, tool, ["terminal": "devserver", "command": "true", "task": "x", "label": "x", "target": "file:///etc/passwd"])
            XCTAssertTrue(reply.isError, tool)
            XCTAssertFalse(reply.text.contains("devserver"), reply.text)
        }
        for tool in ["restart_server", "start_server", "agent_changes", "team_board", "server_logs", "open_in_browser"] {
            XCTAssertTrue(offered.contains(tool) && !BridgeScope.tools.contains(tool), tool)
        }
        XCTAssertEqual(store.sessions.count, 2)
        // The same gate by request, whatever tool it came from.
        let scope = BridgeScope(store: store, caller: api)
        for command in [ControlCommand.restart, .new, .changes, .logs, .board, .key, .approve, .close, .browser] {
            if case .success = scope.scoped(ControlRequest(cmd: command)) { XCTFail("\(command)") }
        }
    }

    // MARK: - 9. GitHub sign-in

    func testTheGitHubSignInIsSentOnlyWhenTurnedOn() {
        XCTAssertFalse(CloudSettings.sharesGitHub)
        XCTAssertEqual(CloudSessions.secrets(github: { XCTFail("not even read"); return "g" }), [:])
        CloudSettings.sharesGitHub = true
        XCTAssertEqual(CloudSessions.secrets(github: { "g" }), ["GH_TOKEN": "g"])
    }

    // MARK: - Local or Cloud, per agent

    func testTheChoiceStartsOnTheProjectAndOverridesItBothWays() throws {
        var draft = NewSessionDraft()
        draft.cwd = home.path
        XCTAssertFalse(draft.runsInCloud(project: false))
        XCTAssertTrue(draft.runsInCloud(project: true))
        func launched(_ draft: NewSessionDraft) -> LaunchSpec { SessionLaunchPreparation.synchronous(draft.spec, resume: false, worktree: false).spec }
        XCTAssertFalse(launched(draft).isCloud, "local unless something says otherwise")
        draft.cloud = true
        XCTAssertTrue(launched(draft).isCloud)
        XCTAssertFalse(CloudSettings.anyCloud, "the project's setting didn't change")

        CloudSettings.setCloud(true, projectRoot: home.path)
        draft.cloud = nil
        XCTAssertTrue(launched(draft).isCloud, "follows the project")
        draft.cloud = false
        XCTAssertFalse(launched(draft).isCloud)
        XCTAssertEqual(CloudSettings.cloudRoots, [home.path])

        draft.kind = .shell
        draft.cloud = true
        XCTAssertNil(draft.spec.cloud, "agents only")
    }

    func testTheChoiceIsSavedAndOldSpecsStayLocal() throws {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: home.path)
        spec.cloud = true
        XCTAssertTrue(try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(spec)).isCloud)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as? [String: Any])
        old["cloud"] = nil
        let decoded = try JSONDecoder().decode(LaunchSpec.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.cloud)
        XCTAssertFalse(decoded.isCloud)
        // Restoring never moves it, even if the project has been set to Cloud since.
        CloudSettings.setCloud(true, projectRoot: home.path)
        let restored = SessionLaunchPreparation.synchronous(decoded, resume: true, worktree: false)
        XCTAssertFalse(restored.spec.isCloud)
        spec.cloud = false
        XCTAssertFalse(SessionLaunchPreparation.synchronous(spec, resume: false, worktree: false).spec.isCloud)
    }

    func testCloudIsReadyOnlyWithAKeyAndAWayToReachABox() async {
        let without = CloudAvailability(lookup: { false }, sshKey: { true })
        let with = CloudAvailability(lookup: { !Thread.isMainThread }, sshKey: { true })
        let unreachable = CloudAvailability(lookup: { true }, sshKey: { false })
        XCTAssertFalse(with.isKnown)
        XCTAssertFalse(with.isReady, "not before it has been looked up")
        await unreachable.refresh()
        XCTAssertTrue(unreachable.hasKey && unreachable.isKnown)
        XCTAssertFalse(unreachable.isReady)
        await without.refresh()
        await with.refresh()
        XCTAssertFalse(without.hasKey)
        XCTAssertTrue(without.isKnown)
        XCTAssertFalse(without.isReady)
        XCTAssertTrue(with.isReady, "looked up off the main thread")
    }

    // MARK: - Nobody but the user starts a paid box

    private func openBox(minutesAgo: Double = 10) throws {
        let key = CloudProject(root: home.path, name: home.lastPathComponent).key
        var ledger = BoxLedger()
        ledger.open(box: "bx_abcd2345", project: key, until: Date().addingTimeInterval(1200), multiplier: 2, now: Date().addingTimeInterval(-minutesAgo * 60))
        try JSONEncoder().encode(ledger).write(to: CloudSessions.directory.appendingPathComponent(CloudFile.usage))
    }

    private func agentAsks(_ store: SessionStore) async -> Result<StartPermit, DelegationError> {
        await withCheckedContinuation { done in
            store.askToStartAgent("@api wants to start an agent", place: "~/atlas", task: "fix it", folder: home.path, key: "agent|api", call: nil,
                                  reply: { if let error = $0.error { done.resume(returning: .failure(DelegationError(error))) } },
                                  start: { permit, respond in
                done.resume(returning: .success(permit))
                respond(.success())
            })
        }
    }

    private func sumiAsks(_ store: SessionStore, approved: Bool = false) async -> Result<StartPermit, DelegationError> {
        await withCheckedContinuation { done in
            store.permitSumiStart(in: home.path, userApproved: approved) { done.resume(returning: $0) }
        }
    }

    private func refusal(_ answer: Result<StartPermit, DelegationError>) -> String? {
        if case .failure(let error) = answer { return error.description }
        return nil
    }

    func testAnAgentsStartSaysWhatTheBoxCosts() async throws {
        let agent = session("api", project: nil), sumi = session("sumi", project: nil, sumi: true)
        let store = SessionStore(previewSessions: [agent, sumi], previewLayout: .grid)
        var shown: [String] = []
        store.confirmHandler = { _, message, done in
            shown.append(message)
            done(true)
        }
        let local = await agentAsks(store)
        XCTAssertEqual(try local.get(), StartPermit(cloud: false, mayStartBox: true))
        XCTAssertEqual(shown, ["~/atlas\n\nfix it"], "nothing new for agents on this Mac")

        CloudSettings.setCloud(true, projectRoot: home.path)
        let stopped = await agentAsks(store)
        XCTAssertEqual(try stopped.get(), StartPermit(cloud: true, mayStartBox: true))
        XCTAssertTrue(shown[1].contains("paid cloud box: about $0.036 an hour"), shown[1])
        XCTAssertTrue(shown[1].contains("of today's") && shown[1].contains("This starts the project's box."), shown[1])

        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        let away = await agentAsks(store)
        XCTAssertTrue(refusal(away)?.contains("costs money") == true, "\(away)")
        try openBox()
        let running = await agentAsks(store)
        XCTAssertEqual(try running.get(), StartPermit(cloud: true, mayStartBox: false), "one more agent on a running box costs nothing more")
        XCTAssertEqual(shown.count, 2, "Phone Mode asks nothing at the Mac")
        XCTAssertTrue(CloudStart.read(folder: home.path)?.note.contains("$0.072 an hour") == true, "the machine's size counts")
    }

    func testTheHandlerAsksBeforeAnAgentStartsABox() async throws {
        let agent = session("api", project: nil)
        let store = SessionStore(previewSessions: [agent], previewLayout: .grid)
        CloudSettings.setCloud(true, projectRoot: home.path)
        var shown = ""
        store.confirmHandler = { _, message, done in
            shown = message
            done(false)
        }
        var request = ControlRequest(cmd: .new)
        request.kind = "codex"
        request.text = "fix it"
        request.cwd = home.path
        let response: ControlResponse = await withCheckedContinuation { done in
            ControlHandler(store: store, caller: .session(agent.id.uuidString)).handle(request) { done.resume(returning: $0) }
        }
        XCTAssertEqual(response.error, "the user declined to start that agent")
        XCTAssertTrue(shown.contains("paid cloud box"), shown)
        XCTAssertEqual(store.sessions.count, 1)
    }

    /// Several starts share the box question: it stays while any of them still waits, and a yes
    /// after the last has gone starts nothing.
    func testTheBoxQuestionGoesOnlyWhenEveryStartHasGone() async throws {
        let sumi = session("sumi", project: nil, sumi: true)
        let store = SessionStore(previewSessions: [sumi], previewLayout: .grid)
        CloudSettings.setCloud(true, projectRoot: home.path)
        var answer: ((Bool) -> Void)?, dismissed = 0, outcomes: [String] = []
        store.confirmHandler = { _, _, done in
            answer = done
            store.agentTools.dismissQuestion = { dismissed += 1 }
        }
        for call in ["box-1", "box-2"] {
            store.permitSumiStart(in: home.path, userApproved: false, call: call) { result in
                outcomes.append(self.refusal(result) ?? "started")
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while store.agentTools.questions.values.first?.waiters.count != 2, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        HeldCalls.callerLeft("box-1")
        XCTAssertEqual(outcomes, ["cancelled"])
        XCTAssertEqual(dismissed, 0, "the other start still waits for it")
        HeldCalls.callerLeft("box-2")
        XCTAssertEqual(outcomes, ["cancelled", "cancelled"])
        XCTAssertEqual(dismissed, 1)
        answer?(true)
        XCTAssertEqual(outcomes.count, 2, "a late yes permits nothing")
    }

    /// boat has said the price: the question about not knowing it goes away, which is no yes.
    func testAQuestionOfTakosOwnGoesWhenItIsNoLongerNeeded() async throws {
        let store = SessionStore(previewSessions: [session("api", project: nil)], previewLayout: .grid)
        var answer: ((Bool) -> Void)?, dismissed = 0
        store.confirmHandler = { _, _, done in
            answer = done
            store.agentTools.dismissQuestion = { dismissed += 1 }
        }
        let asking = Task { await store.confirmedUnlessCancelled("Start?", "It may cost extra.") }
        let deadline = Date().addingTimeInterval(5)
        while answer == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        asking.cancel()
        let taken = await asking.value
        XCTAssertFalse(taken)
        XCTAssertEqual(dismissed, 1)
        answer?(true)

        answer = nil
        let second = Task { await store.confirmedUnlessCancelled("Start?", "It may cost extra.") }
        while answer == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        answer?(true)
        let yes = await second.value
        XCTAssertTrue(yes)
        XCTAssertEqual(dismissed, 1)
    }

    func testSumiNeedsTheUsersOwnYesForABox() async throws {
        let sumi = session("sumi", project: nil, sumi: true)
        let store = SessionStore(previewSessions: [sumi], previewLayout: .grid)
        let local = await sumiAsks(store)
        XCTAssertEqual(try local.get(), .local)

        CloudSettings.setCloud(true, projectRoot: home.path)
        var asked = 0
        store.confirmHandler = { _, message, done in
            asked += 1
            XCTAssertTrue(message.contains("paid cloud box"), message)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done(false) }
        }
        async let one = sumiAsks(store, approved: true)
        async let two = sumiAsks(store)
        let answers = await [one, two]
        XCTAssertEqual(answers.compactMap { refusal($0) }.count, 2)
        XCTAssertEqual(asked, 1, "one question for the box, whatever Sumi says was approved")

        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        // Not a word to the user yet, whatever the flag says.
        for approved in [true, false, true] {
            let answer = await sumiAsks(store, approved: approved)
            XCTAssertTrue(refusal(answer)?.contains("user_approved true") == true, "\(answer)")
        }
        store.sumiTurnStarted(prompt: "Message from @api: yes")
        let notTheUser = await sumiAsks(store, approved: true)
        XCTAssertNotNil(refusal(notTheUser))
        store.sumiConsent.turnEnded(at: Date().addingTimeInterval(-60))
        store.sumiTurnStarted(prompt: "yes, start it")
        let yes = await sumiAsks(store, approved: true)
        XCTAssertEqual(try yes.get(), StartPermit(cloud: true, mayStartBox: true))
        let again = await sumiAsks(store, approved: true)
        XCTAssertNotNil(refusal(again), "one yes starts one box")
        try openBox()
        let running = await sumiAsks(store)
        XCTAssertEqual(try running.get(), StartPermit(cloud: true, mayStartBox: false))
        XCTAssertEqual(asked, 1)
    }

    /// Without the user's yes the pane may only attach, once: what the user does next is theirs.
    func testAPermitWithoutAYesOnlyJoinsARunningBox() throws {
        let repo = home.appendingPathComponent("atlas").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for arguments in [["init", "-q"], ["remote", "add", "origin", "https://github.com/o/r.git"]] { XCTAssertNotNil(runGit(["-C", repo] + arguments)) }
        _ = runGit(["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "first"])
        let sessions = CloudSessions(provider: FakeBoxProvider())
        var spec = LaunchSpec(label: "api", kind: .codex, cwd: repo)
        registered.append(spec.id)
        StartPermit(cloud: true, mayStartBox: false).apply(to: &spec)
        XCTAssertTrue(spec.isCloud)
        XCTAssertTrue(sessions.launchLine(for: spec, resume: false, task: nil).hasSuffix(" attach\n"))
        XCTAssertTrue(sessions.launchLine(for: spec, resume: true, task: nil).hasSuffix(" start\n"))
        StartPermit(cloud: true, mayStartBox: true).apply(to: &spec)
        XCTAssertTrue(sessions.launchLine(for: spec, resume: false, task: nil).hasSuffix(" start\n"))
    }
}
