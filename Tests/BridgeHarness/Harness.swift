import CryptoKit
import Foundation

// Drives the real HookServer + BridgeRouter + MCPServerCore + RemoteAgentConfig over loopback.
// `harness` runs the checks; `harness serve <dir>` keeps a server up for real CLIs.

nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    print((ok ? "PASS " : "FAIL ") + name + (ok ? "" : "  -- " + detail()))
    if !ok { failures += 1 }
}

final class Hooks: @unchecked Sendable {
    var received: [(String, String, String)] = []
    let lock = NSLock()
    func add(_ v: (String, String, String)) { lock.withLock { received.append(v) } }
    func all() -> [(String, String, String)] { lock.withLock { received } }
}

@MainActor
func makeServer(_ store: SessionStore, hooks: Hooks) throws -> HookServer {
    let bridge = BridgeRouter(store: store)
    let server = HookServer(router: { bridge.route($0, session: $1, connection: $2) }) { source, session, body, _ in
        hooks.add((source, session, String(decoding: body, as: UTF8.self)))
    }
    try server.start()
    Bridge.port = server.port
    return server
}

func post(_ port: UInt16, _ path: String, session: String?, token: String?, body: Any, origin: String? = nil,
          timeout: TimeInterval = 10) async throws -> (Int, Data, [AnyHashable: Any]) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: timeout)
    request.httpMethod = "POST"
    if let session { request.setValue(session, forHTTPHeaderField: "X-HT-Session") }
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = body is Data ? body as! Data : try JSONSerialization.data(withJSONObject: body)
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    return (http.statusCode, data, http.allHeaderFields)
}

func rpc(_ id: Int, _ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
    ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
}

func object(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }

func canonical(_ value: Any) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
}

