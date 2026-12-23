import Foundation
import Network

/// The one way out for the browsers of a box's agents: a SOCKS5 proxy on this Mac's loopback that asks
/// CloudBrowserReach about every connection and connects to the address it checked, never to a
/// name, so a name that changes its mind between check and use changes nothing. Chromium leaves
/// looking up names to a SOCKS5 proxy, and opens a new connection for every host and port.
///
/// Another program on this Mac that finds the port gets nothing it hasn't already.
final class CloudBrowserProxy: @unchecked Sendable {
    /// Connections one box's pages may hold open; a page seldom needs forty.
    static let maxConnections = 256
    private static let handshakeSeconds = 10.0
    static let connectSeconds = 15
    /// A refusal after a lookup waits for the end of this, or of the next one: a name this network knows is
    /// found in milliseconds and another not, and no list has every router's and company's names.
    static let refusalSeconds = 1.0

    struct Refused: Sendable { var refusal: CloudBrowserReach.Refusal; var at: Date }

    let reach: CloudBrowserReach
    private let queue = DispatchQueue(label: "dev.tako.cloud-browser.proxy", qos: .userInitiated)
    /// Name lookups block: a page asking for a thousand names must not take every thread.
    private let lookups: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let lock = NSLock()
    private var listener: NWListener?
    private var open: [ObjectIdentifier: SocksConnection] = [:]
    private var refusals: [Refused] = []
    private let onRefusal: @Sendable (CloudBrowserReach.Refusal) -> Void

    init(reach: CloudBrowserReach, onRefusal: @escaping @Sendable (CloudBrowserReach.Refusal) -> Void = { _ in }) {
        self.reach = reach
        self.onRefusal = onRefusal
    }

