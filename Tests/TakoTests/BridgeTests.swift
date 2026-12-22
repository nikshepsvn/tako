import XCTest
@testable import Tako

/// The bridge for agents on cloud boxes: token auth, MCP over HTTP with the same tool table as
/// `ht mcp`, hooks and permission requests for any agent kind, and the generated box files.
/// Who may use it, and what a cloud agent may reach, is in CloudSafetyTests.
@MainActor
final class BridgeTests: XCTestCase {
    nonisolated(unsafe) private var registered: [UUID] = []

    override func setUp() {
        super.setUp()
        TestSecret.install()
    }

    override func tearDown() {
        registered.forEach(CloudRegistry.remove)
        registered = []
        SessionStore.channelsEnabledOverride = nil
        super.tearDown()
    }

    private func fixture() throws -> (SessionStore, TerminalSession, HookServer, Received) {
        SessionStore.channelsEnabledOverride = true
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace/atlas")
        spec.cloud = true
        let api = TerminalSession(spec: spec, resume: false)
        api.apply(.processStarted, source: "test", force: .idle)
        CloudRegistry.add(api.id, project: "atlas")
        registered.append(api.id)
        let store = SessionStore(previewSessions: [api], previewLayout: .grid)
        api.store = store
        let received = Received()
        let bridge = BridgeRouter(store: store)
        let server = HookServer(router: { bridge.route($0, session: $1, connection: $2) }) { source, session, body, _ in
            received.add(source, session, String(decoding: body, as: UTF8.self))
        }
        try server.start()
        return (store, api, server, received)
    }

