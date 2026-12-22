import Foundation

enum SocketClientError: Error, CustomStringConvertible {
    case connectFailed(String)
    case writeFailed
    case emptyResponse
    case timedOut(Int)
    case cancelled
    case badResponse(String)

    var description: String {
        switch self {
        case .connectFailed(let path): return "Tako isn't running (no socket at \(path))"
        case .writeFailed: return "failed to write request to Tako"
        case .emptyResponse: return "Tako closed the connection without replying"
        case .timedOut(let seconds): return "Tako didn't answer within \(seconds) s"
        case .cancelled: return "cancelled"
        case .badResponse(let raw): return "unreadable reply from Tako: \(raw.prefix(200))"
        }
    }

    /// The same failure for an agent: what to do next. Only a call that never reached Tako is
    /// safe to repeat blindly.
    var advice: String {
        switch self {
        case .connectFailed, .writeFailed:
            return "Tako didn't answer; it may be restarting. Wait a few seconds and try once more, then go on without it."
        case .timedOut, .emptyResponse, .badResponse:
            return "\(description). The call may still have gone through: check with list_terminals before you repeat it."
        case .cancelled:
            return description
        }
    }
}

/// Lets another thread give up on a request that is waiting for Tako's reply. Hanging up is also
/// how Tako learns that nobody wants the answer any more.
final class ControlRequestCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let fd { shutdown(fd, SHUT_RDWR) }
    }

    /// False when the request was cancelled before it was sent.
    fileprivate func attach(_ socket: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        fd = socket
        return true
    }

    /// Before the socket closes: its number may be reused at once, and must not be shut down then.
    fileprivate func detach() {
        lock.lock()
        defer { lock.unlock() }
        fd = nil
    }
}

/// Blocking request/response over the control socket. Used by the CLI, hooks, and MCP bridge.
func sendControlRequest(_ request: ControlRequest, socketPath: String = ControlPaths.socketPath, timeout: Int? = nil,
                        cancel: ControlRequestCancel? = nil) throws -> ControlResponse {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SocketClientError.connectFailed(socketPath) }
    defer { close(fd) }
    if let cancel, !cancel.attach(fd) { throw SocketClientError.cancelled }
    defer { cancel?.detach() }
    if let timeout {
        var value = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        throw SocketClientError.connectFailed(socketPath)
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: pathBytes)
        raw[pathBytes.count] = 0
    }
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { throw SocketClientError.connectFailed(socketPath) }
    return try exchange(request, on: fd, timeout: timeout, cancel: cancel)
}

/// Sends `request` on a connected socket and reads the reply.
func exchange(_ request: ControlRequest, on fd: Int32, timeout: Int? = nil, cancel: ControlRequestCancel? = nil) throws -> ControlResponse {
    var line = try JSONEncoder().encode(request)
    line.append(0x0A)
    // Cancelled while connecting: hanging up did nothing then, as there was no connection yet. From
    // here on it does, and a write to a socket hung up on must fail rather than end this process.
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    if cancel?.isCancelled == true { throw SocketClientError.cancelled }
    let written = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
    guard written == line.count else {
        throw cancel?.isCancelled == true ? SocketClientError.cancelled : SocketClientError.writeFailed
    }

    let asked = Date()
    let raw = readLine(fd: fd)
    if cancel?.isCancelled == true { throw SocketClientError.cancelled }
    if raw.isEmpty, let timeout, Date().timeIntervalSince(asked) >= Double(timeout) { throw SocketClientError.timedOut(timeout) }
    guard !raw.isEmpty else { throw SocketClientError.emptyResponse }
    do {
        return try JSONDecoder().decode(ControlResponse.self, from: raw)
    } catch {
        throw SocketClientError.badResponse(String(decoding: raw, as: UTF8.self))
    }
}

/// Reads until newline or EOF.
func readLine(fd: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        if let newline = buffer[0..<n].firstIndex(of: 0x0A) {
            data.append(contentsOf: buffer[0..<newline])
            break
        }
        data.append(contentsOf: buffer[0..<n])
    }
    return data
}
