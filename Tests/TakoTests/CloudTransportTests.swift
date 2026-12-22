import Foundation
import XCTest
@testable import Tako

final class CloudTransportTests: XCTestCase {
    private let endpoint = BoxEndpoint(boxID: "bx_abcd2345", user: "user", ipv6: "2001:db8::2d",
                                       host4: "203.0.113.9", port4: 22007, hostKeyAlias: "tako-bx_abcd2345",
                                       knownHostsPath: "/Users/me/.tako/cloud/known_hosts")

    func testMoshAttachesToTheSessionThroughThePinnedConfig() {
        let line = CloudTransport.moshCommand(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: "/Users/me/.tako/cloud/ssh/bx_abcd2345.config")
        XCTAssertEqual(line, "TERM=xterm-256color mosh --predict=always -p 60000:60100 "
            + "--ssh='ssh -F '\\''/Users/me/.tako/cloud/ssh/bx_abcd2345.config'\\''' tako-bx_abcd2345 -- tmux -u attach -t =tako-1a2b3c4d")
    }

    func testSSHFallbackGoesThroughTheIPv4Port() {
        let line = CloudTransport.sshCommand(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: "/Users/me/My Data/it's.config")
        XCTAssertEqual(line, "TERM=xterm-256color ssh -F '/Users/me/My Data/it'\\''s.config' -tt tako-bx_abcd2345-4 'tmux -u attach -t =tako-1a2b3c4d'")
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
        XCTAssertTrue(config.contains("Host tako-bx_abcd2345\n  HostName 2001:db8::2d\n"))
        XCTAssertTrue(config.contains("Host tako-bx_abcd2345-4\n  HostName 203.0.113.9\n  Port 22007\n"))
        XCTAssertEqual(config.components(separatedBy: "HostKeyAlias tako-bx_abcd2345\n").count, 3, "both routes check the same key")
        XCTAssertEqual(config.components(separatedBy: "StrictHostKeyChecking yes").count, 3)
        XCTAssertTrue(config.contains("UserKnownHostsFile \"/Users/me/.tako/cloud/known_hosts\""))
        XCTAssertTrue(config.contains("IdentityFile \"/Users/me/.ssh/ascii_box_ed25519\""))
        XCTAssertFalse(config.contains("StrictHostKeyChecking no"))
    }

