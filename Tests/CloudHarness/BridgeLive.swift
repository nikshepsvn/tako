// Bridge live check: the real hook listener + BridgeRouter + CloudSessions in one process, a real
// box, and the box's generated `ht` shim standing in for an agent CLI (no CLI is signed in there).
// usage: BridgeLive <projectDir> [--restarted]   (env: TAKO_TEST_BOX, HT_HOME, TAKO_CLOUD_TRANSPORT=ssh)
// The first launch runs every check, then dies as a crash would (its ssh left running). The
// second (--restarted) must reclaim that ssh and hear the same agent with the token it was
// started with. Prints RESULT OK or RESULT FAIL with each check.
import AppKit
import Foundation
import Security
@testable import Tako

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let projectDir = args[1]
let restarted = args.contains("--restarted")
let cloud = ControlPaths.supportDirectory.appendingPathComponent("cloud")
try? FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
// HookServer's secret is the real Keychain one, under this harness's own HT_HOME.
let keyProcess = Process()
keyProcess.executableURL = URL(fileURLWithPath: "/usr/bin/security")
keyProcess.arguments = ["find-generic-password", "-s", Vault.boatService, "-a", NSUserName(), "-w"]
let keyPipe = Pipe()
keyProcess.standardOutput = keyPipe
try! keyProcess.run()
let boatKey = String(decoding: keyPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
keyProcess.waitUntilExit()
CloudSessions.makeProvider = { BoatProvider(apiKey: { boatKey }) }
guard let boxID = ProcessInfo.processInfo.environment["TAKO_TEST_BOX"], !boxID.isEmpty else { print("set TAKO_TEST_BOX"); exit(2) }
let root = GitInspector.query(projectDir)!.mainRoot
let project = CloudProject(root: root, name: (root as NSString).lastPathComponent)
try! JSONEncoder().encode([project.key: BoxRecord(boxID: boxID, bootstrapVersion: nil)]).write(to: cloud.appendingPathComponent("boxes.json"))

// What the probe runs on the box, in place of an agent: hooks, a permission request and an MCP
// tool call through the generated shim, with the variables the launcher sourced from the
// session's env file. Then a hook every 2 s, for as long as it lives.
let probe = #"""
H="$HOME/.tako/bin/ht"
printf '{"hook_event_name":"UserPromptSubmit","session_id":"probe","prompt":"hi"}' | "$H" hook claude; sleep 5
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"set_status","arguments":{"text":"hello from the box"}}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_terminals","arguments":{}}}' \
  '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"restart_server","arguments":{"terminal":"x"}}}' | "$H" mcp > /tmp/probe-mcp.out
printf '{"hook_event_name":"PermissionRequest","session_id":"probe","tool_name":"Bash","tool_input":{"command":"make deploy"}}' | "$H" permission claude > /tmp/probe-permission.out
printf '{"hook_event_name":"Stop","session_id":"probe"}' | "$H" hook claude; sleep 4
printf '{"hookEventName":"PreInvocation","conversationId":"agy-1","invocationNum":0,"lastUserInput":"go"}' | "$H" hook agy > /tmp/probe-agy.out; sleep 4
printf '{"hookEventName":"Stop","conversationId":"agy-1"}' | "$H" hook agy >> /tmp/probe-agy.out
n=0
while :; do
  n=$((n + 1)); e=Stop; [ $((n % 4)) -lt 2 ] && e=UserPromptSubmit
  printf '{"hook_event_name":"%s","session_id":"probe","prompt":"beat %s"}' "$e" "$n" | "$H" hook claude; sleep 2
