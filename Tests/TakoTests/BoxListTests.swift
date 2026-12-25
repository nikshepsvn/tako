import Foundation
import XCTest
@testable import Tako

/// The Boxes list: what a row says, and that nothing with work on it is deleted by surprise.
final class BoxListTests: XCTestCase {
    private var directory: URL!
    private var provider: FakeBoxProvider!
    private let project = CloudProject(root: "/Users/me/Code/web", name: "web")

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("box-list-\(UUID().uuidString)")
        provider = FakeBoxProvider()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func manager(mac: String = "mac1") -> BoxManager {
        BoxManager(provider: provider, directory: directory, pause: { _ in }, limits: { BoxLimits() },
                   publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: mac)
    }

    /// A stopped box of the project, with this work seen on it.
    private func stopped(_ manager: BoxManager, _ work: BoxWork?) async throws -> BoxRecord {
        _ = try await manager.ensureRunning(project, .start)
        if let work { await manager.note(work, project: project.key) }
        try await manager.stop(key: project.key)
        let record = await manager.record(for: project)
        return try XCTUnwrap(record)
    }

    private func refused(_ work: () async throws -> Void) async -> String? {
        do { try await work(); return nil } catch { return "\(error)" }
    }

    func testRows() {
        let now = Date(), midnight = Calendar.current.startOfDay(for: now)
        var ledger = BoxLedger()
        ledger.open(box: "bx_a", project: "a", until: now.addingTimeInterval(600), multiplier: nil, now: now.addingTimeInterval(-3600))
        let work = BoxWork(unpushed: 2, changed: 0, checkedAt: now)
        let rows = BoxRow.rows(records: ["b": BoxRecord(boxID: "bx_b", work: work, stoppedAt: now), "a": BoxRecord(boxID: "bx_a")],
                               running: ["a"], ledger: ledger, names: ["b": "api"], agents: ["a": ["one", "two"]], now: now)
        XCTAssertEqual(rows.map(\.id), ["a", "b"], "running boxes first")
        XCTAssertEqual(rows[0].project, "Unnamed project")
        XCTAssertEqual(rows[0].dollarsToday, 0.036 * min(3600, now.timeIntervalSince(midnight)) / 3600, accuracy: 0.0001)
        XCTAssertEqual(rows[0].workText, "Not known")
        XCTAssertFalse(rows[0].mayDelete)
        XCTAssertEqual(rows[1].workText, "2 unpushed commits")
        XCTAssertTrue(rows[1].mayDelete)
        XCTAssertTrue(rows[1].loss.isSerious)
        XCTAssertNil(rows[0].recoveryWarning(at: now))
        XCTAssertNil(rows[1].recoveryWarning(at: now))
        XCTAssertTrue(rows[1].recoveryWarning(at: now.addingTimeInterval(12 * 86_400))?.contains("2 days") == true)
        XCTAssertTrue(rows[1].recoveryWarning(at: now.addingTimeInterval(14 * 86_400))?.contains("may have removed") == true)
    }

    func testAnOpenAgentKeepsItsBox() {
        let rows = BoxRow.rows(records: ["a": BoxRecord(boxID: "bx_a")], running: [], ledger: BoxLedger(), names: [:], agents: ["a": ["one"]], now: Date())
        XCTAssertFalse(rows[0].mayDelete)
    }

