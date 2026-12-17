// Bridge live check: the real hook listener + BridgeRouter + CloudSessions in one process, a real
// box, and the box's generated `ht` shim standing in for an agent CLI (no CLI is signed in there).
// usage: BridgeLive <projectDir> --box bx_…   (env: HT_HOME, TAKO_CLOUD=1, TAKO_CLOUD_TRANSPORT=ssh)
// Prints RESULT OK or RESULT FAIL with each check.
import AppKit
import CryptoKit
import Foundation
@testable import Tako

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let projectDir = args[1]
let cloud = ControlPaths.supportDirectory.appendingPathComponent("cloud")
try? FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
// A throwaway secret: the Keychain one belongs to the real app.
HookServer.loadSecret = { SymmetricKey(size: .bits256) }
let keyProcess = Process()
keyProcess.executableURL = URL(fileURLWithPath: "/usr/bin/security")
keyProcess.arguments = ["find-generic-password", "-s", Vault.boatService, "-a", NSUserName(), "-w"]
let keyPipe = Pipe()
keyProcess.standardOutput = keyPipe
try! keyProcess.run()
let boatKey = String(decoding: keyPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
keyProcess.waitUntilExit()
CloudSessions.makeProvider = { BoatProvider(apiKey: { boatKey }) }
let boxID = args[args.firstIndex(of: "--box")! + 1]
let root = GitInspector.query(projectDir)!.mainRoot
let project = CloudProject(root: root, name: (root as NSString).lastPathComponent)
try! JSONEncoder().encode([project.key: BoxRecord(boxID: boxID, bootstrapVersion: nil)]).write(to: cloud.appendingPathComponent("boxes.json"))

// What the probe runs on the box, in place of an agent: hooks and an MCP tool call through the
// generated shim, with the variables the launcher sourced from the session's env file.
let probe = #"""
H="$HOME/.tako/bin/ht"
echo "[probe] session=${HT_SESSION_ID:+set} token=${HT_HOOK_TOKEN:+set} port=$TAKO_BRIDGE_PORT label=$HT_LABEL"
{ date +%T; curl -s -o /dev/null -w 'root %{http_code}\n' "http://127.0.0.1:$TAKO_BRIDGE_PORT/"
  curl -s -w ' ping %{http_code}\n' -H "X-HT-Session: $HT_SESSION_ID" -H "Authorization: Bearer $HT_HOOK_TOKEN" -H 'Content-Type: application/json' \
    --data-binary '{"jsonrpc":"2.0","id":9,"method":"ping"}' "http://127.0.0.1:$TAKO_BRIDGE_PORT/mcp"; } > /tmp/probe-debug.out 2>&1
printf '{"hook_event_name":"UserPromptSubmit","session_id":"probe","prompt":"hi"}' | "$H" hook claude; sleep 4
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"set_status","arguments":{"text":"hello from the box"}}}' | "$H" mcp > /tmp/probe-mcp.out
printf '{"hook_event_name":"Stop","session_id":"probe"}' | "$H" hook claude; sleep 4
printf '{"hookEventName":"PreInvocation","conversationId":"agy-1","invocationNum":0,"lastUserInput":"go"}' | "$H" hook agy > /tmp/probe-agy.out; sleep 4
printf '{"hookEventName":"Stop","conversationId":"agy-1"}' | "$H" hook agy >> /tmp/probe-agy.out
echo "[probe] done"; sleep 900
"""#

MainActor.assumeIsolated {
    var spec = LaunchSpec(label: "bridgeprobe", kind: .claude, cwd: projectDir)
    spec.agentSessionId = UUID().uuidString.lowercased()
    let session = TerminalSession(spec: spec, resume: false)
    let store = SessionStore(previewSessions: [session])
    let bridge = BridgeRouter(store: store)
    // The app's listener, as AppDelegate.startHookServer builds it.
    let server = HookServer(advisor: { _, _ in nil }, router: { print("bridge \($0.method) \($0.route)"); bridge.route($0, session: $1, connection: $2) }) { source, sessionID, body, sentAt in
        print("hook \(source) \(String(decoding: body, as: UTF8.self).prefix(120))")
        guard let body = RemoteHooks.normalize(source: source, body: body) else { return }
        store.receiveHook(source: source, sessionID: sessionID, payload: body, sentAt: sentAt)
    }
    try! server.start()
    Bridge.port = server.port
    print("bridge listening on 127.0.0.1:\(server.port!)")

    guard CloudSessions.shared.launchLine(for: spec, resume: false, task: nil) != nil else { print("NOT CLOUD"); exit(2) }
    let planURL = cloud.appendingPathComponent("sessions/\(spec.id.uuidString).json")
    var plan = try! JSONDecoder().decode(CloudSessionPlan.self, from: Data(contentsOf: planURL))
    plan.command = probe
    try! JSONEncoder().encode(plan).write(to: planURL)
    // Stand in for the pane's attach loop: ask for the session once.
    try! "1-1 1".write(to: cloud.appendingPathComponent("requests/\(spec.id.uuidString)"), atomically: true, encoding: .utf8)

    var states: [String] = []
    var statusSeen = false
    var aliveSeen = false
    var workingSeen = false
    var ttlAfterSleep: Int?
    var askedSleep = false
    var killed = false
    var goneSeen = false
    let start = Date()
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
        MainActor.assumeIsolated {
            let state = "\(session.state)"
            if states.last != state { states.append(state); print(String(format: "%5.1fs state %@", Date().timeIntervalSince(start), state)) }
            if !statusSeen, session.agentStatus == "hello from the box" { statusSeen = true; print("set_status arrived: \(session.agentStatus!)") }
            CloudSessions.shared.tick([session])
            if session.state == .working, !askedSleep {
                workingSeen = true
                askedSleep = true
                CloudSessions.shared.willSleep()
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    ttlAfterSleep = (try? await CloudSessions.shared.provider.info(boxID))?.ttlSeconds
                    print("ttl after willSleep: \(ttlAfterSleep.map(String.init) ?? "?")")
                }
            }
            if !aliveSeen, CloudSessions.shared.remoteAlive(session.id), FileManager.default.fileExists(atPath: ControlLink.socketPath(boxID: boxID)) {
                // remoteAlive answers from the poll once one has run; before that from the attach loop (absent here).
                aliveSeen = true
                print("tmux session seen alive by the poll")
            }
            if aliveSeen, statusSeen, states.filter({ $0 == "idle" }).count >= 2, !killed {
                killed = true
                Task { @MainActor in
                    let side = try? await CloudSessions.shared.provider.run(boxID, command: "cat /tmp/probe-debug.out /tmp/probe-mcp.out; echo; cat /tmp/probe-agy.out; tmux kill-session -t =\(plan.tmuxSession)",
                                                                            env: [:], stdin: nil, timeoutSeconds: 30)
                    print("box side:\n" + (side?.stdout ?? "?"))
                }
            }
            if killed, !goneSeen, !CloudSessions.shared.remoteAlive(session.id) { goneSeen = true; print("tmux session gone per the poll") }
            if !killed, Date().timeIntervalSince(start) > 150 {
                killed = true
                Task { @MainActor in
                    let side = try? await CloudSessions.shared.provider.run(boxID, command: "date +%T; cat /tmp/probe-debug.out /tmp/probe-mcp.out; tmux kill-session -t =\(plan.tmuxSession)",
                                                                            env: [:], stdin: nil, timeoutSeconds: 30)
                    print("box side (timeout):\n" + (side?.stdout ?? "?"))
                }
            }
            let done = goneSeen || Date().timeIntervalSince(start) > 200
            if done {
                timer.invalidate()
                let checks: [(String, Bool)] = [
                    ("hook flipped state to working", workingSeen),
                    ("set_status over MCP through the tunnel", statusSeen),
                    ("Stop hook and agy hooks flipped state back and forth", states.filter { $0 == "idle" }.count >= 2 && states.filter { $0 == "working" }.count >= 2),
                    ("willSleep raised the TTL to 7200", ttlAfterSleep == 7200),
                    ("poll saw the session, then saw it gone", aliveSeen && goneSeen),
                ]
                for (name, ok) in checks { print("\(ok ? "PASS" : "FAIL") \(name)") }
                print("states: \(states.joined(separator: " -> "))")
                print(checks.allSatisfy(\.1) ? "RESULT OK" : "RESULT FAIL")
                // As the app quits: the tunnel ends with it.
                NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
                usleep(500_000)
                exit(checks.allSatisfy(\.1) ? 0 : 1)
            }
        }
    }
}
RunLoop.main.run(until: Date().addingTimeInterval(400))
