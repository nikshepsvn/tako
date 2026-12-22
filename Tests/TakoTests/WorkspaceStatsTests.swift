import Foundation
import XCTest
@testable import Tako

/// The poll's reading: no git while nothing changed, and never a stale answer when something did.
final class WorkspaceStatsTests: XCTestCase {
    private var fixture: GitFixture!
    private var now: TimeInterval = 0
    private var calls: [String] = []
    private var root: String { fixture.root }

    override func setUpWithError() throws {
        fixture = try GitFixture()
        now = 0
        calls = []
    }

    override func tearDown() { fixture = nil }

    private func stats(_ watcher: WorkspaceWatching = WorkspaceWatcher()) -> WorkspaceStats {
        WorkspaceStats(git: { [unowned self] in
            self.calls.append($0.count > 2 ? $0[2] : "")
            return runGit($0)
        }, clock: { [unowned self] in self.now }, watcher: watcher)
    }

    private func target(_ path: String) -> WorkspaceStats.Target { .init(path: path, base: "main", isWorktree: true) }

    /// Settles (making the fixture leaves events of its own), then forgets the calls so far.
    private func settle(_ stats: WorkspaceStats, _ target: WorkspaceStats.Target) {
        var quiet = 0
        for _ in 0..<100 where quiet < 3 {
            let before = calls.count
            _ = stats.reading(target)
            quiet = calls.count == before ? quiet + 1 : 0
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(quiet, 3, "never settled: \(calls.suffix(10))")
        calls = []
    }

    /// The reading once it differs from `old`: file events take a moment to arrive.
    private func next(_ stats: WorkspaceStats, _ target: WorkspaceStats.Target, after old: WorkspaceStats.Reading) -> WorkspaceStats.Reading {
        for _ in 0..<100 {
            let reading = stats.reading(target)
            if reading != old { return reading }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return old
    }

    func testAnIdleWorktreeRunsNoGit() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        fixture.commit(tree, "mine.txt")
        fixture.write(tree, "new.txt", "one\n")
        let first = stats.reading(target)
        print("Executed \(calls.count) git commands on the first reading (\(calls.joined(separator: ", ")))")
        XCTAssertLessThanOrEqual(calls.count, 8)
        settle(stats, target)
        for tick in 1...20 {
            now = TimeInterval(tick * 10)
            XCTAssertEqual(stats.reading(target), first)
        }
        XCTAssertEqual(calls, [])
        XCTAssertEqual(first, .init(diff: DiffStat(added: 2, removed: 0, files: 2), uncommitted: 1, risk: WorkAtRisk(uncommitted: 1, unmerged: 1)))
    }

    func testEverythingIsReadAgainNowAndThen() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        settle(stats, target)
        now = WorkspaceStats.fullInterval - 1
        _ = stats.reading(target)
        XCTAssertEqual(calls, [])
        now = WorkspaceStats.fullInterval + 1
        _ = stats.reading(target)
        XCTAssertTrue(calls.contains("status") && calls.contains("for-each-ref"), "\(calls)")
    }

