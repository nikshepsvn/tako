import Foundation
import XCTest
@testable import Tako

/// Commit, push, pull request and merge: what they say is what happened.
final class FinishActionsTests: XCTestCase {
    private var fixture: GitFixture!
    private var root: String { fixture.root }

    override func setUpWithError() throws { fixture = try GitFixture() }
    override func tearDown() { fixture = nil }

    private func failure(_ result: Result<String, ReviewError>, file: StaticString = #filePath, line: UInt = #line) -> String {
        switch result {
        case .success(let text):
            XCTFail("succeeded: \(text)", file: file, line: line)
            return ""
        case .failure(let error): return error.description
        }
    }

    // MARK: - Merge

    func testMergeOfUncommittedWorkSaysSo() {
        let tree = fixture.worktree("agent")
        fixture.write(tree, "new.txt", "x\n")
        let before = fixture.git(root, "rev-parse", "main")
        let said = failure(Review.merge(branch: "tako/agent", into: "main", mainRoot: root, worktree: tree))
        XCTAssertEqual(said, "Nothing to merge: tako/agent has no commits that main doesn't have. 1 file isn't committed: commit it first")
        XCTAssertEqual(fixture.git(root, "rev-parse", "main"), before)
    }

    func testMergeWithNoNewCommitsSaysSo() {
        let tree = fixture.worktree("agent")
        XCTAssertEqual(failure(Review.merge(branch: "tako/agent", into: "main", mainRoot: root, worktree: tree)),
                       "Nothing to merge: tako/agent has no commits that main doesn't have")
        fixture.commit(tree, "mine.txt")
        XCTAssertNoThrow(try Review.merge(branch: "tako/agent", into: "main", mainRoot: root, worktree: tree).get())
        XCTAssertTrue(failure(Review.merge(branch: "tako/agent", into: "main", mainRoot: root)).hasPrefix("Nothing to merge"), "the second time")
    }

