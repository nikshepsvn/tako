import XCTest
@testable import Tako

/// The tool lists themselves: honest hints, typed arguments, calls that don't block one another,
/// and a size every agent can afford.
final class MCPToolTableTests: XCTestCase {
    // MARK: - Size

    /// Every agent carries these on every turn. Raise a number only for something agents need.
    func testListsStayWithinTheirByteBudgets() throws {
        func bytes(_ value: Any) throws -> Int { try JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes).count }
        let worker = mcpToolList(isSumi: false), sumi = mcpToolList(isSumi: true)
        let browser = BrowserToolList.offered(try capturedBrowserTools()).tools
        let sizes = [
            "worker tools": (try bytes(worker), 8_300),
            "worker instructions": (mcpInstructions(selfLabel: "alpha", me: nil, heavyCommand: "ht heavy --").utf8.count, 1_500),
            "browser tools": (try bytes(browser), 13_600),
            "browser instructions": (BrowserToolList.instructions.utf8.count, 400),
            "sumi tools": (try bytes(sumi), 26_500),
        ]
        for (name, (size, budget)) in sizes.sorted(by: { $0.key < $1.key }) {
            print("tool list size: \(name) \(size) bytes (budget \(budget))")
            XCTAssertLessThanOrEqual(size, budget, name)
        }
    }

    // MARK: - Hints

    func testHintsAreTrue() {
        let tools = mcpToolList(isSumi: false) + mcpToolList(isSumi: true)
        func hints(_ name: String) -> [String: Bool]? { tools.first { $0["name"] as? String == name }?["annotations"] as? [String: Bool] }
        for name in ["list_terminals", "read_terminal", "server_logs", "agent_changes", "wait_for"] { XCTAssertEqual(hints(name)?["readOnlyHint"], true, name) }
        for name in ["set_status", "rename_terminal", "team_board", "notify_user"] {
            XCTAssertNil(hints(name)?["readOnlyHint"], name)
            XCTAssertEqual(hints(name)?["destructiveHint"], false, name)
        }
        for name in ["send_message", "start_agent", "start_server", "stop_server", "restart_server", "open_in_browser", "close_terminal",
                     "type_text", "press_keys", "standup"] {
            XCTAssertNil(hints(name), "\(name) does something, so a client should ask")
        }
    }

    /// server_logs, agent_changes and wait_for can reach another project's terminals, so running
    /// them without a prompt stays the user's choice.
    func testClaudesAllowListIsUnchanged() throws {
        let settings = try JSONSerialization.jsonObject(with: Data(ClaudeAdapter.settings(hookPort: nil).utf8)) as? [String: Any]
        let allow = (settings?["permissions"] as? [String: Any])?["allow"] as? [String] ?? []
        XCTAssertEqual(Set(allow.filter { $0.hasPrefix("mcp__tako__") }),
                       ["mcp__tako__list_terminals", "mcp__tako__read_terminal", "mcp__tako__rename_terminal", "mcp__tako__set_status"])
    }

    // MARK: - Arguments

    func testArgumentsTakeTheirSchemasTypes() throws {
        func typed(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] { try typedToolArguments(tool, arguments).get() }
        XCTAssertEqual(try typed("read_terminal", ["terminal": "api", "lines": "50"])["lines"] as? Int, 50)
        XCTAssertEqual(try typed("server_logs", ["terminal": "web", "errors": "true"])["errors"] as? Bool, true)
        XCTAssertEqual(try typed("wait_for", ["terminals": "api, web"])["terminals"] as? [String], ["api", "web"])
        XCTAssertEqual(try typed("agent_changes", ["paths": "a,b.ts"])["paths"] as? [String], ["a,b.ts"], "a path may hold a comma")
        XCTAssertNil(try typed("read_terminal", ["terminal": "api", "lines": NSNull()])["lines"])
        XCTAssertEqual(typedToolArguments("read_terminal", ["lines": "many"]).failure?.message, "lines must be a whole number, not \"many\"")
        XCTAssertEqual(typedToolArguments("read_terminal", ["lines": true]).failure?.message, "lines must be a whole number, not true")
        guard case .failure(let error) = mcpToolRequest("server_logs", ["terminal": "web", "errors": "maybe"], sessionID: nil, cwd: "/", selfKind: nil)
        else { return XCTFail("ran with the default instead") }
        XCTAssertEqual(error.message, "errors must be true or false, not \"maybe\"")
    }

    // MARK: - Calls beside one another

    func testAWaitingCallHoldsUpNothingAndCancelsQuietly() {
        let replies = LockedList(), waiting = DispatchSemaphore(value: 0), quick = expectation(description: "quick reply")
        let calls = MCPCallRunner { message in
            replies.add(message["id"] as? Int ?? 0)
            if message["id"] as? Int == 2 { quick.fulfill() }
        }
        let released = expectation(description: "the wait ended")
        calls.start(id: 1, lane: mcpToolLane("wait_for")) { cancel in
            waiting.signal()
            while !cancel.isCancelled { usleep(1000) }
            released.fulfill()
            return ["id": 1]
        }
        waiting.wait()
        calls.start(id: 2, lane: mcpToolLane("set_status")) { _ in ["id": 2] }
        wait(for: [quick], timeout: 3)
        XCTAssertTrue(calls.cancel(id: 1))
        wait(for: [released], timeout: 3)
        calls.drain(seconds: 3)
        XCTAssertEqual(replies.all, [2], "a cancelled call is not answered")
        XCTAssertFalse(calls.cancel(id: 2), "already answered")
    }

    func testCallsWithAnEffectKeepTheirOrder() {
        let replies = LockedList()
        let calls = MCPCallRunner { replies.add($0["id"] as? Int ?? 0) }
        for id in 1...20 {
            calls.start(id: id, lane: mcpToolLane("send_message")) { _ in
                usleep(UInt32((20 - id) * 100))
                return ["id": id]
            }
        }
        calls.drain(seconds: 5)
        XCTAssertEqual(replies.all, Array(1...20))
    }

    func testASilentTakoTimesOutAndACancelHangsUp() throws {
        let path = "/tmp/tako-\(UUID().uuidString.prefix(8)).sock"
        let listener = try silentListener(path)
        defer { close(listener); unlink(path) }
        XCTAssertThrowsError(try sendControlRequest(ControlRequest(cmd: .list), socketPath: path, timeout: 1)) { error in
            guard case SocketClientError.timedOut(1)? = error as? SocketClientError else { return XCTFail("\(error)") }
            XCTAssertTrue((error as? SocketClientError)?.advice.contains("may still have gone through") == true)
        }
        let cancel = ControlRequestCancel()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { cancel.cancel() }
        let began = Date()
        XCTAssertThrowsError(try sendControlRequest(ControlRequest(cmd: .wait), socketPath: path, timeout: 20, cancel: cancel)) { error in
            guard case SocketClientError.cancelled? = error as? SocketClientError else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        XCTAssertThrowsError(try sendControlRequest(ControlRequest(cmd: .list), socketPath: path + ".none")) { error in
            XCTAssertTrue((error as? SocketClientError)?.advice.contains("restarting") == true, "never sent, so trying again is safe")
        }
    }

    func testARequestCancelledWhileConnectingIsNeverSent() throws {
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        defer { ends.forEach { close($0) } }
        let cancel = ControlRequestCancel()
        cancel.cancel()
        XCTAssertThrowsError(try exchange(ControlRequest(cmd: .new), on: ends[0], timeout: 1, cancel: cancel)) { error in
            guard case SocketClientError.cancelled? = error as? SocketClientError else { return XCTFail("\(error)") }
        }
        var byte: UInt8 = 0
        XCTAssertEqual(recv(ends[1], &byte, 1, MSG_PEEK | MSG_DONTWAIT), -1, "Tako must see nothing of it")
    }

    // MARK: - Helpers

    /// Accepts connections and never answers.
    private func silentListener(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: Array(path.utf8))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return fd
    }
}

private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []

    var all: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func add(_ item: Int) {
        lock.lock()
        defer { lock.unlock() }
        items.append(item)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// chrome-devtools-mcp's tools as captured in Sources/ht, which tests can't import.
func capturedBrowserTools(file: StaticString = #filePath) throws -> [[String: Any]] {
    let source = URL(fileURLWithPath: "\(file)").deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Shared/BrowserMCPTools.swift")
    let text = try String(contentsOf: source, encoding: .utf8)
    let start = try XCTUnwrap(text.range(of: "#\"\"\"\n")), end = try XCTUnwrap(text.range(of: "\n\"\"\"#"))
    let capture = try JSONSerialization.jsonObject(with: Data(text[start.upperBound..<end.lowerBound].utf8)) as? [String: Any]
    return try XCTUnwrap(capture?["tools"] as? [[String: Any]])
}
