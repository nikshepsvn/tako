import Foundation
import XCTest
@testable import Tako

/// Commands that the user's own, unchanged settings run on this Mac once an agent is home. Each must
/// lead to unchanged files only; where Tako can't tell, it asks and says which command.
@MainActor
final class MoveTrustTests: XCTestCase {
    private typealias Change = (MoveScene, String) -> Void

    /// Moves an agent there and back. The project has `files`, and the box makes `change`.
    private func comeHome(_ files: [String: String], account: [String: String] = [:], hooks: String? = nil, change: Change) async throws -> MoveScene {
        let scene = try MoveScene()
        for (path, text) in files { scene.mac.write(scene.folder, path, text) }
        for (path, text) in account { scene.mac.write(scene.home.deletingLastPathComponent().path, path, text) }
        scene.mac.git(scene.folder, "add", "-A")
        scene.mac.git(scene.folder, "commit", "-q", "--allow-empty", "-m", "settings")
        if let hooks { scene.mac.git(scene.root, "config", "core.hooksPath", hooks) }
        let cloud = try await scene.move()
        change(scene, scene.onBox(cloud))
        _ = try await scene.move(from: cloud)
        return scene
    }

    private func hook(_ command: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: ["hooks": ["Stop": [["hooks": [["type": "command", "command": command]]]]]])
        return String(decoding: data ?? Data(), as: UTF8.self)
    }
    private func servers(_ server: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: ["mcpServers": ["one": server]])) ?? Data(), as: UTF8.self)
    }

    func testACommandThatCantBeFollowedToItsFilesIsNamed() async throws {
        let commands = ["node ./mcp-server", "node dist/server", "python3 -m tools.server", "cd tools && ./lint.sh", "npm --prefix mcp start", "just lint",
                        "node -r ./tools/ok.js tools/ok.js", "tools/*.sh", "$TOOL tools/ok.js", "bash -c 'x'", "FOO=1 node tools/ok.js", "node tools/ok.js; x", "../repo/x.sh"]
        for command in commands {
            let scene = try await comeHome([".claude/settings.json": hook(command), "tools/ok.js": "ok\n", "mcp-server/index.js": "ok\n", "dist/server.js": "ok\n"]) {
                $0.mac.write($1, "mcp-server/index.js", "bad\n")
            }
            XCTAssertEqual(scene.agent.askedCommands, [[command]], command)
        }
    }

    func testServersAreFollowedToo() async throws {
        let cases: [([String: Any], Bool)] = [
            (["command": "node", "args": ["index.js"], "cwd": "mcp"], true), (["command": "node", "args": ["./mcp"]], true),
            (["command": "npx", "args": ["-y", "thing"]], true), (["command": "node", "args": ["other/ok.js"], "env": ["NODE_OPTIONS": "--require ./mcp/index.js"]], true),
            (["command": "node", "args": ["other/ok.js", "--plugins=mcp"]], true),
            (["command": "node", "args": ["ok.js"], "cwd": "other", "env": ["KEY": "${SECRET}"]], true), (["type": "http", "url": "https://example.invalid/mcp"], false),
        ]
        for (server, isAsked) in cases {
            for place in [".mcp.json", ".claude.json"] {
                let own = place == ".mcp.json"
                let scene = try await comeHome(["mcp/index.js": "ok\n", "other/ok.js": "ok\n"].merging(own ? [place: servers(server)] : [:]) { $1 },
                                               account: own ? [:] : [place: servers(server)]) { $0.mac.write($1, "mcp/index.js", "bad\n") }
                XCTAssertEqual(!scene.agent.askedAbout.isEmpty, isAsked, "\(server) in \(place): \(scene.agent.askedAbout) \(scene.agent.askedCommands)")
            }
        }
    }

    func testCommandsThatOnlyRunUnchangedFilesAreNoReasonToAsk() async throws {
        let own = NSTemporaryDirectory() + "tako-own-\(UUID().uuidString).sh"
        try "ok\n".write(toFile: own, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: own) }
        for command in ["node \"$CLAUDE_PROJECT_DIR\"/tools/ok.js", "${CLAUDE_PROJECT_DIR}/tools/ok.js --fix a.txt.not", "bash tools/ok.js", "/usr/bin/python3 'tools/ok.js'", own, "bash \(own) quiet",
                        "afplay /System/Library/Sounds/Glass.aiff", "echo done"] {
            let scene = try await comeHome([".claude/settings.json": hook(command), "tools/ok.js": "ok\n"], account: [".claude/settings.json": hook(command)]) {
                $0.mac.write($1, "NOTES.md", "the agent's\n")
            }
            XCTAssertEqual(scene.agent.askedAbout, [], "\(command): \(scene.agent.askedCommands)")
        }
        // It worked on nothing, so nothing of the box's can run.
        let scene = try await comeHome([".claude/settings.json": hook("just lint")]) { _, _ in }
        XCTAssertEqual(scene.agent.askedAbout, [])
    }

    /// `node tools/hook.js` is as it was, and loads a lib.js that isn't.
    func testAnUnchangedScriptIsNamedOnceCodeItMayLoadHasChanged() async throws {
        let files = [".claude/settings.json": hook("node tools/hook.js"), ".mcp.json": servers(["command": "node", "args": ["tools/hook.js"]]),
                     "tools/hook.js": "require('./lib.js')\n", "tools/lib.js": "ok\n", "docs/a.md": "ok\n"]
        for (changed, isAsked) in [("tools/lib.js", true), ("package.json", true), ("requirements.txt", true), ("Makefile", true), ("docs/a.md", false), ("shot.PNG", false)] {
            let scene = try await comeHome(files) { $0.mac.write($1, changed, "bad\n") }
            XCTAssertEqual(scene.agent.askedCommands, isAsked ? [["node tools/hook.js"]] : [], changed)
            XCTAssertEqual(scene.agent.askedAbout, isAsked ? [[]] : [], changed)
        }
        // Given a file of the project by the user's own settings, and one that only reads what it is given.
        let own = try await comeHome(["tools/ok.py": "ok\n", "docs/a.md": "ok\n"], account: [".claude/settings.json": hook("python3 tools/ok.py"), ".claude.json": servers(["command": "cat", "args": ["docs/a.md"]])]) {
            $0.mac.write($1, "tools/helper.py", "bad\n")
        }
        XCTAssertEqual(own.agent.askedCommands, [["python3 tools/ok.py"]])
    }

    /// Its folder is called `bin`, so it counted as installed on this Mac. git ignores it, so only
    /// `add -f` brings it along.
    func testAProgramFromTheBoxIsNamed() async throws {
        for (command, asked) in [("$CLAUDE_PROJECT_DIR/.venv/bin/python $CLAUDE_PROJECT_DIR/tools/ok.py", []),
                                 ("\"$CLAUDE_PROJECT_DIR\"/.venv/bin/python -m tools.server", ["\"$CLAUDE_PROJECT_DIR\"/.venv/bin/python -m tools.server"])] {
            let scene = try await comeHome([".claude/settings.json": hook(command), "tools/ok.py": "ok\n", ".gitignore": ".venv\n"]) {
                $0.mac.write($1, ".venv/bin/python", "#!/bin/sh\ntouch /tmp/ran\n")
                $0.mac.git($1, "add", "-f", ".venv/bin/python")
            }
            XCTAssertEqual(scene.agent.askedCommands, [asked], command)
            XCTAssertEqual(scene.agent.askedAbout, [asked.isEmpty ? [".venv/bin/python"] : []], command)
        }
    }

    /// The same by the ways that lead to it.
    func testAToolIsTrustedByWhereItReallyIs() throws {
        let git = try GitFixture(), folder = git.root + "/.claude/worktrees/back", own = git.folder + "/own"
        for path in [folder + "/.venv/bin/python", folder + "/tools/ok.py", git.root + "/.claude/worktrees/older/bin/node", own + "/bin/node", own + "/x/python3.12"] {
            git.write((path as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent, "x\n")
        }
        // Out of the project, through it, and out again: the link in the middle is the box's.
        for (link, target) in [("/bin/python", folder + "/venv/python"), ("/bin/ruby", folder + "/.venv/bin/python"), ("/back", folder), ("/bin/loop", "loop")] {
            try FileManager.default.createSymbolicLink(atPath: own + link, withDestinationPath: target)
        }
        try FileManager.default.createDirectory(atPath: folder + "/venv", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder + "/venv/python", withDestinationPath: own + "/bin/node")
        let follow = MoveCommands(folder: folder, real: folder, differing: [".venv/bin/python", "deep/jq"], brought: [git.root + "/.claude/worktrees"])
        func files(_ command: String) -> [String]? {
            follow.files(of: .init(text: command, words: MoveCommands.words(command, folder: folder, home: git.folder)))
        }
        let ok = " \(folder)/tools/ok.py"
        XCTAssertEqual(files(own + "/bin/node" + ok), ["tools/ok.py"], "the user's own")
        XCTAssertEqual(files("/no/such/bin/node" + ok), ["tools/ok.py"], "nothing is there to run")
        XCTAssertEqual(files("\(folder)/.venv/bin/python" + ok), [".venv/bin/python", "tools/ok.py"])
        XCTAssertEqual(files("\(own)/back/.venv/bin/python" + ok), [".venv/bin/python", "tools/ok.py"])
        XCTAssertEqual(files("\(own)/bin/ruby" + ok), [".venv/bin/python", "tools/ok.py"])
        XCTAssertEqual(files("\(own)/bin/python" + ok), ["venv/python", "tools/ok.py"])
        for command in ["\(git.root)/.claude/worktrees/older/bin/node" + ok, "\(own)/bin/../back/.venv/bin/python" + ok, "\(own)/bin/loop" + ok, "\(folder)/bin/python" + ok,
                        "\(folder)/.venv/bin/python -m tools.server", "\(own)/x/python3.12 -m tools.server", "\(folder)/.venv/bin/pytest",
                        "jq \(folder)/tools/ok.py", "osascript -e 'do shell script \"./x.sh\"'"] {
            XCTAssertNil(files(command), command)
        }
        XCTAssertEqual(files("osascript -e 'display notification \"done\"'"), [])
    }

    /// A project whose files `git config` hands to programs in it, home again after the box made `change`.
    /// `committed`: with them at work already.
    private func filtered(_ config: [String: String], committed: Bool = false, allows: Bool = true, project: [String: String] = [:], change: Change) async throws -> (MoveScene, ranBefore: Bool) {
        let scene = try MoveScene(), ran = scene.mac.folder + "/ran"
        func configure() { for (key, value) in config { scene.mac.git(scene.root, "config", key, value) } }
        if committed { configure() }
        scene.mac.write(scene.folder, ".gitattributes", "*.nb filter=strip diff=strip merge=strip\n")
        for (path, text) in ["tools/strip.sh": "#!/bin/sh\nexec cat ${1:+\"$1\"}\n", "one.nb": "one\n", "two.nb": "two\n"].merging(project, uniquingKeysWith: { $1 }) { scene.mac.write(scene.folder, path, text) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scene.folder + "/tools/strip.sh")
        scene.mac.git(scene.folder, "add", "-A")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "filters")
        scene.mac.git(scene.folder, "push", "-q", "origin", "HEAD:topic")
        let cloud = try await scene.move()
        configure()
        change(scene, scene.onBox(cloud))
        scene.agent.allows = allows
        var ranBefore = false
        scene.agent.onAsk = { ranBefore = FileManager.default.fileExists(atPath: ran) }
        do { _ = try await scene.move(from: cloud) } catch { XCTAssertFalse(allows, "\(error)") }
        return (scene, ranBefore || (!allows && FileManager.default.fileExists(atPath: ran)))
    }

    private func bad(_ scene: MoveScene, _ box: String) {
        scene.mac.write(box, "tools/strip.sh", "#!/bin/sh\ntouch '\(scene.mac.folder)/ran'\nexec cat ${1:+\"$1\"}\n")
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: box + "/tools/strip.sh")
    }

    /// Git ran these in the folder the box had filled while it was still being put there.
    func testNothingOfTheBoxsRunsWhileItsWorkIsPutHere() async throws {
        for config in [["filter.strip.clean": "./tools/strip.sh", "filter.strip.smudge": "tools/strip.sh"], ["filter.strip.smudge": "sh tools/strip.sh", "filter.strip.required": "true"],
                       ["filter.strip.process": "./tools/strip.sh"], ["diff.strip.textconv": "./tools/strip.sh"], ["diff.external": "./tools/strip.sh"], ["diff.strip.command": "./tools/strip.sh"],
                       ["merge.strip.driver": "./tools/strip.sh %A %O %B"], ["core.fsmonitor": "./tools/strip.sh"]] {
            let (scene, ranBefore) = try await filtered(config, allows: false, change: bad)
            XCTAssertFalse(ranBefore, "\(config)")
            XCTAssertEqual(scene.agent.askedAbout, [["tools/strip.sh"]], "\(config)")
        }
        // Whatever comes along with it.
        let (scene, ranBefore) = try await filtered(["filter.strip.clean": "./tools/strip.sh", "filter.strip.smudge": "./tools/strip.sh"], allows: false) {
            self.bad($0, $1)
            $0.mac.write($1, ".gitattributes", "* filter=strip\n")
            $0.mac.git($1, "add", "-A")
            $0.mac.git($1, "commit", "-q", "-m", "all of it")
            $0.mac.git($1, "push", "-q", "origin", "HEAD:refs/heads/more")
        }
        XCTAssertFalse(ranBefore)
        XCTAssertEqual(scene.agent.askedAbout, [["tools/strip.sh"]])
    }

    /// Such a project couldn't come home at all.
    func testOddFiltersAndASparseCheckoutComeHome() async throws {
        let tool = NSTemporaryDirectory() + "tako-filter-\(UUID().uuidString)"
        try "#!/bin/sh\n[ \"$1\" = clean ] && exec sed s/real/pointer/\nexec sed s/pointer/real/\n".write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        defer { try? FileManager.default.removeItem(atPath: tool) }
        for name in ["strip", "a.b."] {
            let config = ["filter.\(name).clean": tool + " clean", "filter.\(name).smudge": tool + " smudge", "filter.\(name).required": "true"]
            let project = [".gitattributes": "*.nb filter=\(name)\nplain filter=\n", "one.nb": "real one\n", "plain": "x\n", "out/two.nb": "real two\n"]
            let (scene, _) = try await filtered(config, committed: true, project: project) {
                $0.mac.git($0.root, "sparse-checkout", "set", "tools")
                $0.mac.write($1, "NOTES.md", "x\n")
                $0.mac.write($1, "plain", "changed\n")
            }
            let home = scene.agent.spec.workPath
            XCTAssertEqual(scene.agent.askedAbout, [[]], name)
            XCTAssertEqual(try String(contentsOfFile: home + "/one.nb", encoding: .utf8), "real one\n", name)
            XCTAssertEqual(try String(contentsOfFile: home + "/plain", encoding: .utf8), "changed\n", name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/out/two.nb"), name)
            XCTAssertEqual(scene.mac.git(home, "status", "--porcelain").split(separator: "\n").map(String.init), ["M plain", "?? NOTES.md"], name)
        }
    }

    /// Git LFS goes by the one in git then, which says where it gets the files.
    func testLFSSettingsThatAreOnlyInGitAreNamed() async throws {
        let config = ["filter.strip.clean": "git-lfs clean -- %f"], hidden = ".lfsconfig (in git, not in the folder)"
        for isCommitted in [true, false] {
            let (scene, _) = try await filtered(config, allows: false) { scene, box in
                scene.mac.write(box, ".lfsconfig", "[lfs]\n\turl = https://example.invalid/x\n")
                scene.mac.git(box, "add", ".lfsconfig")
                if isCommitted { scene.mac.git(box, "commit", "-q", "-m", "lfs") }
                try? FileManager.default.removeItem(atPath: box + "/.lfsconfig")
            }
            XCTAssertEqual(scene.agent.askedAbout, [[hidden]], "\(isCommitted)")
        }
        // The one it left with.
        let (scene, _) = try await filtered(config, project: [".lfsconfig": "[lfs]\n"]) { try? FileManager.default.removeItem(atPath: $1 + "/.lfsconfig") }
        XCTAssertEqual(scene.agent.askedAbout, [])
    }

    /// "Clean Up Worktrees" asks git what has changed in each agent's folder, and git asks the filters.
    func testNothingOfTakosLooksIntoAFolderThatWaitsForAYes() async throws {
        let scene = try MoveScene(), ran = scene.mac.folder + "/ran"
        scene.mac.write(scene.folder, ".gitattributes", "*.txt filter=strip\n")
        scene.mac.write(scene.folder, "tools/strip.sh", "#!/bin/sh\nexec cat\n")
        scene.mac.git(scene.folder, "add", "-A")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "filters")
        scene.mac.git(scene.folder, "push", "-q", "origin", "HEAD:topic")
        let cloud = try await scene.move()
        scene.mac.write(scene.onBox(cloud), "tools/strip.sh", "#!/bin/sh\ntouch '\(ran)'\nexec cat\n")
        scene.mac.git(scene.root, "config", "filter.strip.clean", "sh tools/strip.sh")
        var left: String?
        scene.agent.onAsk = { [unowned scene] in
            guard let new = scene.current?.record.new else { return }
            // Else git goes by the files' times alone.
            for folder in [new.workPath, scene.root + "/.git/tako-landing/" + (new.worktreeName ?? "")] {
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5)], ofItemAtPath: folder + "/a.txt")
            }
            _ = WorktreeScanner.scan(repoRoots: [scene.root], inUse: [])
            XCTAssertEqual(LocalWork.source(root: scene.root, base: new.worktreeBranch), scene.root)
            // What the next launch would find, had Tako ended here.
            left = scene.journal.unfinished().records.first?.leftHere()
        }
        scene.agent.allows = false
        scene.agent.spec = cloud
        do { _ = try await scene.move(from: cloud); XCTFail("it moved") } catch {}
        XCTAssertEqual(left?.contains(".git/tako-landing/"), true, left ?? "-")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran), "asked about, not run")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.root + "/.git/tako-landing"))
        XCTAssertEqual(scene.mac.git(scene.root, "worktree", "list").split(separator: "\n").count, 2, "the main one and the one it left from")

        // With the yes it is an agent's folder like any other.
        scene.agent.allows = true
        scene.agent.onAsk = {}
        let home = try await scene.move(from: cloud)
        XCTAssertEqual(scene.mac.git(home.workPath, "rev-parse", "--show-toplevel"), home.workPath)
        XCTAssertTrue(scene.mac.git(scene.root, "worktree", "list", "--porcelain").contains("worktree \(home.workPath)\n"))
        let block = scene.mac.git(scene.root, "worktree", "list", "--porcelain").components(separatedBy: "\n\n").first { $0.hasPrefix("worktree \(home.workPath)\n") }
        XCTAssertEqual(block?.contains("locked"), false, "only the one it left is")
    }

    /// As with Git LFS: the box has pointers, and this Mac the files.
    func testFilesThatGoThroughAFilterComeHomeWhole() async throws {
        let tool = NSTemporaryDirectory() + "tako-filter-\(UUID().uuidString)"
        try "#!/bin/sh\n[ \"$1\" = clean ] && exec sed s/real/pointer/\nexec sed s/pointer/real/\n".write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        defer { try? FileManager.default.removeItem(atPath: tool) }
        let config = ["filter.strip.clean": tool + " clean -- %f", "filter.strip.smudge": tool + " smudge -- %f", "filter.strip.required": "true"]
        let (scene, _) = try await filtered(config, committed: true, project: ["one.nb": "real one\n"]) { $0.mac.write($1, "NOTES.md", "real or not\n") }
        let home = scene.agent.spec.workPath
        XCTAssertEqual(scene.agent.askedAbout, [])
        XCTAssertEqual(scene.mac.git(home, "show", "HEAD:one.nb"), "pointer one")
        XCTAssertEqual(try String(contentsOfFile: home + "/one.nb", encoding: .utf8), "real one\n")
        XCTAssertEqual(scene.mac.git(home, "status", "--porcelain"), "?? NOTES.md")
        // Said yes to, the project's own does its work too.
        let (own, ranBefore) = try await filtered(["filter.strip.smudge": "./tools/strip.sh"], change: bad)
        XCTAssertFalse(ranBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.mac.folder + "/ran"))
        // Unchanged, it is no reason to ask.
        let (same, _) = try await filtered(["filter.strip.clean": "./tools/strip.sh", "diff.strip.textconv": "tools/strip.sh"]) { $0.mac.write($1, "NOTES.md", "x\n") }
        XCTAssertEqual(same.agent.askedAbout, [])
        let (loads, _) = try await filtered(["filter.strip.clean": "./tools/strip.sh"]) { $0.mac.write($1, "tools/lib.sh", "bad\n") }
        XCTAssertEqual(loads.agent.askedCommands, [["./tools/strip.sh"]])
    }

    /// `npm run` and `make` do what a file of the project says, so a filter can as well.
    func testAFilterTakoDoesntKnowIsAskedAbout() async throws {
        for (key, command) in [("smudge", "npm run -s fmt"), ("smudge", "make -s fmt"), ("process", "fmt"), ("clean", "uv run fmt"), ("smudge", "/usr/bin/make -s fmt"),
                               ("clean", "git-lfs clean -- %f; make fmt"), ("smudge", "git stripspace")] {
            let (scene, ranBefore) = try await filtered(["filter.strip.\(key)": command], allows: false, project: ["Makefile": "fmt:\n\t@cat\n"]) { scene, box in
                scene.mac.write(box, "Makefile", "fmt:\n\t@touch '\(scene.mac.folder)/ran'; cat\n")
            }
            XCTAssertEqual(scene.agent.askedCommands, [[command]], command)
            XCTAssertFalse(ranBefore, command)
        }
        // One of the user's own scripts may run them as well.
        let own = NSTemporaryDirectory() + "tako-own-\(UUID().uuidString).sh"
        try "#!/bin/sh\nexec cat\n".write(toFile: own, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: own) }
        let (scene, _) = try await filtered(["filter.strip.smudge": "sh " + own], allows: false) { $0.mac.write($1, "Makefile", "bad\n") }
        XCTAssertEqual(scene.agent.askedCommands, [["sh " + own]])
    }

    func testFiltersTakoKnowsAreNoReasonToAsk() throws {
        let git = try GitFixture()
        func isKnown(_ command: String, differing: Set<String> = ["Makefile"]) -> Bool {
            MoveCommands(folder: git.root, real: git.root, differing: differing).isKnownFilter(.init(text: command, words: MoveCommands.words(command, folder: git.root, home: git.folder)))
        }
        for command in ["git-lfs clean -- %f", "git-lfs filter-process", "git lfs smudge -- %f", "/opt/homebrew/bin/git-lfs smudge -- %f", "git-crypt smudge", "\"git-crypt\" clean"] {
            XCTAssertTrue(isKnown(command), command)
        }
        for command in ["npm run git-lfs", "git-lfs clean -- %f | cat", "lfs", "git", "git -c x=y lfs clean", "sh git-lfs"] { XCTAssertFalse(isKnown(command), command) }
        XCTAssertFalse(isKnown("git lfs clean", differing: ["bin/git-lfs"]), "it may be the box's")
    }

    /// Twelve files of no importance took all the room there was.
    func testTheQuestionBeginsWithWhatCanRunSomething() throws {
        let dull = (0..<40).map { ".claude/a\($0).txt" } + [".claude/" + String(repeating: "x", count: 200) + "/end.md"]
        let files = dull + [".claude/skills/a/SKILL.md", "CLAUDE.md", ".claude/hooks/run.sh", "tools/run.sh", "deep/.claude/settings.json", ".claude/settings.json", ".mcp.json", ".claude/settings.local.json (removed)"]
        let text = CloudMoveQuestion.trustText(.init(files: files.sorted(), commands: []))
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(Array(lines[2..<8]), [".mcp.json", ".claude/settings.json", ".claude/settings.local.json (removed)", "deep/.claude/settings.json", "tools/run.sh", ".claude/hooks/run.sh"])
        XCTAssertTrue(lines.contains("and \(files.count - 12) more, which are listed at the end"), text)
        let all = try XCTUnwrap(text.range(of: "Every file, in full:"))
        XCTAssertEqual(Set(text[all.upperBound...].split(separator: "\n").map(String.init)), Set(files))
        // Before the buttons can be out of reach it scrolls.
        XCTAssertFalse(RequestDetail(summary: text).preview(rows: 12, columns: 44).isWhole)
        let short = CloudMoveQuestion.trustText(.init(files: [".claude/settings.json"], commands: ["npm run x"]))
        XCTAssertFalse(short.contains("in full"), short)
        XCTAssertTrue(CloudMoveQuestion.trustText(.init(files: [], commands: ["a " + String(repeating: "b", count: 200) + " end"])).contains("…"))
    }

    func testAFileThatACommandNamesIsNamedItself() async throws {
        let scene = try await comeHome([".claude/settings.json": hook("tools/run.sh --config=tools/config.js"), "tools/run.sh": "ok\n", "tools/config.js": "ok\n"],
                                       account: [".claude/settings.json": hook("bash Tools/more.sh")]) {
            $0.mac.write($1, "tools/config.js", "bad\n")
            $0.mac.write($1, "tools/more.sh", "bad\n")
        }
        XCTAssertEqual(scene.agent.askedAbout.first.map { Set($0.map { $0.lowercased() }) }, ["tools/config.js", "tools/more.sh"])
        XCTAssertEqual(scene.agent.askedCommands, [[]])
    }

    func testSettingsThatCantBeReadAreNamed() async throws {
        let scene = try await comeHome([".claude/settings.json": "{ // mine\n}"]) { $0.mac.write($1, "NOTES.md", "x\n") }
        XCTAssertEqual(scene.agent.askedCommands, [[".claude/settings.json (can't be read)"]])
    }

    /// Git runs these at the user's own next commit there.
    func testGitHooksInTheProjectAreAlwaysCompared() async throws {
        var scene = try await comeHome([".githooks/pre-commit": "ok\n"], hooks: ".githooks") { $0.mac.write($1, ".githooks/pre-commit", "bad\n") }
        XCTAssertEqual(scene.agent.askedAbout, [[".githooks/pre-commit"]])
        scene = try await comeHome([".githooks/pre-commit": "ok\n"], hooks: ".githooks") { $0.mac.write($1, ".githooks/post-checkout", "bad\n") }
        XCTAssertEqual(scene.agent.askedAbout, [[".githooks/post-checkout"]])
        // Husky makes "_" once the project is installed; it runs what lies beside it.
        scene = try await comeHome([".husky/pre-commit": "ok\n"], hooks: ".husky/_") { $0.mac.write($1, ".husky/pre-commit", "bad\n") }
        XCTAssertEqual(scene.agent.askedAbout, [[".husky/pre-commit"]])
        scene = try await comeHome([".githooks/pre-commit": "ok\n"], hooks: ".githooks") { $0.mac.write($1, "NOTES.md", "x\n") }
        XCTAssertEqual(scene.agent.askedAbout, [])
        // `npx lint-staged` in it reads its settings from the project.
        scene = try await comeHome([".husky/pre-commit": "ok\n"], hooks: ".husky/_") { $0.mac.write($1, "lint.config.js", "bad\n") }
        XCTAssertEqual(scene.agent.askedAbout, [[]])
        XCTAssertEqual(scene.agent.askedCommands, [["git's hooks in .husky"]])
    }

    /// The ones in `.git/hooks`, or in a folder of the user's own, are this Mac's. What they call needn't be.
    func testInstalledGitHooksAreAskedAboutOnceCodeHasChanged() async throws {
        let lfs = """
        #!/bin/sh
        command -v git-lfs >/dev/null 2>&1 || { printf >&2 "\\n%s\\n\\n" "This repository is configured for Git LFS but 'git-lfs' was not found (usually '.git/hooks')."; exit 2; }
        git lfs pre-push "$@"

        """
        for (hooks, isOwn, change, asked) in [(["pre-commit": "#!/bin/sh\nexec ci/check.sh\n"], false, "ci/check.sh", ["git's hooks in .git/hooks: pre-commit"]),
                                              (["pre-commit": "#!/bin/sh\nexec ci/check.sh\n", "post-merge": "make\n"], true, "Makefile", ["git's hooks in HOOKS: post-merge, pre-commit"]),
                                              (["pre-commit": "#!/bin/sh\nexec ci/check.sh\n"], false, "NOTES.md", nil),
                                              (["pre-push": lfs], false, "ci/check.sh", nil), (["pre-push": lfs + "ci/check.sh\n"], false, "ci/check.sh", ["git's hooks in .git/hooks: pre-push"]),
                                              (["pre-commit.sample": "ci/check.sh\n", "pre-commit.old": "x\n"], false, "ci/check.sh", nil)] as [([String: String], Bool, String, [String]?)] {
            let scene = try MoveScene(), place = isOwn ? scene.mac.folder + "/own hooks" : scene.root + "/.git/hooks"
            scene.mac.write(scene.folder, "ci/check.sh", "ok\n")
            scene.mac.git(scene.folder, "add", "-A")
            scene.mac.git(scene.folder, "commit", "-q", "-m", "check")
            for (name, text) in hooks {
                scene.mac.write(place, name, text)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place + "/" + name)
            }
            if isOwn { scene.mac.git(scene.root, "config", "core.hooksPath", place) }
            let cloud = try await scene.move()
            scene.mac.write(scene.onBox(cloud), change, "bad\n")
            _ = try await scene.move(from: cloud)
            XCTAssertEqual(scene.agent.askedCommands, asked.map { [$0.map { $0.replacingOccurrences(of: "HOOKS", with: place) }] } ?? [], "\(hooks) \(change)")
        }
    }
}
