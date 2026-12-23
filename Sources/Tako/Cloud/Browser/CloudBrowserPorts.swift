import Foundation

/// Which port of this Mac leads to a port of the box, for the proxy's lookups. Asking opens the
/// port, which can take ssh many seconds, and a page asks for several things at once: those that
/// want the same port wait for one answer, and a no holds for a moment.
final class CloudBrowserPorts: @unchecked Sendable {
    /// A server the agent has only just started is asked about again soon.
    static let holdsNo: TimeInterval = 2

    private let ask: @Sendable (UInt16) -> UInt16?
    private let now: @Sendable () -> Date
    private let state = NSCondition()
    private var asking: Set<UInt16> = []
    private var refused: [UInt16: Date] = [:]

    init(now: @escaping @Sendable () -> Date = { Date() }, ask: @escaping @Sendable (UInt16) -> UInt16?) {
        self.now = now
        self.ask = ask
    }

    /// Blocks: never on the main thread.
    func lead(to port: UInt16) -> UInt16? {
        state.lock()
        while asking.contains(port) { state.wait() }
        let time = now()
        refused = refused.filter { time.timeIntervalSince($0.value) < Self.holdsNo }
        guard refused[port] == nil else {
            state.unlock()
            return nil
        }
        asking.insert(port)
        state.unlock()
        let local = ask(port)
        state.lock()
        asking.remove(port)
        if local == nil { refused[port] = now() }
        state.broadcast()
        state.unlock()
        return local
    }
}
