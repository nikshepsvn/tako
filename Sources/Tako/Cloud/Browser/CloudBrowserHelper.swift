import Foundation

/// One cloud agent's chrome-devtools-mcp, the same pinned server local agents use, run on this
/// Mac and spoken to over its stdin and stdout. It is given pages and arguments a box chose, so
/// it runs in a sandbox: it reaches the agent's gate and nothing else on the network, reads
/// nothing in the user's home but its own code, and writes no file at all, so no box can fill
/// the disk with it.
final class CloudBrowserHelper: @unchecked Sendable {
    enum Failure: Error { case gone, timedOut, tooLong }

    /// The program and what comes before the server's own arguments.
    struct Program: Sendable {
        var node: String
        var script: String
    }

    let gate: DevToolsGateServer
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private let writes = DispatchQueue(label: "dev.tako.cloud-browser.helper")
    private var waiting: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextID = 0
    /// A screenshot before it is made to fit, in base64, stays well under it.
    static let longestAnswer = 32 << 20
    private var lines = WireLines(limit: longestAnswer)
    private var gone = false

    init(gate: DevToolsGateServer) {
        self.gate = gate
        // The gate takes one connection. When that ends, because Chromium did or a message was too long,
        // the server would live on and answer every call with an error; the next call starts another.
        gate.onClose = { [weak self] in self?.stop() }
    }

    var isRunning: Bool { lock.withLock { !gone } }

    /// Starts the server on the gate and shakes hands.
    func start(_ program: Program) async -> Bool {
        guard let port = await gate.start() else { return false }
        do {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-p", Self.sandbox(program, gate: port), program.node, program.script,
                                 "--ws-endpoint", "ws://127.0.0.1:\(port)/", "--ws-headers", #"{"\#(DevToolsGateServer.secretHeader)":"\#(gate.secret)"}"#]
                + Self.arguments
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": Self.nowhere, "TMPDIR": Self.nowhere, "CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS": "1",
                                   // It keeps every line a page logs. Out of room it ends, and the next call starts another.
                                   "NODE_OPTIONS": "--max-old-space-size=1024"]
            process.currentDirectoryURL = URL(fileURLWithPath: Self.nowhere)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                data.isEmpty ? self?.ended() : self?.read(data)
            }
            process.terminationHandler = { [weak self] _ in self?.ended() }
            // A write to a helper that just died must be an error, not a signal.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
        } catch {
            stop()
            return false
        }
        let hello: [String: Any] = ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "tako", "version": "1"]]
        guard (try? await request("initialize", hello, seconds: 30)) != nil else {
            stop()
            return false
        }
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return true
    }

    /// macOS's own empty folder, which nobody writes to: the server's home and temporary folder.
    static let nowhere = "/var/empty"

    /// Source maps are off because the server fetches them itself, from this Mac, wherever a page
    /// says they are.
    static let arguments = ["--no-usage-statistics", "--no-performance-crux", "--no-source-maps",
                            "--screenshot-max-width", "2000", "--screenshot-max-height", "2000"]

    static func sandbox(_ program: Program, gate: UInt16) -> String {
        func quoted(_ path: String) -> String {
            "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        // The package's dependencies lie beside it.
        let parts = program.script.components(separatedBy: "/node_modules/")
        let package = parts.count > 1 ? parts.dropLast().joined(separator: "/node_modules/") + "/node_modules" : (program.script as NSString).deletingLastPathComponent
        // <prefix>/bin/node, whose libraries are under the same prefix.
        let node = ((program.node as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let own = [package, node].map { "(subpath \(quoted($0)))" }.joined(separator: " ")
        return """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-outbound (remote tcp "localhost:\(gate)"))
        (deny file-write*)
        (allow file-write* (literal "/dev/null") (literal "/dev/dtracehelper"))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes") (subpath "/private/tmp") (subpath "/private/var/folders"))
        (allow file-read-data \(own))
        (deny process-fork)
        (deny signal)
        (allow signal (target self))
        (deny mach-lookup)
        (deny appleevent-send)
        """
    }

    // MARK: - Calls

    func call(_ tool: String, _ arguments: [String: Any], seconds: Double) async throws -> [String: Any] {
        nonisolated(unsafe) var result = try await request("tools/call", ["name": tool, "arguments": arguments], seconds: seconds)
        guard tool == "take_screenshot" else { return result }
        // From 2 MB on the server saves a picture to a file instead of answering with it, which it
        // can't here. The same picture in fewer bytes comes back in the answer.
        for quality in Self.smallerQualities where Self.wantedAFile(result) {
            nonisolated(unsafe) let smaller = arguments.merging(["format": "jpeg", "quality": quality]) { $1 }
            result = try await request("tools/call", ["name": tool, "arguments": smaller], seconds: seconds)
        }
        return Self.wantedAFile(result) ? CloudBrowserAgent.error(CloudBrowserTools.tooLarge) : result
    }

    private static let smallerQualities = [60, 20]

    /// Its error names the file it couldn't make, a path of this Mac the agent has no use for.
    private static func wantedAFile(_ result: [String: Any]) -> Bool {
        result["isError"] as? Bool == true && CloudBrowserAgent.words(result).contains(nowhere + "/")
    }

    private func request(_ method: String, _ params: [String: Any], seconds: Double) async throws -> [String: Any] {
        nonisolated(unsafe) let params = params
        nonisolated(unsafe) let result: [String: Any] = try await withCheckedThrowingContinuation { continuation in
            let id = lock.withLock { () -> Int? in
                guard !gone else { return nil }
                nextID += 1
                waiting[nextID] = continuation
                return nextID
            }
            guard let id else { return continuation.resume(throwing: Failure.gone) }
            send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                self?.take(id)?.resume(throwing: Failure.timedOut)
            }
        }
        return result
    }

    private func take(_ id: Int) -> CheckedContinuation<[String: Any], Error>? { lock.withLock { waiting.removeValue(forKey: id) } }

    private func send(_ message: [String: Any]) {
        let line = BridgeRouter.json(message) + Data("\n".utf8)
        writes.async { [self] in
            do { try input.fileHandleForWriting.write(contentsOf: line) } catch { ended() }
        }
    }

    private func read(_ data: Data) {
        for line in lock.withLock({ lines.read(data) }) {
            guard let line else {
                // Whose answer it was stood in what was thrown away.
                let left = lock.withLock { defer { waiting = [:] }; return Array(waiting.values) }
                left.forEach { $0.resume(throwing: Failure.tooLong) }
                continue
            }
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = message["id"] as? Int,
                  let continuation = take(id) else { continue }
            nonisolated(unsafe) let result = message["result"] as? [String: Any]
            if let result {
                continuation.resume(returning: result)
            } else {
                let text = (message["error"] as? [String: Any])?["message"] as? String ?? "the browser tools gave no answer"
                nonisolated(unsafe) let failed: [String: Any] = ["content": [["type": "text", "text": text]], "isError": true]
                continuation.resume(returning: failed)
            }
        }
    }

    private func ended() {
        let left = lock.withLock { () -> [CheckedContinuation<[String: Any], Error>] in
            gone = true
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        output.fileHandleForReading.readabilityHandler = nil
        left.forEach { $0.resume(throwing: Failure.gone) }
        gate.close()
    }

    func stop() {
        if process.isRunning { ProcessGroup.terminateSoon(leader: process.processIdentifier, grace: 1) }
        ended()
    }
}
