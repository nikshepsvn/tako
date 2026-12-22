import Foundation
import XCTest
@testable import Tako

/// What a box holds that exists nowhere else. The box's own script runs here on real repositories:
/// what it misses, Delete throws away without a word.
final class BoxWorkTests: XCTestCase {
    private var home: String!
    private var repo: String { home + "/work/web" }

    override func setUp() {
        super.setUp()
        home = NSTemporaryDirectory() + "box-work-" + UUID().uuidString
        run("""
            mkdir -p "$HOME/work" && git init -q --bare -b main "$HOME/origin.git" && git clone -q "$HOME/origin.git" "$HOME/work/web"
            cd "$HOME/work/web" && git checkout -q -b main && echo a > a && git add a && git commit -q -m a && git push -q -u origin main
            printf '.tako/\\n.claude/worktrees/\\n' >> .git/info/exclude
            """)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: home)
        super.tearDown()
    }

    @discardableResult
    private func run(_ script: String, shell: String = "/bin/sh", file: StaticString = #filePath, line: UInt = #line) -> String {
        try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: shell)
        task.arguments = ["-c", script]
        task.environment = ["PATH": home + "/bin:/usr/bin:/bin", "HOME": home, "TAKO_PROC_DIR": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
                            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"]
        // Without input: in a terminal, rm asks before it removes git's read-only files.
        guard let result = try? ChildProcess.run(task, timeout: 20) else { XCTFail("couldn't start \(shell)", file: file, line: line); return "" }
        XCTAssertFalse(result.timedOut, "\(shell) hangs in: \(script.prefix(300))", file: file, line: line)
        return String(decoding: result.output, as: UTF8.self)
    }

    /// One look at the box, by both shells it may have: dash on Linux, bash on some images.
    private func look(file: StaticString = #filePath, line: UInt = #line) throws -> BoxWork {
        let looks = ["/bin/sh", "/bin/dash"].map { shell in
            BoxSnapshot(run(BoxSnapshot.script(work: true), shell: shell))?.work(at: Date(timeIntervalSince1970: 0))
        }
        XCTAssertEqual(looks[0], looks[1], file: file, line: line)
        return try XCTUnwrap(looks[0], file: file, line: line)
    }

    private func numbers(_ work: BoxWork) -> [Int?] { [work.unpushed, work.changed, work.stashes] }
    private func loss(_ work: BoxWork) -> BoxLoss { BoxLoss(BoxRecord(boxID: "bx_a", work: work)) }

    func testACleanCloneAndWorktreeHoldNothing() throws {
        run("cd \"$HOME/work/web\" && git worktree add -q -b tako/w .tako/worktrees/w")
        let work = try look()
        XCTAssertTrue(work.isEmpty, work.summary)
        XCTAssertFalse(loss(work).isSerious)
    }

    func testAStashIsWork() throws {
        run("cd \"$HOME/work/web\" && echo b >> a && git stash -q")
        let work = try look()
        XCTAssertEqual(numbers(work), [0, 0, 1])
        XCTAssertEqual(work.summary, "1 stash")
        XCTAssertTrue(loss(work).isSerious)
    }

    func testACommitOnNoBranchInAWorktreeIsWork() throws {
        run("cd \"$HOME/work/web\" && git worktree add -q --detach \"$HOME/elsewhere\" && cd \"$HOME/elsewhere\" && git commit -q --allow-empty -m b")
        let work = try look()
        XCTAssertEqual(numbers(work), [1, 0, 0])
        XCTAssertTrue(loss(work).isSerious)
    }

    /// Two worktrees and a branch on the same commits, a stash, and a new file.
    func testEverythingIsCountedOnce() throws {
        run("""
            cd "$HOME/work/web" && echo b >> a && git stash -q && git worktree add -q --detach .tako/worktrees/one
            (cd .tako/worktrees/one && git commit -q --allow-empty -m b && git commit -q --allow-empty -m c)
            git worktree add -q -b same .claude/worktrees/two "$(git -C .tako/worktrees/one rev-parse HEAD)" && echo n > .claude/worktrees/two/new
            """)
        let work = try look()
        XCTAssertEqual(numbers(work), [2, 1, 1])
        XCTAssertEqual(work.summary, "2 unpushed commits, 1 changed file and 1 stash")
        XCTAssertNotEqual(work.isUnread, true)
    }

    /// Whatever breaks, it is said that Tako couldn't look, and what it could read still counts.
    func testWhatGitCannotReadIsNeverNothing() throws {
        let add = "cd \"$HOME/work/web\" && git worktree add -q -b tako/w .tako/worktrees/w && "
        for damage in [add + "rm -f .tako/worktrees/w/.git", add + "echo junk > .tako/worktrees/w/.git", add + "echo junk > .git/worktrees/w/HEAD",
                       add + "rm -rf .git/worktrees/w", add + "echo junk > .git/worktrees/w/index",
                       "echo junk > \"$HOME/work/web/.git/HEAD\"", "rm -rf \"$HOME/work/web/.git\"",
                       "mkdir \"$HOME/work/notes\" && echo n > \"$HOME/work/notes/n\""] {
            tearDown()
            setUp()
            // A repository around it all must not answer for a broken one.
            run("git init -q \"$HOME\" && " + damage)
            let work = try look()
            XCTAssertEqual(work.isUnread, true, damage)
            XCTAssertFalse(work.isEmpty, damage)
            XCTAssertEqual(loss(work), .unknown, damage)
            XCTAssertTrue(loss(work).isSerious && loss(work).sentence(now: Date()).contains("couldn't look"), damage)
        }
        run("cd \"$HOME/work/web\" && git commit -q --allow-empty -m b")
        let work = try look()
        XCTAssertEqual(work.summary, "1 unpushed commit and work Tako can't read")
        XCTAssertTrue(loss(work).sentence(now: Date()).contains("It has 1 unpushed commit that") && loss(work).sentence(now: Date()).contains("couldn't look"))
    }

    /// A pipe where git expects a file makes it wait for ever, and a box runs whatever it likes. Linux has
    /// `timeout`; here a stand-in ends git after a second.
    func testAGitThatHangsIsEndedAndNotTakenForNothing() throws {
        run("""
            mkdir "$HOME/bin" && printf '%s\\n' '#!/usr/bin/perl' 'splice @ARGV, 0, 3; alarm 1; exec @ARGV;' > "$HOME/bin/timeout" && chmod +x "$HOME/bin/timeout"
            cd "$HOME/work/web" && git worktree add -q -b tako/w .tako/worktrees/w && rm -f .git/worktrees/w/index && mkfifo .git/worktrees/w/index
            """)
        let one = try look()
        XCTAssertEqual(loss(one), .unknown)
        run("cd \"$HOME/work/web\" && rm -f .git/HEAD && mkfifo .git/HEAD")
        let all = try look()
        XCTAssertEqual(loss(all), .unknown)
    }

    /// Agents delete worktree folders by hand all the time: the files are gone, the commits are not.
    func testADeletedWorktreeStillHoldsItsCommits() throws {
        run("""
            cd "$HOME/work/web" && git worktree add -q --detach .tako/worktrees/w && (cd .tako/worktrees/w && git commit -q --allow-empty -m b)
            rm -rf .tako/worktrees/w
            """)
        XCTAssertEqual(numbers(try look()), [1, 0, 0])
    }

    func testRecordsFromBeforeStashesWereCountedLoad() throws {
        let work = try JSONDecoder().decode(BoxWork.self, from: Data(#"{"unpushed":2,"changed":0,"checkedAt":0}"#.utf8))
        XCTAssertEqual(work.summary, "2 unpushed commits")
    }
}
