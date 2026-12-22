import Foundation
import XCTest
@testable import Tako

/// "What is this agent's own work?", asked the ways Tako asks it: the diff, the commit list and
/// what closing would lose.
final class OwnWorkTests: XCTestCase {
    private var fixture: GitFixture!
    private var root: String { fixture.root }
    private let nothing = WorkAtRisk(uncommitted: 0, unmerged: 0)

    override func setUpWithError() throws { fixture = try GitFixture() }
    override func tearDown() { fixture = nil }

    private func check(_ tree: String, base: String?, files: Int, commits: Int, atRisk: Int? = nil,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Review.diffStat(at: tree, base: base)?.files, files, "files", file: file, line: line)
        XCTAssertEqual(Review.fileDiffs(at: tree, base: base).count, files, "Changes tab", file: file, line: line)
        XCTAssertEqual(Review.ownCommits(at: tree, base: base)?.count, commits, "commits", file: file, line: line)
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: base)?.unmerged, atRisk ?? commits, "at risk", file: file, line: line)
    }

    func testStaleLocalMain() {
        fixture.addOrigin()
        fixture.originMovesAhead(5)
        let tree = fixture.worktree("agent", from: "origin/main")
        check(tree, base: "main", files: 0, commits: 0)
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), nothing)
        fixture.commit(tree, "mine.txt")
        check(tree, base: "main", files: 1, commits: 1)
    }

    func testStartedFromTheRemoteWhileTheMainCheckoutWasOnAnOldFeature() {
        fixture.addOrigin()
        fixture.git(root, "checkout", "-q", "-b", "feat/old")
        fixture.commit(root, "old.txt")
        fixture.originMovesAhead(3)
        let tree = fixture.worktree("agent", from: "origin/main")
        fixture.commit(tree, "mine.txt")
        check(tree, base: "feat/old", files: 1, commits: 1)
    }

    /// The feature's own unpushed commits aren't the agent's.
    func testFeatureBranchAsBase() {
        fixture.addOrigin()
        fixture.git(root, "checkout", "-q", "-b", "feat/x")
        fixture.commit(root, "feature.txt")
        let tree = fixture.worktree("agent")
        check(tree, base: "feat/x", files: 0, commits: 0)
        fixture.commit(tree, "mine.txt")
        check(tree, base: "feat/x", files: 1, commits: 1)
    }

    func testNoRemote() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.commit(root, "main-moves-on.txt")
        check(tree, base: "main", files: 1, commits: 1)
    }

    /// Origin moved on after the agent started: its new commits aren't "removed" by the agent.
    func testFetchedAheadOrigin() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.originMovesAhead(4)
        check(tree, base: "main", files: 1, commits: 1)
    }

    func testLocalMainAheadOfOrigin() {
        fixture.addOrigin()
        fixture.commit(root, "unpushed.txt")
        let tree = fixture.worktree("agent")
        check(tree, base: "main", files: 0, commits: 0)
    }

    func testRebasedOntoTheRemote() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.originMovesAhead(3)
        fixture.git(tree, "rebase", "-q", "origin/main")
        check(tree, base: "main", files: 1, commits: 1)
    }

    /// The base branch was rewritten after the agent left it.
    func testRebasedBase() {
        fixture.git(root, "checkout", "-q", "-b", "feat/x")
        fixture.commit(root, "feature.txt")
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.git(root, "commit", "-q", "--amend", "-m", "reworded")
        XCTAssertEqual(Review.diffStat(at: tree, base: "feat/x")?.files, 1)
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "feat/x")?.unmerged, 1)
    }

    func testBaseBranchDeleted() {
        fixture.git(root, "checkout", "-q", "-b", "feat/x")
        fixture.commit(root, "feature.txt")
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.git(root, "checkout", "-q", "main")
        fixture.git(root, "branch", "-q", "-D", "feat/x")
        XCTAssertEqual(Review.diffStat(at: tree, base: "feat/x")?.files, 1, "measured from where the worktree started")
        // The feature's commit now lives only here too, so it does count as at risk.
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "feat/x")?.unmerged, 2)
    }

    /// A worktree made again from its branch (reopening a closed agent) starts at the agent's own
    /// commits. They are still its work, and still at risk.
    func testReopenedWorktreeKeepsItsEarlierWork() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.git(root, "worktree", "remove", tree)
        fixture.git(root, "worktree", "add", "-q", tree, "tako/agent")
        check(tree, base: "main", files: 1, commits: 1)
    }

    /// The same when the agent moves its work to a branch with a better name.
    func testWorkMovedToANewBranchStillCounts() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.git(tree, "switch", "-q", "-c", "fix/better-name")
        check(tree, base: "main", files: 1, commits: 1)
        fixture.git(tree, "switch", "-q", "-c", "fix/another", "tako/agent")
        check(tree, base: "main", files: 1, commits: 1)
    }

    /// Fetched without a ref to show for it (a single-branch clone).
    func testStartedFromAFetchThatMovedNoBranch() {
        let other = fixture.folder + "/other"
        fixture.git(fixture.folder, "clone", "-q", root, other)
        fixture.git(other, "config", "user.name", "o")
        fixture.git(other, "config", "user.email", "o@example.invalid")
        fixture.commit(other, "x.txt")
        fixture.commit(other, "y.txt")
        fixture.git(root, "fetch", "-q", other, "main")
        let tree = fixture.worktree("agent", from: "FETCH_HEAD")
        // Nothing here shows that the two commits are still anywhere else, so they are warned about.
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 2)
        XCTAssertEqual(Review.diffStat(at: tree, base: "main")?.files, 0)
        fixture.commit(tree, "mine.txt")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 3)
        XCTAssertEqual(Review.diffStat(at: tree, base: "main")?.files, 1)
    }

    /// Started from a remote branch that was later deleted unmerged: this is the last copy.
    func testWorkWhoseRemoteBranchIsGoneIsAtRisk() {
        fixture.addOrigin()
        fixture.git(root, "checkout", "-q", "-b", "feat/x")
        fixture.commit(root, "feature.txt")
        fixture.git(root, "push", "-q", "origin", "feat/x")
        fixture.git(root, "checkout", "-q", "main")
        fixture.git(root, "branch", "-q", "-D", "feat/x")
        let tree = fixture.worktree("agent", from: "origin/feat/x")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main"), nothing)
        fixture.git(root, "push", "-q", "origin", "--delete", "feat/x")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
    }

    /// Reopening costs no extra git: where a branch began is read from git's own log file.
    func testReopenedWorktreeAsksGitNoMore() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        func calls() -> [String] {
            var asked: [String] = []
            _ = WorkAtRisk.evaluate(at: tree, base: "main", git: { asked.append($0.count > 2 ? $0[2] : ""); return runGit($0) })
            return asked
        }
        let before = calls()
        fixture.git(root, "worktree", "remove", tree)
        fixture.git(root, "worktree", "add", "-q", tree, "tako/agent")
        XCTAssertEqual(calls(), before)
    }

    func testPushedWorkIsSafeButStillShowsInTheDiff() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        // No upstream is set, so only the remote's copy says it was pushed.
        fixture.git(tree, "push", "-q", "origin", "HEAD:refs/heads/some/name")
        check(tree, base: "main", files: 1, commits: 1, atRisk: 0)
        fixture.commit(tree, "later.txt")
        check(tree, base: "main", files: 2, commits: 2, atRisk: 1)
    }

    /// Joining two pushed branches makes a commit no remote has.
    func testAMergeMadeHereIsAtRisk() {
        fixture.addOrigin()
        fixture.git(root, "checkout", "-q", "-b", "feat/b")
        fixture.commit(root, "b.txt")
        fixture.git(root, "push", "-q", "origin", "feat/b")
        fixture.git(root, "checkout", "-q", "main")
        fixture.commit(root, "c.txt")
        fixture.git(root, "push", "-q", "origin", "main")
        let tree = fixture.worktree("agent")
        fixture.git(tree, "merge", "-q", "--no-ff", "-m", "join", "origin/feat/b")
        XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main")?.unmerged, 1)
    }

    func testMergingMainInAddsNothingOfItsOwn() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.originMovesAhead(3)
        fixture.git(tree, "merge", "-q", "-m", "catch up", "origin/main")
        XCTAssertEqual(Review.diffStat(at: tree, base: "main")?.files, 1)
    }

    /// Git failing must never read as "nothing at risk".
    func testAFailedGitCommandIsNotSafe() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        for broken in ["status", "for-each-ref", "rev-list"] {
            XCTAssertNil(WorkAtRisk.evaluate(at: tree, base: "main", git: { $0.contains(broken) ? nil : runGit($0) }), broken)
        }
        for broken in ["cherry", "merge-tree", "merge-base"] {
            XCTAssertEqual(WorkAtRisk.evaluate(at: tree, base: "main", git: { $0.contains(broken) ? nil : runGit($0) })?.unmerged, 1, broken)
        }
    }

    func testAgentDiffListsOnlyTheAgentsCommits() {
        fixture.addOrigin()
        fixture.originMovesAhead(3)
        let tree = fixture.worktree("agent", from: "origin/main")
        fixture.commit(tree, "mine.txt")
        let report = AgentChanges.report(at: tree, base: "main", uncommitted: false, patch: false, paths: [])
        XCTAssertTrue(report.contains("add mine.txt"), report)
        XCTAssertFalse(report.contains("upstream-"), report)
        XCTAssertTrue(report.contains("1 file, +1 −0"), report)
    }

    /// Branch names on both sides of "main" in git's sorted answer: none may get lost from it.
    func testBranchNamesOnEitherSideOfTheBase() {
        for name in ["aaa", "zzz"] {
            let tree = fixture.worktree(name, branch: name)
            fixture.commit(tree, name + ".txt")
            // Another branch holding the same commit must not make it look landed.
            fixture.git(root, "branch", name + "-copy", name)
            check(tree, base: "main", files: 1, commits: 1)
        }
    }

    func testStatusParsing() {
        let hash = String(repeating: "a", count: 40)
        let text = ["# branch.oid \(hash)", "# branch.head feat/x", "1 .M N... 100644 100644 100644 \(hash) \(hash) a b.txt",
                    "2 R. N... 100644 100644 100644 \(hash) \(hash) R100 new name.txt", "1 old name.txt",
                    "u UU N... 100644 100644 100644 100644 \(hash) \(hash) \(hash) both.txt", "? é \"q\".txt", ""].joined(separator: "\0")
        let status = WorkspaceStatus.parse(text)
        XCTAssertEqual(status.head, hash)
        XCTAssertEqual(status.branch, "feat/x")
        XCTAssertEqual(status.changed, ["a b.txt", "new name.txt", "both.txt"])
        XCTAssertEqual(status.untracked, ["é \"q\".txt"])
        let empty = WorkspaceStatus.parse("# branch.oid (initial)\0# branch.head (detached)\0")
        XCTAssertNil(empty.head)
        XCTAssertNil(empty.branch)
        XCTAssertEqual(empty.uncommitted, 0)
    }
}
