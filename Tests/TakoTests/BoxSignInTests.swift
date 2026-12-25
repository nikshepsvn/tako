import Foundation
import XCTest
@testable import Tako

/// Runs the box's sign-in steps for real, under /bin/sh in a fake home, with made-up tokens: what
/// lands where, that nothing can refresh, and that it goes when the last agent does.
final class BoxSignInTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private var shm: URL { root.appendingPathComponent("shm") }
    private var bin: URL { root.appendingPathComponent("bin") }
    private var signs: URL { shm.appendingPathComponent("tako-signin") }

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("signin-\(UUID().uuidString)")
        for dir in [home.appendingPathComponent(".tako/bin"), shm, bin] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        stub(bin.appendingPathComponent("flock"), "exit 0")
        // A session is there while its file is.
        stub(bin.appendingPathComponent("tmux"), #"""
        echo "tmux $*" >> "$ROOT/calls"
        case "$1" in
          has-session) [ -f "$ROOT/live$3" ] ;;
          kill-session) rm -f "$ROOT/live$3" ;;
          *) exit 0 ;;
        esac
        """#)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func codex(_ account: String = "default", token: String = "aa.bb.cc") -> BoxSignIn {
        BoxSignIn(kind: .codex, account: account, way: .sent, secret: Secret(token), codexWorkspace: "ws-1")
    }

    func testABoxGetsAnAccessTokenInMemoryAndNothingToRefreshItWith() throws {
        XCTAssertEqual(codex().environment, ["TAKO_CODEX_HOME": ".tako/accounts/codex/default", "TAKO_SIGNIN": "codex-default",
                                             "TAKO_CODEX_TOKEN": "aa.bb.cc", "TAKO_CODEX_WORKSPACE": "ws-1"])
        let result = try setup(codex(), session: "one")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("home=\(home.path)/.tako/accounts/codex/default token=gone"), result.output)
        XCTAssertFalse(result.output.contains("aa.bb.cc"))

        let link = home.appendingPathComponent(".tako/accounts/codex/default/auth.json")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), signs.appendingPathComponent("codex-default.json").path)
        let auth = try json(link)
        XCTAssertEqual(auth["auth_mode"] as? String, "chatgpt")
        let tokens = try XCTUnwrap(auth["tokens"] as? [String: String])
        XCTAssertEqual(tokens, ["id_token": "aa.bb.cc", "access_token": "aa.bb.cc", "refresh_token": "", "account_id": "ws-1"])
        XCTAssertEqual(try mode(signs.appendingPathComponent("codex-default.json")), 0o600)
        XCTAssertEqual(try mode(signs), 0o700)
        XCTAssertEqual(try filesHolding("aa.bb.cc"), ["shm/tako-signin/codex-default.json"], "in memory only")
    }

    func testAnAPIKeyGoesAsOne() throws {
        let key = BoxSignIn(kind: .codex, account: "default", way: .sent, secret: Secret("sk-made-up"))
        XCTAssertEqual(try setup(key, session: "one").status, 0)
        let auth = try json(signs.appendingPathComponent("codex-default.json"))
        XCTAssertEqual(auth["auth_mode"] as? String, "apikey")
        XCTAssertEqual(auth["OPENAI_API_KEY"] as? String, "sk-made-up")
    }

    func testAccountsKeepTheirSignInsApartAndShareTheConversations() throws {
        XCTAssertEqual(try setup(codex(token: "aa.aa.aa"), session: "one").status, 0)
        XCTAssertEqual(try setup(codex("work", token: "bb.bb.bb"), session: "two").status, 0)
        let accounts = home.appendingPathComponent(".tako/accounts/codex")
        for (account, token) in [("default", "aa.aa.aa"), ("work", "bb.bb.bb")] {
            let folder = accounts.appendingPathComponent(account)
            XCTAssertEqual((try json(folder.appendingPathComponent("auth.json"))["tokens"] as? [String: String])?["access_token"], token)
        }
        try "said".write(to: accounts.appendingPathComponent("default/sessions/a.jsonl"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try String(contentsOf: accounts.appendingPathComponent("work/sessions/a.jsonl"), encoding: .utf8), "said")
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".codex/sessions/a.jsonl"), encoding: .utf8), "said")
    }

    func testANewTokenReplacesTheOldOneOnlyWhereAnAgentUsesIt() throws {
        XCTAssertEqual(try run(BoxSignIn.renewScript, codex(token: "nn.nn.nn").environment).output, "unused\n")
        XCTAssertEqual(try setup(codex(), session: "one").status, 0)
        live("one")
        XCTAssertEqual(try run(BoxSignIn.renewScript, codex(token: "nn.nn.nn").environment).output, "sent\n")
        XCTAssertEqual(try filesHolding("aa.bb.cc"), [])
        XCTAssertEqual(try filesHolding("nn.nn.nn").count, 1)
        // tmux went without the launcher getting to say so.
        try FileManager.default.removeItem(at: root.appendingPathComponent("live=one"))
        XCTAssertEqual(try run(BoxSignIn.renewScript, codex(token: "oo.oo.oo").environment).output, "unused\n")
        XCTAssertEqual(try filesHolding("nn.nn.nn") + filesHolding("oo.oo.oo"), [])
    }

    func testTheLastAgentToEndTakesTheSignInWithIt() throws {
        stub(home.appendingPathComponent(".tako/bin/codex"), #"cat "$CODEX_HOME/auth.json" >> "$ROOT/seen"; exit 3"#)
        for session in ["one", "two"] { XCTAssertEqual(try setup(codex(), session: session).status, 0) }
        XCTAssertEqual(try launch("one").status, 3, "the agent's own exit code")
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("seen"), encoding: .utf8).contains("aa.bb.cc"))
        XCTAssertEqual(try filesHolding("aa.bb.cc").filter { !$0.hasSuffix("seen") }.count, 1, "the other one still needs it")
        // Its pane was closed in Tako.
        XCTAssertEqual(try run(BoxSignIn.release("two"), [:]).status, 0)
        XCTAssertEqual(try filesHolding("aa.bb.cc").filter { !$0.hasSuffix("seen") }, [])
        XCTAssertEqual(try run(BoxSignIn.release("two"), [:]).status, 0, "nothing left to do is fine")
    }

    func testABoxIsClearedBeforeItStopsAndItsAgentGetsTheNextToken() throws {
        XCTAssertEqual(try setup(codex(), session: "one").status, 0)
        live("one")
        XCTAssertEqual(try run(BoxSignIn.clearScript, [:]).status, 0)
        XCTAssertEqual(try filesHolding("aa.bb.cc"), [])
        XCTAssertEqual(try run(BoxSignIn.renewScript, codex(token: "nn.nn.nn").environment).output, "sent\n")
        XCTAssertEqual(try filesHolding("nn.nn.nn").count, 1)
        XCTAssertEqual(try run(BoxSignIn.clearScript, [:]).status, 0)
        XCTAssertEqual(try run(BoxSignIn.clearScript, [:]).status, 0, "nothing there is fine")
    }

    func testShutdownVerifiesPersistentLoginsAndPreservesWork() throws {
        let credentials = [".claude/.credentials.json", ".codex/auth.json",
                           ".tako/accounts/claude-box/second/.credentials.json",
                           ".tako/accounts/codex-box/second/auth.json", ".gemini/antigravity-cli/token.json"]
        let keep = [".claude/projects/chat.jsonl", ".codex/sessions/thread.jsonl",
                    ".gemini/antigravity-cli/conversations/task.db", "work/repo/auth.json", ".claude/settings.json"]
        for file in credentials + keep {
            let url = home.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "fixture".write(to: url, atomically: true, encoding: .utf8)
        }
        stub(bin.appendingPathComponent("timeout"), #"shift; exec "$@""#)
        stub(bin.appendingPathComponent("agy"), #"""
        case "$1" in
          login) [ ! -e "$ROOT/out" ] ;;
          logout) touch "$ROOT/out" ;;
        esac
        """#)
        for _ in 1...2 {
            let result = try run(BoxSignIn.clearScript, [:])
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(result.output, "tako-credentials-cleared\n")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("out").path))
        for file in credentials { XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(file).path)) }
        for file in keep { XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(file).path)) }
    }

    func testShutdownRejectsRedirectedDirectoryAndUnconfirmedLogout() throws {
        let file = root.appendingPathComponent(".credentials.json")
        try "fixture".write(to: file, atomically: true, encoding: .utf8)
        let link = home.appendingPathComponent(".claude")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let result = try run(BoxSignIn.clearScript, [:])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertFalse(result.output.contains("tako-credentials-cleared"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: link)
        stub(bin.appendingPathComponent("timeout"), #"shift; exec "$@""#)
        stub(bin.appendingPathComponent("agy"), "exit 0")
        XCTAssertNotEqual(try run(BoxSignIn.clearScript, [:]).status, 0)
    }

    func testWithoutASentSignInTheBoxAsksOnce() throws {
        stub(home.appendingPathComponent(".tako/bin/codex"), #"""
        echo "codex $*" >> "$ROOT/calls"
        case "$*" in
          "login status") [ -f "$ROOT/signed-in" ] ;;
          "login --device-auth") touch "$ROOT/signed-in" ;;
        esac
        """#)
        let own = BoxSignIn(kind: .codex, account: "default", way: .box)
        XCTAssertEqual(own.environment, ["TAKO_LOGIN": "codex"], "the box's own ~/.codex")
        XCTAssertEqual(BoxSignIn(kind: .codex, account: "work", way: .box).environment["TAKO_CODEX_HOME"], ".tako/accounts/codex-box/work")
        let first = try launch("one", own.environment)
        XCTAssertTrue(first.output.contains(BoxSignIn.loginMarker), first.output)
        let second = try launch("one", own.environment)
        XCTAssertFalse(second.output.contains(BoxSignIn.loginMarker), second.output)
        let calls = try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
        XCTAssertEqual(calls, "codex login status\ncodex login --device-auth\ncodex go\ncodex login status\ncodex go\n")
        let again = BoxSignIn(kind: .codex, account: "default", way: .box, signInAgain: true)
        XCTAssertTrue(try launch("one", again.environment).output.contains(BoxSignIn.loginMarker))
    }

    /// Claude's own sign-in, made on the box: each account in its folder, all with the box's conversations.
    func testEachClaudeAccountSignsInOnTheBoxOnce() throws {
        stub(home.appendingPathComponent(".tako/bin/claude"), #"""
        echo "claude $*" >> "$ROOT/calls"
        case "$*" in
          "auth status") [ -f "$CLAUDE_CONFIG_DIR/.credentials.json" ] ;;
          "auth login --claudeai") echo made-here > "$CLAUDE_CONFIG_DIR/.credentials.json" ;;
        esac
        """#)
        XCTAssertEqual(BoxSignIn(kind: .claude, account: "default", way: .box).environment, ["TAKO_LOGIN": "claude"], "the box's own ~/.claude")
        for account in ["work", "home"] {
            let own = BoxSignIn(kind: .claude, account: account, way: .box)
            XCTAssertEqual(try setup(own, session: "one").status, 0)
            let folder = home.appendingPathComponent(".tako/accounts/claude-box/\(account)")
            XCTAssertEqual(try json(folder.appendingPathComponent(".claude.json"))["hasCompletedOnboarding"] as? Bool, true)
            XCTAssertEqual(folder.appendingPathComponent("projects").resolvingSymlinksInPath().path,
                           home.appendingPathComponent(".claude/projects").resolvingSymlinksInPath().path)
            var env = own.environment
            env["CLAUDE_CONFIG_DIR"] = folder.path
            XCTAssertTrue(try launch("one", env, kind: .claude).output.contains(BoxSignIn.loginMarker))
            XCTAssertFalse(try launch("one", env, kind: .claude).output.contains(BoxSignIn.loginMarker), "once per box")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/.credentials.json").path))
        XCTAssertEqual(try run(BoxSignIn.scrubScript, [:]).status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".tako/accounts").path), "none in a box others are made from")
    }

    /// Agents that start together on a new box: one signs in, the others wait and find it done.
    func testOneSignInServesEveryAgentThatStartsWithIt() throws {
        stub(bin.appendingPathComponent("flock"), #"""
        # Enough of flock for one lock: held while the folder is there.
        [ "$1" = -n ] && { mkdir "$ROOT/held" 2>/dev/null; exit; }
        while ! mkdir "$ROOT/held" 2>/dev/null; do sleep 0.1; done
        """#)
        stub(home.appendingPathComponent(".tako/bin/claude"), #"""
        case "$*" in
          "auth status") [ -f "$ROOT/signed-in" ] || exit 1; rmdir "$ROOT/held" ;;
          "auth login --claudeai") echo in >> "$ROOT/logins"; sleep 1; touch "$ROOT/signed-in"; rmdir "$ROOT/held" ;;
        esac
        """#)
        let env = BoxSignIn(kind: .claude, account: "default", way: .box).environment
        let group = DispatchGroup(), lock = NSLock()
        nonisolated(unsafe) var outputs: [String] = []
        for name in ["one", "two", "three"] {
            group.enter()
            DispatchQueue.global().async { [self] in
                let output = (try? launch(name, env, kind: .claude))?.output ?? "failed"
                lock.withLock { outputs.append(output) }
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(outputs.filter { $0.contains(BoxSignIn.loginMarker) }.count, 1, "\(outputs)")
        XCTAssertEqual(outputs.filter { $0.contains("[tako] Waiting") }.count, 2, "\(outputs)")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("logins"), encoding: .utf8), "in\n")
    }

    func testTheAgentIsReplacedOncePerRequest() throws {
        live("one")
        var env = codex().environment
        env["TAKO_REPLACE"] = "r1"
        XCTAssertEqual(try setup(env, session: "one").status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("live=one").path))
        live("one")
        XCTAssertEqual(try setup(env, session: "one").status, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("live=one").path), "the same request sent twice")
    }

    func testClaudeGetsItsTokenAndNoWelcomeSteps() throws {
        let claude = BoxSignIn(kind: .claude, account: "work", way: .sent, secret: Secret("sk-ant-oat01-x"))
        XCTAssertEqual(claude.environment, ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-x"])
        XCTAssertEqual(try setup(claude, session: "one").status, 0)
        XCTAssertEqual(try json(home.appendingPathComponent(".claude.json"))["hasCompletedOnboarding"] as? Bool, true)
        XCTAssertEqual(try filesHolding("sk-ant-oat01-x"), [], "the bootstrap's own file in memory is the only one")
    }

    /// The whole setup script: an agent that runs gets a newer token on a reattach, and no token
    /// is in the launcher's file, tmux's environment or what the script says.
    func testTheSetupScriptSignsTheAgentInAndKeepsItSignedIn() throws {
        for tool in ["sudo", "ufw", "sleep", "mosh-server"] { stub(bin.appendingPathComponent(tool), "exit 0") }
        stub(bin.appendingPathComponent("git"), #"case "$1" in clone) mkdir -p "$4/.git" ;; esac; exit 0"#)
        stub(bin.appendingPathComponent("tmux"), #"""
        case "$1" in
          has-session) [ -f "$ROOT/live$3" ] ;;
          new-session) env > "$ROOT/tmux-env"; touch "$ROOT/live=$4" ;;
        esac
        """#)
        var plan = CloudSessionPlan(sessionID: "S", tmuxSession: "one", projectRoot: "/p/web", projectName: "web", repoURL: "https://github.com/me/web.git",
                                    remoteDir: "", worktreePath: nil, worktreeBranch: nil, worktreeBase: nil, command: "exec codex", firstCommand: nil)
        plan.kind = .codex
        let first = try run(BoxBootstrap.script, BoxBootstrap.environment(for: plan, secrets: [:], signIn: codex()))
        XCTAssertEqual(first.status, 0, first.output)
        XCTAssertTrue(BoxBootstrap.said("created", in: first.output), first.output)
        XCTAssertEqual(try filesHolding("aa.bb.cc"), ["shm/tako-signin/codex-default.json"])
        let env = try String(contentsOf: shm.appendingPathComponent("tako-one.env"), encoding: .utf8)
        XCTAssertEqual(env, "export CODEX_HOME='\(home.path)/.tako/accounts/codex/default'\nexport TAKO_SIGNIN='codex-default'\n")
        let second = try run(BoxBootstrap.script, BoxBootstrap.environment(for: plan, secrets: [:], signIn: codex(token: "nn.nn.nn")))
        XCTAssertEqual(second.output, "attached\n")
        XCTAssertEqual(try filesHolding("nn.nn.nn"), ["shm/tako-signin/codex-default.json"])
        XCTAssertEqual(try filesHolding("aa.bb.cc"), [])
    }

    func testAValueThatIsNoTokenIsLeftOut() {
        XCTAssertNil(codex(token: "a'; rm -rf ~ #").environment["TAKO_CODEX_TOKEN"])
        XCTAssertEqual(codex("../x").environment, [:])
        XCTAssertFalse("\(codex())".contains("aa.bb.cc"))
        var dumped = ""
        dump(codex(), to: &dumped)
        XCTAssertFalse(dumped.contains("aa.bb.cc"))
    }

    // MARK: - Running

    private func live(_ session: String) { FileManager.default.createFile(atPath: root.appendingPathComponent("live=\(session)").path, contents: nil) }

    private func setup(_ signIn: BoxSignIn, session: String) throws -> (status: Int32, output: String) { try setup(signIn.environment, session: session) }

    private func setup(_ env: [String: String], session: String) throws -> (status: Int32, output: String) {
        let around = "fail() { echo \"$*\" >&2; exit 1; }\nshm=\"$TAKO_SHM_DIR\"\ns=\(session)\n" + BoxSignIn.setup
            + "\necho \"home=${CODEX_HOME:-} token=${TAKO_CODEX_TOKEN:-gone}\"\n"
        return try run(around, env)
    }

    private func launch(_ session: String, _ env: [String: String]? = nil, kind: SessionKind = .codex) throws -> (status: Int32, output: String) {
        let env = env ?? ["TAKO_SIGNIN": "codex-default", "CODEX_HOME": home.appendingPathComponent(".tako/accounts/codex/default").path]
        return try run(BoxSignIn.launch("exec \"$HOME\"/.tako/bin/\(kind.rawValue) go", session: session, kind: kind), env)
    }

    private func run(_ script: String, _ env: [String: String]) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = env.merging(["HOME": home.path, "TAKO_SHM_DIR": shm.path, "ROOT": root.path, "PATH": "\(bin.path):/usr/bin:/bin"]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    private func stub(_ url: URL, _ body: String) {
        try? "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }

    /// Every plain file under the fake box with `text` in it.
    private func filesHolding(_ text: String) throws -> [String] {
        let all = FileManager.default.enumerator(at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey])?.compactMap { $0 as? URL } ?? []
        return all.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .filter { (try? String(contentsOf: $0, encoding: .utf8))?.contains(text) == true }
            .map { String($0.path.components(separatedBy: root.lastPathComponent + "/").last ?? "") }
    }
}
