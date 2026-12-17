import Foundation
import XCTest
@testable import Tako

final class CloudTransportTests: XCTestCase {
    private let endpoint = BoxEndpoint(boxID: "bx_xhydnee3", user: "user", ipv6: "2001:41d0:8:c9c9:100::2d",
                                       host4: "5.135.136.201", port4: 19045, hostKeyAlias: "tako-bx_xhydnee3",
                                       knownHostsPath: "/Users/me/.tako/cloud/known_hosts")

    func testMoshAttachesToTheSessionThroughThePinnedConfig() {
        let line = CloudTransport.moshCommand(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: "/Users/me/.tako/cloud/ssh/bx_xhydnee3.config")
        XCTAssertEqual(line, "TERM=xterm-256color mosh --predict=always -p 60000:60100 "
            + "--ssh='ssh -F '\\''/Users/me/.tako/cloud/ssh/bx_xhydnee3.config'\\''' tako-bx_xhydnee3 -- tmux attach -t =tako-1a2b3c4d")
    }

    func testSSHFallbackGoesThroughTheIPv4Port() {
        let line = CloudTransport.sshCommand(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: "/Users/me/My Data/it's.config")
        XCTAssertEqual(line, "TERM=xterm-256color ssh -F '/Users/me/My Data/it'\\''s.config' -tt tako-bx_xhydnee3-4 'tmux attach -t =tako-1a2b3c4d'")
    }

    func testOnlyRoutesThatExistGetACommand() {
        var v4Only = endpoint
        v4Only.ipv6 = nil
        XCTAssertNil(CloudTransport.moshCommand(endpoint: v4Only, session: "s", configPath: "/c"))
        XCTAssertNotNil(CloudTransport.sshCommand(endpoint: v4Only, session: "s", configPath: "/c"))
        var v6Only = endpoint
        v6Only.host4 = nil
        XCTAssertNil(CloudTransport.sshCommand(endpoint: v6Only, session: "s", configPath: "/c"))
    }

    func testSSHConfigPinsTheHostKeyUnderTheBoxAlias() {
        let config = CloudTransport.sshConfig(for: endpoint, keyPath: "/Users/me/.ssh/ascii_box_ed25519")
        XCTAssertTrue(config.contains("Host tako-bx_xhydnee3\n  HostName 2001:41d0:8:c9c9:100::2d\n"))
        XCTAssertTrue(config.contains("Host tako-bx_xhydnee3-4\n  HostName 5.135.136.201\n  Port 19045\n"))
        XCTAssertEqual(config.components(separatedBy: "HostKeyAlias tako-bx_xhydnee3\n").count, 3, "both routes check the same key")
        XCTAssertEqual(config.components(separatedBy: "StrictHostKeyChecking yes").count, 3)
        XCTAssertTrue(config.contains("UserKnownHostsFile \"/Users/me/.tako/cloud/known_hosts\""))
        XCTAssertTrue(config.contains("IdentityFile \"/Users/me/.ssh/ascii_box_ed25519\""))
        XCTAssertFalse(config.contains("StrictHostKeyChecking no"))
    }

    func testReadyFileSourcesBackToTheSameCommands() throws {
        let config = "/tmp/it's here/bx.config"
        let text = CloudTransport.readyFile(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: config, forceSSH: false)
        let output = try sh(". \"$1\"; printf '%s\\n%s\\n%s' \"$TAKO_BOX\" \"$TAKO_MOSH\" \"$TAKO_SSH\"", file: text)
        XCTAssertEqual(output, ["bx_xhydnee3",
                                CloudTransport.moshCommand(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: config)!,
                                CloudTransport.sshCommand(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: config)!]
            .joined(separator: "\n"))
        let sshOnly = CloudTransport.readyFile(endpoint: endpoint, session: "s", configPath: config, forceSSH: true)
        XCTAssertTrue(sshOnly.contains("TAKO_MOSH=''"))
    }

    func testHTTPSCloneURLs() {
        XCTAssertEqual(CloudTransport.httpsCloneURL("git@github.com:nikshepsvn/tako.git"), "https://github.com/nikshepsvn/tako.git")
        XCTAssertEqual(CloudTransport.httpsCloneURL("ssh://git@github.com/o/r"), "https://github.com/o/r.git")
        XCTAssertEqual(CloudTransport.httpsCloneURL("https://github.com/o/r.git\n"), "https://github.com/o/r.git")
        XCTAssertEqual(CloudTransport.httpsCloneURL("https://x-access-token:secret@github.com/o/r"), "https://github.com/o/r.git",
                       "a token in the Mac's remote never reaches the box")
        XCTAssertNil(CloudTransport.httpsCloneURL("/Users/me/repo"))
        XCTAssertNil(CloudTransport.httpsCloneURL("https://github.com/o/r'; rm -rf ~"))
    }

    // MARK: - Remote agent command

    func testClaudeResumesOnTheBoxWhenItHasTheConversation() {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/Users/me/Code/web")
        spec.agentSessionId = "0b7e7c1e-1111-4222-8333-444455556666"
        spec.worktreeName = "api"
        let line = RemoteAgentCommand.line(for: spec, resume: true, task: "fix it's tests")
        XCTAssertEqual(line, """
        if ls "$HOME"/.claude/projects/*/0b7e7c1e-1111-4222-8333-444455556666.jsonl >/dev/null 2>&1; then
          [ -d .claude/worktrees/'api' ] && cd .claude/worktrees/'api'
          exec "$HOME"/.tako/bin/claude --name 'api' --resume '0b7e7c1e-1111-4222-8333-444455556666'
        else
          exec "$HOME"/.tako/bin/claude --name 'api' --session-id '0b7e7c1e-1111-4222-8333-444455556666' --worktree 'api' -- 'fix it'\\''s tests'
        fi
        """)
    }

