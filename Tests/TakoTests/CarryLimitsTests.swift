import Foundation
import XCTest
@testable import Tako

/// Looking for this Mac's unpushed work never holds up an agent's start: too much of it is refused
/// by its size, what is left is read a portion at a time, and all of it ends at a time limit.
@MainActor
final class CarryLimitsTests: XCTestCase {
    private func refusal(_ scene: CarryScene, _ limits: LocalWork.Limits = .init()) -> String? {
        guard case .refused(let why, _) = LocalWork.pack(scene.root, base: "main", limits: limits) else { return nil }
        return why
    }

    /// Takes no room on the disk.
    private func sparse(_ scene: CarryScene, _ name: String, _ bytes: Int) throws {
        let path = scene.root + "/" + name
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: nil))
        XCTAssertEqual(truncate(path, off_t(bytes)), 0)
    }

    private func noise(_ count: Int, seed: UInt64 = 7) -> Data {
        var seed = seed
        return Data((0..<count).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) })
    }

    // MARK: - By size alone

    /// Files nobody may read: only their sizes can have been looked at.
    func testTooManyMegabytesAreRefusedBeforeAFileIsRead() async throws {
        let scene = try CarryScene()
        for index in 0..<6 {
            try sparse(scene, "data\(index)", 4_900_000)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: scene.root + "/data\(index)")
        }
        XCTAssertEqual(refusal(scene), "its changed files are over the 25 MB Tako sends (to have it there, push it, or leave less uncommitted)")
        try await scene.start(scene.plan("one"))
        XCTAssertEqual(scene.notes.filter { $0.contains("can't go to the box: its changed files are over the 25 MB") }.count, 1, "\(scene.notes)")
        XCTAssertEqual(scene.box.calls.count, 1, "nothing was sent")
    }

    func testTooManyFilesAreRefused() throws {
        let scene = try CarryScene()
        for index in 0..<4 { scene.mac.write(scene.root, "new\(index)", "x\n") }
        var limits = LocalWork.Limits()
        limits.count = 4
        XCTAssertNil(refusal(scene, limits))
        limits.count = 3
        XCTAssertEqual(refusal(scene, limits)?.hasPrefix("it has more than the 3 changed files Tako sends (to have it there, push it"), true)
    }

    /// The diff that deletes a file holds the file.
    func testDeletedFilesCount() throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "old.txt", (0..<20_000).map { "\($0)" }.joined(separator: "\n"))
        scene.mac.git(scene.root, "push", "-q", "origin", "main")
        try FileManager.default.removeItem(atPath: scene.root + "/old.txt")
        var limits = LocalWork.Limits()
        limits.total = 50_000
        XCTAssertEqual(refusal(scene, limits)?.hasPrefix("its changed and deleted files are over the 50 KB"), true)
    }

    /// Commits are added up from what git stores of them; nothing is packed to find out.
    func testUnpushedCommitsAreRefusedByWhatTheyTakeInGit() throws {
        let scene = try CarryScene()
        try noise(300_000).write(to: URL(fileURLWithPath: scene.root + "/noise"))
        scene.mac.git(scene.root, "add", "-A")
        scene.mac.git(scene.root, "commit", "-q", "-m", "noise")
        var limits = LocalWork.Limits()
        limits.stored = 200_000
        XCTAssertEqual(refusal(scene, limits)?.hasPrefix("its 1 unpushed commit is 300 KB, over the 25 MB Tako sends (to have it there, push it"), true,
                       refusal(scene, limits) ?? "sent")
        // One file is too much too, whatever it packs to.
        limits = .init()
        limits.total = 100_000
        let even = try CarryScene()
        even.mac.commit(even.root, "even.txt", String(repeating: "x", count: 200_000))
        XCTAssertEqual(refusal(even, limits)?.hasPrefix("an unpushed commit holds even.txt, which is 200 KB, over the 100 KB Tako sends"), true)
    }

    /// Every version of a file lies in `.git` whole until git packs it; what is sent is small.
    func testManyVersionsOfOneFileStillGo() throws {
        let scene = try CarryScene()
        let text = noise(60_000).base64EncodedString()
        for index in 0..<8 { scene.mac.commit(scene.root, "same.txt", text + "\(index)\n") }
        var limits = LocalWork.Limits()
        limits.total = 150_000
        guard case .work(let work) = LocalWork.pack(scene.root, base: "main", limits: limits) else { return XCTFail(refusal(scene, limits) ?? "nothing") }
        XCTAssertEqual(work.commits, 8)
    }

    // MARK: - By time

    /// A clean filter of the repository's own that never ends stands for anything slow.
    func testAtTheTimeLimitTheAgentStartsWithoutTheWorkAndNothingIsLeftRunning() async throws {
        let scene = try CarryScene()
        let nap = "7\(Int.random(in: 100_000...999_999))"
        scene.mac.git(scene.root, "config", "filter.slow.clean", "/bin/sleep \(nap)")
        scene.mac.write(scene.root, ".gitattributes", "*.slow filter=slow\n")
        scene.mac.write(scene.root, "one.slow", "x\n")
        scene.carry.workLimits.seconds = 1
        let start = ProcessInfo.processInfo.systemUptime
        try await scene.start(scene.plan("one"))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 15)
        XCTAssertEqual(scene.notes, ["This Mac's unpushed work can't go to the box: checking it takes longer than 1 seconds "
            + "(to have it there, push it, or leave less uncommitted). The agent starts from what is on GitHub."])
        XCTAssertNil(scene.onBox("one.slow", in: "one"))
        let look = Process()
        look.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        look.arguments = ["-f", "sleep \(nap)"]
        XCTAssertEqual(try ChildProcess.run(look).output, Data(), "git and what it started have ended")
    }

    /// Return in the pane, or a new agent beside it: the same work is as much too much as before.
    func testARefusalIsRememberedUntilTheWorkChanges() async throws {
        let scene = try CarryScene()
        for name in ["one.conf", "two.conf"] { scene.mac.commit(scene.root, name, "ok\n") }
        scene.mac.git(scene.root, "config", "filter.slow.clean", "/bin/sleep 30")
        scene.mac.write(scene.root, ".gitattributes", "*.slow filter=slow\n")
        scene.mac.write(scene.root, "one.slow", "x\n")
        let clock = TestClock()
        let refusals = LocalWork.Refusals(now: { clock.now })
        var limits = LocalWork.Limits()
        limits.seconds = 3
        func look() -> (outcome: LocalWork.Outcome, seconds: Double) {
            let begun = ProcessInfo.processInfo.systemUptime
            return (LocalWork.find(root: scene.root, base: "main", limits: limits, refusals: refusals), ProcessInfo.processInfo.systemUptime - begun)
        }
        func hide(_ name: String) {
            scene.mac.git(scene.root, "update-index", "--assume-unchanged", name)
            scene.mac.write(scene.root, name, "local\n")
        }
        func named(_ outcome: LocalWork.Outcome) -> [String] { if case .refused(_, let leftOut) = outcome { leftOut.map(\.path) } else { ["not refused"] } }
        hide("one.conf")
        let first = look(), second = look()
        guard case .refused = first.outcome else { return XCTFail("\(first)") }
        XCTAssertGreaterThan(first.seconds, 2.9)
        XCTAssertEqual(second.outcome, first.outcome)
        XCTAssertEqual(named(second.outcome), ["one.conf"])
        // Git says nothing of it, so the refusal is still the remembered one.
        hide("two.conf")
        let third = look()
        XCTAssertEqual(named(third.outcome), ["one.conf", "two.conf"])
        XCTAssertLessThan(third.seconds, 2.9)
        XCTAssertLessThan(second.seconds, 2.9)
        // Slowness may pass by itself.
        clock.advance(minutes: 11)
        XCTAssertGreaterThan(look().seconds, 2.9)

        // Too much, then less of it in the same file: git's list of changes reads the same.
        try FileManager.default.removeItem(atPath: scene.root + "/one.slow")
        limits.seconds = 15
        limits.total = 1000
        scene.mac.write(scene.root, "new.txt", String(repeating: "x", count: 2000))
        guard case .refused = look().outcome else { return XCTFail("it was sent") }
        scene.mac.write(scene.root, "new.txt", "x\n")
        guard case .work = look().outcome else { return XCTFail("it is little enough now") }
    }

    func testEditsGitIsToldToIgnoreAreNamedWithEveryRefusal() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "conf.txt", "ok\n")
        scene.mac.git(scene.root, "update-index", "--skip-worktree", "conf.txt")
        scene.mac.write(scene.root, "conf.txt", "local\n")
        scene.mac.write(scene.root, "new.txt", String(repeating: "x", count: 2000))
        scene.carry.workLimits.total = 1000
        for name in ["one", "two"] {
            try await scene.start(scene.plan(name))
            XCTAssertEqual(scene.notes.count, 2, "\(scene.notes)")
            XCTAssertTrue(scene.notes.first?.hasPrefix("This Mac's unpushed work can't go to the box: ") == true, "\(scene.notes)")
            XCTAssertEqual(scene.notes.last, "Left on this Mac, not on the box: conf.txt (git is told to ignore changes to it).")
        }
    }

    /// The pane says what this Mac is busy with; the box does nothing meanwhile.
    func testWhatThisMacIsDoingIsSaid() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, "new.txt", "x\n")
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.carry.ask = { _ in [] }
        let plan = scene.plan("one")
        var doing: [String] = []
        let load = await scene.carry.gather(plan, attended: true, note: { _ in }, doing: { doing.append($0) })
        XCTAssertEqual(doing.first, "Looking for this project's env files")
        XCTAssertTrue(doing.contains("Waiting for your answer about the env files"), "\(doing)")
        XCTAssertEqual(doing.last, "Checking this Mac's unpushed work")
        _ = await scene.carry.send(load, plan: plan, to: "bx", note: { _ in }, doing: { doing.append($0) })
        XCTAssertEqual(doing.last?.hasPrefix("Sending this Mac's unpushed work to the box ("), true, "\(doing)")
    }

    func testACloneSaysHowMuchThereIsToCopy() {
        XCTAssertTrue(BoxBootstrap.script.contains(ProjectSize.cloneStep))
        XCTAssertEqual(ProjectSize.cloning(nil), "Copying the project to the box")
        XCTAssertEqual(ProjectSize.cloning(ProjectSize.bytes("1400000\n")), "Copying the project to the box (1.4 GB on GitHub)")
        XCTAssertNil(ProjectSize.bytes("0"))
        XCTAssertNil(ProjectSize.bytes("Not Found"))
        XCTAssertEqual(ProjectSize.repository("https://github.com/acme/web.git"), "acme/web")
        for other in ["https://gitlab.com/acme/web.git", "https://github.com/acme", "https://github.com/acme/web/x", "https://github.com/../x", "/tmp/origin.git"] {
            XCTAssertNil(ProjectSize.repository(other), other)
        }
    }

    // MARK: - Memory

    private nonisolated static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// The most memory that `body` had at once, beyond what was in use before.
    private func peak(_ body: () throws -> Void) rethrows -> Int {
        final class Peak: @unchecked Sendable { let lock = NSLock(); var bytes = 0; var isOver = false }
        let peak = Peak(), before = Self.footprint(), watched = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while !peak.lock.withLock({ peak.isOver }) {
                let now = Self.footprint()
                peak.lock.withLock { peak.bytes = max(peak.bytes, now) }
                usleep(2000)
            }
            watched.signal()
        }
        defer { watched.wait() }
        defer { peak.lock.withLock { peak.isOver = true } }
        try body()
        return peak.lock.withLock { peak.bytes } - before
    }

    /// As much as may go, and it is all looked through.
    func testMemoryStaysSmallWithAsMuchWorkAsMayGo() throws {
        let scene = try CarryScene()
        for index in 0..<4 { try noise(4_500_000, seed: UInt64(index)).write(to: URL(fileURLWithPath: scene.root + "/noise\(index)")) }
        let used = try peak {
            guard case .work(let work) = LocalWork.pack(scene.root, base: "main") else { return XCTFail(refusal(scene) ?? "nothing") }
            XCTAssertEqual(work.added, 4)
        }
        XCTAssertLessThan(used, 100_000_000)
    }

    /// Commits that are small when sent can hold far more than fits in memory well.
    func testCommitsAreReadAPortionAtATime() throws {
        let scene = try CarryScene()
        let lines = String(repeating: "one line like all the others\n", count: 130_000)
        for index in 0..<30 { scene.mac.commit(scene.root, "same.txt", "\(index)\n" + lines) }
        let used = try peak {
            guard case .work(let work) = LocalWork.pack(scene.root, base: "main") else { return XCTFail(refusal(scene) ?? "nothing") }
            XCTAssertEqual(work.commits, 30)
        }
        XCTAssertLessThan(used, 60_000_000)
    }
}
