import Foundation
import XCTest
@testable import Tako

/// Runs the real bootstrap script under /bin/sh in a fake home, with stub `sudo`, `ufw`, `git`
/// and `tmux` that log what they were asked, to check each step happens once.
final class BoxBootstrapTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private var shm: URL { root.appendingPathComponent("shm") }
    private var bin: URL { root.appendingPathComponent("bin") }
    private var log: URL { root.appendingPathComponent("calls.log") }

    private let plan = CloudSessionPlan(sessionID: "S", tmuxSession: "tako-1a2b3c4d", projectRoot: "/Users/me/Code/web",
                                        projectName: "web", repoURL: "https://github.com/me/web.git", remoteDir: ".tako/worktrees/w",
                                        worktreePath: ".tako/worktrees/w", worktreeBranch: "ht/w", worktreeBase: "main",
                                        command: "exec codex", firstCommand: "exec codex -- 'go'")

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("bootstrap-\(UUID().uuidString)")
        for dir in [home, shm, bin] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        stub("sudo", #"echo "sudo $*" >> "$LOG"; if [ "$4" = install ] || [ "$5" = install ]; then printf '#!/bin/sh\n' > "$BIN/mosh-server"; chmod +x "$BIN/mosh-server"; fi; [ "$1" = -n ] && shift; [ "$1" = ufw ] && "$BIN/ufw" "$@" ; exit 0"#)
        stub("ufw", #"echo "ufw $*" >> "$LOG""#)
        stub("git", #"""
        echo "git $*" >> "$LOG"
        case "$1" in
          clone) mkdir -p "$4/.git" ;;
          rev-parse) exit 1 ;;
          worktree) if [ "$4" = -b ]; then mkdir -p "$6"; else mkdir -p "$4"; fi ;;
        esac
        exit 0
        """#)
        stub("tmux", #"""
        echo "tmux $*" >> "$LOG"
        case "$1" in
          has-session) [ -f "$ROOT/tmux-session" ] ;;
          new-session) env > "$ROOT/tmux-env"; touch "$ROOT/tmux-session" ;;
          *) exit 0 ;;
        esac
        """#)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testEachStepRunsOnceAcrossAttaches() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123", "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-xyz"])
        let first = try run(env: env, stdin: BoxBootstrap.launcher(for: plan))
        XCTAssertEqual(first.status, 0, first.output)
        XCTAssertEqual(first.output.split(separator: "\n"), ["bootstrapped", "cloned", "worktree", "created"])
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(calls.contains("apt-get install -y -qq mosh"), calls)
        XCTAssertTrue(calls.contains("ufw allow 60000:60100/udp"), calls)
        XCTAssertTrue(calls.contains("git clone -q https://github.com/me/web.git \(home.path)/work/web"), calls)
        XCTAssertTrue(calls.contains("git worktree add -q -b ht/w .tako/worktrees/w HEAD"), calls)
        XCTAssertTrue(calls.contains("tmux new-session -d -s tako-1a2b3c4d -x 200 -y 50 sh \(home.path)/.tako/sessions/tako-1a2b3c4d.sh"), calls)
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".tmux.conf"), encoding: .utf8), BoxBootstrap.tmuxConf + "\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".tako/bootstrap-v\(BoxBootstrap.version)").path))
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".tako/sessions/tako-1a2b3c4d.sh"), encoding: .utf8),
                       BoxBootstrap.launcher(for: plan))

        // Secrets: in a 0600 RAM file for the launcher, and not in tmux's own environment.
        let secrets = shm.appendingPathComponent("tako-tako-1a2b3c4d.env")
        XCTAssertEqual(try String(contentsOf: secrets, encoding: .utf8),
                       "export CLAUDE_CODE_OAUTH_TOKEN='sk-ant-oat01-xyz'\nexport GH_TOKEN='gho_abc123'\n")
        let mode = try FileManager.default.attributesOfItem(atPath: secrets.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let tmuxEnv = try String(contentsOf: root.appendingPathComponent("tmux-env"), encoding: .utf8)
        XCTAssertFalse(tmuxEnv.contains("gho_abc123"))
        XCTAssertFalse(tmuxEnv.contains("sk-ant-oat01-xyz"))

        try FileManager.default.removeItem(at: log)
        let second = try run(env: env, stdin: BoxBootstrap.launcher(for: plan))
        XCTAssertEqual(second.status, 0, second.output)
        XCTAssertEqual(second.output, "attached\n")
        let again = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(again, "tmux has-session -t =tako-1a2b3c4d\n", "nothing is redone on a reattach")
    }

    func testTheFirewallOpensOncePerBoot() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: [:])
        _ = try run(env: env, stdin: "")
        try FileManager.default.removeItem(at: shm.appendingPathComponent("tako-firewall"))
        try FileManager.default.removeItem(at: log)
        _ = try run(env: env, stdin: "")
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(calls.contains("ufw allow 60000:60100/udp"), "a resumed box lost its RAM marker, so the rule is applied again")
        XCTAssertFalse(calls.contains("apt-get"))
    }

    func testFailuresAreReported() throws {
        stub("git", #"echo "git $*" >> "$LOG"; [ "$1" = clone ] && exit 128; exit 0"#)
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("git clone https://github.com/me/web.git failed"), result.output)
    }

    func testOnlyPlainTokensArePassed() {
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_ok", "CLAUDE_CODE_OAUTH_TOKEN": "x'; rm -rf ~; '"])
        XCTAssertEqual(env["GH_TOKEN"], "gho_ok")
        XCTAssertNil(env["CLAUDE_CODE_OAUTH_TOKEN"])
        XCTAssertFalse(BoxBootstrap.script.contains("gho_ok"), "secrets travel as env, never in the script")
    }

    func testLauncherReadsAndDeletesTheSecretFile() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("work/web/sub"), withIntermediateDirectories: true)
        var plan = self.plan
        plan.remoteDir = "sub"
        plan.firstCommand = nil
        plan.command = #"echo "token=$GH_TOKEN dir=$(basename "$PWD")""#
        let secrets = shm.appendingPathComponent("tako-tako-1a2b3c4d.env")
        try "export GH_TOKEN='gho_abc'\n".write(to: secrets, atomically: true, encoding: .utf8)
        let launcher = root.appendingPathComponent("launcher.sh")
        try BoxBootstrap.launcher(for: plan).write(to: launcher, atomically: true, encoding: .utf8)
        let result = try execute(["/bin/sh", launcher.path], env: ["HOME": home.path, "TAKO_SHM_DIR": shm.path], stdin: "")
        XCTAssertEqual(result.output, "token=gho_abc dir=sub\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: secrets.path))
    }

    // MARK: - Bridge

    func testBridgeFilesAndVariablesReachTheSession() throws {
        let config = RemoteAgentConfig(port: 47_830, home: home.path)
        var plan = self.plan
        plan.label = "it's-api"
        plan.channels = true
        let bridge = BoxBootstrap.bridgeEnvironment(for: plan, token: "tok123", port: 47_830)
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123"], bridge: bridge, home: home.path)
        let result = try run(env: env, stdin: BoxBootstrap.launcher(for: plan), files: config.files())
        XCTAssertEqual(result.status, 0, result.output)
        for file in config.files() {
            XCTAssertEqual(try String(contentsOfFile: file.path, encoding: .utf8), file.contents, file.path)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, file.executable ? 0o755 : 0o644, file.path)
        }
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: home.appendingPathComponent(".tako/bin/agy").path))

        // The env file carries the bridge variables, quoted, and tmux's own environment doesn't.
        let envFile = shm.appendingPathComponent("tako-tako-1a2b3c4d.env")
        let sourced = try execute(["/bin/sh", "-c", #". "$1"; printf '%s|%s|%s|%s|%s|%s' "$HT_SESSION_ID" "$HT_HOOK_TOKEN" "$HT_LABEL" "$TAKO_BRIDGE_PORT" "$HT_CHANNELS" "$GH_TOKEN""#, "sh", envFile.path],
                                  env: [:], stdin: "")
        XCTAssertEqual(sourced.output, "S|tok123|it's-api|47830|1|gho_abc123")
        let tmuxEnv = try String(contentsOf: root.appendingPathComponent("tmux-env"), encoding: .utf8)
        XCTAssertFalse(tmuxEnv.contains("tok123"))

        // A second attach rewrites the files (an update reaches running boxes) and nothing else.
        try "stale".write(toFile: config.htPath, atomically: true, encoding: .utf8)
        let again = try run(env: env, stdin: "", files: config.files())
        XCTAssertEqual(again.output, "attached\n")
        XCTAssertEqual(try String(contentsOfFile: config.htPath, encoding: .utf8), config.htShim())
    }

    func testAgyGetsTakosServerOnlyWhenItIsSetUp() throws {
        let config = RemoteAgentConfig(port: 47_830, home: home.path)
        let gemini = home.appendingPathComponent(".gemini/config/mcp_config.json")
        let env = BoxBootstrap.environment(for: plan, secrets: [:], home: home.path)
        _ = try run(env: env, stdin: "", files: config.files())
        XCTAssertFalse(FileManager.default.fileExists(atPath: gemini.path), "no ~/.gemini: agy isn't set up on this box")

        try FileManager.default.createDirectory(at: gemini.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"mcpServers": {"mine": {"command": "x"}}}"#.write(to: gemini, atomically: true, encoding: .utf8)
        _ = try run(env: env, stdin: "", files: config.files())
        let merged = try JSONSerialization.jsonObject(with: Data(contentsOf: gemini)) as? [String: Any]
        let servers = merged?["mcpServers"] as? [String: Any]
        XCTAssertNotNil(servers?["mine"], "the user's servers stay")
        XCTAssertEqual((servers?["tako"] as? [String: Any])?["command"] as? String, config.htPath)
    }

    func testAnUnexpectedHomeFails() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: [:], home: "/home/user")
        let result = try run(env: env, stdin: "")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("not /home/user"), result.output)
    }

    // MARK: - Helpers

    private func stub(_ name: String, _ body: String) {
        let url = bin.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func run(env: [String: String], stdin: String, files: [RemoteAgentConfig.File] = []) throws -> (status: Int32, output: String) {
        let script = root.appendingPathComponent("bootstrap.sh")
        try BoxBootstrap.script(files: files).write(to: script, atomically: true, encoding: .utf8)
        var environment = env
        environment["HOME"] = home.path
        environment["TAKO_SHM_DIR"] = shm.path
        environment["LOG"] = log.path
        environment["BIN"] = bin.path
        environment["ROOT"] = root.path
        return try execute(["/bin/sh", script.path], env: environment, stdin: stdin)
    }

    private func execute(_ argv: [String], env: [String: String], stdin: String) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        var environment = env
        environment["PATH"] = bin.path + ":/usr/bin:/bin"
        process.environment = environment
        let input = Pipe()
        let out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        try process.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
