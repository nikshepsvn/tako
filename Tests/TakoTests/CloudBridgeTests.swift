import CryptoKit
import Foundation
import XCTest
@testable import Tako

/// The cloud side of the bridge: the persistent hook secret, the box's `ht` shim and agy
/// wrapper, agy's remote hooks, the agent lines, the link's ssh, and hook-driven activity.
final class CloudBridgeTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-bridge-\(UUID().uuidString)")
        for name in ["bin", "shm"] { try? FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        FlockStub.install(in: bin)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: - Hook secret

    private final class MemoryStore: HookSecretStore {
        var data: Data?
        var adds = 0
        func read() -> Data? { data }
        func add(_ data: Data) -> Bool {
            adds += 1
            self.data = data
            return true
        }
    }

    private func token(_ key: SymmetricKey, _ session: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(session.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    func testTheHookSecretIsCreatedOnceAndOutlivesALaunch() {
        let store = MemoryStore()
        let first = HookSecret.load(store: store)
        let second = HookSecret.load(store: store)
        XCTAssertEqual(store.adds, 1, "created once")
        XCTAssertEqual(store.data?.count, 32)
        XCTAssertEqual(token(first, "S1"), token(second, "S1"), "a token from before a restart still matches")
        XCTAssertNotEqual(token(first, "S1"), token(first, "S2"))
    }

    func testAnotherCopysSecretWinsARace() {
        let theirs = Data(repeating: 7, count: 32)
        // The add fails because another copy stored one in between: that one is used.
        final class RacingStore: HookSecretStore {
            var reads = 0
            let theirs: Data
            init(_ theirs: Data) { self.theirs = theirs }
            func read() -> Data? { reads += 1; return reads == 1 ? nil : theirs }
            func add(_ data: Data) -> Bool { false }
        }
        let key = HookSecret.load(store: RacingStore(theirs))
        XCTAssertEqual(token(key, "S"), token(SymmetricKey(data: theirs), "S"))
    }

    // MARK: - Agent lines on the box

    func testAgentsRunThroughTheBoxWrappers() {
        var claude = LaunchSpec(label: "api", kind: .claude, cwd: "/r")
        claude.agentSessionId = "0f0e0d0c-0000-4000-8000-000000000001"
        let line = RemoteAgentCommand.line(for: claude, resume: false, task: "go")
        XCTAssertTrue(line.contains(#"exec "$HOME"/.tako/bin/claude --name 'api' --session-id"#), line)

        let agy = LaunchSpec(label: "g", kind: .agy, cwd: "/r")
        XCTAssertEqual(RemoteAgentCommand.line(for: agy, resume: false, task: "fix it"), #"exec "$HOME"/.tako/bin/agy -i 'fix it'"#)
        var resumed = agy
        resumed.agentSessionId = "conv-1"
        XCTAssertEqual(RemoteAgentCommand.line(for: resumed, resume: true, task: nil), #"exec "$HOME"/.tako/bin/agy --conversation 'conv-1'"#)

        let codex = LaunchSpec(label: "c", kind: .codex, cwd: "/r")
        XCTAssertEqual(RemoteAgentCommand.line(for: codex, resume: false, task: nil), #"exec "$HOME"/.tako/bin/codex"#)
    }

    // MARK: - The box's ht shim and agy wrapper

    private var bin: URL { root.appendingPathComponent("bin") }
    private var shm: URL { root.appendingPathComponent("shm") }

    private func stub(_ name: String, _ body: String) {
        let url = bin.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func sh(_ script: String, _ args: [String], env: [String: String], stdin: String) throws -> String {
        let file = root.appendingPathComponent("script-\(UUID().uuidString).sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [file.path] + args
        process.environment = env.merging(["PATH": bin.path + ":/usr/bin:/bin", "ROOT": root.path, "TAKO_SHM_DIR": shm.path]) { $1 }
        let input = Pipe()
        let out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        try process.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func testTheShimAnswersAgyHooksAndCarriesMCP() throws {
        stubBridge()
        let shim = RemoteAgentConfig(port: 47_830, home: "/home/user").htShim()
        XCTAssertEqual(try sh(shim, ["hook", "agy"], env: [:], stdin: "{}"), "{}\n", "agy gets its reply outside Tako too")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("curl.log").path))

        let session = ["HT_SESSION_ID": "S", "HT_HOOK_TOKEN": "T", "TAKO_BRIDGE_PORT": "47830"]
        XCTAssertEqual(try sh(shim, ["hook", "agy"], env: session, stdin: #"{"hookEventName":"Stop"}"#), "{}\n")
        // Hooks go out in the background; this waits for that.
        _ = try sh(shim, ["flush"], env: [:], stdin: "")
        let mcp = try sh(shim, ["mcp"], env: session,
                         stdin: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"# + "\n" + #"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n")
        XCTAssertEqual(mcp, #"{"jsonrpc":"2.0","id":1,"result":{}}"# + "\n", "one answer per request, none for a notification")
        let log = try String(contentsOf: root.appendingPathComponent("curl.log"), encoding: .utf8)
        XCTAssertEqual(log, """
        http://127.0.0.1:47830/hook/agy {"hookEventName":"Stop"}
        http://127.0.0.1:47830/mcp {"jsonrpc":"2.0","id":1,"method":"ping"}
        http://127.0.0.1:47830/mcp {"jsonrpc":"2.0","method":"notifications/initialized"}

        """)
    }

    /// curl stand-in: logs its URL and body, answers like the bridge. With `$ROOT/down` there is
    /// no tunnel; `$ROOT/args.log` gets every argument, as any process on the box could read them.
    private func stubBridge() {
        stub("curl", #"""
        printf '%s\n' "$*" >> "$ROOT/args.log"
        for a; do [ "$before" = --data-binary ] && from="$a"; before="$a"; url="$a"; done
        if [ "$from" = @- ]; then body=$(cat); else body=$(cat "${from#@}"); fi
        [ -f "$ROOT/down" ] && { case "$*" in *http_code*) printf 000 ;; esac; exit 7; }
        printf '%s %s\n' "$url" "$body" >> "$ROOT/curl.log"
        case "$url" in
          */mcp) case "$body" in *'"id"'*) printf '{"jsonrpc":"2.0","id":1,"result":{}}' ;; esac ;;
          */hook/*) printf 200 ;;
        esac
        """#)
    }

    /// The tunnel is down when a turn ends: the end is known once it is back, everything in order,
    /// and a question the agent has moved on from isn't raised again.
    func testHooksWaitForTheTunnelAndArriveInOrder() throws {
        stubBridge()
        let shim = RemoteAgentConfig(port: 47_830, home: "/home/user").htShim()
        let session = ["HT_SESSION_ID": "S", "HT_HOOK_TOKEN": "T0PSECRET"]
        let down = root.appendingPathComponent("down"), log = root.appendingPathComponent("curl.log")
        try Data().write(to: down)
        for body in [#"{"n":1}"#, #"{"notification_type":"permission_prompt"}"#, #"{"n":2}"#, #"{"hook_event_name":"Stop"}"#] {
            _ = try sh(shim, ["hook", "claude"], env: session, stdin: body)
        }
        // An approval is asked now or not at all.
        XCTAssertEqual(try sh(shim, ["permission", "claude"], env: session, stdin: #"{"ask":1}"#), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        try FileManager.default.removeItem(at: down)
        _ = try sh(shim, ["flush"], env: [:], stdin: "")
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), """
        http://127.0.0.1:47830/hook/claude {"n":1}
        http://127.0.0.1:47830/hook/claude {"n":2}
        http://127.0.0.1:47830/hook/claude {"hook_event_name":"Stop"}

        """)
        // Nothing is sent twice, and the token is in a file only this user can read.
        try FileManager.default.removeItem(at: log)
        _ = try sh(shim, ["flush"], env: [:], stdin: "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        let arguments = try String(contentsOf: root.appendingPathComponent("args.log"), encoding: .utf8)
        XCTAssertFalse(arguments.contains("T0PSECRET"), "a token in an argument is readable by every process on the box")
        let auth = shm.appendingPathComponent("tako-hooks/S/auth")
        XCTAssertEqual(try String(contentsOf: auth, encoding: .utf8), "header = \"X-HT-Session: S\"\nheader = \"Authorization: Bearer T0PSECRET\"\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: auth.path)[.posixPermissions] as? Int, 0o600)
    }

    func testTheAgyWrapperAttachesTakosPluginOnlyInTako() throws {
        let config = RemoteAgentConfig(port: 47_830, home: root.path)
        stub("agy", #"printf '%s\n' "$*""#)
        // The wrapper names the shim by absolute path: put it where the config says.
        try FileManager.default.createDirectory(atPath: config.binDirectory, withIntermediateDirectories: true)
        try config.htShim().write(toFile: config.htPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: config.htPath)
        let wrapper = config.agyWrapper()
        XCTAssertEqual(try sh(wrapper, ["-i", "hi"], env: [:], stdin: ""), "-i hi\n")
        XCTAssertEqual(try sh(wrapper, ["-i", "hi"], env: ["HT_SESSION_ID": "S"], stdin: ""),
                       "--add-dir \(config.agyAddDirectory) --settings {\"notifications\":true} -i hi\n")
        // The user's own --settings are merged with Tako's, as `ht agy-launch` does on the Mac.
        XCTAssertEqual(try sh(wrapper, ["--settings", #"{"theme":"dark"}"#, "-i", "hi"], env: ["HT_SESSION_ID": "S"], stdin: ""),
                       "--add-dir \(config.agyAddDirectory) --settings {\"notifications\":true,\"theme\":\"dark\"} -i hi\n")
        let hooks = try XCTUnwrap(config.files().first { $0.path.hasSuffix(".agents/plugins/tako/hooks.json") })
        XCTAssertTrue(hooks.path.hasPrefix(config.agyAddDirectory + "/"), "agy finds the plugin under the --add-dir folder")
        XCTAssertEqual(hooks.contents, AgyAdapter.hooks(ht: config.htPath), "the Mac's hooks, naming the box's ht")
    }

    // MARK: - agy's hooks from a box

    func testRemoteAgyHooksAreTranslated() throws {
        let prompt = Data(#"{"hookEventName":"PreInvocation","conversationId":"c1","invocationNum":0,"lastUserInput":"hi"}"#.utf8)
        let out = try XCTUnwrap(RemoteHooks.normalize(source: "agy", body: prompt))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
        XCTAssertEqual(json["hook_event_name"] as? String, "UserPromptSubmit")
        XCTAssertEqual(json["session_id"] as? String, "c1")
        XCTAssertNil(RemoteHooks.normalize(source: "agy", body: Data(#"{"hookEventName":"PostInvocation","conversationId":"c1"}"#.utf8)))
        let claude = Data(#"{"hook_event_name":"Stop"}"#.utf8)
        XCTAssertEqual(RemoteHooks.normalize(source: "claude", body: claude), claude)
    }

    // MARK: - Link and activity

    func testTheLinkForwardsTheBridgeAndPollsThroughItsMaster() {
        let args = ControlLink.arguments(configPath: "/c", socketPath: "/s.sock", alias: "tako-bx_a", boxPort: 47_830, localPort: 51_234)
        XCTAssertEqual(args, ["-F", "/c", "-N", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
                              "-o", "ControlMaster=yes", "-o", "ControlPath=/s.sock", "-o", "ControlPersist=no",
                              "-R", "127.0.0.1:47830:127.0.0.1:51234", "tako-bx_a"])
        let poll = ControlLink.pollArguments(configPath: "/c", socketPath: "/s.sock", alias: "tako-bx_a")
        XCTAssertTrue(poll.contains("ControlMaster=no") && poll.contains("ControlPath=/s.sock"))
        let socket = ControlLink.socketPath(boxID: "bx_abcd2345", home: "/Users/someone/Library/Application Support/a very long Tako home folder",
                                            temp: "/var/folders/ab/abcdefghijklmnopqrstuvwxyz0123/T")
        XCTAssertTrue(socket.utf8.count + 17 <= 104, "ssh binds <path>.<16 random chars> first")
        XCTAssertNotEqual(socket, ControlLink.socketPath(boxID: "bx_abcd2345", home: "/other", temp: "/var/folders/ab/abcdefghijklmnopqrstuvwxyz0123/T"))
    }

    /// The poll's script against a fake `/proc` and tmux: CPU time adds up over an agent's whole
    /// process tree, whatever the processes are called.
    func testThePollReadsWhatEachAgentsProcessesDo() throws {
        stub("tmux", #"printf 'pane tako-a 0 1000 100\npane tako-b 1 990 555\n'"#)
        let proc = root.appendingPathComponent("proc")
        for (pid, stat) in [("100", "100 (sh) S 1 1 1 0 0 0 0 0 0 0 10 5 3 2 0"), ("101", "101 (we ird) x) S 100 1 1 0 0 0 0 0 0 0 100 50 0 0 0"),
                            ("7", "7 (other) S 1 1 1 0 0 0 0 0 0 0 9999 0 0 0 0")] {
            let folder = proc.appendingPathComponent(pid)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try (stat + "\n").write(to: folder.appendingPathComponent("stat"), atomically: true, encoding: .utf8)
        }
        let output = try sh(BoxSnapshot.script(work: true), [], env: ["HOME": root.path, "TAKO_PROC_DIR": proc.path], stdin: "")
        let snapshot = try XCTUnwrap(BoxSnapshot(output), output)
        XCTAssertEqual(snapshot.panes, ["tako-a": .init(alive: true, activity: 1000, ticks: 170), "tako-b": .init(alive: false, activity: 990, ticks: 0)])
        XCTAssertNil(snapshot.unpushed, "no clone, nothing counted")
        XCTAssertNil(BoxSnapshot(""), "no answer is not an empty box")
    }

    /// Any program on the box can print what the poll prints; no number may end Tako.
    func testNumbersNoBoxCanHaveAreDropped() throws {
        XCTAssertNil(BoxSnapshot("now \(Int.max)"), "a clock no box has")
        let lines = "now 1000\nwork \(Int.max) 0\nwork 1 \(Int.max)\nwork 2 3\npane tako-a 0 \(Int.min) 5\npane tako-b 0 990 \(Int.max)\npane tako-c 0 990 7"
        let snapshot = try XCTUnwrap(BoxSnapshot(lines))
        XCTAssertEqual([snapshot.unpushed, snapshot.changed], [2, 3])
        XCTAssertEqual(snapshot.panes, ["tako-c": .init(alive: true, activity: 990, ticks: 7)])
        var pulse = AgentPulse()
        for pane in [BoxSnapshot("now 0\npane x 0 1000000000000 0"), BoxSnapshot("now 1000000000000\npane x 0 0 1000000000000")] {
            let read = try XCTUnwrap(pane)
            pulse.note(try XCTUnwrap(read.panes["x"]), boxNow: read.now, at: Date())
        }
    }

    func testUnpushedAndChangedWorkOnTheBoxIsCounted() throws {
        let repo = root.appendingPathComponent("work/web").path
        try FileManager.default.createDirectory(atPath: repo + "/.tako/worktrees/w", withIntermediateDirectories: true)
        _ = runGit(["-C", repo, "init", "-q"])
        for name in ["one", "two"] { _ = runGit(["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", name]) }
        for name in ["new", ".tako/worktrees/w/file"] { try "x".write(toFile: repo + "/" + name, atomically: true, encoding: .utf8) }
        let output = try sh(BoxSnapshot.script(work: true), [], env: ["HOME": root.path, "TAKO_PROC_DIR": root.path], stdin: "")
        let snapshot = try XCTUnwrap(BoxSnapshot(output))
        XCTAssertEqual(snapshot.unpushed, 2)
        XCTAssertEqual(snapshot.changed, 1, "worktree folders are not new files")
    }

    /// What keeps a box up is something happening on it, not a state that says so.
    func testAnAgentCountsAsWorkingOnlyWhileSomethingMoves() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        var pulse = AgentPulse()
        pulse.note(.init(alive: true, activity: 5000, ticks: 100), boxNow: 5000, at: at(0))
        pulse.note(.init(alive: true, activity: 5015, ticks: 110), boxNow: 5015, at: at(15))
        XCTAssertFalse(pulse.isBusy(at: at(15)), "a spinner is not work")
        XCTAssertFalse(pulse.isStill(since: at(0), at: at(15)))
        // Esc: the screen stops, no hook comes.
        for step in 2...12 { pulse.note(.init(alive: true, activity: 5015, ticks: 110), boxNow: 5000 + step * 15, at: at(Double(step) * 15)) }
        XCTAssertTrue(pulse.isStill(since: at(10), at: at(180)))
        XCTAssertFalse(pulse.isStill(since: at(100), at: at(180)), "a hook just now is a sign of life")
        XCTAssertFalse(pulse.isStill(since: at(10), at: at(400)), "without a recent poll Tako can't say")
        let stuck = BoxActivity(state: .working, lastHook: at(10), stateChanged: at(5), pulse: pulse, now: at(180))
        XCTAssertEqual(stuck.lastSign, at(15))
        // A build in the background, its agent at rest.
        pulse.note(.init(alive: true, activity: 5015, ticks: 2000), boxNow: 5195, at: at(195))
        let build = BoxActivity(state: .idle, lastHook: at(10), stateChanged: at(5), pulse: pulse, now: at(195))
        XCTAssertEqual(build, BoxActivity(hasPanes: true, working: true, lastSign: at(195)))
        // An idle prompt that redraws itself keeps nothing up.
        var idle = AgentPulse()
        idle.note(.init(alive: true, activity: 9000, ticks: 0), boxNow: 9000, at: at(900))
        XCTAssertEqual(BoxActivity(state: .idle, lastHook: at(10), stateChanged: at(5), pulse: idle, now: at(900)),
                       BoxActivity(hasPanes: true, working: false, lastSign: at(10)))
        XCTAssertEqual(build.merged(with: stuck).lastSign, at(195))
    }

    // MARK: - The link's ssh

    /// ssh stand-in: the master makes its socket and stays; the poll answers or hangs.
    @MainActor
    func testADeadLinkIsNoticedAndDialedAgain() async throws {
        stub("ssh", #"""
        case "$*" in
          *" -N "*) echo dial >> "$ROOT/ssh.log"; for a; do case "$a" in ControlPath=*) touch "${a#ControlPath=}" ;; esac; done; exec /bin/sleep 60 ;;
          *list-panes*) [ -f "$ROOT/dead" ] && exit 255; echo "now 5" ;;
        esac
        """#.replacingOccurrences(of: "$ROOT", with: root.path))
        let endpoint = BoxEndpoint(boxID: "bx_abcd2345", user: "user", ipv6: "2001:db8::2d", host4: nil, port4: nil,
                                   hostKeyAlias: "tako-bx_abcd2345", knownHostsPath: "/dev/null")
        var port: UInt16?
        var connections = 0
        let link = ControlLink(endpoint: endpoint, configPath: "/none", socketPath: root.path + "/s.sock", localPort: { port },
                               ssh: bin.appendingPathComponent("ssh").path) { connections += 1 }
        defer { link.stop() }
        func until(_ what: () -> Bool) async throws {
            for _ in 0..<200 where !what() { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        link.start()
        try await Task.sleep(nanoseconds: 500_000_000)
        port = 1
        try await until { link.connected }
        XCTAssertTrue(link.connected, "Tako's listener came up after the first try")
        let alive = await link.poll()
        XCTAssertEqual(alive?.now, 5)
        try Data().write(to: root.appendingPathComponent("dead"))
        // Another agent starts on the box: the link is asked, not believed.
        link.start()
        let missed = await link.poll()
        XCTAssertNil(missed)
        // It stays dead until dialed again: the check start() makes may run only now, and would find it well.
        try await until { connections == 2 }
        XCTAssertEqual(connections, 2)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("ssh.log"), encoding: .utf8), "dial\ndial\n")
    }

    func testACommandThatHangsIsCutOff() {
        let started = Date()
        XCTAssertNil(ControlLink.output(of: "/bin/sleep", ["30"], within: 0.5))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(ControlLink.output(of: "/bin/echo", ["hi"], within: 5), "hi\n")
    }

    func testSleepRaisesTheTTLOfWorkingBoxesOnly() async throws {
        let provider = FakeBoxProvider()
        let directory = root.appendingPathComponent("cloud")
        let manager = BoxManager(provider: provider, directory: directory, now: { Date() }, pause: { _ in },
                                 limits: { BoxLimits() }, publicKey: { "ssh-ed25519 AAAApub me@mac" })
        let project = CloudProject(root: "/Users/me/Code/web", name: "web")
        let endpoint = try await manager.ensureRunning(project, .start)
        let extended = await manager.extend([project.key, "not-running"], ttlSeconds: BoxManager.maxTTL)
        XCTAssertEqual(extended, [endpoint.boxID])
        XCTAssertEqual(provider.calls.last, "extend \(endpoint.boxID) ttl=7200")
        await manager.extend([project.key], ttlSeconds: nil)
        XCTAssertEqual(provider.calls.last, "extend \(endpoint.boxID) ttl=1200", "a reconnect extends by the idle minutes")
    }
}