    func testCodexStartsOrResumesItsThread() {
        var spec = LaunchSpec(label: "w", kind: .codex, cwd: "/r")
        XCTAssertEqual(RemoteAgentCommand.line(for: spec, resume: false, task: nil), #"exec "$HOME"/.tako/bin/codex"#)
        XCTAssertEqual(RemoteAgentCommand.line(for: spec, resume: false, task: "go"), #"exec "$HOME"/.tako/bin/codex -- 'go'"#)
        spec.agentSessionId = "019a-thread"
        XCTAssertEqual(RemoteAgentCommand.line(for: spec, resume: true, task: nil), #"exec "$HOME"/.tako/bin/codex resume '019a-thread'"#)
    }

    func testRemoteCommandsParseAsShell() throws {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/r")
        spec.agentSessionId = "0b7e7c1e-1111-4222-8333-444455556666"
        for line in [RemoteAgentCommand.line(for: spec, resume: true, task: "a \"b\" $c `d`"),
                     RemoteAgentCommand.line(for: LaunchSpec(label: "w", kind: .codex, cwd: "/r"), resume: false, task: "x'y")] {
            XCTAssertNoThrow(try sh("sh -n \"$1\"", file: line))
        }
    }

    // MARK: - Plan

    func testPlanMirrorsTheProjectAndItsFolder() throws {
        let repo = try makeRepo(origin: "git@github.com:me/web.git")
        defer { try? FileManager.default.removeItem(atPath: repo) }
        try FileManager.default.createDirectory(atPath: repo + "/apps/site", withIntermediateDirectories: true)
        var spec = LaunchSpec(label: "site", kind: .codex, cwd: repo + "/apps/site")
        spec.agentSessionId = nil
        let plan = try CloudTransport.plan(for: spec, resume: false, task: "build").get()
        XCTAssertEqual(plan.projectName, (repo as NSString).lastPathComponent)
        XCTAssertEqual(plan.repoURL, "https://github.com/me/web.git")
        XCTAssertEqual(plan.remoteDir, "apps/site")
        XCTAssertEqual(plan.tmuxSession, "tako-" + spec.id.uuidString.lowercased().prefix(8))
        XCTAssertEqual(plan.command, #"exec "$HOME"/.tako/bin/codex"#)
        XCTAssertEqual(plan.firstCommand, #"exec "$HOME"/.tako/bin/codex -- 'build'"#, "the task rides on the first start only")
        XCTAssertNil(plan.worktreePath)
    }

    func testPlanRefusesProjectsItCannotClone() throws {
        let repo = try makeRepo(origin: nil)
        defer { try? FileManager.default.removeItem(atPath: repo) }
        guard case .failure(let error) = CloudTransport.plan(for: LaunchSpec(label: "a", kind: .claude, cwd: repo), resume: false, task: nil) else {
            return XCTFail("a repo without an origin can't be cloned on the box")
        }
        XCTAssertTrue(error.description.contains("origin"))
    }

    func testAttachScriptParses() throws {
        XCTAssertNoThrow(try sh("sh -n \"$1\"", file: CloudTransport.attachScript))
        XCTAssertEqual(CloudTransport.launchLine(scriptPath: "/Users/me/My Data/tako-cloud-attach", sessionID: "ABC"),
                       "'/Users/me/My Data/tako-cloud-attach' ABC\n")
    }

    /// The real attach loop against a fake Tako: a dropped link is retried, a clean exit ends it.
    func testAttachLoopReattachesAfterAFailureAndEndsOnACleanExit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("attach-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("requests"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("tako-cloud-attach")
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        let id = UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, id]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // Fake Tako: the first answer's link fails with 255 (ssh's network error), the second ends cleanly.
        var answers = ["TAKO_BOX='bx_t'\nTAKO_MOSH=''\nTAKO_SSH='sh -c \"exit 255\"'\n", "TAKO_BOX='bx_t'\nTAKO_MOSH=''\nTAKO_SSH='true'\n"]
        let request = dir.appendingPathComponent("requests/\(id)")
        let deadline = Date().addingTimeInterval(15)
        while process.isRunning, Date() < deadline {
            if let line = try? String(contentsOf: request, encoding: .utf8), !answers.isEmpty {
                try? FileManager.default.removeItem(at: request)
                let nonce = line.split(separator: " ")[0]
                try answers.removeFirst().write(to: dir.appendingPathComponent("sessions/\(id).ready.\(nonce)"), atomically: true, encoding: .utf8)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertFalse(process.isRunning, "the loop ends once the agent exits cleanly")
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(output.contains("Connection lost (exit 255). Reattaching in 1s."), output)
        XCTAssertTrue(output.contains("Reattaching..."), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("sessions/\(id).pid").path),
                       "the pid file goes with the loop, so Tako sees the agent end")
    }

    // MARK: - Helpers

    /// Runs `/bin/sh -c script _ <file holding text>` and returns its output.
    private func sh(_ script: String, file text: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sh-\(UUID().uuidString)")
        try text.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", url.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        if process.terminationStatus != 0 { throw BoxError.command(output) }
        return output
    }

    private func makeRepo(origin: String?) throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("cloudrepo-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let resolved = (path as NSString).resolvingSymlinksInPath
        _ = runGit(["-C", resolved, "init", "-q"])
        _ = runGit(["-C", resolved, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init"])
        if let origin { _ = runGit(["-C", resolved, "remote", "add", "origin", origin]) }
        return resolved
    }
}
