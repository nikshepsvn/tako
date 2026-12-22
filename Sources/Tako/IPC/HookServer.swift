import CryptoKit
import Darwin
import Foundation

/// Loopback HTTP/1.1 listener for agent hooks, so a hook event is a POST instead of a new `ht`
/// process, and the bridge for agents on other machines (Bridge.swift: MCP, permission requests,
/// statusline). One request per connection. Each request names its session (`X-HT-Session`) and
/// carries that session's token (`Authorization: Bearer`), both read from the agent's own
/// environment. A missing or wrong token gets 401 before the body is read.
///
/// An agent on this Mac may use one route, `POST /hook/claude`: local processes can read each
/// other's environment, so a token alone must not stand for a session here (the control socket
/// asks the kernel instead). Everything else is for live cloud sessions only (CloudRegistry),
/// whose tokens come from their own secret and are never put in a local agent's environment.
/// `POST /hook/<kind>` is answered here, before the store sees the event: these events carry no
/// decision. The one thing a reply may carry is the advisor's heads-up for an edit inside another
/// agent's file claim (ClaimAdvisor). Every other bridge path goes to `router`.
final class HookServer: @unchecked Sendable {
    typealias Handler = @Sendable (_ source: String, _ sessionID: String, _ body: Data, _ sentAt: UInt64) -> Void
    /// A JSON body for the reply, or nil for an empty one. Runs on the connection's thread, so
    /// it must answer from memory.
    typealias Advisor = @Sendable (_ sessionID: String, _ body: Data) -> Data?
    /// An authorized request for any other bridge path; it owns the connection and must answer
    /// it (now or later: a permission request is held open until the user decides).
    typealias Router = @Sendable (_ request: HookHTTPRequest, _ sessionID: String, _ connection: HTTPConnection) -> Void

    static let path = "/hook/claude"
    private static let maxRequestBytes = 16_000_000
    /// What a box may send in one request, and what anyone may send before the headers end.
    static let maxRemoteBytes = 1_000_000
    private static let maxHeadBytes = 64_000

    /// This Mac's agents: a new secret each launch, only ever in memory.
    private static let secret = SymmetricKey(size: .bits256)
    /// Cloud sessions: kept in the Keychain, so agents on a box keep a valid token across a
    /// restart (HookSecret). Read the first time a cloud session needs it, never on main;
    /// harnesses swap in a throwaway one.
    nonisolated(unsafe) static var loadRemoteSecret: () -> SymmetricKey = { HookSecret.load() }
    private static let remoteSecret = loadRemoteSecret()

    /// The token a local session's agent sends; set as HT_HOOK_TOKEN in its environment.
    static func token(for sessionID: String) -> String { token(for: sessionID, secret: secret) }

    /// The token a cloud session's agent sends from its box. Call off the main thread: the first
    /// call reads the Keychain.
    static func remoteToken(for sessionID: String) -> String { token(for: sessionID, secret: remoteSecret) }

    private static func token(for sessionID: String, secret: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(sessionID.utf8), using: secret)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The kind in a `/hook/<kind>` or `/permission/<kind>` path: what `ht hook <kind>` takes
    /// ("claude", "codex", "codex-notify", …). Nil for anything else.
    static func kind(in path: String, under prefix: String) -> String? {
        guard path.hasPrefix(prefix) else { return nil }
        let kind = path.dropFirst(prefix.count)
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        return (1...40).contains(kind.count) && kind.allSatisfy(allowed.contains) ? String(kind) : nil
    }

    /// Whether `method path` is one of the bridge's routes; a cloud session gets no other.
    static func isBridgeRoute(method: String, path: String) -> Bool {
        switch method {
        case "POST":
            return path == "/mcp" || path == BridgeRouter.browserRoute || path == "/statusline"
                || kind(in: path, under: "/hook/").map(RemoteHooks.hookKinds.contains) == true
                || kind(in: path, under: "/permission/").map(RemoteHooks.permissionKinds.contains) == true
        case "GET", "DELETE": return path == "/mcp"
        default: return false
        }
    }

    /// The session a request is for, when it carries that session's token and the session may
    /// use the route.
    static func authorizedSession(_ request: HookHTTPRequest) -> String? {
        guard let session = request.headers["x-ht-session"], UUID(uuidString: session) != nil else { return nil }
        let remote = CloudRegistry.contains(session)
        guard remote ? isBridgeRoute(method: request.method, path: request.route) : request.method == "POST" && request.route == path,
              let auth = request.headers["authorization"], auth.hasPrefix("Bearer ") else { return nil }
        let given = Array(auth.dropFirst("Bearer ".count).utf8), expected = Array((remote ? remoteToken(for: session) : token(for: session)).utf8)
        guard given.count == expected.count else { return nil }
        return zip(given, expected).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 ? session : nil
    }