done
"""#

/// Runs a local command and returns what it printed.
func local(_ path: String, _ arguments: [String]) -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = pipe
    guard (try? task.run()) != nil else { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

let socketPath = ControlLink.socketPath(boxID: boxID)
let configPath = cloud.appendingPathComponent("ssh/\(boxID).config").path

/// The pid of the link's ssh, as its control socket reports it.
func linkPID() -> pid_t? {
    let said = local("/usr/bin/ssh", ["-F", configPath, "-o", "ControlPath=\(socketPath)", "-O", "check", "tako-\(boxID)"])
    guard let range = said.range(of: "pid=[0-9]+", options: .regularExpression) else { return nil }
    return pid_t(said[range].dropFirst(4))
}

@MainActor var checks: [(String, Bool)] = []
@MainActor func check(_ name: String, _ ok: Bool) {
    checks.append((name, ok))
    print("\(ok ? "PASS" : "FAIL") \(name)")
}

/// Waits for `condition`, answering whether it came true in time.
@MainActor func wait(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    return condition()
}

@MainActor func run() async {
    let idFile = cloud.appendingPathComponent("probe-id")
    var spec = LaunchSpec(label: "bridgeprobe", kind: .claude, cwd: projectDir)
    if restarted { spec.id = UUID(uuidString: try! String(contentsOf: idFile, encoding: .utf8))! }
    try! spec.id.uuidString.write(to: idFile, atomically: true, encoding: .utf8)
    spec.cloud = true
    spec.agentSessionId = UUID().uuidString.lowercased()
    let session = TerminalSession(spec: spec, resume: false)
    let store = SessionStore(previewSessions: [session])
    let bridge = BridgeRouter(store: store)
    var beats = 0
    // The app's listener, as AppDelegate.startHookServer builds it.
    let server = HookServer(advisor: { _, _ in nil }, router: { print("bridge \($0.method) \($0.route)"); bridge.route($0, session: $1, connection: $2) }) { source, sessionID, body, sentAt in
        if body.range(of: Data("beat ".utf8)) != nil { DispatchQueue.main.async { beats += 1 } } else { print("hook \(source) \(String(decoding: body, as: UTF8.self).prefix(120))") }
        store.receiveHook(source: source, sessionID: sessionID, payload: body, sentAt: sentAt)
    }
    try! server.start()
    Bridge.port = server.port
    let orphan = restarted ? linkPID() : nil

    let sessions = CloudSessions.shared
    let launch = sessions.launchLine(for: spec, resume: restarted, task: nil)
    guard launch.contains("tako-cloud-attach") else { print("NOT CLOUD: \(launch)"); exit(2) }
    let planURL = cloud.appendingPathComponent("sessions/\(spec.id.uuidString).json")
    var plan = try! JSONDecoder().decode(CloudSessionPlan.self, from: Data(contentsOf: planURL))
    plan.command = restarted ? "echo 'the agent was not kept'; sleep 600" : probe
    try! JSONEncoder().encode(plan).write(to: planURL)

    var states: [String] = []
    let start = Date()
    Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
        MainActor.assumeIsolated {
            let state = "\(session.state)"
            if states.last != state, states.count < 12 { print(String(format: "%5.1fs state %@", Date().timeIntervalSince(start), state)) }
            if states.last != state { states.append(state) }
            sessions.tick([session])
        }
    }
    // Stand in for the pane's attach loop: ask for the session once.
    // Only the first launch may start the box; the second finds it running, as a restore does.
    try! "\(getpid())".write(to: cloud.appendingPathComponent("sessions/\(spec.id.uuidString).pid"), atomically: true, encoding: .utf8)
    try! "1-1 1 \(restarted ? "attach" : "start")".write(to: cloud.appendingPathComponent("requests/\(spec.id.uuidString)"), atomically: true, encoding: .utf8)

    func onBox(_ command: String) async -> String {
        (try? await sessions.provider.run(boxID, command: command, env: [:], stdin: nil, timeoutSeconds: 30))?.stdout ?? "?"
    }

    if restarted {
        check("the dead launch's ssh was still holding the box's port", orphan != nil)
        check("hooks arrive after a restart, with the token from before it", await wait(90) { beats >= 2 })
        check("they flip the state", await wait(20) { states.contains("working") && states.contains("idle") })
        check("the orphaned ssh was ended and replaced", orphan != nil && kill(orphan!, 0) != 0 && linkPID() != nil)
        // Hooks start again with the link, before the attach itself is done.
        let ready = cloud.appendingPathComponent("sessions/\(spec.id.uuidString).ready.1-1").path
        check("the attach is answered", await wait(120) { FileManager.default.fileExists(atPath: ready) })
        let after = beats
        check("the same agent runs on", await wait(20) { beats >= after + 2 })
        check("the poll sees the tmux session", await wait(40) { sessions.remoteAlive(session.id) })
        _ = await onBox("tmux kill-session -t =\(plan.tmuxSession); rm -f \"$HOME/.tako/sessions/\(plan.tmuxSession).sh\" /tmp/probe-*.out")
        check("the poll sees it gone", await wait(40) { !sessions.remoteAlive(session.id) })
        finish()
        return
    }

    check("a hook flipped the state to working", await wait(240) { session.state == .working })
    // The app notes who is working on its poll; let one pass.
    check("the poll notes the project as working", await wait(10) { !sessions.workingProjects.isEmpty })
    sessions.willSleep()
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    let ttl = (try? await sessions.provider.info(boxID))?.ttlSeconds
    check("willSleep raised the TTL to 7200", ttl == 7200)
    check("set_status over MCP through the tunnel", await wait(30) { session.agentStatus == "hello from the box" })
    check("a permission request shows as needs-input", await wait(30) { states.last?.hasPrefix("needsInput") == true })
    _ = store.answer(session, .approve)
    let allowed = await wait(30) { states.filter { $0 == "idle" }.count >= 1 }
    check("Stop after the approval: idle", allowed)
    check("agy's hooks flip the state too", await wait(30) { beats > 0 || states.filter { $0 == "idle" }.count >= 2 })
    let side = await onBox("cat /tmp/probe-mcp.out /tmp/probe-permission.out; echo; cat /tmp/probe-agy.out; env | grep -ci boat_api || true")
    print("box side:\n\(side)")
    check("the box got the approval and the tool answers", side.contains("\"allow\"") && side.contains("bridgeprobe"))
    check("a tool that works on the Mac is refused", side.contains("works on the user's Mac"))
    check("hooks keep arriving", await wait(20) { beats >= 2 })

    // The link dies.
    guard let first = linkPID() else { check("the link has a master", false); return finish() }
    kill(first, SIGKILL)
    var before = beats
    var at = Date()
    check("a killed link comes back and hooks arrive again", await wait(60) { beats >= before + 2 })
    print(String(format: "recovered in %.1fs", Date().timeIntervalSince(at)))
    let second = linkPID()
    check("over a new ssh", second != nil && second != first)

    // The link dies and something else takes the box's port before it is back.
    if let second {
        let squatter = Process()
        squatter.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        squatter.arguments = ["-F", configPath, "-N", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ControlPath=none",
                              "-R", "127.0.0.1:\(ControlLink.boxPort):127.0.0.1:9", "tako-\(boxID)"]
        squatter.standardError = FileHandle.nullDevice
        kill(second, SIGKILL)
        // The box lets go of the port at once; the link waits a second before it dials again.
        try? squatter.run()
        try? await Task.sleep(nanoseconds: 900_000_000)
        before = beats
        at = Date()
        let back = await wait(90) { beats >= before + 2 }
        check("a link whose port is taken frees it and comes back", back)
        print(String(format: "recovered in %.1fs", Date().timeIntervalSince(at)))
        check("the one that took the port was ended", !squatter.isRunning)
        if squatter.isRunning { squatter.terminate() }
    }
    print("states: \(states.prefix(12).joined(separator: " -> "))")
    let ok = checks.allSatisfy(\.1)
    print(ok ? "FIRST LAUNCH OK" : "RESULT FAIL")
    // Die as a crash does: nothing is stopped, the ssh stays behind.
    _exit(ok ? 0 : 1)
}

@MainActor func finish() {
    let ok = checks.allSatisfy(\.1)
    print(ok ? "RESULT OK" : "RESULT FAIL")
    // As the app quits: the tunnel ends with it.
    NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
    usleep(500_000)
    let left = linkPID()
    print(left == nil ? "PASS quitting ended the tunnel" : "FAIL quitting left the tunnel")
    SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: HookSecret.service,
                   kSecAttrAccount: ControlPaths.supportDirectory.path] as CFDictionary)
    exit(ok && left == nil ? 0 : 1)
}

Task { @MainActor in await run() }
RunLoop.main.run(until: Date().addingTimeInterval(700))
print("RESULT FAIL: timed out")
exit(1)
