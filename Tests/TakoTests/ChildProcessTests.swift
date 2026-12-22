import Foundation
import XCTest
@testable import Tako

final class ChildProcessTests: XCTestCase {
    private func child(_ path: String, _ arguments: String...) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        return process
    }

    private func shell(_ script: String) -> Process { child("/bin/sh", "-c", script) }

    private func seconds(_ body: () throws -> Void) rethrows -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        try body()
        return ProcessInfo.processInfo.systemUptime - start
    }

    /// `waitUntilExit` cost about 72 ms a call here, on top of the child's own time.
    @MainActor
    func testWaitingOnTheMainThreadAddsNoDelay() throws {
        let times = try (0..<20).map { _ in
            try seconds { XCTAssertTrue(try ChildProcess.run(child("/usr/bin/true")).succeeded) }
        }.sorted()
        print("Executed /usr/bin/true 20 times on main: median \(Int(times[10] * 1000)) ms, slowest \(Int(times[19] * 1000)) ms")
        XCTAssertLessThan(times[10], 0.04)
    }

    func testReportsExitCodeOutputAndErrors() throws {
        let result = try ChildProcess.run(shell("printf out; printf err >&2; exit 3"), capturesErrors: true)
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(String(decoding: result.output, as: UTF8.self), "out")
        XCTAssertEqual(String(decoding: result.errors, as: UTF8.self), "err")
    }

    func testWritingMoreThanAllowedStopsIt() throws {
        let took = try seconds {
            let result = try ChildProcess.run(shell("exec cat /dev/zero"), timeout: 60, limit: 1_000_000)
            XCTAssertTrue(result.wroteTooMuch)
            XCTAssertFalse(result.succeeded || result.timedOut)
            XCTAssertLessThan(result.output.count, 1_100_000)
        }
        XCTAssertLessThan(took, 10)
        XCTAssertFalse(try ChildProcess.run(shell("printf 12345"), limit: 4).succeeded, "also when it ended by itself")
        XCTAssertTrue(try ChildProcess.run(shell("printf 1234"), limit: 4).succeeded)
    }

    func testEndedByASignalIsNotSuccess() throws {
        let result = try ChildProcess.run(shell("kill -9 $$"))
        XCTAssertNil(result.exitCode)
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(result.timedOut)
    }

    func testMissingProgramThrows() {
        XCTAssertThrowsError(try ChildProcess.run(child("/nonexistent/program")))
    }

    /// Far more than a pipe holds on all three streams at once: input is still being written
    /// while both outputs fill up.
    func testFullPipesDontDeadlock() throws {
        let input = Data(repeating: 0x61, count: 3_000_000)
        let result = try ChildProcess.run(shell("tee /dev/stderr"), input: input, capturesErrors: true, timeout: 30)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.output, input)
        XCTAssertEqual(result.errors, input)
    }

    func testAChildThatIgnoresItsInputIsFine() throws {
        let result = try ChildProcess.run(child("/usr/bin/true"), input: Data(repeating: 0x61, count: 1_000_000), timeout: 10)
        XCTAssertTrue(result.succeeded)
    }

    func testTimeoutStopsTheChildAndWhatItStarted() throws {
        let marker = NSTemporaryDirectory() + "child-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: marker) }
        // The background sleep holds the output open after the shell is gone.
        let took = try seconds {
            let result = try ChildProcess.run(shell("sleep 60 & echo $! > '\(marker)'; wait"), timeout: 0.5)
            XCTAssertTrue(result.timedOut)
            XCTAssertFalse(result.succeeded)
        }
        XCTAssertLessThan(took, 5)
        let sleeper = try XCTUnwrap(pid_t(String(contentsOfFile: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let gone = expectation(for: NSPredicate { _, _ in kill(sleeper, 0) != 0 }, evaluatedWith: nil)
        wait(for: [gone], timeout: 5)
    }

    func testAChildThatIgnoresTheFirstSignalIsKilled() throws {
        let took = try seconds {
            let result = try ChildProcess.run(shell("trap '' TERM; while :; do sleep 0.2; done"), timeout: 0.3)
            XCTAssertTrue(result.timedOut)
            XCTAssertNil(result.exitCode)
        }
        XCTAssertLessThan(took, 6)
    }

    func testAProcessLeftBehindDoesNotHoldTheCall() throws {
        var result: ChildProcess.Result?
        let took = try seconds { result = try ChildProcess.run(shell("sleep 20 & echo done"), timeout: 15) }
        XCTAssertLessThan(took, 5)
        XCTAssertEqual(result?.succeeded, true)
        XCTAssertEqual(result.map { String(decoding: $0.output, as: UTF8.self) }, "done\n")
    }

    /// A shell forked at the wrong moment keeps a copy of the pipe that tells of the exit.
    func testTheExitIsSeenWhileAnotherProcessHoldsThePipe() throws {
        let exit = try ChildProcess.Exit()
        let held = dup(exit.writeEnd)
        defer { close(held) }
        var watched = pollfd(fd: exit.descriptor, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&watched, 1, 0), 0)
        exit.ended(with: 0)
        XCTAssertEqual(poll(&watched, 1, 1000), 1)
        XCTAssertEqual(exit.code, 0)
    }

    // MARK: - Callers

    func testAStatusLineCommandGetsItsInputAndMayFail() {
        let input = Data("{\"a\": 1}".utf8)
        XCTAssertEqual(StatusLineRunner.runCommand(executable: "/bin/sh", arguments: ["-c", "cat; exit 1"], input: input), input)
        XCTAssertEqual(StatusLineRunner.runCommand(executable: "/nonexistent", arguments: [], input: input), Data())
    }

    /// merge-tree answers "conflicts" with exit code 1, which is not a failure.
    func testOverlapsTellConflictsFromFailures() throws {
        let fixture = try GitFixture()
        let one = fixture.worktree("one"), two = fixture.worktree("two")
        fixture.commit(one, "a.txt", "one\n")
        fixture.commit(two, "b.txt")
        XCTAssertEqual(Overlaps.conflicts("tako/one", "tako/two", at: fixture.root, environment: [:]), [])
        fixture.commit(two, "a.txt", "two\n")
        XCTAssertEqual(Overlaps.conflicts("tako/one", "tako/two", at: fixture.root, environment: [:]), ["a.txt"])
        XCTAssertNil(Overlaps.conflicts("tako/one", "gone", at: fixture.root, environment: [:]))
    }

    // MARK: - Which git

    func testGitIsResolvedOnceAndAgainWhenItGoes() throws {
        let folder = NSTemporaryDirectory() + "git-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        func install(_ name: String) {
            XCTAssertTrue(FileManager.default.createFile(atPath: folder + "/" + name, contents: Data(), attributes: [.posixPermissions: 0o755]))
        }
        var looks = 0
        let resolver = GitBinary.Resolver { looks += 1; return [folder + "/a", folder + "/b"] }
        XCTAssertNil(resolver.path, "no developer tools yet")
        install("a")
        install("b")
        XCTAssertEqual(resolver.path, folder + "/a", "tools installed since are found")
        XCTAssertEqual(resolver.path, folder + "/a")
        XCTAssertEqual(looks, 2)
        try FileManager.default.removeItem(atPath: folder + "/a")
        XCTAssertEqual(resolver.path, folder + "/b", "Xcode moved")
    }

    func testGitIsLookedForWhereAppleWould() {
        XCTAssertEqual(GitBinary.gits(developerDir: "/X.app", chosen: "/chosen").prefix(3),
                       ["/X.app/usr/bin/git", "/X.app/Contents/Developer/usr/bin/git", "/chosen/usr/bin/git"])
        XCTAssertEqual(GitBinary.gits(developerDir: nil, chosen: nil),
                       ["/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git"])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: GitBinary.path))
    }
}
