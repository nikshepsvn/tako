import Foundation
import XCTest
@testable import Tako

/// What the disk warning offers: only Tako's own worktrees that nothing uses and that hold nothing.
final class ReclaimableTests: XCTestCase {
    private func worktree(_ name: String, in root: String) throws -> String {
        let path = root + "/.claude/worktrees/" + name
        _ = try XCTUnwrap(Git.run(["worktree", "add", "-q", "-b", name, path], at: root))
        return path
    }

    func testOffersOnlyUnusedWorktreesWithNothingAtRisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reclaim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let root = WorktreeJanitor.canonical(folder.path)
        for arguments in [["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "first"]] {
            _ = try XCTUnwrap(Git.run(arguments, at: root, environment: Git.identity))
        }
        let clean = try worktree("clean", in: root), dirty = try worktree("dirty", in: root), ahead = try worktree("ahead", in: root)
        let busy = try worktree("busy", in: root), users = try worktree("users", in: root)
        try "work".write(toFile: dirty + "/work.txt", atomically: true, encoding: .utf8)
        try "done".write(toFile: ahead + "/done.txt", atomically: true, encoding: .utf8)
        for arguments in [["add", "-A"], ["commit", "-q", "-m", "only here"]] {
            _ = try XCTUnwrap(Git.run(arguments, at: ahead, environment: Git.identity))
        }
        try FileManager.default.createDirectory(atPath: busy + "/src", withIntermediateDirectories: true)

        let records = [clean, dirty, ahead, busy].map { WorktreeRecord(path: $0, session: $0, root: root, base: "main", created: Date()) }
        let known = WorktreeJanitor.Known(live: [], closed: [:], sessions: [:], bases: [:])
        // A shell sits in a folder below `busy`; `users` isn't one Tako made.
        let found = Reclaimable.measure(records: records, known: known, inUse: [busy + "/src"], roots: [root], closed: [])
        XCTAssertEqual(found.worktrees.map(\.path), [clean])
        XCTAssertNotNil(found.worktrees.first?.bytes)
        XCTAssertEqual(found.holdingWork, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: users) && FileManager.default.fileExists(atPath: clean), "looking removes nothing")
        XCTAssertTrue(found.describe().contains("clean"), found.describe())

        let blind = Reclaimable.measure(records: records, known: known, inUse: nil, roots: [root], closed: [])
        XCTAssertEqual(blind.worktrees, [])
        XCTAssertTrue(blind.worktreesUnknown)
    }

    func testDescription() {
        XCTAssertEqual(Reclaimable().describe(), "Tako has nothing of its own worth removing.")
        var some = Reclaimable(worktrees: [.init(path: "/", bytes: 2_000_000_000), .init(path: "/nonexistent/gone", bytes: 1)], holdingWork: 1)
        some.checkpointAgents = 3
        some.checkpointBytes = 1_500_000_000
        let text = some.describe()
        XCTAssertTrue(text.contains("1 unused worktree has nothing left to lose, up to 2 GB"), text)
        XCTAssertFalse(text.contains("gone"), "removed since it was measured")
        XCTAssertTrue(text.contains("Checkpoints of 3 closed agents hold 1.5 GB"), text)

        // Some saved session couldn't be read: its worktree must not be offered.
        let unsure = some.withoutWorktrees().describe()
        XCTAssertFalse(unsure.contains("nothing left to lose") || unsure.contains("isn't merged"), unsure)
        XCTAssertTrue(unsure.contains("couldn't tell which worktrees are in use"), unsure)
        XCTAssertTrue(unsure.contains("Checkpoints of 3 closed agents"), unsure)
    }
}
