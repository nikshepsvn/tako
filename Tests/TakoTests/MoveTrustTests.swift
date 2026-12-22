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
            (["command": "node", "args": ["ok.js"], "cwd": "other", "env": ["KEY": "${SECRET}"]], false), (["type": "http", "url": "https://example.invalid/mcp"], false),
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
                $0.mac.write($1, "work.txt", "the agent's\n")
            }
            XCTAssertEqual(scene.agent.askedAbout, [], "\(command): \(scene.agent.askedCommands)")
        }
        // It worked on nothing, so nothing of the box's can run.
        let scene = try await comeHome([".claude/settings.json": hook("just lint")]) { _, _ in }
        XCTAssertEqual(scene.agent.askedAbout, [])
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
        let scene = try await comeHome([".claude/settings.json": "{ // mine\n}"]) { $0.mac.write($1, "work.txt", "x\n") }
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
        scene = try await comeHome([".githooks/pre-commit": "ok\n"], hooks: ".githooks") { $0.mac.write($1, "work.txt", "x\n") }
        XCTAssertEqual(scene.agent.askedAbout, [])
    }
}