    /// Browsers send Origin; agents' HTTP clients don't. A page in a browser on this Mac must
    /// not reach the bridge (DNS rebinding), so any Origin but a loopback one is refused, and so is
    /// a loopback one whose page comes from a box (a forwarded port).
    static func originAllowed(_ headers: [String: String]) -> Bool {
        guard let origin = headers["origin"], let url = URL(string: origin), let host = url.host else { return headers["origin"] == nil }
        if let port = url.port, ForwardedPorts.entry(port) != nil { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private let handler: Handler
    private let advisor: Advisor?
    private let router: Router?
    /// How long one connection may take to deliver its whole request.
    private let connectionDeadline: UInt64
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private(set) var port: UInt16?
    private let acceptQueue = DispatchQueue(label: "dev.tako.hooks.accept")
    /// Serial, so events reach the store in the order Claude sent them.
    private let ioQueue = DispatchQueue(label: "dev.tako.hooks.io", qos: .userInitiated)
    /// Connections are read in parallel, so one idle or slow socket can't hold up the rest.
    private let readQueue = DispatchQueue(label: "dev.tako.hooks.read", qos: .userInitiated, attributes: .concurrent)

    init(connectionDeadline: TimeInterval = 5, advisor: Advisor? = nil, router: Router? = nil, handler: @escaping Handler) {
        self.connectionDeadline = UInt64(connectionDeadline * 1_000_000_000)
        self.advisor = advisor
        self.router = router
        self.handler = handler
    }

    /// Binds 127.0.0.1 on an ephemeral port.
    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard bound, listen(fd, 128) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: addr.sin_port)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        if listenFD >= 0 { close(listenFD) }
    }

    private func acceptConnection() {
        let client = accept(listenFD, nil, nil)
        guard client >= 0 else { return }
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        HTTPConnection.limitWrites(client)
        readQueue.async { [weak self] in self?.serve(client) }
    }

    /// How reading a request ended.
    enum ReadOutcome: Equatable {
        case request(HookHTTPRequest)
        case unauthorized, malformed, tooLarge, timedOut, closedEarly

        var status: String {
            switch self {
            case .request: return "200 OK"
            case .unauthorized: return "401 Unauthorized"
            case .malformed, .closedEarly: return "400 Bad Request"
            case .tooLarge: return "413 Content Too Large"
            case .timedOut: return "408 Request Timeout"
            }
        }
    }

    private func serve(_ client: Int32) {
        var handedOff = false
        defer { if !handedOff { close(client) } }
        let outcome = Self.readRequest(client, deadline: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + connectionDeadline)
        guard case .request(let request) = outcome else {
            // A dropped hook leaves a card's status stale; keep a trace of each one.
            EventLog.record("hook", "answered \(outcome.status)", fields: ["outcome": "\(outcome)"])
            return reply(client, status: outcome.status)
        }
        guard let session = Self.authorizedSession(request) else {
            EventLog.record("hook", "answered \(ReadOutcome.unauthorized.status)", fields: ["path": request.route])
            return reply(client, status: ReadOutcome.unauthorized.status)
        }
        guard Self.originAllowed(request.headers) else {
            EventLog.record("hook", "answered 403 Forbidden", fields: ["path": request.route, "origin": request.headers["origin"] ?? ""])
            return reply(client, status: "403 Forbidden")
        }
        guard request.method == "POST", let source = Self.kind(in: request.route, under: "/hook/") else {
            guard let router else { return reply(client, status: "404 Not Found") }
            handedOff = true
            return router(request, session, HTTPConnection(client))
        }
        // Queued before the reply: Claude sends its next event only once this one is answered,
        // so the serial queue gets them in the order they were sent.
        let handler = self.handler
        let remote = CloudRegistry.contains(session)
        // A box's event loses every field Tako doesn't show; nil says nothing Tako uses.
        guard let body = remote ? RemoteHooks.normalize(source: source, body: request.body) : request.body else {
            return reply(client, status: "200 OK")
        }
        // Stamped on the serial queue, so stamps rise in the order the store gets them: a slow
        // read finishing late isn't dropped as older than events queued before it.
        ioQueue.async { handler(source, session, body, clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
        reply(client, status: "200 OK", body: remote ? nil : advisor?(session, body))
    }

    /// Reads one request until its Content-Length has arrived or `deadline` (uptime ns) passes.
    /// Waits with poll() for the time left rather than a per-read socket timeout: under load
    /// (180 agents) a 2 s SO_RCVTIMEO made read() return EAGAIN mid-request, which used to end
    /// the loop and answer a perfectly good hook with 400, leaving card status stale.
    static func readRequest(_ client: Int32, deadline: UInt64) -> ReadOutcome {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var headChecked = false
        var limit = maxHeadBytes
        while true {
            switch HookHTTPRequest.parse(data) {
            case .complete(let request): return .request(request)
            case .invalid: return .malformed
            case .incomplete: break
            }
            guard data.count <= limit else { return .tooLarge }
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard now < deadline else { return .timedOut }
            var poller = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min((deadline - now) / 1_000_000 + 1, UInt64(Int32.max))))
            if ready < 0, errno != EINTR { return .closedEarly }
            guard ready > 0 else { continue }
            let n = read(client, &buffer, buffer.count)
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
            guard n > 0 else { return .closedEarly }
            data.append(contentsOf: buffer[0..<n])
            // Auth comes from the headers, so an unauthorized sender is dropped before its body is read.
            if !headChecked, let head = HookHTTPRequest.parseHead(data) {
                guard let session = authorizedSession(head) else { return .unauthorized }
                headChecked = true
                let body = CloudRegistry.contains(session) ? maxRemoteBytes : maxRequestBytes
                guard Int(head.headers["content-length"] ?? "0").map({ $0 <= body }) ?? false else { return .tooLarge }
                limit = body + maxHeadBytes
            }
        }
    }

