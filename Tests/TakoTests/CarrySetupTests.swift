import Foundation
import XCTest
@testable import Tako

/// The user's own instructions for their agents on their way to a box.
@MainActor
final class CarrySetupTests: XCTestCase {
    private func link(_ scene: CarryScene, _ path: String, to target: String) throws {
        let full = scene.userHome + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: full, withDestinationPath: target)
    }

    func testInstructionsGoAndEverythingElseStays() throws {
        let scene = try CarryScene()
        let home = scene.userHome
        let sent = [
            ".claude/CLAUDE.md": "Be kind. See @RTK.md and @~/private/notes.md\n", ".claude/RTK.md": "rtk\n",
            ".claude/agents/reviewer.md": "---\nname: reviewer\n---\n", ".claude/commands/git/ship.md": "ship\n",
            ".claude/skills/pdf/SKILL.md": "---\nname: pdf\n---\n", ".claude/skills/pdf/scripts/run.sh": "#!/bin/sh\n",
            ".codex/AGENTS.md": "codex\n", ".codex/prompts/plan.md": "plan\n", ".agents/skills/shared/SKILL.md": "shared\n", ".gemini/GEMINI.md": "agy\n",
        ]
        let kept = [
            ".claude/settings.json", ".claude/.credentials.json", ".claude/history.jsonl", ".claude/projects/x/1.jsonl", ".claude/hooks/a.sh",
            ".claude/agents/notes.txt", ".claude/skills/README.md", ".codex/auth.json", ".codex/config.toml", ".codex/sessions/1.jsonl",
            ".gemini/antigravity-cli/token.json", "private/notes.md",
        ]
        for (path, text) in sent { scene.mac.write(home, path, text) }
        for path in kept { scene.mac.write(home, path, "private\n") }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/.claude/skills/pdf/scripts/run.sh")
        let setup = AgentSetup.collect(home: home)
        XCTAssertEqual(setup.files.map(\.path).sorted(), sent.keys.sorted())
        XCTAssertEqual(setup.files.first { $0.path.hasSuffix("run.sh") }?.mode, 0o755)
        XCTAssertEqual(setup.leftOut.count, 1)
        XCTAssertTrue(setup.leftOutNote?.contains("private/notes.md (CLAUDE.md imports it from outside ~/.claude)") == true, "\(setup.leftOut)")
    }

    /// There can be any number of skills after the last one that fits: files nobody may read show
    /// that only their sizes were looked at.
    func testWhatDoesntFitIsLeftOutBeforeItIsRead() throws {
        let scene = try CarryScene()
        let skills = scene.userHome + "/.claude/skills/"
        scene.mac.write(scene.userHome, ".claude/skills/a/SKILL.md", String(repeating: "a", count: 600))
        for name in ["b", "c"] {
            scene.mac.write(scene.userHome, ".claude/skills/\(name)/SKILL.md", String(repeating: name, count: name == "b" ? 600 : 2000))
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: skills + name + "/SKILL.md")
        }
        var limits = AgentSetup.Limits()
        (limits.total, limits.item) = (1000, 1500)
        let setup = AgentSetup.collect(home: scene.userHome, limits: limits)
        XCTAssertEqual(setup.files.map(\.path), [".claude/skills/a/SKILL.md"])
        XCTAssertEqual(setup.leftOut, [LeftOut(path: "~/.claude/skills/b", why: "no room left"), LeftOut(path: "~/.claude/skills/c", why: "too big")])
    }

    func testWhatCantGoIsNamed() throws {
        let scene = try CarryScene()
        let home = scene.userHome
        scene.mac.write(home, "dotfiles/good/SKILL.md", "good\n")
        try link(scene, ".claude/skills/linked", to: home + "/dotfiles/good")
        scene.mac.write(home, ".ssh/SKILL.md", "no\n")
        try link(scene, ".claude/skills/keys", to: home + "/.ssh")
        try link(scene, ".claude/skills/everything", to: home)
        scene.mac.write(home, "dotfiles/plain/x", "x\n")
        try link(scene, ".claude/skills/plain", to: home + "/dotfiles/plain")
        scene.mac.write(home, ".claude/skills/inner/SKILL.md", "inner\n")
        try link(scene, ".claude/skills/inner/data", to: home + "/.ssh")
        scene.mac.write(home, ".claude/skills/inner/.env", "A=1\n")
        scene.mac.write(home, ".claude/skills/leaky/SKILL.md", "use sk-" + String(repeating: "a1", count: 20) + "\n")
        scene.mac.write(home, ".claude/skills/leaky/more.md", "more\n")
        scene.mac.write(home, ".claude/skills/hooked/SKILL.md", "---\nhooks:\n  PreToolUse:\n    - command: ~/bin/check\n---\n")
        scene.mac.write(home, ".claude/skills/huge/SKILL.md", "x\n")
        for index in 0..<4 { scene.mac.write(home, ".claude/skills/huge/\(index)", String(repeating: "x", count: 900_000)) }
        try link(scene, ".claude/CLAUDE.md", to: home + "/dotfiles/CLAUDE.md")
        let setup = AgentSetup.collect(home: home)
        XCTAssertEqual(setup.files.map(\.path), [".claude/skills/inner/SKILL.md", ".claude/skills/linked/SKILL.md"])
        let why = Dictionary(setup.leftOut.map { ($0.path, $0.why) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(why, [
            "~/.claude/CLAUDE.md": "a broken link", "~/.claude/skills/everything": "a link that isn't a skill's folder",
            "~/.claude/skills/hooked/SKILL.md": "its hooks run programs of this Mac", "~/.claude/skills/huge": "too big",
            "~/.claude/skills/inner/.env": "env file", "~/.claude/skills/inner/data": "a link",
            "~/.claude/skills/keys": "a link into a folder of credentials", "~/.claude/skills/leaky/SKILL.md": "holds an API key",
            "~/.claude/skills/plain": "a link that isn't a skill's folder",
        ])
    }

    func testTheBoxGetsItOnceAndKeepsItsOwn() async throws {
        let scene = try CarryScene()
        let saved = UserDefaults.standard.object(forKey: CloudSettings.setupKey)
        defer { UserDefaults.standard.set(saved, forKey: CloudSettings.setupKey) }
        UserDefaults.standard.removeObject(forKey: CloudSettings.setupKey)
        let there = scene.box.home.path
        scene.mac.write(scene.userHome, ".claude/CLAUDE.md", "one\n")
        scene.mac.write(scene.userHome, ".claude/skills/mine/SKILL.md", "mine\n")
        scene.mac.write(scene.userHome, ".claude/skills/boat/SKILL.md", "my boat\n")
        scene.mac.write(there, ".claude/skills/boat/SKILL.md", "the box's\n")
        func read(_ path: String) -> String? { try? String(contentsOfFile: there + "/" + path, encoding: .utf8) }

        try await scene.start(scene.plan("one"), attended: false)
        XCTAssertEqual(read(".claude/CLAUDE.md"), "one\n")
        XCTAssertEqual(read(".claude/skills/mine/SKILL.md"), "mine\n")
        XCTAssertEqual(read(".claude/skills/boat/SKILL.md"), "the box's\n")
        XCTAssertTrue(scene.notes.contains { $0.contains("Your own agent setup goes to your cloud boxes: 3 files") && $0.contains(CloudSettings.setupTitle) }, "\(scene.notes)")
        XCTAssertTrue(scene.notes.contains { $0.contains("the box keeps its own version of: .claude/skills/boat/SKILL.md.") }, "\(scene.notes)")

        let calls = scene.box.calls.count
        try await scene.start(scene.plan("two"), attended: false)
        XCTAssertEqual(scene.box.calls.count, calls + 1)
        XCTAssertEqual(scene.notes, [])

        // An update replaces what Tako sent; a skill removed here goes there too.
        scene.mac.write(scene.userHome, ".claude/CLAUDE.md", "two\n")
        try FileManager.default.removeItem(atPath: scene.userHome + "/.claude/skills/mine")
        try await scene.start(scene.plan("three"), attended: false)
        XCTAssertEqual(read(".claude/CLAUDE.md"), "two\n")
        XCTAssertNil(read(".claude/skills/mine/SKILL.md"))
        XCTAssertFalse(scene.notes.contains { $0.contains("Your own agent setup goes") }, "said once")

        CloudSettings.sendsSetup = false
        try await scene.start(scene.plan("four"), attended: false)
        XCTAssertNil(read(".claude/CLAUDE.md"), "turned off, it is taken back")
        XCTAssertEqual(read(".claude/skills/boat/SKILL.md"), "the box's\n")
    }
}