    final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, String, String)] = []
        func add(_ source: String, _ session: String, _ body: String) { lock.withLock { items.append((source, session, body)) } }
        var all: [(String, String, String)] { lock.withLock { items } }
    }

    private func post(_ server: HookServer, _ path: String, session: String?, token: String?, body: Any,
                      origin: String? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port!)\(path)")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        if let session { request.setValue(session, forHTTPHeaderField: "X-HT-Session") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try (body as? Data) ?? JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func rpc(_ id: Int, _ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    }

    private func result(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
    }

    private func canonical(_ value: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    // MARK: - Auth

    func testOnlyTheSessionsOwnTokenGetsIn() async throws {
        let (_, api, server, _) = try fixture()
        defer { server.stop() }
        let id = api.id.uuidString, token = HookServer.remoteToken(for: id)
        let initialize = rpc(1, "initialize", ["protocolVersion": "2025-06-18"])
        let valid = try await post(server, "/mcp", session: id, token: token, body: initialize)
        XCTAssertEqual(valid.0, 200)
        let forged = try await post(server, "/mcp", session: id, token: "forged", body: initialize)
        XCTAssertEqual(forged.0, 401)
        let missing = try await post(server, "/mcp", session: id, token: nil, body: initialize)
        XCTAssertEqual(missing.0, 401)
        let other = try await post(server, "/mcp", session: UUID().uuidString, token: token, body: initialize)
        XCTAssertEqual(other.0, 401, "a token is good only for its own session")
        let browser = try await post(server, "/mcp", session: id, token: token, body: initialize, origin: "http://evil.example")
        XCTAssertEqual(browser.0, 403, "a web page can't reach the bridge")
        let unknown = try await post(server, "/mcp", session: UUID().uuidString.lowercased(), token: nil, body: initialize)
        XCTAssertEqual(unknown.0, 401)
    }

    func testOnlyBridgeRoutesAreAuthorized() {
        XCTAssertTrue(HookServer.isBridgeRoute(method: "POST", path: "/mcp"))
        XCTAssertTrue(HookServer.isBridgeRoute(method: "GET", path: "/mcp"))
        XCTAssertTrue(HookServer.isBridgeRoute(method: "POST", path: "/hook/codex-notify"))
        XCTAssertTrue(HookServer.isBridgeRoute(method: "POST", path: "/permission/codex"))
        XCTAssertFalse(HookServer.isBridgeRoute(method: "POST", path: "/hook/../x"))
        XCTAssertFalse(HookServer.isBridgeRoute(method: "GET", path: "/hook/claude"))
        XCTAssertFalse(HookServer.isBridgeRoute(method: "POST", path: "/other"))
    }

    // MARK: - MCP

    func testInitializeAndToolsListComeFromTheSharedTable() async throws {
        let (_, api, server, _) = try fixture()
        defer { server.stop() }
        let id = api.id.uuidString, token = HookServer.remoteToken(for: id)
        let (_, initData) = try await post(server, "/mcp", session: id, token: token, body: rpc(1, "initialize", ["protocolVersion": "2025-06-18"]))
        let initialized = result(initData)
        XCTAssertEqual(initialized["protocolVersion"] as? String, "2025-06-18")
        let instructions = initialized["instructions"] as? String ?? ""
        XCTAssertTrue(instructions.contains("@api"))
        XCTAssertFalse(instructions.contains("heavy --"), "no ht on the box")

        let (_, listData) = try await post(server, "/mcp", session: id, token: token, body: rpc(2, "tools/list"))
        let tools = result(listData)["tools"] as? [[String: Any]] ?? []
        let shared = mcpToolList(isSumi: false).filter { BridgeScope.tools.contains($0["name"] as? String ?? "") }
        XCTAssertEqual(canonical(tools), canonical(shared), "the same definitions `ht mcp` lists, for the tools a box has")
        XCTAssertEqual(tools.count, 10)

        let (status, body) = try await post(server, "/mcp", session: id, token: token, body: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertEqual(status, 202)
        XCTAssertTrue(body.isEmpty)
    }

    func testAToolCallActsAsTheTokensSession() async throws {
        let (_, api, server, _) = try fixture()
        defer { server.stop() }
        let id = api.id.uuidString, token = HookServer.remoteToken(for: id)
        let (_, data) = try await post(server, "/mcp", session: id, token: token,
                                       body: rpc(3, "tools/call", ["name": "set_status", "arguments": ["text": "migrating"]]))
        XCTAssertEqual(result(data)["isError"] as? Bool, false)
        XCTAssertEqual(api.agentStatus, "migrating")

        let (_, listed) = try await post(server, "/mcp", session: id, token: token, body: rpc(4, "tools/call", ["name": "list_terminals"]))
        let text = ((result(listed)["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(text.contains("@api [claude]") && text.contains("← you"), text)
    }

    func testToolsThatWouldRunOnTheMacAreRefused() async throws {
        let (store, api, server, _) = try fixture()
        defer { server.stop() }
        let id = api.id.uuidString, token = HookServer.remoteToken(for: id)
        let before = store.sessions.count
        let (_, data) = try await post(server, "/mcp", session: id, token: token,
                                       body: rpc(5, "tools/call", ["name": "start_server", "arguments": ["label": "x", "command": "true"]]))
        XCTAssertEqual(result(data)["isError"] as? Bool, true)
        XCTAssertEqual(store.sessions.count, before)
    }

    // MARK: - Hooks and permissions

    func testHooksOfAnyKindAreForwarded() async throws {
        let (_, api, server, received) = try fixture()
        defer { server.stop() }
        let id = api.id.uuidString
        let (status, _) = try await post(server, "/hook/codex", session: id, token: HookServer.remoteToken(for: id), body: ["hook_event_name": "Stop"])
        XCTAssertEqual(status, 200)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(received.all.contains { $0.0 == "codex" && $0.1 == id && $0.2.contains("Stop") })
    }

    func testAPermissionRequestIsHeldUntilTheUserDecides() async throws {
        let (store, api, server, _) = try fixture()
        defer { server.stop() }
        let id = api.id.uuidString
        Task { @MainActor in
            while !api.hasHookApproval { try await Task.sleep(nanoseconds: 50_000_000) }
            _ = store.answer(api, .approve)
        }
        let payload = ["hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "pnpm test"]] as [String: Any]
        let (status, data) = try await post(server, "/permission/claude", session: id, token: HookServer.remoteToken(for: id), body: payload)
        XCTAssertEqual(status, 200)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("allow"))
    }

    // MARK: - Box files

    func testGeneratedClaudeConfigPointsAtTheBridge() throws {
        let config = RemoteAgentConfig(port: 7777, home: "/home/user")
        let mcp = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(config.claudeMCPConfig().utf8)) as? [String: Any])
        let tako = try XCTUnwrap((mcp["mcpServers"] as? [String: Any])?["tako"] as? [String: Any])
        XCTAssertEqual(tako["type"] as? String, "http")
        XCTAssertEqual(tako["url"] as? String, "http://127.0.0.1:7777/mcp")
        XCTAssertEqual((tako["headers"] as? [String: String])?["Authorization"], "Bearer ${HT_HOOK_TOKEN}")

        let browser = (mcp["mcpServers"] as? [String: Any])?["browser"] as? [String: Any]
        XCTAssertEqual(browser?["url"] as? String, "http://127.0.0.1:7777/browser")
        XCTAssertEqual(browser?["headers"] as? [String: String], tako["headers"] as? [String: String])
        var without = config
        without.offersBrowser = false
        XCTAssertFalse(without.claudeMCPConfig().contains("browser") || without.codexWrapper().contains("mcp_servers.browser"))

        XCTAssertTrue(config.claudeWrapper().contains(" --no-chrome "))

        let literal = config.claudeMCPConfig(credentials: .literal(sessionID: "S", token: "T"))
        XCTAssertTrue(literal.contains("Bearer T") && literal.contains("\"S\""))

        let settings = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(config.claudeSettings().utf8)) as? [String: Any])
        let local = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(ClaudeAdapter.settings(hookPort: 1).utf8)) as? [String: Any])
        XCTAssertEqual(Set(((settings["hooks"] as? [String: Any]) ?? [:]).keys), Set(((local["hooks"] as? [String: Any]) ?? [:]).keys),
                       "the box follows the same hook events as the Mac")
        // Read from the parsed JSON: JSONSerialization writes "/" as "\\/" in the raw text.
        let permission = ((settings["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]]
        XCTAssertEqual(permission?.first?["command"] as? String, "'/home/user/.tako/bin/ht' permission claude")
        // Through the shim, which keeps an event that finds no tunnel; an HTTP hook would lose it.
        for event in RemoteAgentConfig.claudeHookEvents {
            let hook = ((settings["hooks"] as? [String: Any])?[event] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]]
            XCTAssertEqual(hook?.first?["command"] as? String, "'/home/user/.tako/bin/ht' hook claude", event)
        }
    }

    func testGeneratedCodexWrapperUsesHTTPMCPAndTrustedHooks() {
        let config = RemoteAgentConfig(port: 7777, home: "/home/user")
        let wrapper = config.codexWrapper()
        XCTAssertTrue(wrapper.contains("mcp_servers.tako.url=\"http://127.0.0.1:7777/mcp\""))
        XCTAssertTrue(wrapper.contains("mcp_servers.tako.bearer_token_env_var=\"HT_HOOK_TOKEN\""))
        XCTAssertTrue(wrapper.contains("mcp_servers.tako.env_http_headers={\"X-HT-Session\"=\"HT_SESSION_ID\"}"))
        XCTAssertTrue(wrapper.contains("mcp_servers.browser.url=\"http://127.0.0.1:7777/browser\""))
        XCTAssertTrue(wrapper.contains("mcp_servers.browser.bearer_token_env_var=\"HT_HOOK_TOKEN\""))
        XCTAssertTrue(wrapper.contains(CodexAdapter.hookHash(event: "stop", command: "/home/user/.tako/bin/ht hook codex", timeout: 10)))
        XCTAssertFalse(wrapper.contains("command=\"$HT_DIR"), "no Mac paths")
        XCTAssertEqual(Set(config.files().map(\.path)), ["/home/user/.tako/bin/ht", "/home/user/.tako/bin/claude", "/home/user/.tako/bin/codex",
                                                          "/home/user/.tako/claude-settings.json", "/home/user/.tako/mcp.json",
                                                          // agy, added with the cloud branch
                                                          "/home/user/.tako/bin/agy", "/home/user/.tako/agy-mcp.json",
                                                          "/home/user/.tako/agy/.agents/plugins/tako/plugin.json",
                                                          "/home/user/.tako/agy/.agents/plugins/tako/hooks.json"])
    }
}
