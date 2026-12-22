import AppKit
import XCTest
@testable import Tako

/// Racing, reviewing and committing: nobody's work lands on somebody else's.
@MainActor
final class StartAndReviewTests: XCTestCase {
    private var base = ""

    override func setUpWithError() throws {
        base = NSTemporaryDirectory() + "start-review-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: base)
        super.tearDown()
    }

    // MARK: - Racing

    func testARaceNeedsARepositoryWithACommit() throws {
        XCTAssertTrue(RaceRules.refusal(folder: base)?.detail.contains("isn't a Git repository") == true)
        let repo = try repository(commit: false)
        XCTAssertTrue(RaceRules.refusal(folder: repo)?.detail.contains("no commits yet") == true)
        commit(repo)
        XCTAssertNil(RaceRules.refusal(folder: repo))
    }

    func testARefusedRaceStartsNobodyAndSaysWhy() async {
        let store = SessionStore(previewSessions: [], previewLayout: .focus)
        let started = await withCheckedContinuation { done in
            store.dispatch("fix the tests", kinds: [.claude, .codex], cwd: base, options: nil) { done.resume(returning: $0) }
        }
        XCTAssertFalse(started)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(store.lastError?.headline, "The agents weren't started.")
    }

    /// A cloud racer's folder of its own is on the box: the race starts, and nothing here is merged.
    func testARaceStartsInTheCloudAndIsNotMergedHere() async throws {
        let repo = try repository(commit: true)
        let store = SessionStore(previewSessions: [], previewLayout: .focus)
        var spec = LaunchSpec(label: "fix", kind: .codex, cwd: repo)
        spec.cloud = true
        // The repository has no remote, so the pane only says why no box is used.
        let racer = try await store.launchRacer(spec, select: false, task: "fix it").get()
        XCTAssertTrue(racer.spec.isCloud && racer.spec.hasOwnWorktree)
        XCTAssertFalse(racer.spec.isWorktree)
        racer.apply(.processStarted, source: "test", force: .idle)
        var answer: Result<String, ReviewError>?
        store.pickWinner(racer) { answer = $0 }
        guard case .failure(let error)? = answer else { return XCTFail("nothing to merge on this Mac") }
        XCTAssertTrue(error.description.contains("cloud box"), error.description)
    }

    func testTheComposerOffersEveryAgent() {
        XCTAssertEqual(ComposerAgents().title, "Claude")
        XCTAssertEqual(ComposerAgents(claude: 0, agy: 1).kinds, [.agy])
        XCTAssertEqual(ComposerAgents(claude: 0, agy: 2).title, "2 × Antigravity")
        XCTAssertEqual(ComposerAgents(claude: 1, codex: 1).title, "Claude + Codex")
        XCTAssertEqual(ComposerAgents(claude: 0).title, "No agents")
    }

    // MARK: - Review

    func testReviewIsForTheAgentsOwnChanges() throws {
        let repo = try repository(commit: true), session = UUID().uuidString
        func turn(own: Bool = false, edited: Bool = false, message: Bool = false) -> OwnChanges.Turn {
            .init(ownFolder: own, edited: edited, fromMessage: message, checkpointed: true)
        }
        // Someone else's edit was there before the turn, which changed nothing.
        try "theirs".write(toFile: repo + "/other.txt", atomically: true, encoding: .utf8)
        XCTAssertNotNil(Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "why?"))
        XCTAssertNotNil(Checkpoints.capture(at: repo, session: session, turn: 1, phase: .end, prompt: ""))
        XCTAssertFalse(OwnChanges.happened(in: turn(), at: repo, session: session))
        XCTAssertTrue(OwnChanges.happened(in: turn(own: true), at: repo, session: session))
        XCTAssertTrue(OwnChanges.happened(in: turn(edited: true), at: repo, session: session))
        XCTAssertFalse(OwnChanges.happened(in: turn(message: true), at: repo, session: session))
        // A shell command that writes counts, though no edit tool ran.
        XCTAssertNotNil(Checkpoints.capture(at: repo, session: session, turn: 2, phase: .start, prompt: "write it"))
        try "mine".write(toFile: repo + "/mine.txt", atomically: true, encoding: .utf8)
        XCTAssertNotNil(Checkpoints.capture(at: repo, session: session, turn: 2, phase: .end, prompt: ""))
        XCTAssertTrue(OwnChanges.happened(in: turn(), at: repo, session: session))
    }

    func testAnEmptyDiffLeavesNothingToReview() {
        let session = TerminalSession(spec: LaunchSpec(label: "api", kind: .claude, cwd: "/tmp"), resume: false)
        addTeardownBlock { @MainActor in session.terminate() }
        session.apply(.processStarted, source: "test", force: .idle)
        let some = DiffStat(added: 3, removed: 0, files: 1), none = DiffStat(added: 0, removed: 0, files: 0)
        session.takeDiff(some, changed: true, turnEnded: true)
        XCTAssertTrue(session.readyForReview)
        session.takeDiff(nil, changed: false, turnEnded: true)
        XCTAssertTrue(session.hasUnreviewedWork, "a folder that couldn't be read says nothing")
        session.takeDiff(none, changed: false, turnEnded: false)
        XCTAssertFalse(session.readyForReview)
        session.takeDiff(some, changed: false, turnEnded: true)
        XCTAssertFalse(session.readyForReview, "someone else's change, after the agent's own was committed")
    }

    func testCleanupListsProjectsWithNothingOpen() {
        let record = WorktreeRecord(path: "/a/wt", session: "s", root: "/a", base: "main", created: Date())
        var closed = LaunchSpec(label: "old", kind: .claude, cwd: "/b")
        closed.worktreeName = "old"
        let plain = LaunchSpec(label: "plain", kind: .claude, cwd: "/c")
        XCTAssertEqual(WorktreeScanner.roots(open: ["/z"], ledger: [record], closed: [closed, plain]), ["/a", "/b", "/z"])
    }

    // MARK: - Commit

    func testALateDraftNeverReplacesTypedText() {
        var draft = CommitDraft()
        draft.receive("fix: first")
        XCTAssertEqual(draft.message, "fix: first")
        draft.receive("fix: second")
        XCTAssertEqual(draft.message, "fix: second", "nobody touched the first draft")
        draft.message = "my own words"
        draft.receive("fix: third")
        XCTAssertEqual(draft.message, "my own words")
        XCTAssertEqual(draft.offered, "fix: third")
        draft.useOffered()
        XCTAssertEqual(draft.message, "fix: third")
        XCTAssertNil(draft.offered)
    }

    // MARK: - Edit menu

    func testTheEditMenuHasUndoRedoAndCut() throws {
        let items = MainMenu.editMenu(try XCTUnwrap(NSApp.delegate as? AppDelegate)).items
        func item(_ title: String) -> NSMenuItem? { items.first { $0.title == title } }
        XCTAssertEqual(item("Undo")?.keyEquivalent, "z")
        XCTAssertEqual(item("Redo")?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(item("Cut")?.action, #selector(NSText.cut(_:)))
    }

    // MARK: - Fixtures

    private func repository(commit first: Bool) throws -> String {
        let repo = base + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        XCTAssertNotNil(Git.run(["init", "-q", "-b", "main"], at: repo))
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        if first { commit(repo) }
        return repo
    }

    private func commit(_ repo: String) {
        _ = Git.run(["add", "-A"], at: repo)
        XCTAssertNotNil(Git.run(["commit", "-q", "-m", "first"], at: repo, environment: Git.identity))
    }
}
