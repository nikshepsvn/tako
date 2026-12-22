import XCTest
@testable import Tako

/// Lists saved as JSON arrays: one entry this build can't read costs nothing else.
final class SavedListTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("saved-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private let future = #"{"kind":"from-the-future","label":"a \"b\", [c] }","nested":[{"x":1.50}]}"#

    private func saved(_ labels: [String], with extra: String) throws -> Data {
        let specs = labels.map { LaunchSpec(label: $0, kind: .shell, cwd: "/w") }
        let parts = try specs.map { String(decoding: try SavedListFile.encode([$0], unreadable: [], pretty: true), as: UTF8.self) }
            .map { String($0.drop { $0 != "{" }.dropLast()) }
        return Data(("[" + [parts[0], extra, parts[1]].joined(separator: " ,\n") + "]").utf8)
    }

    func testAnUnreadableEntryLeavesTheOthersAndIsWrittenBackUnchanged() throws {
        let list = SavedListFile.read(try saved(["api", "web"], with: future), as: LaunchSpec.self)
        XCTAssertEqual(list.entries.map(\.label), ["api", "web"])
        XCTAssertEqual(list.unreadable, [Data(future.utf8)])
        XCTAssertEqual(list.damaged, 0)

        let rewritten = try SavedListFile.encode(list.entries, unreadable: list.unreadable, pretty: true)
        XCTAssertNotNil(rewritten.range(of: Data(future.utf8)), "byte for byte")
        let again = SavedListFile.read(rewritten, as: LaunchSpec.self)
        XCTAssertEqual(again.entries.map(\.id), list.entries.map(\.id))
        XCTAssertEqual(again.unreadable, list.unreadable)
        // An older Tako decodes the array as a whole, so it has to be valid JSON.
        XCTAssertEqual((try JSONSerialization.jsonObject(with: rewritten) as? [Any])?.count, 3)
    }

    func testAFileCutShortKeepsWhatIsWhole() throws {
        let whole = try saved(["api", "web"], with: future)
        let list = SavedListFile.read(whole.dropLast(20), as: LaunchSpec.self)
        XCTAssertEqual(list.entries.map(\.label), ["api"])
        XCTAssertEqual(list.unreadable.count, 1)
        XCTAssertEqual(list.damaged, 1)
        XCTAssertEqual(SavedListFile.read(Data("not a list".utf8), as: LaunchSpec.self).missing, 1)
        XCTAssertEqual(SavedListFile.read(Data("[ ]".utf8), as: LaunchSpec.self).missing, 0)
        XCTAssertEqual(SavedListFile.read(folder.appendingPathComponent("none.json"), as: LaunchSpec.self).missing, 0)
    }

    func testRewritingKeepsUnreadableEntries() throws {
        let url = folder.appendingPathComponent("worktree-ledger.json")
        try Data("[\(future)]".utf8).write(to: url)
        let record = WorktreeRecord(path: "/w", session: "s", root: nil, base: nil, created: Date(timeIntervalSince1970: 0))
        WorktreeLedger.save([record], to: url)
        XCTAssertEqual(WorktreeLedger.load(from: url).map(\.path), ["/w"])
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data(future.utf8)))
    }

    func testBackupsAreDatedKeptToAFewAndSkippedWhenNothingChanged() throws {
        let url = folder.appendingPathComponent("sessions.json")
        XCTAssertNil(try SavedListFile.backUp(url), "nothing to copy")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try Data("[0]".utf8).write(to: url)
        let marked = try XCTUnwrap(SavedListFile.backUp(url, tag: "unreadable", now: start))
        for index in 0..<8 {
            try Data("[\(index)]".utf8).write(to: url)
            let copy = try XCTUnwrap(SavedListFile.backUp(url, keep: 3, now: start.addingTimeInterval(Double(index) * 60)))
            XCTAssertEqual(try SavedListFile.backUp(url, keep: 3, now: start.addingTimeInterval(Double(index) * 60 + 30)), copy)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("backups").path).sorted()
        XCTAssertEqual(names.count, 4, "three ordinary ones, and the one that matters: \(names)")
        XCTAssertTrue(names.contains(marked.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: marked), Data("[0]".utf8))
    }
}
