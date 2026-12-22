import XCTest
@testable import Tako

final class WorkAtRiskTests: XCTestCase {
    private var root = ""
    private var tree = ""

    override func setUpWithError() throws {
        let base = NSTemporaryDirectory() + "risk-" + UUID().uuidString
        root = base + "/repo"
        tree = base + "/agent"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        git(root, "init", "-b", "main")
        write(root, "a.txt", "one\n")
        git(root, "add", "-A")
        commit(root, "first")
        git(root, "worktree", "add", "-b", "tako/agent", tree)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent)
    }

    func testFreshWorktreeHasNothingAtRisk() {
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), WorkAtRisk(uncommitted: 0, unmerged: 0))
    }

    func testUncommittedFilesCount() {
        write(tree, "b.txt", "new\n")
        write(tree, "a.txt", "changed\n")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), WorkAtRisk(uncommitted: 2, unmerged: 0))
    }

    func testCommitsNotInBaseCount() {
        write(tree, "b.txt", "new\n")
        git(tree, "add", "-A")
        commit(tree, "work")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), WorkAtRisk(uncommitted: 0, unmerged: 1))
    }

    func testMergedWorkIsNotAtRisk() {
        write(tree, "b.txt", "new\n")
        git(tree, "add", "-A")
        commit(tree, "work")
        git(root, "merge", "--no-ff", "-m", "merge", "tako/agent")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), WorkAtRisk(uncommitted: 0, unmerged: 0))
    }

    func testSquashMergedWorkIsNotAtRisk() {
        for name in ["b.txt", "c.txt"] {
            write(tree, name, "x\n")
            git(tree, "add", "-A")
            commit(tree, "add \(name)")
        }
        git(root, "merge", "--squash", "tako/agent")
        commit(root, "squashed")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 0)
    }

    func testOnlyWorkAddedAfterASquashMergeIsAtRisk() {
        write(tree, "b.txt", "x\n")
        git(tree, "add", "-A")
        commit(tree, "add b")
        git(root, "merge", "--squash", "tako/agent")
        commit(root, "squashed")
        write(tree, "c.txt", "later\n")
        git(tree, "add", "-A")
        commit(tree, "add c")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
    }

    /// Merging the branch again would change nothing here either, but main still has the file.
    func testWorkUndoneAfterASquashMergeIsAtRisk() {
        commitInTree("debug.txt")
        landInMain()
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 0)
        git(tree, "rm", "-q", "debug.txt")
        commit(tree, "remove debug")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
        landInMain(removing: "debug.txt")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 0, "main removed it too")
    }

    /// The same inside a file that keeps its other changes, after several commits, with main moved on.
    func testPartOfAFileUndoneAfterASquashMergeIsAtRisk() {
        func lines(_ changes: [Int: String]) -> String { (1...30).map { (changes[$0] ?? "\($0)") + "\n" }.joined() }
        write(root, "long.txt", lines([:]))
        git(root, "add", "-A")
        commit(root, "long")
        git(tree, "merge", "-q", "--ff-only", "main")
        for changes in [[2: "two"], [2: "TWO", 28: "late"]] {
            write(tree, "long.txt", lines(changes))
            git(tree, "add", "-A")
            commit(tree, "edit")
        }
        landInMain()
        write(root, "long.txt", lines([2: "TWO", 15: "main's own", 28: "late"]))
        git(root, "add", "-A")
        commit(root, "main moves on")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 0, "all of it landed")
        write(tree, "long.txt", lines([2: "TWO"]))
        git(tree, "add", "-A")
        commit(tree, "undo one part")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
    }

    func testMissingFolderCantBeChecked() {
        XCTAssertNil(WorkAtRisk.evaluate(at: tree + "-gone", base: "main"))
    }

    func testHeadlineNamesWhatIsAtRisk() {
        XCTAssertEqual(WorkAtRisk(uncommitted: 3, unmerged: 0).headline(base: "main"), "3 files aren't committed")
        XCTAssertEqual(WorkAtRisk(uncommitted: 0, unmerged: 1).headline(base: "main"), "1 commit isn't in main or pushed yet")
        XCTAssertEqual(WorkAtRisk(uncommitted: 0, unmerged: 2).headline(base: "feat/x"),
                       "2 commits aren't in feat/x or the default branch or pushed yet")
        XCTAssertEqual(WorkAtRisk(uncommitted: 1, unmerged: 2).headline(base: nil),
                       "1 file isn't committed and 2 commits aren't in the base branch or pushed yet")
    }

    func testArchiveSavesUncommittedWorkOnTheBranchWithoutForce() {
        // Archive snapshots uncommitted work onto the branch first, so the folder can go without --force.
        write(tree, "b.txt", "keep me\n")
        XCTAssertNoThrow(try Review.archive(worktree: tree, mainRoot: root).get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree))
        let kept = runGit(["-C", root, "show", "tako/agent:b.txt"])
        XCTAssertEqual(kept, "keep me")
    }

    // MARK: - A stale recorded base

    /// The main checkout was on feat/x when the agent started, so feat/x is its recorded base;
    /// the work then landed on main. It is safe, though feat/x never got it.
    func testWorkMergedIntoMainIsSafeWhateverTheRecordedBase() {
        git(root, "branch", "feat/x")
        commitInTree("b.txt")
        git(root, "merge", "--no-ff", "-m", "merge", "tako/agent")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "feat/x"), WorkAtRisk(uncommitted: 0, unmerged: 0))
    }

    func testWorkPushedToItsOwnUpstreamIsSafe() {
        let remote = addRemote()
        commitInTree("b.txt")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
        git(tree, "push", "-q", "-u", "origin", "tako/agent")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), WorkAtRisk(uncommitted: 0, unmerged: 0), remote)
        commitInTree("c.txt")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1, "only the commit pushed nowhere counts")
    }

    /// A clone whose default branch isn't main or master is found through origin/HEAD.
    func testWorkInTheRemoteDefaultBranchIsSafe() {
        let remote = addRemote()
        git(root, "branch", "-m", "main", "trunk")
        git(root, "push", "-q", "origin", "trunk")
        git(root, "remote", "set-head", "origin", "trunk")
        commitInTree("b.txt")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "feat/gone")?.unmerged, 1)
        git(tree, "push", "-q", "origin", "HEAD:trunk")
        git(root, "fetch", "-q", "origin")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "feat/gone"), WorkAtRisk(uncommitted: 0, unmerged: 0), remote)
    }

    func testWorkThatExistsNowhereElseIsAtRisk() {
        git(root, "branch", "feat/x")
        _ = addRemote()
        commitInTree("b.txt")
        commitInTree("c.txt")
        let risk = WorkAtRisk.evaluate(at: tree, base: "feat/x")
        XCTAssertEqual(risk?.unmerged, 2)
        XCTAssertEqual(risk?.isEmpty, false)
    }

    /// A detached worktree has no branch to ask about; its commits still count.
    func testDetachedWorkIsAtRisk() {
        git(tree, "checkout", "-q", "--detach")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), WorkAtRisk(uncommitted: 0, unmerged: 0))
        commitInTree("b.txt")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
    }

    // MARK: - helpers

    private func landInMain(removing removed: String? = nil) {
        if let removed { git(root, "rm", "-q", removed) } else { git(root, "merge", "-q", "--squash", "tako/agent") }
        commit(root, "squashed")
    }

    private func commitInTree(_ name: String) {
        write(tree, name, name + "\n")
        git(tree, "add", "-A")
        commit(tree, "add \(name)")
    }

    /// A bare origin holding main, with origin/HEAD pointing at it.
    private func addRemote() -> String {
        let remote = (root as NSString).deletingLastPathComponent + "/origin.git"
        git(root, "init", "-q", "--bare", remote)
        git(root, "remote", "add", "origin", remote)
        git(root, "push", "-q", "origin", "main")
        git(root, "remote", "set-head", "origin", "main")
        return remote
    }


    private func write(_ dir: String, _ name: String, _ text: String) {
        try? text.write(toFile: (dir as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func commit(_ dir: String, _ message: String) {
        git(dir, "-c", "commit.gpgsign=false", "commit", "-m", message)
    }

    @discardableResult
    private func git(_ dir: String, _ args: String...) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", dir] + args
        process.environment = ProcessInfo.processInfo.environment.merging([
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
        ]) { _, new in new }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
