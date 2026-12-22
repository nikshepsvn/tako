import Foundation
import Network

/// Carries UserPagesGate: chrome-devtools-mcp connects here, and each of its connections has one of
/// its own to Chromium behind it.
final class UserPagesGateServer: @unchecked Sendable {
    /// Larger messages are first looked at from the outside (`isPageAnswer`).
    private static let large = 256 << 10

    private let browserPort: Int
    private let queue = DispatchQueue(label: "dev.tako.user-pages-gate", qos: .userInitiated)
    // On `queue`.
    private var listener: NWListener?
    private var passages: [ObjectIdentifier: Passage] = [:]
    private var closed = false

    private final class Passage {
        var gate = UserPagesGate()
        let client: DevToolsSocket, browser: DevToolsSocket
        init(client: DevToolsSocket, browser: DevToolsSocket) { (self.client, self.browser) = (client, browser) }

        func deliver(_ output: DevToolsOutput, _ message: Data, toBrowser: Bool) {
            if output.pass { (toBrowser ? browser : client).send(message) }
            output.toBrowser.forEach { browser.send(Self.json($0)) }
            output.toClient.forEach { client.send(Self.json($0)) }
        }

        static func json(_ message: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: message)) ?? Data("{}".utf8) }
    }

    init(browserPort: Int) { self.browserPort = browserPort }

    /// The address to give chrome-devtools-mcp, or nil when it can't listen.
    func start() async -> String? {
        guard let listener = await DevToolsSocket.listen(on: queue, accept: { [weak self] in self?.accept($0) }), let port = listener.port else { return nil }
        queue.sync { closed ? listener.cancel() : (self.listener = listener) }
        return "ws://127.0.0.1:\(port.rawValue)/"
    }

    func close() {
        queue.async { [self] in
            closed = true
            listener?.cancel()
            listener = nil
            for passage in passages.values {
                passage.client.close()
                passage.browser.close()
            }
            passages = [:]
        }
    }

    /// Chromium's address is asked for each time: it has a new one after a restart.
    private func accept(_ connection: NWConnection) {
        Task { [self] in
            guard let address = await DevToolsSocket.browserAddress(port: browserPort) else { return connection.cancel() }
            queue.async { [self] in closed ? connection.cancel() : join(connection, address) }
        }
    }

    private func join(_ connection: NWConnection, _ address: URL) {
        let passage = Passage(client: DevToolsSocket(connection, queue: queue), browser: DevToolsSocket(url: address, queue: queue))
        let id = ObjectIdentifier(passage)
        passages[id] = passage
        let end = { [weak self, weak passage] in
            passage?.client.close()
            passage?.browser.close()
            self?.passages[id] = nil
        }
        passage.client.onClose = end
        passage.browser.onClose = end
        passage.client.onText = { [weak passage] data in
            guard let passage, let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            passage.deliver(passage.gate.fromClient(message), data, toBrowser: true)
        }
        passage.browser.onText = { [weak passage] data in
            guard let passage else { return }
            if data.count > Self.large, passage.gate.isPageAnswer(data) { return passage.client.send(data) }
            guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            passage.deliver(passage.gate.fromBrowser(message), data, toBrowser: false)
            if passage.gate.failed { end() }
        }
        passage.browser.start()
        passage.browser.send(Passage.json(passage.gate.opening()))
        passage.client.start()
    }
}
