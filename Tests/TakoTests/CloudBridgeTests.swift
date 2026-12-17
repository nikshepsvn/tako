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
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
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
        process.environment = env.merging(["PATH": bin.path + ":/usr/bin:/bin", "ROOT": root.path]) { $1 }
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
        // curl stand-in: logs its URL and body, answers like the bridge.
        stub("curl", #"""
        for a; do url="$a"; done
        body=$(cat)
        printf '%s %s\n' "$url" "$body" >> "$ROOT/curl.log"
        case "$url" in
          */mcp) case "$body" in *'"id"'*) printf '{"jsonrpc":"2.0","id":1,"result":{}}' ;; esac ;;
        esac
        """#)
        let shim = RemoteAgentConfig(port: 47_830, home: "/home/user").htShim()
        XCTAssertEqual(try sh(shim, ["hook", "agy"], env: [:], stdin: "{}"), "{}\n", "agy gets its reply outside Tako too")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("curl.log").path))

        let session = ["HT_SESSION_ID": "S", "HT_HOOK_TOKEN": "T", "TAKO_BRIDGE_PORT": "47830"]
        XCTAssertEqual(try sh(shim, ["hook", "agy"], env: session, stdin: #"{"hookEventName":"Stop"}"#), "{}\n")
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
        XCTAssertEqual(ControlLink.liveSessions("tako-1 0\ntako-2 1\ntako-3 0\nbad\n"), ["tako-1", "tako-3"])
        let socket = ControlLink.socketPath(boxID: "bx_abcd2345", home: "/Users/someone/Library/Application Support/a very long Tako home folder",
                                            temp: "/var/folders/ab/abcdefghijklmnopqrstuvwxyz0123/T")
        XCTAssertTrue(socket.utf8.count + 17 <= 104, "ssh binds <path>.<16 random chars> first")
        XCTAssertNotEqual(socket, ControlLink.socketPath(boxID: "bx_abcd2345", home: "/other", temp: "/var/folders/ab/abcdefghijklmnopqrstuvwxyz0123/T"))
    }

    func testOnlyWorkingAgentsKeepABoxUp() {
        let working = CloudSessions.workingProjects([("a", .working), ("b", .idle), ("c", .needsInput("approve")), ("b", .working), ("d", .starting)])
        XCTAssertEqual(working, ["a", "b"])
    }

    func testSleepRaisesTheTTLOfWorkingBoxesOnly() async throws {
        let provider = FakeBoxProvider()
        let directory = root.appendingPathComponent("cloud")
        let manager = BoxManager(provider: provider, directory: directory, now: { Date() }, pause: { _ in },
                                 idleMinutes: { 20 }, publicKey: { "ssh-ed25519 AAAApub me@mac" })
        let project = CloudProject(root: "/Users/me/Code/web", name: "web")
        let endpoint = try await manager.ensureRunning(project, mayStart: true)
        let extended = await manager.extend([project.key, "not-running"], ttlSeconds: BoxManager.maxTTL)
        XCTAssertEqual(extended, [endpoint.boxID])
        XCTAssertEqual(provider.calls.last, "extend \(endpoint.boxID) ttl=7200")
        await manager.extend([project.key], ttlSeconds: nil)
        XCTAssertEqual(provider.calls.last, "extend \(endpoint.boxID) ttl=1200", "a reconnect extends by the idle minutes")
    }
}
