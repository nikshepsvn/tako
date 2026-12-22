import XCTest
@testable import Tako

/// `ht heavy` while it is queued: an agent whose shell stops it must see that nothing ran.
final class HeavyWaitTests: XCTestCase {
    func testAQueuedJobSaysItHasNotStartedAndSaysSoWhenStopped() throws {
        let ht = try XCTUnwrap(Bundle.main.resourceURL?.appendingPathComponent("bin/ht").path)
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ht))
        // Short: a socket's path has room for 103 bytes.
        let id = UUID().uuidString.prefix(8)
        let socket = "/tmp/tako-heavy-\(id).sock", ran = NSTemporaryDirectory() + "heavy-ran-\(id)"
        var asked: ControlRequest?
        var held: [ControlServer.Reply] = []
        let server = ControlServer(path: socket, identify: { _ in .unknown }) { request, _, _, reply in
            if request.text == "place" { reply(.success(text: "2 ahead of you; running now: @api npm test (4 min)")); return }
            asked = request
            held.append(reply)
        }
        try server.start()
        defer { server.stop(); held.forEach { $0(.success()) } }

        let job = Process(), errors = Pipe()
        job.executableURL = URL(fileURLWithPath: ht)
        job.arguments = ["heavy", "--", "/usr/bin/touch", ran]
        job.environment = ProcessInfo.processInfo.environment.merging(["HT_SOCKET": socket]) { _, new in new }
        job.standardError = errors
        let lock = NSLock()
        var output = ""
        let spoke = expectation(description: "says where it stands")
        errors.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            lock.lock()
            let first = output.isEmpty && !text.isEmpty
            output += text
            lock.unlock()
            if first { spoke.fulfill() }
        }
        let ended = expectation(description: "stopped")
        job.terminationHandler = { _ in ended.fulfill() }
        try job.run()
        wait(for: [spoke], timeout: 20)
        XCTAssertEqual(asked?.command, "touch", "the path isn't shown to others")
        job.terminate()
        wait(for: [ended], timeout: 10)
        Thread.sleep(forTimeInterval: 0.3)
        errors.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        defer { lock.unlock() }
        XCTAssertTrue(output.contains("not started yet"), output)
        XCTAssertTrue(output.contains("2 ahead of you; running now: @api npm test"), output)
        XCTAssertTrue(output.contains("The command never started"), output)
        XCTAssertEqual(job.terminationStatus, 128 + SIGTERM)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
    }
}
