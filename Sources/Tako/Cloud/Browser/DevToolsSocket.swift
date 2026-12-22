import Foundation
import Network

/// A WebSocket to Chromium's DevTools port, or the gate's side of one from a helper. Texts are
/// handed on in order on `queue`.
final class DevToolsSocket: @unchecked Sendable {
    /// A page's text or a screenshot in one message.
    static let maxMessageBytes = 64 << 20

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var closed = false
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
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish() }
        })
    }

    func close() { queue.async { [self] in finish() } }

    private func finish() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?()
        onText = nil
        onClose = nil
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.closed else { return }
            let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, let frame, frame.opcode != .close else { return self.finish() }
            if frame.opcode == .text, let data { self.onText?(data) }
            self.receive()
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