    func testEditsAreNoticed() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        settle(stats, target)
        var last = stats.reading(target)
        fixture.write(tree, "a.txt", "one\ntwo\n")
        last = next(stats, target, after: last)
        XCTAssertEqual(last.diff, DiffStat(added: 2, removed: 1, files: 1))
        // The file already shows as changed: git status answers the same as before.
        fixture.write(tree, "a.txt", "one\ntwo\nthree\n")
        last = next(stats, target, after: last)
        XCTAssertEqual(last.diff, DiffStat(added: 3, removed: 1, files: 1))
        fixture.write(tree, "deep/er/new.txt", "x\n")
        last = next(stats, target, after: last)
        XCTAssertEqual(last.diff, DiffStat(added: 4, removed: 1, files: 2))
        XCTAssertEqual(last.risk, WorkAtRisk(uncommitted: 2, unmerged: 0))
        XCTAssertFalse(calls.contains("for-each-ref"), "an edit moves no branch: \(calls)")
        fixture.git(tree, "checkout", "-q", "--", "a.txt")
        XCTAssertNoThrow(try FileManager.default.removeItem(atPath: tree + "/deep"))
        for _ in 0..<100 where last.diff?.isEmpty == false { last = next(stats, target, after: last) }
        XCTAssertEqual(last.diff?.isEmpty, true)
    }

    /// These are seen without the file events at all.
    func testCommitsBranchesAndBaseUpdatesAreNoticedAtOnce() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 0)
        fixture.commit(tree, "mine.txt")
        XCTAssertEqual(stats.reading(target).risk, WorkAtRisk(uncommitted: 0, unmerged: 1))
        XCTAssertEqual(stats.reading(target).diff?.files, 1)

        // The base takes it in.
        fixture.git(root, "merge", "-q", "--no-ff", "-m", "merge", "tako/agent")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 0)
        XCTAssertEqual(stats.reading(target).diff?.files, 0)

        // A new commit, pushed.
        fixture.commit(tree, "more.txt")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 1)
        fixture.git(tree, "push", "-q", "origin", "HEAD:refs/heads/deep/er/name")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 0)

        // Another branch.
        fixture.git(tree, "switch", "-q", "-c", "elsewhere", "main~1")
        XCTAssertEqual(stats.reading(target).diff?.files, 0)
        fixture.git(tree, "switch", "-q", "tako/agent")
        XCTAssertEqual(stats.reading(target).diff?.files, 1)

        // Branches packed into one file, and moved from there.
        fixture.git(root, "pack-refs", "--all")
        XCTAssertEqual(stats.reading(target).diff?.files, 1)
        fixture.git(root, "merge", "-q", "--no-ff", "-m", "merge more", "tako/agent")
        XCTAssertEqual(stats.reading(target).diff?.files, 0)
    }

    func testFreshLooksEvenWhenNothingSeemsToHaveChanged() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        _ = stats.reading(target)
        fixture.write(tree, "new.txt", "x\n")
        XCTAssertEqual(stats.reading(target).diff?.files, 0, "the watcher here is blind")
        XCTAssertEqual(stats.reading(target, fresh: true).diff?.files, 1)
    }

    func testAnUnwatchableFolderIsReadEveryTime() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(BrokenWatcher())
        _ = stats.reading(target)
        calls = []
        fixture.write(tree, "new.txt", "x\n")
        XCTAssertEqual(stats.reading(target).diff?.files, 1)
        XCTAssertEqual(calls, ["status"], "a new file needs no diff from git")
    }

    func testFailuresAreNeitherShownNorRemembered() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        var broken = true
        let stats = WorkspaceStats(git: { broken && $0.contains("diff") ? nil : runGit($0) }, clock: { 0 }, watcher: StillWatcher())
        XCTAssertNil(stats.reading(target(tree)).diff)
        broken = false
        XCTAssertEqual(stats.reading(target(tree)).diff?.files, 1)
    }

    func testAPlainFolderRunsNoGitAndAMissingOneSaysSo() throws {
        let plain = fixture.folder + "/plain", stats = stats()
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        XCTAssertEqual(stats.reading(.init(path: plain, base: nil, isWorktree: false)), .init())
        XCTAssertEqual(calls, [])
        XCTAssertFalse(stats.reading(target(plain + "-gone")).folderExists)
    }

    func testAWorktreeMadeAgainInTheSamePlace() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        fixture.commit(tree, "mine.txt")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 1)
        fixture.git(root, "worktree", "remove", tree)
        XCTAssertFalse(stats.reading(target).folderExists)
        fixture.git(root, "worktree", "add", "-q", "-b", "second", tree)
        XCTAssertEqual(stats.reading(target).risk, WorkAtRisk(uncommitted: 0, unmerged: 0))
    }

    func testWhichFileEventsMatter() {
        for path in ["/r/src/", "/r/", "/r", "/", "/r/.github/", "/r/.git/modules/lib/", "/r/.claude/"] {
            XCTAssertTrue(WorkspaceWatcher.matters(path, root: "/r"), path)
        }
        for path in ["/r/.git/", "/r/.git/objects/ab/", "/r/.git/refs/kuronami/x/", "/r/.claude/worktrees/other/src/"] {
            XCTAssertFalse(WorkspaceWatcher.matters(path, root: "/r"), path)
        }
    }

    /// Never reports a change.
    private final class StillWatcher: WorkspaceWatching {
        func changes(under root: String) -> UInt64? { 0 }
        func stop(_ root: String) {}
    }

    private final class BrokenWatcher: WorkspaceWatching {
        func changes(under root: String) -> UInt64? { nil }
        func stop(_ root: String) {}
    }
}
