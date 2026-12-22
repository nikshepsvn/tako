import XCTest
@testable import Tako

/// When a page is stopped for sending Chromium more than it can take, and when it isn't.
final class FloodGuardTests: XCTestCase {
    private let mb: UInt64 = 1 << 20

    /// Eight looks a second at a queue and a memory, with each renderer's messages a second.
    private func stopped(seconds: Double, rates: [pid_t: Double], waited: (Double) -> Double = { _ in 0 }, footprint: (Double) -> UInt64 = { _ in 0 },
                         start: Int32 = 0) -> [(pid: pid_t, at: Double)] {
        var judge = FloodGuard.Judge(), out: [(pid: pid_t, at: Double)] = []
        for step in 0..<Int(seconds * 8) {
            let now = Double(step) / 8
            let sent = { rates.filter { rate in !out.contains { $0.pid == rate.key } }.mapValues { start &+ Int32($0 * now) } }
            if let pid = judge.judge(waited: waited(now), footprint: footprint(now), now: now, sent: sent) { out.append((pid, now)) }
        }
        return out
    }

    func testAFloodIsStoppedByItsQueueOrItsMemory() throws {
        let byQueue = stopped(seconds: 4, rates: [1: 200_000, 2: 300], waited: { $0 })
        XCTAssertEqual(byQueue.map(\.pid), [1])
        XCTAssertLessThan(try XCTUnwrap(byQueue.first).at, 2)
        let byMemory = stopped(seconds: 4, rates: [1: 50_000, 2: 300], footprint: { [mb] in UInt64($0 * 1000) * mb })
        XCTAssertEqual(byMemory.map(\.pid), [1])
        XCTAssertLessThan(try XCTUnwrap(byMemory.first).at, 0.6, "a gigabyte a second is caught within half of one")
    }

    func testABusyPageAChattyPageAndASlowMacAreLeftAlone() {
        XCTAssertTrue(stopped(seconds: 10, rates: [1: 130_000]).isEmpty, "Chromium keeps up, however much it logs")
        XCTAssertTrue(stopped(seconds: 10, rates: [1: 2_000, 2: 400], waited: { $0 }).isEmpty, "slow, but no page is flooding")
        XCTAssertTrue(stopped(seconds: 10, rates: [1: 130_000], waited: { $0 < 1 ? $0 : 0 }).isEmpty, "20,000 lines at once take a second")
        XCTAssertTrue(stopped(seconds: 10, rates: [1: 130_000], footprint: { [mb] in UInt64($0 * 20) * mb }).isEmpty, "slow growth isn't a flood's")
    }

    func testThePageItTalkedToIsNotStoppedAsWell() {
        // Page 2 gets page 1's messages, and is busy with them for some seconds after it stopped.
        let out = stopped(seconds: 12, rates: [1: 55_000, 2: 30_000], waited: { $0 < 6 ? $0 : 0 })
        XCTAssertEqual(out.map(\.pid), [1])
        // Two floods: the second one's turn comes.
        XCTAssertEqual(stopped(seconds: 12, rates: [1: 200_000, 2: 100_000], waited: { $0 }).map(\.pid), [1, 2])
    }

    func testTheKernelsCounterWraps() {
        XCTAssertEqual(stopped(seconds: 3, rates: [1: 200_000, 2: 300], waited: { $0 }, start: .max - 1000).map(\.pid), [1])
    }

    func testTheTileSaysWhy() {
        XCTAssertEqual(BrowserStop.text(byGuard: true).title, "Page stopped")
        XCTAssertEqual(BrowserStop.text(byGuard: false).title, "Page crashed")
    }
}