    func testARunningBoxIsNotDeleted() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        let said = await refused { try await manager.delete(key: self.project.key, accepting: .unknown) }
        XCTAssertTrue(said?.contains("Stop it first") == true, said ?? "deleted")
        XCTAssertEqual(provider.count("delete"), 0)
    }

    func testOnlyTheLossTheUserSawIsAccepted() async throws {
        let manager = manager(), work = BoxWork(unpushed: 3, changed: 1, checkedAt: Date())
        let record = try await stopped(manager, work)
        for shown in [BoxLoss.unknown, .nothingSeen(Date()), .work(BoxWork(unpushed: 1, changed: 0, checkedAt: Date()))] {
            let said = await refused { try await manager.delete(key: self.project.key, accepting: shown) }
            XCTAssertNotNil(said)
        }
        XCTAssertEqual(provider.count("delete"), 0)
        try await manager.delete(key: project.key, accepting: BoxLoss(record))
        XCTAssertEqual(provider.count("delete \(record.boxID)"), 1)
        let left = await manager.allRecords
        XCTAssertTrue(left.isEmpty)
    }

    private func searching(_ search: @escaping @Sendable (String) async -> BoxWork?) -> BoxManager {
        BoxManager(provider: provider, directory: directory, pause: { _ in }, limits: { BoxLimits() },
                   publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1", search: search)
    }

    /// Only a stopped box can be deleted and nothing can be looked for on one, so the whole search comes
    /// before the stop. What it finds is what the question then says.
    func testABoxIsSearchedBeforeItStopsAndTheQuestionSaysWhatWasFound() async throws {
        let provider = provider!, poll = BoxWork(unpushed: 0, changed: 0, isPartial: true, checkedAt: Date())
        let found = BoxWork(unpushed: 1, changed: 0, checkedAt: Date())
        let manager = searching { _ in
            XCTAssertEqual(provider.count("stop"), 0, "it still runs")
            return found
        }
        let record = try await stopped(manager, poll)
        XCTAssertEqual(record.work, found)
        // A poll that was on its way comes too late to say less.
        await manager.note(poll, project: project.key)
        let said = await refused { try await manager.delete(key: self.project.key, accepting: BoxLoss(BoxRecord(boxID: record.boxID, work: poll))) }
        XCTAssertNotNil(said)
        XCTAssertEqual(provider.count("delete"), 0)
        try await manager.delete(key: project.key, accepting: .work(found))
        XCTAssertEqual(provider.count("delete"), 1)
    }

    /// The box stopped by itself, or the search gave no answer: what wasn't looked at is said to be at risk.
    func testABoxThatWasNotSearchedIsNeverCalledEmpty() async throws {
        let poll = BoxWork(unpushed: 0, changed: 0, isPartial: true, checkedAt: Date())
        let record = try await stopped(searching { _ in nil }, poll)
        let loss = BoxLoss(record)
        XCTAssertEqual(loss, .partlySeen(poll.checkedAt))
        XCTAssertTrue(loss.isSerious && loss.sentence(now: Date()).contains("couldn't look into folders of installed packages"))
        let rows = { (running: Set<String>) in
            BoxRow.rows(records: ["a": record], running: running, ledger: BoxLedger(), names: [:], agents: [:], now: Date())[0]
        }
        XCTAssertEqual(rows([]).workText, "Not fully known")
        XCTAssertTrue(rows([]).isAtRisk)
        XCTAssertFalse(rows(["a"]).isAtRisk, "it is looked into when the box stops")
    }

    func testASearchWithoutAWholeAnswerFindsNothingOut() async {
        let provider = provider!
        provider.onRun = { script, env, _ in
            XCTAssertEqual(script, BoxSnapshot.search)
            XCTAssertEqual(env, [:])
            return BoxCommandResult(exitCode: 0, stdout: "now 5\nwork 2 0\nstashes 0\nunread\n", stderr: "", timedOut: false)
        }
        let whole = await BoxSnapshot.searched("bx_a", by: provider)
        XCTAssertEqual(whole?.unpushed, 2)
        XCTAssertEqual(whole?.isUnread, true, "unread still counts as work")
        provider.onRun = { _, _, _ in BoxCommandResult(exitCode: nil, stdout: "now 5\nwork 0 0\n", stderr: "", timedOut: true) }
        let cut = await BoxSnapshot.searched("bx_a", by: provider)
        XCTAssertNil(cut)
        provider.onRun = { _, _, _ in
            try await Task.sleep(nanoseconds: 300_000_000)
            return BoxCommandResult(exitCode: 0, stdout: "now 5\nwork 0 0\n", stderr: "", timedOut: false)
        }
        let late = await BoxSnapshot.searched("bx_a", by: provider, pause: { _ in })
        XCTAssertNil(late, "a stop doesn't wait for ever")
    }

    func testABoxBoatSaysIsRunningIsLeftAlone() async throws {
        let manager = manager(), record = try await stopped(manager, nil)
        provider.boxes[record.boxID]?.state = .running
        let said = await refused { try await manager.delete(key: self.project.key, accepting: .unknown) }
        XCTAssertTrue(said?.contains("Nothing was deleted") == true, said ?? "deleted")
        XCTAssertEqual(provider.count("delete"), 0)
        let kept = await manager.record(for: project)
        XCTAssertEqual(kept?.boxID, record.boxID)
    }

    func testAnotherMacsBoxIsLeftAlone() async throws {
        let manager = manager(), record = try await stopped(manager, nil)
        provider.boxes[record.boxID]?.labels[BoxManager.macKey] = "mac2"
        let said = await refused { try await manager.delete(key: self.project.key, accepting: .unknown) }
        XCTAssertTrue(said?.contains("another Mac") == true, said ?? "deleted")
        XCTAssertEqual(provider.count("delete"), 0)
    }

    func testNamesAreKept() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        BoxNames.note(project, in: directory)
        BoxNames.note(CloudProject(root: "/Users/me/Code/api", name: "api"), in: directory)
        XCTAssertEqual(Set(BoxNames.all(in: directory).values), ["web", "api"])
    }
}