    private func reply(_ client: Int32, status: String, body: Data? = nil) {
        HTTPConnection.write(client, HTTPConnection.response(status: status, contentType: body == nil ? nil : "application/json", body: body))
    }
}

/// One client connection whose answer comes later or as a stream: written from any thread,
/// closed once. Writes report whether the client is still there.
final class HTTPConnection: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init(_ fd: Int32) { self.fd = fd }

    deinit { close() }

    /// How long one write may make no progress, and how long a whole answer may take: the client
    /// decides how fast it reads, so neither is left to it.
    static let stallSeconds = 5
    static let answerSeconds: UInt64 = 20
    private static let writeQueue = DispatchQueue(label: "dev.tako.http.write", qos: .userInitiated, attributes: .concurrent)

    static func limitWrites(_ fd: Int32) {
        var timeout = timeval(tv_sec: stallSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// A complete response, then the connection is closed. Written on a background queue: this is
    /// called on main, and a client that doesn't read must not hold it.
    func respond(status: String, contentType: String? = nil, headers: [String: String] = [:], body: Data? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        let data = Self.response(status: status, contentType: contentType, headers: headers, body: body)
        Self.writeQueue.async { [fd] in
            Self.write(fd, data)
            Darwin.close(fd)
        }
    }

    /// Starts a response whose body runs until the connection closes (an SSE stream).
    func openStream(contentType: String) -> Bool {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        return send(Data(head.utf8))
    }

    /// False once the client is gone (or the connection was closed here).
    func send(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        return Self.write(fd, data)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    static func response(status: String, contentType: String?, headers: [String: String] = [:], body: Data?) -> Data {
        var head = "HTTP/1.1 \(status)\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        if status.hasPrefix("401") { head += "WWW-Authenticate: Bearer\r\n" }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body?.count ?? 0)\r\nConnection: close\r\n\r\n"
        var message = Data(head.utf8)
        if let body { message.append(body) }
        return message
    }

    /// Writes all of `data`, through partial writes; false when the peer is gone or too slow.
    @discardableResult
    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return true }
            var left = raw.count
            let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + answerSeconds * 1_000_000_000
            while left > 0 {
                guard clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline else { return false }
                let n = Darwin.write(fd, base, left)
                // EAGAIN is the send timeout (SO_SNDTIMEO): the client stopped reading.
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                left -= n
                base += n
            }
            return true
        }
    }
}

/// The parts of an HTTP/1.1 request the hook listener needs. Bodies must have a Content-Length.
struct HookHTTPRequest: Equatable {
    enum Parse: Equatable {
        case incomplete, invalid, complete(HookHTTPRequest)
    }

    let method: String
    let path: String
    /// Names lowercased.
    let headers: [String: String]
    let body: Data

    /// The path without its query string, which routing ignores.
    var route: String { String(path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }

    /// The request line and headers as soon as they have all arrived, with an empty body.
    static func parseHead(_ data: Data) -> HookHTTPRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              case .complete(let head) = parse(Data(data[data.startIndex..<end.lowerBound]) + Data("\r\n\r\n".utf8), bodyOptional: true)
        else { return nil }
        return head
    }

    static func parse(_ data: Data, bodyOptional: Bool = false) -> Parse {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        let lines = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { return .invalid }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return .invalid }
        let body = data[end.upperBound...]
        guard bodyOptional || body.count >= length else { return .incomplete }
        return .complete(HookHTTPRequest(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(body.prefix(length))))
    }
}
