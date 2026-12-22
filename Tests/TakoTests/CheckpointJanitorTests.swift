import XCTest
@testable import Tako

/// Checkpoint refs of sessions gone for good are pruned; live, reopenable and recent ones stay.
final class CheckpointJanitorTests: XCTestCase {
    /// Read as each test starts: XCTest makes every test object up front, minutes before the last ones run.
    private var now = Date()
    private let week: TimeInterval = 7 * 24 * 3600

    override func setUp() {
        super.setUp()
        now = Date()
    }

    private func makeRepository() throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("checkpoints-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let root = folder.path
        for arguments in [["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "first"]] {
            _ = try XCTUnwrap(Git.run(arguments, at: root, environment: Git.identity))
        }
        return root
    }

    func testCheckpointListingAndStaleness() {
        let listing = """
        refs/kuronami/aaa/0001-start\t100
        refs/kuronami/aaa/0001-end\t300
        refs/kuronami/bbb/undo\t200
        refs/heads/main\t999
        """
        let found = CheckpointJanitor.sessions(inListing: listing)
        XCTAssertEqual(found, ["aaa": Date(timeIntervalSince1970: 300), "bbb": Date(timeIntervalSince1970: 200)])
        let later = Date(timeIntervalSince1970: 300 + week)
        XCTAssertEqual(CheckpointJanitor.stale(found, keep: [], now: later), ["aaa", "bbb"])
        XCTAssertEqual(CheckpointJanitor.stale(found, keep: ["aaa"], now: later), ["bbb"])
        XCTAssertEqual(CheckpointJanitor.stale(found, keep: [], now: Date(timeIntervalSince1970: 250 + week)), ["bbb"])
    }

    func testCheckpointCollectionKeepsKnownAndRecentSessions() throws {
        let root = try makeRepository()
        for session in ["gone", "kept", "fresh"] {
            Checkpoints.capture(at: root, session: session, turn: 1, phase: .start, prompt: "task")
        }
        var lines: [String] = []
        CheckpointJanitor.collect(roots: [root], keep: ["kept"], now: now) { line, _ in lines.append(line) }
        XCTAssertEqual(Checkpoints.turns(at: root, session: "gone").count, 1, "younger than a week: another Tako's, maybe")
        XCTAssertTrue(lines.isEmpty)

        CheckpointJanitor.collect(roots: [root], keep: ["kept"], now: now.addingTimeInterval(week + 60)) { line, _ in lines.append(line) }
        XCTAssertTrue(Checkpoints.turns(at: root, session: "gone").isEmpty)
        XCTAssertTrue(Checkpoints.turns(at: root, session: "fresh").isEmpty)
        XCTAssertEqual(Checkpoints.turns(at: root, session: "kept").count, 1)
        XCTAssertEqual(lines.count, 1)
    }

    /// Closed agents Tako can reopen used to keep theirs for good.
    func testAClosedAgentKeepsItsCheckpointsAWeekFromClosing() throws {
        let root = try makeRepository()
        for session in ["old", "recent", "open"] {
            Checkpoints.capture(at: root, session: session, turn: 1, phase: .start, prompt: "task")
        }
        let later = now.addingTimeInterval(week * 2)
        CheckpointJanitor.collect(roots: [root], keep: ["open"], closed: ["old": now, "recent": later.addingTimeInterval(-week + 60)],
                                  now: later) { _, _ in }
        XCTAssertTrue(Checkpoints.turns(at: root, session: "old").isEmpty)
        XCTAssertEqual(Checkpoints.turns(at: root, session: "recent").count, 1)
        XCTAssertEqual(Checkpoints.turns(at: root, session: "open").count, 1, "open or asleep, however long it has been quiet")
    }

    func testTheOldestClosedAgentsGoFirstWhenTheyHoldTooMuch() throws {
        let root = try makeRepository()
        let file = URL(fileURLWithPath: root).appendingPathComponent("noise.bin")
        for session in ["a", "b", "c", "open", "stranger"] {
            // Random, so it can't be compressed away: about 200 KB each.
            try Data((0..<200_000).map { _ in UInt8.random(in: 0...255) }).write(to: file)
            Checkpoints.capture(at: root, session: session, turn: 1, phase: .start, prompt: "task")
        }
        let head = Git.run(["rev-parse", "HEAD"], at: root)
        let each = try XCTUnwrap(CheckpointJanitor.usage(of: ["a"], besides: ["b", "c", "open", "stranger"], at: root))
        XCTAssertGreaterThan(each, 190_000)
        XCTAssertLessThan(each, 230_000)
        XCTAssertEqual(CheckpointJanitor.usage(of: ["a"], besides: ["a"], at: root), 0, "shared bytes aren't counted")

        let closed = ["a": now.addingTimeInterval(100), "b": now.addingTimeInterval(200), "c": now.addingTimeInterval(300)]
        var lines: [String] = []
        func collect(stillOpen: (() -> Set<String>?)? = nil) {
            CheckpointJanitor.collect(roots: [root], keep: ["open"], closed: closed, now: now.addingTimeInterval(400), maxBytes: 450_000,
                                      stillOpen: stillOpen) { line, _ in lines.append(line) }
        }
        // Reopened while it was being measured, or nobody left to ask: nothing goes.
        collect { ["open", "a"] }
        collect { nil }
        XCTAssertEqual(Checkpoints.turns(at: root, session: "a").count, 1)
        XCTAssertTrue(lines.isEmpty)

        collect()
        XCTAssertTrue(Checkpoints.turns(at: root, session: "a").isEmpty)
        for session in ["b", "c", "open", "stranger"] {
            XCTAssertEqual(Checkpoints.turns(at: root, session: session).count, 1, session)
        }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(Git.run(["rev-parse", "HEAD"], at: root), head)
    }

    func testKeepCountFindsTheMostThatFit() {
        let sessions = (0..<9).map(String.init)
        for fits in 0...9 {
            XCTAssertEqual(CheckpointJanitor.keepCount(sessions, cap: Int64(fits * 10 + 5)) { Int64($0.count * 10) }, fits)
        }
        XCTAssertEqual(CheckpointJanitor.keepCount([], cap: 1) { _ in nil }, 0)
        XCTAssertNil(CheckpointJanitor.keepCount(sessions, cap: 1) { _ in nil }, "not measured isn't the same as too much")
    }
}