@MainActor
func runChecks(scratch: String) async throws {
    let store = SessionStore()
    let api = TerminalSession(label: "api", kind: .claude, cwd: "/work/atlas")
    let shellSession = TerminalSession(label: "sh", kind: .shell, cwd: "/work")
    store.sessions = [api, shellSession]
    CloudRegistry.add(api.id, project: "atlas")
    let hooks = Hooks()
    let server = try makeServer(store, hooks: hooks)
    defer { server.stop() }
    let port = server.port!
    let id = api.id.uuidString, token = HookServer.remoteToken(for: id)

    // 1. Token auth.
    let initialize = rpc(1, "initialize", ["protocolVersion": "2025-06-18"])
    var (status, data, _) = try await post(port, "/mcp", session: id, token: token, body: initialize)
    check(status == 200, "valid token: 200", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: id, token: "forged", body: initialize)
    check(status == 401, "forged token: 401", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: id, token: nil, body: initialize)
    check(status == 401, "missing token: 401", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: nil, token: token, body: initialize)
    check(status == 401, "missing session header: 401", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: shellSession.id.uuidString, token: token, body: initialize)
    check(status == 401, "another session's token: 401", "\(status)")
    (status, _, _) = try await post(port, "/elsewhere", session: id, token: token, body: initialize)
    check(status == 401, "path outside the bridge: 401", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: id, token: token, body: initialize, origin: "http://evil.example")
    check(status == 403, "foreign Origin: 403", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: shellSession.id.uuidString, token: HookServer.remoteToken(for: shellSession.id.uuidString), body: initialize)
    check(status == 401, "a session that isn't a live cloud agent is refused: 401", "\(status)")
    check(EventLog.lines.contains { $0.contains("401") }, "refusals are logged")

    // 2. initialize.
    (_, data, _) = try await post(port, "/mcp", session: id, token: token, body: initialize)
    let result = object(data)["result"] as? [String: Any] ?? [:]
    check(result["protocolVersion"] as? String == "2025-06-18", "initialize echoes the protocol version")
    let instructions = result["instructions"] as? String ?? ""
    check(instructions.contains("@api") && !instructions.contains("heavy --"), "instructions name the session, no ht heavy", instructions)

    // 3. tools/list: the shared table, and the same bytes the stdio `ht mcp` lists.
    (_, data, _) = try await post(port, "/mcp", session: id, token: token, body: rpc(2, "tools/list"))
    let tools = (object(data)["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    func boxes(_ list: [[String: Any]]) -> [[String: Any]] { list.filter { BridgeScope.tools.contains($0["name"] as? String ?? "") } }
    check(tools.count == BridgeScope.tools.count && canonical(tools) == canonical(boxes(mcpToolList(isSumi: false))), "tools/list is the shared table, cut to a box's tools")
    let stdio = (try? String(contentsOfFile: scratch + "/ht.out", encoding: .utf8))?.split(separator: "\n")
        .map { object(Data($0.utf8)) }.first { ($0["id"] as? Int) == 2 }
    let stdioTools = (stdio?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
    check(stdioTools.map { canonical(boxes($0)) == canonical(tools) } ?? false, "tools/list matches stdio ht mcp (\(tools.count) tools)")

    // 4. tools/call round trip, as the session.
    store.received = []
    (_, data, _) = try await post(port, "/mcp", session: id, token: token,
                                  body: rpc(3, "tools/call", ["name": "set_status", "arguments": ["text": "migrating"]]))
    let call = object(data)["result"] as? [String: Any] ?? [:]
    let text = ((call["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    check(text == "status set: migrating" && call["isError"] as? Bool == false, "set_status round trip", canonical(call))
    let seen = store.received.first { $0.0.cmd == .status }
    check(seen?.0.from == id && seen?.1 == .session(id), "handled as the token's session")
    (_, data, _) = try await post(port, "/mcp", session: id, token: token, body: rpc(4, "tools/call", ["name": "list_terminals"]))
    let listed = (((object(data)["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    check(listed.contains("@api [claude] idle") && listed.contains("← you"), "list_terminals marks the caller", listed)
    check(!listed.contains("@sh"), "and shows nothing that isn't a cloud agent of its project", listed)
    (_, data, _) = try await post(port, "/mcp", session: id, token: token,
                                  body: rpc(5, "tools/call", ["name": "start_server", "arguments": ["label": "x", "command": "rm -rf ~"]]))
    let refused = object(data)["result"] as? [String: Any] ?? [:]
    check(refused["isError"] as? Bool == true && !store.received.contains { $0.0.cmd == .new }, "start_server refused for remote agents")
    AgentBrowser.agentsMayUseOutsideChrome = true
    (_, data, _) = try await post(port, "/mcp", session: id, token: token, body: rpc(6, "tools/list"))
    let withChrome = (object(data)["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    AgentBrowser.agentsMayUseOutsideChrome = false
    check(withChrome.count == tools.count + 1 && withChrome.contains { $0["name"] as? String == AskChrome.name }, "ask_chrome is listed only with the Chrome setting on")
    (_, data, _) = try await post(port, "/mcp", session: id, token: token, body: rpc(7, "tools/call", ["name": AskChrome.name, "arguments": ["task": "read a title"]]))
    check(canonical(object(data)["result"] ?? [:]).contains("@api asked: read a title"), "ask_chrome goes to the token's own helper", canonical(object(data)))
    (status, data, _) = try await post(port, "/mcp", session: id, token: token, body: ["jsonrpc": "2.0", "method": "notifications/initialized"])
    check(status == 202 && data.isEmpty, "notification: 202, no body", "\(status)")
    (status, _, _) = try await post(port, "/mcp", session: id, token: token, body: Data("[1,2]".utf8))
    check(status == 400, "batch or junk: 400", "\(status)")

    // 5. Hooks for any kind.
    (status, _, _) = try await post(port, "/hook/codex", session: id, token: token, body: ["hook_event_name": "Stop"])
    try await Task.sleep(nanoseconds: 200_000_000)
    check(status == 200 && hooks.all().contains { $0.0 == "codex" && $0.1 == id && $0.2.contains("Stop") }, "POST /hook/codex forwarded", "\(hooks.all())")

    // 6. Permission held open until decided.
    let decision = #"{"hookSpecificOutput":{"decision":{"behavior":"allow"}}}"#
    Task { @MainActor in
        while store.pendingPermission == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 300_000_000)
        store.pendingPermission?(.success(text: decision))
    }
    let started = Date()
    (status, data, _) = try await post(port, "/permission/claude", session: id, token: token, body: ["tool_name": "Bash"])
    check(status == 200 && String(decoding: data, as: UTF8.self) == decision && Date().timeIntervalSince(started) > 0.25,
          "permission held open, answered with the decision", "\(status) \(String(decoding: data, as: UTF8.self))")
    let permission = store.received.last { $0.0.cmd == .permission }
    check(permission?.0.source == "claude" && permission?.0.payload?.contains("Bash") == true, "permission carries kind and payload")
    store.pendingPermission = nil

    // 7. Claude channel over SSE.
    var get = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
    get.setValue(id, forHTTPHeaderField: "X-HT-Session")
    get.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    get.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    // URLSession holds the response back until some body arrives (content sniffing).
    Task { @MainActor in
        try await Task.sleep(nanoseconds: 300_000_000)
        store.push("Message from @web: rebased", to: api)
        try await Task.sleep(nanoseconds: 300_000_000)
        store.push("second", to: api)
    }
    let (bytes, response) = try await URLSession.shared.bytes(for: get)
    check((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/event-stream", "GET /mcp opens SSE")
    var events: [String] = []
    for try await line in bytes.lines where line.hasPrefix("data: ") {
        events.append(String(line.dropFirst(6)))
        if events.count == 2 { break }
    }
    let first = object(Data((events.first ?? "").utf8))
    check(first["method"] as? String == "notifications/claude/channel"
          && (first["params"] as? [String: Any])?["content"] as? String == "Message from @web: rebased", "channel message arrives as SSE", events.first ?? "")
    try await Task.sleep(nanoseconds: 200_000_000)
    check(store.acked.contains("c1"), "first message acknowledged on the next poll", "\(store.acked)")

    // 8. Generated wrappers: valid sh, and the ht shim reaches the bridge.
    let home = scratch + "/box-home"
    try? FileManager.default.removeItem(atPath: home)
    let config = RemoteAgentConfig(port: port, home: home)
    for file in config.files() {
        try FileManager.default.createDirectory(atPath: (file.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try file.contents.write(toFile: file.path, atomically: true, encoding: .utf8)
        if file.executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            check(shell("/bin/sh", ["-n", file.path]).0 == 0, "sh -n \((file.path as NSString).lastPathComponent)")
        } else {
            check((try? JSONSerialization.jsonObject(with: Data(file.contents.utf8))) != nil, "valid JSON \((file.path as NSString).lastPathComponent)")
        }
    }
    // BridgeTests.testGeneratedClaudeConfigPointsAtTheBridge: the raw text escapes "/", so the
    // command is read from the parsed JSON.
    let settingsJSON = (try? JSONSerialization.jsonObject(with: Data(config.claudeSettings().utf8))) as? [String: Any]
    let permissionHooks = ((settingsJSON?["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]]
    check(!config.claudeSettings().contains("'/"), "raw settings text escapes slashes (why the old assertion failed)")
    check(permissionHooks?.first?["command"] as? String == "'\(home)/.tako/bin/ht' permission claude", "permission hook runs the box ht")
    // Linux has flock; this is the same lock for a Mac.
    let bin = scratch + "/box-bin", flock = bin + "/flock"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try """
    #!/usr/bin/perl
    use Fcntl ':flock';
    my $wait = 0;
    if ($ARGV[0] eq '-w') { shift; $wait = shift; }
    open(my $file, '>&=', $ARGV[0]) or exit 1;
    $SIG{ALRM} = sub { exit 1 };
    alarm $wait if $wait;
    exit(flock($file, LOCK_EX) ? 0 : 1);
    """.write(toFile: flock, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: flock)
    let path = bin + ":/usr/bin:/bin"
    let env = ["HT_SESSION_ID": id, "HT_HOOK_TOKEN": token, "PATH": path, "TAKO_SHM_DIR": scratch + "/box-shm"]
    /// Hooks go out in the background, one after the other.
    func arrives(_ found: @escaping () -> Bool) async throws -> Bool {
        for _ in 0..<50 where !found() { try await Task.sleep(nanoseconds: 100_000_000) }
        return found()
    }
    let hooked = shell(config.htPath, ["hook", "claude"], stdin: #"{"hook_event_name":"UserPromptSubmit"}"#, env: env)
    let claudeArrived = try await arrives { hooks.all().contains { $0.0 == "claude" && $0.2.contains("UserPromptSubmit") } }
    check(hooked.0 == 0 && claudeArrived, "ht shim: hook claude over the bridge")
    _ = shell(config.htPath, ["hook", "codex-notify", #"{"type":"agent-turn-complete"}"#], env: env)
    let codexArrived = try await arrives { hooks.all().contains { $0.0 == "codex-notify" && $0.2.contains("agent-turn-complete") } }
    check(codexArrived, "ht shim: codex notify payload as argument")
    let bad = shell(config.htPath, ["hook", "claude"], stdin: "{}", env: ["HT_SESSION_ID": id, "HT_HOOK_TOKEN": "nope", "PATH": path, "TAKO_SHM_DIR": scratch + "/box-shm-refused"])
    check(bad.0 == 0 && bad.1.isEmpty, "ht shim never fails the agent on a refusal")
    Task { @MainActor in
        while store.pendingPermission == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        store.pendingPermission?(.success(text: #"{"decision":"approve"}"#))
    }
    let decided = await Task.detached { shell(config.htPath, ["permission", "codex"], stdin: #"{"tool_name":"shell"}"#, env: env) }.value
    check(decided.1 == #"{"decision":"approve"}"#, "ht shim: permission codex prints the decision", decided.1)

    // 9. The browser's route, and `ht mcp browser` for a CLI that only starts programs.
    (status, _, _) = try await post(port, "/browser", session: id, token: "forged", body: initialize)
    check(status == 401, "browser: forged token: 401", "\(status)")
    (status, _, _) = try await post(port, "/browser", session: shellSession.id.uuidString, token: HookServer.remoteToken(for: shellSession.id.uuidString), body: initialize)
    check(status == 401, "browser: a session that isn't a live cloud agent: 401", "\(status)")
    (_, data, _) = try await post(port, "/browser", session: id, token: token, body: rpc(2, "tools/list"))
    let browserTools = (object(data)["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    check(canonical(browserTools) == canonical(CloudBrowserTools.list) && !browserTools.isEmpty, "browser: tools/list (\(browserTools.count) tools)")
    (_, data, _) = try await post(port, "/browser", session: id, token: token, body: rpc(3, "tools/call", ["name": "take_snapshot", "arguments": [:]]))
    let snapshot = CloudBrowserAgent.words(object(data)["result"] as? [String: Any] ?? [:])
    check(snapshot.contains("take_snapshot for \(id)"), "browser: a call reaches the agent's own browser", String(snapshot.prefix(200)))
    check(snapshot.utf8.count < CloudBrowserTools.maxText + 400 && snapshot.contains("[Cut here"), "browser: a long answer is cut", "\(snapshot.utf8.count)")
    (_, data, _) = try await post(port, "/browser", session: id, token: token, body: rpc(4, "tools/call", ["name": "navigate_page", "arguments": ["type": "url", "url": "file:///etc/passwd"]]))
    check((object(data)["result"] as? [String: Any])?["isError"] as? Bool == true, "browser: file:// is refused")
    // Off the main thread, which the route asks for the agent.
    let zipped = await Task.detached { shell("/usr/bin/curl", ["-s", "-o", "/dev/null", "-w", "%{size_download}", "-H", "Accept-Encoding: gzip", "-H", "X-HT-Session: \(id)", "-H", "Authorization: Bearer \(token)",
                                         "-d", #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"take_snapshot"}}"#, "http://127.0.0.1:\(port)/browser"]) }.value
    check((Int(zipped.1) ?? .max) < 10_000, "browser: zipped for a client that takes it", zipped.1)
    let asked = [#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                 #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"click","arguments":{"uid":"1"}}}"#].joined(separator: "\n") + "\n"
    let answers = await Task.detached { shell(config.htPath, ["mcp", "browser"], stdin: asked, env: env).1 }.value
    let lines = answers.split(separator: "\n").map { object(Data($0.utf8)) }
    check(lines.count == 2 && CloudBrowserAgent.words(lines.last?["result"] as? [String: Any] ?? [:]).contains("click for \(id)"), "ht shim: mcp browser", "\(lines.count) lines")
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
}

func shell(_ path: String, _ args: [String], stdin: String = "", env: [String: String] = ProcessInfo.processInfo.environment) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.environment = env
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try? process.run()
    input.fileHandleForWriting.write(Data(stdin.utf8))
    try? input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

@MainActor
func serve(directory: String) throws {
    let store = SessionStore()
    let api = TerminalSession(label: "api", kind: .claude, cwd: directory)
    store.sessions = [api]
    CloudRegistry.add(api.id, project: "atlas")
    let hooks = Hooks()
    let server = try makeServer(store, hooks: hooks)
    let id = api.id.uuidString, token = HookServer.remoteToken(for: id)
    let config = RemoteAgentConfig(port: server.port!, home: directory)
    try config.claudeMCPConfig(credentials: .literal(sessionID: id, token: token)).write(toFile: directory + "/mcp-literal.json", atomically: true, encoding: .utf8)
    try config.claudeMCPConfig().write(toFile: directory + "/mcp-env.json", atomically: true, encoding: .utf8)
    try "export HT_SESSION_ID=\(id)\nexport HT_HOOK_TOKEN=\(token)\nexport TAKO_PORT=\(server.port!)\n".write(toFile: directory + "/env.sh", atomically: true, encoding: .utf8)
    try (config.codexMCPOverrides().map(shellQuote).joined(separator: " ")).write(toFile: directory + "/codex-args", atomically: true, encoding: .utf8)
    print("serving on \(server.port!)")
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
        let trigger = directory + "/push"
        if let text = try? String(contentsOfFile: trigger, encoding: .utf8) {
            try? FileManager.default.removeItem(atPath: trigger)
            MainActor.assumeIsolated { store.push(text.trimmingCharacters(in: .whitespacesAndNewlines), to: api) }
        }
        let calls = MainActor.assumeIsolated { store.received.map { "\($0.0.cmd.rawValue) \($0.0.text ?? "")" } + ["acked: \(store.acked)"] }
        try? calls.joined(separator: "\n").write(toFile: directory + "/calls.log", atomically: true, encoding: .utf8)
    }
    keep = [server, store]
}
nonisolated(unsafe) var keep: [AnyObject] = []

@main
struct Harness {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        // A throwaway secret: the Keychain one belongs to the real app.
        HookServer.loadRemoteSecret = { SymmetricKey(size: .bits256) }
        let args = CommandLine.arguments
        if args.count > 2, args[1] == "serve" { try await MainActor.run { try serve(directory: args[2]) }; while true { try await Task.sleep(nanoseconds: 1_000_000_000_000) } }
        try await runChecks(scratch: args.count > 1 ? args[1] : FileManager.default.currentDirectoryPath)
        exit(failures == 0 ? 0 : 1)
    }
}
