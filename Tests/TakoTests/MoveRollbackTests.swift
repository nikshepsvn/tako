import Foundation
import XCTest
@testable import Tako

@MainActor
final class MoveRollbackTests: XCTestCase {
    private func codex() throws -> (MoveScene, URL) {
        let scene = try MoveScene()
        scene.agent.spec.kind = .codex
        scene.box.stub("codex", #"case "$*" in *"login status"*) exit 0 ;; *) exit 1 ;; esac"#)
        let path = "sessions/2026/12/24/rollout-2026-12-24T01-02-03-\(MoveScene.id).jsonl"
        scene.mac.write(scene.home.path, path, MoveScene.talk)
        return (scene, scene.box.home.appendingPathComponent(".codex/" + path))
    }

    private func expectTimeout(_ scene: MoveScene) async {
        do {
            _ = try await scene.move()
            XCTFail("a copy that never reported in took over")
        } catch { XCTAssertTrue("\(error)".contains("didn't report in"), "\(error)") }
        XCTAssertFalse(scene.agent.did.contains("end"))
    }

    func testCodexRollbackOnlyRemovesItsOwnRolloutAndKeepsChangedWork() async throws {
        let (scene, rollout) = try codex()
        let other = rollout.deletingLastPathComponent().appendingPathComponent("rollout-2026-12-24T00-00-00-\(MoveScene.id).jsonl")
        var work = ""
        scene.afterFill = { work = $0 }
        scene.onStart = { [unowned scene] in
            scene.mac.write(work, "unsynced.txt", "new work")
            try? MoveScene.talk.write(to: other, atomically: true, encoding: .utf8)
            return false
        }
        await expectTimeout(scene)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollout.path))
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), MoveScene.talk)
        let unsynced = work + "/unsynced.txt"
        XCTAssertEqual(try String(contentsOfFile: unsynced, encoding: .utf8), "new work")
        scene.onStart = { true }
        let retried = try await scene.move()
        XCTAssertTrue(retried.isCloud)
        XCTAssertEqual(try String(contentsOf: rollout, encoding: .utf8), MoveScene.talk)
        XCTAssertEqual(try String(contentsOfFile: unsynced, encoding: .utf8), "new work")
    }

    func testCodexRollbackKeepsReplacementEvenWithSameContent() async throws {
        let (scene, rollout) = try codex()
        scene.onStart = {
            let replacement = rollout.appendingPathExtension("replacement")
            try? MoveScene.talk.write(to: replacement, atomically: true, encoding: .utf8)
            XCTAssertEqual(rename(replacement.path, rollout.path), 0)
            return false
        }
        await expectTimeout(scene)
        XCTAssertEqual(try String(contentsOf: rollout, encoding: .utf8), MoveScene.talk)
    }
}
