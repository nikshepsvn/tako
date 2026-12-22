import Foundation
import XCTest
@testable import Tako

/// Large files Git doesn't track stay out of checkpoints, and a revert never deletes, overwrites
/// or keeps quiet about one it has no copy of.
final class CheckpointLargeFileTests: XCTestCase {
    private var repo: String!
    private let session = "B9C1A0F2-0000-4000-8000-000000000003"

    override func setUpWithError() throws {
        repo = NSTemporaryDirectory() + "tako-large-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        XCTAssertNotNil(Git.run(["init", "-q", "-b", "main"], at: repo))
        try small("README.md", "hello\n")
        commitAll()
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: repo) }

    private func full(_ name: String) -> String { (repo as NSString).appendingPathComponent(name) }

    private func put(_ name: String, _ data: Data) throws {
        let url = URL(fileURLWithPath: full(name))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func small(_ name: String, _ text: String) throws { try put(name, Data(text.utf8)) }

    /// Six megabytes of one byte: over the limit, and quick for Git to compress if it is stored.
    private func big(_ byte: UInt8) -> Data { Data(repeating: byte, count: 6 << 20) }

    private func read(_ name: String) -> Data? { FileManager.default.contents(atPath: full(name)) }

    private func commitAll() {
        XCTAssertNotNil(Git.run(["add", "-A"], at: repo))
        XCTAssertNotNil(Git.run(["commit", "-q", "-m", "work"], at: repo, environment: Git.identity))
    }

    private func start() throws -> String {
        try XCTUnwrap(Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "render it"))
    }

    private func files(in commit: String) -> [String] {
        (Git.run(["ls-tree", "-r", "-z", "--name-only", commit], at: repo, trim: false) ?? "").split(separator: "\0").map(String.init)
    }

    /// Reverts as the Changes tab does: only what this agent's turns changed.
    private func revert(to commit: String) throws -> Checkpoints.Restored {
        let scope = Checkpoints.touched(at: repo, session: session, from: 1)
        return try Checkpoints.restore(at: repo, to: commit, session: session, only: scope).get()
    }

    func testLargeUntrackedFilesAreRecordedNotStored() throws {
        let names = ["clip.mp4", "sp ace [1] *.bin", "café/größe.bin", "quote\"d.bin"]
        for name in names { try put(name, big(1)) }
        try small("notes.txt", "small\n")
        let commit = try start()
        XCTAssertEqual(files(in: commit).sorted(), ["README.md", "notes.txt"])
        XCTAssertEqual(Set(try XCTUnwrap(Checkpoints.skipped(in: commit, at: repo)).map(\.path)), Set(names))
        XCTAssertEqual(Checkpoints.turns(at: repo, session: session).first?.prompt, "render it", "the record isn't part of the prompt")
        XCTAssertEqual(Checkpoints.skipped(in: "HEAD", at: repo), [])
        XCTAssertNil(Checkpoints.skipped(in: "0000000000000000000000000000000000000001", at: repo), "unreadable isn't the same as none")
    }

    func testRevertLeavesAndNamesLargeFilesChangedDeletedAndCreated() throws {
        try put("same.bin", big(1))
        try put("changed.bin", big(2))
        try put("deleted.bin", big(3))
        let commit = try start()
        try put("changed.bin", big(4) + Data([9]))
        try FileManager.default.removeItem(atPath: full("deleted.bin"))
        try put("out/created.bin", big(5))
        try small("README.md", "agent\n")
        try small("out/new.txt", "new\n")

        let restored = try revert(to: commit)
        XCTAssertEqual(read("README.md"), Data("hello\n".utf8))
        XCTAssertNil(read("out/new.txt"))
        XCTAssertEqual(read("same.bin"), big(1))
        XCTAssertEqual(read("changed.bin"), big(4) + Data([9]))
        XCTAssertEqual(read("out/created.bin"), big(5))
        XCTAssertEqual(restored.left, [.init(path: "changed.bin", reason: .changed), .init(path: "deleted.bin", reason: .deleted),
                                       .init(path: "out/created.bin", reason: .created)])
        let text = try XCTUnwrap(Checkpoints.describe(restored.left))
        for name in ["changed.bin", "deleted.bin", "out/created.bin", "5 MB"] { XCTAssertTrue(text.contains(name), text) }
        XCTAssertFalse(text.contains("same.bin"))

        // Undoing the revert is as careful.
        let undone = try Checkpoints.restore(at: repo, to: restored.undo, session: session,
                                             only: Checkpoints.undoScope(at: repo, session: session)).get()
        XCTAssertEqual(undone.left, [])
        XCTAssertEqual(read("README.md"), Data("agent\n".utf8))
        XCTAssertEqual(read("changed.bin"), big(4) + Data([9]))
        XCTAssertEqual(read("out/created.bin"), big(5))
    }

    /// Saved on one side only: to Git the file was deleted, or is new.
    func testRevertLeavesFilesThatCrossedTheLimit() throws {
        try small("grows.bin", "small\n")
        try put("shrinks.bin", big(1))
        let commit = try start()
        try put("grows.bin", big(2))
        try small("shrinks.bin", "small now\n")
        let restored = try revert(to: commit)
        XCTAssertEqual(read("grows.bin"), big(2))
        XCTAssertEqual(read("shrinks.bin"), Data("small now\n".utf8))
        XCTAssertEqual(restored.left, [.init(path: "grows.bin", reason: .changed), .init(path: "shrinks.bin", reason: .changed)])
    }

    /// A large file sits where the checkpoint had a folder, and the other way round.
    func testRevertNeverClearsALargeFileOutOfTheWay() throws {
        try small("data/a.txt", "a\n")
        try small("models", "a list\n")
        let commit = try start()
        try FileManager.default.removeItem(atPath: full("data"))
        try put("data", big(1))
        try FileManager.default.removeItem(atPath: full("models"))
        try put("models/large.bin", big(2))
        let restored = try revert(to: commit)
        XCTAssertEqual(read("data"), big(1))
        XCTAssertEqual(read("models/large.bin"), big(2))
        XCTAssertTrue(Set(restored.left.map(\.path)).isSuperset(of: ["data", "data/a.txt", "models", "models/large.bin"]), "\(restored.left)")
    }

    func testTrackedLargeFilesAreSavedAndReverted() throws {
        try put("asset.bin", big(1))
        commitAll()
        let commit = try start()
        try put("asset.bin", big(2))
        XCTAssertEqual(try revert(to: commit).left, [])
        XCTAssertEqual(read("asset.bin"), big(1))
    }

    /// Committed during the turn: new to Git, but it was there before.
    func testRevertKeepsALargeFileCommittedSince() throws {
        try put("clip.bin", big(1))
        let commit = try start()
        commitAll()
        XCTAssertEqual(try revert(to: commit).left, [])
        XCTAssertEqual(read("clip.bin"), big(1))
    }

    /// Checkpoints made before large files were left out hold them.
    func testCheckpointsFromBeforeTheLimitStillRevertSafely() throws {
        try put("same.bin", big(1))
        try put("changed.bin", big(2))
        XCTAssertNotNil(Git.run(["add", "-A"], at: repo))
        let tree = try XCTUnwrap(Git.run(["write-tree"], at: repo))
        let commit = try XCTUnwrap(Git.run(["commit-tree", tree, "-m", "old"], at: repo, environment: Git.identity))
        XCTAssertNotNil(Git.run(["reset", "-q"], at: repo))
        try put("changed.bin", big(3))
        let restored = try Checkpoints.restore(at: repo, to: commit, session: session).get()
        XCTAssertEqual(read("same.bin"), big(1))
        XCTAssertEqual(read("changed.bin"), big(3))
        XCTAssertEqual(restored.left, [.init(path: "changed.bin", reason: .changed)], "an identical file needs no mention")
    }

    func testATurnsDiffMentionsLargeFilesOnlyWhenTheyChanged() throws {
        try put("same.bin", big(1))
        try small("grows.bin", "small\n")
        let commit = try start()
        try put("grows.bin", big(2))
        try small("README.md", "hello\nmore\n")
        let end = try XCTUnwrap(Checkpoints.capture(at: repo, session: session, turn: 1, phase: .end, prompt: "render it"))
        for to in [end, nil] {
            XCTAssertEqual(Set(Checkpoints.changedFiles(at: repo, from: commit, to: to)), ["README.md", "grows.bin"])
            let patch = Checkpoints.diff(at: repo, from: commit, to: to)
            let files = Review.files(fromPatch: patch)
            XCTAssertEqual(files.map(\.path), ["README.md", "grows.bin"])
            XCTAssertEqual(files.first.map { [$0.added, $0.removed] }, [1, 0])
            XCTAssertEqual(files.last.map { [$0.added, $0.removed] }, [0, 0], "growing past the limit isn't a deletion")
            XCTAssertTrue(files.last?.patch.contains("5 MB") == true, patch)
        }
    }

    // MARK: - Other things a checkpoint has no copy of

    func testRevertLeavesAFileIgnoredSince() throws {
        try small("notes.log", "before\n")
        let commit = try start()
        try small("notes.log", "after\n")
        try small(".gitignore", "*.log\n")
        let restored = try Checkpoints.restore(at: repo, to: commit, session: session).get()
        XCTAssertEqual(read("notes.log"), Data("after\n".utf8), "no snapshot holds these bytes, so writing over them can't be undone")
        XCTAssertEqual(restored.left, [.init(path: "notes.log", reason: .unsaved)])
        XCTAssertNil(read(".gitignore"))
    }

    func testRevertLeavesARepositoryClonedDuringTheTurn() throws {
        let commit = try start()
        try small("vendor/lib/a.txt", "a\n")
        let lib = full("vendor/lib")
        XCTAssertNotNil(Git.run(["init", "-q"], at: lib))
        XCTAssertNotNil(Git.run(["add", "-A"], at: lib))
        XCTAssertNotNil(Git.run(["commit", "-q", "-m", "lib"], at: lib, environment: Git.identity))
        let restored = try revert(to: commit)
        XCTAssertEqual(read("vendor/lib/a.txt"), Data("a\n".utf8))
        XCTAssertEqual(restored.left, [.init(path: "vendor/lib", reason: .repository)])
    }

    /// On most Macs both names are one file, so removing the new name must not follow the write.
    func testRevertOfACaseOnlyRenameKeepsTheFile() throws {
        try small("Notes.md", "before\n")
        let commit = try start()
        try FileManager.default.removeItem(atPath: full("Notes.md"))
        try small("notes.md", "after\n")
        _ = try revert(to: commit)
        XCTAssertEqual(read("Notes.md"), Data("before\n".utf8))
    }
}
