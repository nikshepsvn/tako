import Foundation
import Network

/// A WebSocket to Chromium's DevTools port, or the gate's side of one from a helper. Texts are
/// handed on in order on `queue`.
final class DevToolsSocket: @unchecked Sendable {
    /// A page's text or a screenshot in one message.
    static let maxMessageBytes = 64 << 20
    /// What may lie here untaken before whoever fills it waits, and the most there is ever room for:
    /// one more message of any size, and Tako's own few.
    static let mostHeld = 1 << 20, mostWaiting = maxMessageBytes + (16 << 20)

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var closed = false, isWatched = false
    private var waitingBytes = 0, takenBytes = 0
    private var onTaken: (() -> Void)?
    /// Where what this one reads goes. It reads on only once that one has taken what it was given: a
    /// page can send faster than anyone reads, and all of it would pile up in Tako. So it waits in
    /// Chromium, in this connection's own queue; another page's is another connection.
    weak var feeds: DevToolsSocket?
    /// How long that one may take nothing at all: Chromium keeps hundreds of megabytes for this
    /// connection, and only its end frees them.
    var patience: TimeInterval = 20
    var onText: ((Data) -> Void)?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    convenience init(url: URL, queue: DispatchQueue) {
        self.init(NWConnection(to: .url(url), using: Self.parameters()), queue: queue)
    }

    static func parameters(_ configure: (NWProtocolWebSocket.Options) -> Void = { _ in }) -> NWParameters {
        let socket = NWProtocolWebSocket.Options()
        socket.autoReplyPing = true
        socket.maximumMessageSize = maxMessageBytes
        configure(socket)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        parameters.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
        return parameters
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled, .waiting: self?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func send(_ data: Data) {
        waitingBytes += data.count
        guard waitingBytes <= Self.mostWaiting else { return finish() }
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.finish(); return }
            self?.taken(data.count)
        })
    }

    private func taken(_ bytes: Int) {
        waitingBytes -= bytes
        takenBytes += bytes
        guard waitingBytes <= Self.mostHeld, let next = onTaken else { return }
        onTaken = nil
        next()
    }

    func close() { queue.async { [self] in finish() } }

    private func finish() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?()
        onText = nil
        onClose = nil
        onTaken = nil
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.closed else { return }
            let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, let frame, frame.opcode != .close else { return self.finish() }
            if frame.opcode == .text, let data { self.onText?(data) }
            if let feeds = self.feeds, feeds.waitingBytes > Self.mostHeld {
                feeds.onTaken = { [weak self] in self?.receive() }
                feeds.watch(every: self.patience)
            } else {
                self.receive()
            }
        }
    }

    /// Ends when nothing at all was taken in one such time, for as long as somebody waits for it: it may
    /// take a little first and stop then.
    private func watch(every seconds: TimeInterval) {
        guard !isWatched else { return }
        isWatched = true
        let before = takenBytes
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            self.isWatched = false
            guard self.onTaken != nil else { return }
            if self.takenBytes == before { self.finish() } else { self.watch(every: seconds) }
        }
    }

    /// Listens on a free loopback port for connections that aren't a page's: those can open sockets to
    /// loopback too, but always say so with an Origin. Only for those that name the `secret`.
    static func listen(on queue: DispatchQueue, secret: (header: String, value: String),
                       accept: @escaping @Sendable (NWConnection) -> Void) async -> NWListener? {
        let parameters = parameters { options in
            options.setClientRequestHandler(queue) { _, headers in
                func has(_ name: String, _ value: String? = nil) -> Bool {
                    headers.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame && (value == nil || $0.value == value) }
                }
                return NWProtocolWebSocket.Response(status: has(secret.header, secret.value) && !has("Origin") ? .accept : .reject, subprotocol: nil)
            }
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        listener.newConnectionHandler = accept
        return await withCheckedContinuation { continuation in
            let answered = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if answered.take() { continuation.resume(returning: listener) }
                case .failed, .cancelled: if answered.take() { continuation.resume(returning: nil) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// The address of Chromium's own DevTools socket, which speaks for the whole browser.
    static func browserAddress(port: Int) async -> URL? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/version") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let version = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (version["webSocketDebuggerUrl"] as? String).flatMap(URL.init(string:))
    }
}