    func testMergeLandsAndNamesWhatItLeftOut() throws {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.write(tree, "one.txt", "x\n")
        fixture.write(tree, "two.txt", "x\n")
        XCTAssertEqual(try Review.merge(branch: "tako/agent", into: "main", mainRoot: root, worktree: tree).get(),
                       "merged tako/agent into main. 2 files aren't committed, so they weren't merged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/mine.txt"))
    }

    func testMergeConflictNamesTheFilesAndPutsTheCheckoutBack() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "a.txt", "theirs\n")
        fixture.commit(root, "a.txt", "ours\n")
        let before = fixture.git(root, "rev-parse", "main")
        let said = failure(Review.merge(branch: "tako/agent", into: "main", mainRoot: root, worktree: tree))
        XCTAssertTrue(said.contains("conflict in a.txt"), said)
        XCTAssertFalse(said.contains("still in the middle"), said)
        XCTAssertEqual(fixture.git(root, "rev-parse", "main"), before)
        XCTAssertEqual(fixture.git(root, "status", "--porcelain"), "")
    }

    // MARK: - Commit and push

    func testCommitWithNothingToCommitGivesGitsReason() {
        XCTAssertTrue(failure(Review.commit(at: root, message: "x")).contains("nothing to commit"))
    }

    func testPushSaysWhatItPushed() throws {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.write(tree, "later.txt", "x\n")
        XCTAssertEqual(try Review.push(at: tree).get(), "pushed tako/agent. 1 file isn't committed, so it wasn't pushed")
        try FileManager.default.removeItem(atPath: tree + "/later.txt")
        XCTAssertEqual(try Review.push(at: tree).get(), "tako/agent was already pushed")
    }

    func testRejectedPushGivesGitsReason() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        XCTAssertNoThrow(try Review.push(at: tree).get())
        fixture.git(tree, "commit", "-q", "--amend", "-m", "rewritten")
        let said = failure(Review.push(at: tree))
        XCTAssertTrue(said.contains("non-fast-forward"), said)
        XCTAssertFalse(said.contains("hint:"), said)
    }

    func testPushWithoutARemoteGivesGitsReason() {
        XCTAssertEqual(failure(Review.push(at: root)), "Couldn't push main: fatal: 'origin' does not appear to be a git repository\n"
            + "fatal: Could not read from remote repository.")
    }

    func testReasonsAreShortAndHoldNoCredentials() {
        let text = "Counting 1%\rCounting 100%\r\nhint: try again\n\nfatal: unable to access 'https://me:s3cret@example.invalid/a.git/': no\n"
        XCTAssertEqual(GitResult.lastLines(text), "Counting 100%\nfatal: unable to access 'https://example.invalid/a.git/': no")
        XCTAssertEqual(GitResult.lastLines("1\n2\n3\n4\n5\n6"), "3\n4\n5\n6")
        XCTAssertNil(GitResult.lastLines("\n \n"))
        XCTAssertEqual(GitResult.lastLines("fatal: Unable to create 'index.lock'\n\nAnother\nprocess\nmay\nhave\ncrashed"),
                       "fatal: Unable to create 'index.lock'\nmay\nhave\ncrashed", "the reason comes before the help")
        XCTAssertEqual(GitResult.lastLines("To ../o.git\nTo get started with GitHub CLI, please run:  gh auth login"),
                       "To get started with GitHub CLI, please run:  gh auth login")
    }

    // MARK: - Pull request

    /// A stand-in for gh that writes down how it was called.
    private func fakeGH(_ script: String) throws -> String {
        let gh = fixture.folder + "/gh"
        try "#!/bin/sh\n\(script)\n".write(toFile: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        return gh
    }

    func testPullRequestRunsGHInTheWorktree() throws {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.write(tree, "later.txt", "x\n")
        let log = fixture.folder + "/gh.log"
        let gh = try fakeGH("""
        { pwd -P; echo "GIT_DIR=${GIT_DIR-unset}"; git rev-parse --abbrev-ref HEAD; git config core.hooksPath; printf '%s\\n' "$@"; } > '\(log)' 2>&1
        echo "Creating pull request" >&2
        echo https://example.invalid/pull/7
        """)
        XCTAssertEqual(try Review.openPullRequest(at: tree, base: "main", title: "A title", body: "Body", gh: gh).get(),
                       "https://example.invalid/pull/7. 1 file isn't committed, so it wasn't included")
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init),
                       [tree, "GIT_DIR=unset", "tako/agent", "/dev/null",
                        "pr", "create", "--title", "A title", "--body", "Body", "--head", "tako/agent", "--base", "main"])
        XCTAssertEqual(fixture.git(root, "rev-parse", "origin/tako/agent"), fixture.git(tree, "rev-parse", "HEAD"), "it was pushed first")
    }

    func testPullRequestFailureGivesGHsReason() throws {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        let gh = try fakeGH("echo 'a pull request for branch \"tako/agent\" already exists:' >&2; echo https://example.invalid/pull/3 >&2; exit 1")
        let said = failure(Review.openPullRequest(at: tree, base: "main", title: "t", gh: gh))
        XCTAssertTrue(said.contains("was pushed, but gh couldn't open the pull request"), said)
        XCTAssertTrue(said.contains("already exists") && said.contains("pull/3"), said)
    }

    func testAnEmptyPullRequestIsRefusedBeforeAnythingIsPushed() throws {
        fixture.addOrigin()
        let tree = fixture.worktree("agent")
        fixture.write(tree, "new.txt", "x\n")
        let said = failure(Review.openPullRequest(at: tree, base: "main", title: "t", gh: try fakeGH("exit 0")))
        XCTAssertTrue(said.hasPrefix("No pull request to open: tako/agent has no commits that main doesn't have. 1 file isn't committed"), said)
        XCTAssertNil(runGit(["-C", root, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/tako/agent"]))
    }

    func testPullRequestIsDescribedFromCommittedWorkOnly() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        fixture.write(tree, "a.txt", "not committed\n")
        let patch = Review.committedPatch(at: tree, base: "main")
        XCTAssertTrue(patch.contains("mine.txt"))
        XCTAssertFalse(patch.contains("not committed"))
    }

    func testGHIsFoundOnTheLoginPath() {
        XCTAssertEqual(Review.findGH(loginPATH: { "/usr/bin:/custom/bin" }, isExecutable: { $0 == "/custom/bin/gh" }), "/custom/bin/gh")
        XCTAssertEqual(Review.findGH(loginPATH: { XCTFail("asked the shell for nothing"); return nil },
                                     isExecutable: { $0 == "/opt/homebrew/bin/gh" }), "/opt/homebrew/bin/gh")
        XCTAssertNil(Review.findGH(loginPATH: { nil }, isExecutable: { _ in false }))
    }

    // MARK: - Archive

    /// The branch is what keeps the work, and here there is none.
    func testArchiveRefusesWorkThatIsOnNoBranch() {
        let tree = fixture.worktree("agent")
        fixture.git(tree, "checkout", "-q", "--detach")
        fixture.commit(tree, "mine.txt")
        XCTAssertTrue(failure(Review.archive(worktree: tree, mainRoot: root)).contains("isn't on a branch"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree + "/mine.txt"))
        fixture.git(tree, "branch", "kept")
        XCTAssertNoThrow(try Review.archive(worktree: tree, mainRoot: root).get())
    }

    // MARK: - Changes tab

    func testNewFilesAreNamedFromTheRootWhateverTheirName() {
        fixture.write(root, "sub/é \"q\".txt", "x\n")
        let files = Review.fileDiffs(at: root + "/sub", base: nil)
        XCTAssertEqual(files.map(\.path), ["sub/é \"q\".txt"])
        XCTAssertEqual(files.first?.added, 1)
    }

    // MARK: - Command palette

    /// Rows come from what it is handed; looking them up happens once, elsewhere.
    @MainActor
    func testPaletteListsTheActionsItIsGiven() throws {
        let session = TerminalSession(spec: LaunchSpec(label: "api", kind: .claude, cwd: root), resume: false)
        let store = SessionStore(previewSessions: [session], previewLayout: .focus)
        store.select(session)
        try #"{"actions": [{"name": "Lint", "command": "make lint"}]}"#.write(toFile: root + "/.tako.json", atomically: true, encoding: .utf8)
        func titles(_ actions: [ProjectAction]) -> [String] {
            SwitcherModel.items(query: ">run", store: store, projectActions: actions, quickCreate: { _ in }).map(\.title)
        }
        XCTAssertFalse(titles([]).contains("Run Lint"))
        let place = try XCTUnwrap(store.projectActionsPlace(for: store.selected))
        XCTAssertEqual(titles(SessionStore.projectActions(at: place.path, root: place.root)).first, "Run Lint")
    }
}