    /// Listens on a free loopback port and says which, or nil when it can't.
    func start() async -> UInt16? {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        lock.withLock { self.listener = listener }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        return await withCheckedContinuation { continuation in
            let answered = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if answered.take() { continuation.resume(returning: listener.port?.rawValue) }
                case .failed, .cancelled: if answered.take() { continuation.resume(returning: nil) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        let (listener, connections) = lock.withLock { () -> (NWListener?, [SocksConnection]) in
            defer { self.listener = nil; open = [:] }
            return (self.listener, Array(open.values))
        }
        listener?.cancel()
        connections.forEach { $0.close() }
    }

    /// Connections open now.
    var openCount: Int { lock.withLock { open.count } }

    /// What was refused since `date`, each once.
    func refused(since date: Date) -> [CloudBrowserReach.Refusal] {
        var seen: Set<CloudBrowserReach.Refusal> = []
        return lock.withLock { refusals }.filter { $0.at >= date && seen.insert($0.refusal).inserted }.map(\.refusal)
    }

    private func accept(_ client: NWConnection) {
        let connection = SocksConnection(client, queue: queue)
        let id = ObjectIdentifier(connection)
        guard lock.withLock({ () -> Bool in
            guard listener != nil, open.count < Self.maxConnections else { return false }
            open[id] = connection
            return true
        }) else { return client.cancel() }
        connection.onClose = { [weak self] in self?.lock.withLock { _ = self?.open.removeValue(forKey: id) } }
        connection.decide = { [weak self] host, port, answer in
            guard let self else { return answer(.refused(.notFound(host: host))) }
            self.lookups.addOperation {
                let start = Date(), verdict = self.reach.verdict(host: host, port: port)
                guard case .refused(let refusal) = verdict else { return answer(verdict) }
                self.note(refusal)
                guard CloudBrowserReach.isLookedUp(host) else { return answer(verdict) }
                self.queue.asyncAfter(deadline: .now() + Self.untilTold(after: Date().timeIntervalSince(start))) { answer(verdict) }
            }
        }
        connection.start(handshakeSeconds: Self.handshakeSeconds)
    }

    static func untilTold(after seconds: TimeInterval) -> TimeInterval {
        (max(0, seconds) / refusalSeconds).rounded(.down) * refusalSeconds + refusalSeconds - max(0, seconds)
    }

    private func note(_ refusal: CloudBrowserReach.Refusal) {
        lock.withLock { refusals = refusals.suffix(49) + [Refused(refusal: refusal, at: Date())] }
        if reach.grant(for: refusal) != nil { onRefusal(refusal) }
    }
}

/// One proxied connection. Everything runs on the proxy's queue.
private final class SocksConnection: @unchecked Sendable {
    private enum Reply: UInt8 { case connected = 0, failed = 1, notAllowed = 2, refused = 5, unsupported = 7 }

    var decide: ((String, UInt16, @escaping @Sendable (CloudBrowserReach.Verdict) -> Void) -> Void)?
    var onClose: (() -> Void)?
    private let client: NWConnection
    private let queue: DispatchQueue
    private var server: NWConnection?
    private var closed = false
    private var finishedDirections = 0
    private var established = false

    init(_ client: NWConnection, queue: DispatchQueue) {
        self.client = client
        self.queue = queue
    }

    func start(handshakeSeconds: Double) {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        client.start(queue: queue)
        queue.asyncAfter(deadline: .now() + handshakeSeconds + Double(CloudBrowserProxy.connectSeconds) * 2) { [weak self] in
            if let self, !self.established { self.close() }
        }
        greeting()
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            client.cancel()
            server?.cancel()
            onClose?()
            decide = nil
        }
    }

    private func read(_ count: Int, _ then: @escaping ([UInt8]) -> Void) {
        client.receive(minimumIncompleteLength: count, maximumLength: count) { [self] data, _, _, error in
            guard error == nil, let data, data.count == count else { return close() }
            then([UInt8](data))
        }
    }

    // MARK: SOCKS5 (RFC 1928), CONNECT without a sign-in

    private func greeting() {
        read(2) { [self] head in
            guard head[0] == 5, head[1] > 0 else { return close() }
            read(Int(head[1])) { [self] methods in
                guard methods.contains(0) else { return close() }
                client.send(content: Data([5, 0]), contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { _ in })
                request()
            }
        }
    }

    private func request() {
        read(4) { [self] head in
            guard head[0] == 5 else { return close() }
            // CONNECT only: no UDP, no listening for others.
            guard head[1] == 1 else { return answer(.unsupported) }
            switch head[3] {
            case 1: read(6) { [self] in connect(IPAddress(bytes: Array($0[0..<4]))?.description, $0.suffix(2)) }
            case 4: read(18) { [self] in connect(IPAddress(bytes: Array($0[0..<16]))?.description, $0.suffix(2)) }
            case 3: read(1) { [self] length in
                read(Int(length[0]) + 2) { [self] in connect(String(bytes: $0.dropLast(2), encoding: .utf8), $0.suffix(2)) }
            }
            default: answer(.unsupported)
            }
        }
    }

    private func connect(_ host: String?, _ port: ArraySlice<UInt8>) {
        let port = port.reduce(UInt16(0)) { $0 << 8 | UInt16($1) }
        guard let host, !host.isEmpty, port > 0 else { return answer(.failed) }
        decide?(host, port) { [self] verdict in
            queue.async { [self] in
                guard !closed else { return }
                switch verdict {
                // One reply for every reason: a page can tell them apart.
                case .refused: answer(.notAllowed)
                case .box(let local): dial([.localhost], local)
                case .open(let addresses): dial(addresses, port)
                }
            }
        }
    }

    /// Tries the addresses in turn, by number.
    private func dial(_ addresses: [IPAddress], _ port: UInt16) {
        guard let address = addresses.first, let target = NWEndpoint.Port(rawValue: port) else { return answer(.refused) }
        let data = Data(address.bytes)
        guard let host: NWEndpoint.Host = address.isV4 ? IPv4Address(data).map({ .ipv4($0) }) : IPv6Address(data).map({ .ipv6($0) }) else {
            return answer(.failed)
        }
        let options = NWProtocolTCP.Options()
        options.connectionTimeout = CloudBrowserProxy.connectSeconds
        options.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.preferNoProxies = true
        let server = NWConnection(host: host, port: target, using: parameters)
        self.server = server
        let settled = OnceFlag()
        let next = { [self] in
            guard settled.take(), !closed else { return }
            server.cancel()
            dial(Array(addresses.dropFirst()), port)
        }
        server.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                guard settled.take(), !closed else { return }
                established = true
                answer(.connected)
                relay(from: client, to: server)
                relay(from: server, to: client)
            // Waiting is how a refused connection looks: it would try again for as long as it is let.
            case .waiting, .failed: if established { close() } else { next() }
            case .cancelled: if established { close() }
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + .seconds(CloudBrowserProxy.connectSeconds)) { next() }
        server.start(queue: queue)
    }

    private func answer(_ reply: Reply) {
        client.send(content: Data([5, reply.rawValue, 0, 1, 0, 0, 0, 0, 0, 0]), contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { [self] _ in
            if reply != .connected { close() }
        })
    }

    /// Reads on only once what it read was taken, so a slow side slows the other.
    private func relay(from source: NWConnection, to sink: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [self] data, _, ended, error in
            guard error == nil else { return close() }
            let passOn = data?.isEmpty == false
            guard passOn || ended else { return relay(from: source, to: sink) }
            // One stream from first to last: an end sent in a context of its own waits for good for
            // what went before it, and the page's last bytes with it.
            sink.send(content: data, contentContext: .defaultStream, isComplete: ended, completion: .contentProcessed { [self] error in
                guard error == nil else { return close() }
                guard ended else { return relay(from: source, to: sink) }
                finishedDirections += 1
                if finishedDirections == 2 { close() }
            })
        }
    }
}