    func testReadyFileSourcesBackToTheSameCommands() throws {
        let config = "/tmp/it's here/bx.config"
        let text = CloudTransport.readyFile(endpoint: endpoint, session: "tako-1a2b3c4d", configPath: config, forceSSH: false)
        let output = try sh(". \"$1\"; printf '%s\\n%s\\n%s' \"$TAKO_BOX\" \"$TAKO_MOSH\" \"$TAKO_SSH\"", file: text)
        XCTAssertEqual(output, ["bx_abcd2345",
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
          [ -d .claude/worktrees/'api' ] && cd .claude/worktrees/'api' || set -- --worktree 'api'
          exec "$HOME"/.tako/bin/claude --name 'api' --session-id '0b7e7c1e-1111-4222-8333-444455556666' "$@" -- 'fix it'\\''s tests'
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

    /// Codex and agy name their conversation after the plan was written: a box set up again after
    /// an idle stop must carry on with it, not begin a new one.
    func testASecondStartResumesTheConversationNamedSinceTheFirst() throws {
        let repo = try makeRepo(origin: "git@github.com:me/web.git")
        defer { try? FileManager.default.removeItem(atPath: repo) }
        for (kind, resumes) in [(SessionKind.codex, "codex resume 'thread-1'"), (.agy, "agy --conversation 'thread-1'")] {
            var spec = LaunchSpec(label: "w", kind: kind, cwd: repo)
            var plan = try CloudTransport.plan(for: spec, resume: false, task: "go").get()
            spec.agentSessionId = "thread-1"
            XCTAssertEqual(plan.again(for: spec), plan, "a first start that failed half way is still the first")
            var moved = spec, old = plan
            moved.account = "work"
            XCTAssertEqual(plan.again(for: moved).account, "work", "moved before it ever ran")
            old.kind = nil
            XCTAssertEqual(old.again(for: spec).kind, kind, "saved before plans named the kind")
            // What `prepare` saves once the agent has run.
            plan.firstCommand = nil
            plan.firstStart = false
            XCTAssertFalse(plan.command.contains("thread-1"))
            XCTAssertTrue(plan.again(for: spec).command.hasSuffix(resumes), plan.again(for: spec).command)
            XCTAssertTrue(BoxBootstrap.launcher(for: plan.again(for: spec)).contains(resumes))
            XCTAssertEqual(plan.again(for: nil), plan)
        }
    }

    /// A cloud agent's worktree is a name on this Mac and a folder on the box.
    func testACloudAgentMakesNoWorktreeOnThisMac() throws {
        let repo = try makeRepo(origin: "git@github.com:me/web.git")
        defer { try? FileManager.default.removeItem(atPath: repo) }
        let info = try XCTUnwrap(GitInspector.query(repo))
        let branch = info.branch
        for kind in [SessionKind.codex, .claude] {
            var spec = LaunchSpec(label: "site", kind: kind, cwd: repo)
            spec.cloud = true
            if kind == .claude { spec.agentSessionId = "0b7e7c1e-1111-4222-8333-444455556666" }
            let before = try FileManager.default.subpathsOfDirectory(atPath: repo).sorted()
            let prepared = SessionLaunchPreparation.synchronous(spec, resume: false, worktree: true)
            XCTAssertNil(prepared.error)
            XCTAssertEqual(prepared.spec.cwd, info.mainRoot)
            XCTAssertEqual(prepared.spec.baseBranch, branch)
            XCTAssertFalse(prepared.spec.isWorktree, "nothing here to poll, warm, merge or remove")
            XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.spec.workPath))
            XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: repo).sorted(), before)
            XCTAssertEqual(runGit(["-C", repo, "worktree", "list"])?.split(separator: "\n").count, 1)

            let name = "site-" + spec.id.uuidString.lowercased().prefix(8)
            let plan = try CloudTransport.plan(for: prepared.spec, resume: false, task: nil).get()
            XCTAssertEqual(plan.worktreeBase, branch)
            XCTAssertEqual(plan.localRoot, info.root)
            XCTAssertNil(plan.byUser, "only what starts it knows")
            if kind == .codex {
                XCTAssertEqual(plan.worktreePath, ".tako/worktrees/" + name)
                XCTAssertEqual(plan.worktreeBranch, "ht/" + name)
                XCTAssertEqual(plan.remoteDir, ".tako/worktrees/" + name)
            } else {
                XCTAssertEqual(plan.worktreePath, ".claude/worktrees/" + name, "where Claude would make it")
                XCTAssertEqual(plan.worktreeBranch, prepared.spec.worktreeBranch)
                XCTAssertEqual(plan.remoteDir, "", "the command goes in by itself")
                XCTAssertTrue(plan.command.contains("set -- --worktree '\(name)'"), plan.command)
            }
        }
    }

    func testWhatStaysOnThisMacIsSaid() throws {
        let repo = try makeRepo(origin: nil)
        let origin = repo + "-origin"
        defer { [repo, origin].forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let branch = try XCTUnwrap(GitInspector.query(repo)?.branch)
        _ = runGit(["clone", "-q", "--bare", repo, origin])
        _ = runGit(["-C", repo, "remote", "add", "origin", origin])
        _ = runGit(["-C", repo, "fetch", "-q", "origin"])
        _ = runGit(["-C", repo, "remote", "set-head", "origin", branch])
        let clean = try XCTUnwrap(LocalState.read(repo))
        XCTAssertNil(clean.note(base: branch), "nothing is left behind, so nothing is said")
        XCTAssertNil(clean.note(base: nil))

        _ = runGit(["-C", repo, "checkout", "-q", "-b", "feature"])
        _ = runGit(["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "mine"])
        try "x".write(toFile: repo + "/new", atomically: true, encoding: .utf8)
        let state = try XCTUnwrap(LocalState.read(repo))
        XCTAssertEqual(state.note(base: "feature"), "Not on the box, only on this Mac: 1 unpushed commit, 1 new file (branch feature). "
            + "The agent starts from GitHub's \(branch), not from feature. Commit and push to use it there.")
        XCTAssertNil(LocalState.read(repo + "/missing"))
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
        XCTAssertEqual(CloudTransport.launchLine(scriptPath: "/Users/me/My Data/tako-cloud-attach", sessionID: "ABC", mayStart: true),
                       "exec '/Users/me/My Data/tako-cloud-attach' ABC start\n")
        XCTAssertTrue(CloudTransport.launchLine(scriptPath: "/x", sessionID: "ABC", mayStart: false).hasSuffix(" ABC attach\n"))
    }

    /// The failure line takes the shell's place, says why, and ends without running anything.
    func testAFailedLaunchReplacesTheShellAndSaysWhy() throws {
        let line = CloudTransport.failureLine("it's broken; $(touch /tmp/no) `id`")
        let output = try sh(". \"$1\"; echo STILL A SHELL", file: line)
        XCTAssertTrue(output.contains("[tako] Cloud: it's broken; $(touch /tmp/no) `id`"), output)
        XCTAssertTrue(output.contains("Nothing was started"), output)
        XCTAssertFalse(output.contains("STILL A SHELL"), "no shell is left behind")
    }

    /// The real attach loop against a fake Tako, typed into a real shell: a dropped link is retried
    /// without asking for the box to be started, a clean exit waits for Return, and nothing typed
    /// at any point reaches a shell on the Mac.
    func testAttachLoopNeverLeavesAShellAndOnlyReturnStartsABox() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("attach-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["requests", "sessions"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = dir.appendingPathComponent("tako-cloud-attach")
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let id = UUID().uuidString
        func file(_ suffix: String) -> URL { dir.appendingPathComponent("sessions/\(id).\(suffix)") }
        let marks = dir.appendingPathComponent("marks").path, pwned = dir.appendingPathComponent("pwned")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let input = Pipe(), out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        try process.run()
        func type(_ text: String) { input.fileHandleForWriting.write(Data(text.utf8)) }
        type(CloudTransport.launchLine(scriptPath: script.path, sessionID: id, mayStart: true))

        // Each answer's link notes whether the pane counts as attached while it runs.
        let seen = "cat \"\(file("attached").path)\" >> \(marks); echo >> \(marks); exit "
        func answer(_ code: Int) -> String { "TAKO_BOX='bx_t'\nTAKO_MOSH=''\nTAKO_SSH=\(shellQuote("sh -c " + shellQuote(seen + "\(code)")))\n" }
        var answers = [answer(255), answer(0), answer(0)]
        var asked: [Bool] = []
        let request = dir.appendingPathComponent("requests/\(id)")
        let deadline = Date().addingTimeInterval(30)
        while asked.count < 3, process.isRunning, Date() < deadline {
            if let line = try? String(contentsOf: request, encoding: .utf8) {
                try? FileManager.default.removeItem(at: request)
                let parsed = CloudSessions.attachRequest(line)
                asked.append(parsed.ask.mayStart)
                try answers.removeFirst().write(to: file("ready.\(parsed.nonce)"), atomically: true, encoding: .utf8)
                if asked.count == 2 {
                    // The agent ended. Let the pane settle, then type as a late message would,
                    // and press Return.
                    Thread.sleep(forTimeInterval: 3)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: file("attached").path), "nothing to type into")
                    type("touch '\(pwned.path)'\n")
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(asked, [true, false, true], "launch asks, the retry doesn't, Return does")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(process.isRunning, "the pane stays after the agent ends")
        XCTAssertEqual(try String(contentsOf: file("pid"), encoding: .utf8), "\(process.processIdentifier)\n", "the loop took the shell's place")
        try input.fileHandleForWriting.close()
        let closing = Date().addingTimeInterval(10)
        while process.isRunning, Date() < closing { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertFalse(process.isRunning, "the loop ends with its terminal")
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pwned.path), "typed text never runs on the Mac")
        XCTAssertTrue(output.contains("Connection lost (exit 255). Reattaching in 1s."), output)
        XCTAssertTrue(output.contains("Press Return to open it again."), output)
        XCTAssertEqual(try String(contentsOfFile: marks, encoding: .utf8).split(separator: "\n").map(String.init),
                       Array(repeating: "\(process.processIdentifier)", count: 3), "attached exactly while a link runs")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("pid").path), "the pid file goes with the loop")
    }

    /// A pane that had to use ssh once, because the box had no mosh yet, takes mosh as soon as it is offered.
    func testAPaneWithoutMoshOnceUsesItTheNextTime() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mosh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["requests", "sessions"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = dir.appendingPathComponent("tako-cloud-attach"), marks = dir.appendingPathComponent("marks")
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        let id = UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, id, "start"]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        func link(_ name: String, _ code: Int) -> String { shellQuote("sh -c " + shellQuote("echo \(name) >> \"\(marks.path)\"; exit \(code)")) }
        // No mosh twice, then mosh: each ssh drops at once, and mosh ends well.
        var answers = ["''", "''", link("mosh", 0)]
        let request = dir.appendingPathComponent("requests/\(id)"), deadline = Date().addingTimeInterval(30)
        while !answers.isEmpty, process.isRunning, Date() < deadline {
            if let line = try? String(contentsOf: request, encoding: .utf8) {
                try? FileManager.default.removeItem(at: request)
                try "TAKO_BOX='bx_t'\nTAKO_MOSH=\(answers.removeFirst())\nTAKO_SSH=\(link("ssh", 255))\n"
                    .write(to: dir.appendingPathComponent("sessions/\(id).ready.\(CloudSessions.attachRequest(line).nonce)"), atomically: true, encoding: .utf8)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        func links() -> [String] { ((try? String(contentsOf: marks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        while links().count < 3, process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        try input.fileHandleForWriting.close()
        let closing = Date().addingTimeInterval(10)
        while process.isRunning, Date() < closing { Thread.sleep(forTimeInterval: 0.1) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        XCTAssertEqual(links(), ["ssh", "ssh", "mosh"])
    }

    /// Where UDP doesn't get through, mosh takes 20 s to give up, after ssh has signed in for it.
    func testMoshThatNeverConnectsGivesWayToSSH() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("udp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["requests", "sessions", "bin"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = dir.appendingPathComponent("tako-cloud-attach"), marks = dir.appendingPathComponent("marks").path, clock = dir.appendingPathComponent("clock").path
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        // A clock that only the links move.
        let date = dir.appendingPathComponent("bin/date")
        try "#!/bin/sh\ncat '\(clock)'\n".write(to: date, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: date.path)
        try "1000\n".write(toFile: clock, atomically: true, encoding: .utf8)
        let id = UUID().uuidString, process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, id, "start"]
        process.environment = ["PATH": dir.appendingPathComponent("bin").path + ":/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let mosh = shellQuote("echo mosh >> '\(marks)'; echo 1022 > '\(clock)'; (exit 1)"), ssh = shellQuote("echo ssh >> '\(marks)'")
        let request = dir.appendingPathComponent("requests/\(id)"), deadline = Date().addingTimeInterval(20)
        func links() -> [String] { ((try? String(contentsOfFile: marks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        while links().count < 2, process.isRunning, Date() < deadline {
            if let line = try? String(contentsOf: request, encoding: .utf8) {
                try? FileManager.default.removeItem(at: request)
                try "TAKO_BOX='bx_t'\nTAKO_MOSH=\(mosh)\nTAKO_SSH=\(ssh)\n"
                    .write(to: dir.appendingPathComponent("sessions/\(id).ready.\(CloudSessions.attachRequest(line).nonce)"), atomically: true, encoding: .utf8)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        try input.fileHandleForWriting.close()
        let closing = Date().addingTimeInterval(10)
        while process.isRunning, Date() < closing { Thread.sleep(forTimeInterval: 0.1) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        XCTAssertEqual(links(), ["mosh", "ssh"])
    }

    /// A box that is gone: notes are shown, and only Return after the question asks for a new one.
    func testReturnAfterAFailureSaysThatItTriesAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("again-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["requests", "sessions"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = dir.appendingPathComponent("tako-cloud-attach"), id = UUID().uuidString
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        let process = Process(), input = Pipe(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, id, "start"]
        (process.standardInput, process.standardOutput, process.standardError) = (input, out, out)
        try process.run()
        let request = dir.appendingPathComponent("requests/\(id)")
        func answer(_ kind: String, _ text: String) throws {
            for _ in 0..<150 where !FileManager.default.fileExists(atPath: request.path) { Thread.sleep(forTimeInterval: 0.1) }
            let nonce = try String(contentsOf: request, encoding: .utf8).split(separator: " ").first.map(String.init) ?? ""
            try FileManager.default.removeItem(at: request)
            if kind == "error" {
                try "Checking this Mac's unpushed work".write(to: dir.appendingPathComponent("sessions/\(id).step.\(nonce)"), atomically: true, encoding: .utf8)
                Thread.sleep(forTimeInterval: 0.5)
            }
            try text.write(to: dir.appendingPathComponent("sessions/\(id).\(kind).\(nonce)"), atomically: true, encoding: .utf8)
        }
        try answer("error", "Cloud: no luck")
        Thread.sleep(forTimeInterval: 3)
        input.fileHandleForWriting.write(Data("\n".utf8))
        try answer("error", "Cloud: no luck again")
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let again = output.components(separatedBy: "Trying again...")
        XCTAssertEqual(again.count, 2, output)
        XCTAssertTrue(again.last?.contains("[tako] Checking this Mac's unpushed work... ") == true, output)
        XCTAssertFalse(output.contains("Reattaching"), output)
    }

    func testAGoneBoxIsReplacedOnlyAfterReturn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lost-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["requests", "sessions"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = dir.appendingPathComponent("tako-cloud-attach")
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        let id = UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, id, "start"]
        let input = Pipe(), out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let request = dir.appendingPathComponent("requests/\(id)")
        func next() -> (nonce: String, ask: BoxManager.Ask)? {
            for _ in 0..<150 {
                if let line = try? String(contentsOf: request, encoding: .utf8) {
                    try? FileManager.default.removeItem(at: request)
                    return CloudSessions.attachRequest(line)
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            return nil
        }
        func answer(_ suffix: String, _ text: String) throws {
            try text.write(to: dir.appendingPathComponent("sessions/\(id).\(suffix)"), atomically: true, encoding: .utf8)
        }
        let first = try XCTUnwrap(next())
        XCTAssertEqual(first.ask, .start)
        try answer("note.\(first.nonce).1", "Not on the box: 2 changed files.")
        try answer("lost.\(first.nonce)", "The old box is gone.")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.path), "nothing is asked for yet")
        input.fileHandleForWriting.write(Data("\n".utf8))
        let second = try XCTUnwrap(next())
        XCTAssertEqual(second.ask, .replace)
        try input.fileHandleForWriting.close()
        try answer("error.\(second.nonce)", "stop here")
        process.waitUntilExit()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(output.contains("Not on the box: 2 changed files."), output)
        XCTAssertTrue(output.contains("The old box is gone.") && output.contains("new, empty box"), output)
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
        // Nothing to read: a script that waits for Return gets end of file instead of hanging.
        process.standardInput = FileHandle.nullDevice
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
