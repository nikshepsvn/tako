import Foundation
import Network

/// Carries a DevToolsGate: listens on loopback for one agent's helper, and passes what the gate
/// lets through to Chromium. Takes one connection, from whoever knows the secret and isn't a page
/// (pages can open sockets to loopback too, but always say so with an Origin).
final class DevToolsGateServer: @unchecked Sendable {
    static let secretHeader = "X-Tako-Gate"

    let secret = UUID().uuidString
    private let browser: URL
    private let queue = DispatchQueue(label: "dev.tako.cloud-browser.gate", qos: .userInitiated)
    // On `queue`.
    private var gate: DevToolsGate
    private var listener: NWListener?
    private var client: DevToolsSocket?
    private var upstream: DevToolsSocket?
    private var dialogs: [String] = []
    private var closed = false
    /// Called once, on `queue`, when it closes for whatever reason. Set before it starts.
    var onClose: (@Sendable () -> Void)?

    init(tabs: [DevToolsGate.Tab], browser: URL) {
        gate = DevToolsGate(tabs: tabs)
        self.browser = browser
    }

    /// The port it listens on, or nil when it can't.
    func start() async -> UInt16? {
        guard let listener = await DevToolsSocket.listen(on: queue, secret: (Self.secretHeader, secret), accept: { [weak self] in self?.accept($0) })
        else { return nil }
        return queue.sync {
            self.listener = listener
            return listener.port?.rawValue
        }
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            listener?.cancel()
            listener = nil
            client?.close()
            upstream?.close()
            onClose?()
        }
    }

    func add(_ tab: DevToolsGate.Tab) { queue.async { [self] in deliver(gate.add(tab), nil, toBrowser: true) } }
    func remove(_ tab: DevToolsGate.Tab) { queue.async { [self] in gate.remove(tab) } }
    func watch(for text: String) { queue.sync { gate.watch(for: text) } }
    var marked: DevToolsGate.Tab? { queue.sync { gate.marked } }

    /// The dialogs pages opened since the last time, which Tako answered.
    func takeDialogs() -> [String] { queue.sync { defer { dialogs = [] }; return dialogs } }

    private func accept(_ connection: NWConnection) {
        guard client == nil, !closed else { return connection.cancel() }
        let client = DevToolsSocket(connection, queue: queue), upstream = DevToolsSocket(url: browser, queue: queue)
        self.client = client
        self.upstream = upstream
        client.feeds = upstream
        upstream.feeds = client
        client.onText = { [weak self] in self?.fromClient($0) }
        upstream.onText = { [weak self] in self?.fromBrowser($0) }
        client.onClose = { [weak self] in self?.close() }
        upstream.onClose = { [weak self] in self?.close() }
        upstream.start()
        client.start()
    }

    private func fromClient(_ data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        deliver(gate.fromClient(message), data, toBrowser: true)
    }

    private func fromBrowser(_ data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        // Tako answers these itself; to the helper an open dialog would bar every other tool.
        if message["method"] as? String == "Page.javascriptDialogOpening" {
            let params = message["params"] as? [String: Any]
            // Told once per session on the page.
            let dialog = "\(params?["type"] as? String ?? "dialog") \"\((params?["message"] as? String ?? "").prefix(300))\""
            if dialogs.count < 5, dialogs.last != dialog { dialogs.append(dialog) }
            return
        }
        if message["method"] as? String == "Page.javascriptDialogClosed" { return }
        deliver(gate.fromBrowser(message), data, toBrowser: false)
    }

    private func deliver(_ output: DevToolsGate.Output, _ message: Data?, toBrowser: Bool) {
        output.toBrowser.forEach { upstream?.send(BridgeRouter.json($0)) }
        if output.pass, let message { (toBrowser ? upstream : client)?.send(message) }
        output.toClient.forEach { client?.send(BridgeRouter.json($0)) }
    }
}
