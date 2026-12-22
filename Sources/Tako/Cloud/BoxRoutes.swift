import Foundation
import Network

/// The two addresses a box can be reached at.
enum BoxRoute: Sendable { case ipv6, ipv4 }

/// Which of a box's addresses answers this Mac. ssh takes ten seconds to give up on an address
/// that swallows everything, and mosh only works over IPv6; two plain TCP connects tell in half a
/// second. They prove nothing about who answers: ssh checks the host key as always.
@MainActor
final class BoxRoutes {
    /// IPv4 is taken only when IPv6 hasn't answered by then. Europe and back is about 200 ms.
    nonisolated static let headStart = 0.5
    /// How long IPv6 is given to answer after all: a lost packet is sent again after a second, and
    /// a box that was just made may take a moment longer to be found over IPv6.
    nonisolated static let patience = 5.0
    nonisolated static let keptFor: TimeInterval = 600

    /// Whether something accepts a connection there in time.
    typealias Answers = @Sendable (_ host: String, _ port: Int, _ seconds: Double) async -> Bool

    /// By IPv6 address, not for the whole network: boat's boxes have public addresses and private
    /// ones, and a new box may answer over IPv4 first.
    private var kept: [String: (route: BoxRoute, until: Date)] = [:]
    private var looking: [String: Task<BoxRoute?, Never>] = [:]
    /// Counts the networks; what was found on an earlier one is dropped.
    private var network = 0
    private var monitor: NWPathMonitor?
    private var knowsNetwork = false
    private let port6: Int
    private let answers: Answers
    private let now: () -> Date

    init(port6: Int = 22, now: @escaping () -> Date = Date.init, answers: @escaping Answers = BoxRoutes.connects) {
        self.port6 = port6
        self.now = now
        self.answers = answers
    }

    /// What was found in the last ten minutes. Nil also when there is only one address.
    func known(_ endpoint: BoxEndpoint) -> BoxRoute? {
        guard let address = endpoint.ipv6, endpoint.host4 != nil, let found = kept[address], now() < found.until else { return nil }
        return found.route
    }

    /// Tries both addresses, unless one is known to work. Nil when neither answers, or when there
    /// is nothing to choose.
    func find(_ endpoint: BoxEndpoint) async -> BoxRoute? {
        guard let host6 = endpoint.ipv6, let host4 = endpoint.host4 else { return nil }
        if let known = known(endpoint) { return known }
        if let task = looking[host6] { return await task.value }
        let mine = network, port4 = endpoint.port4 ?? 22, port6 = port6, answers = answers
        let task = Task { [weak self] () -> BoxRoute? in
            let (events, tell) = AsyncStream.makeStream(of: Event.self)
            let six = Task.detached { await Self.keepTrying(tell) { await answers(host6, port6, $0) } }
            let four = Task.detached { tell.yield(.four(await answers(host4, port4, Self.patience))) }
            let window = Task.detached {
                try? await Task.sleep(for: .seconds(Self.headStart))
                tell.yield(.headStartOver)
            }
            let route = await Self.verdict(events)
            four.cancel()
            window.cancel()
            guard let self else { six.cancel(); return route }
            if self.network == mine {
                self.looking[host6] = nil
                if let route { self.keep(route, host6) }
            }
            if route == .ipv4 {
                Task { if await six.value, self.network == mine { self.keep(.ipv6, host6) } }
            } else {
                six.cancel()
            }
            return route
        }
        looking[host6] = task
        return await task.value
    }

    /// A connection over it failed or ended, so it has to prove itself again.
    func forget(_ endpoint: BoxEndpoint) {
        if let address = endpoint.ipv6 { kept[address] = nil }
    }

    /// Another network, or the Mac slept.
    func forgetAll() {
        network += 1
        kept = [:]
        looking = [:]
    }

    /// Forgets everything whenever this Mac's network changes.
    func watchNetwork() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The first one only says how things are.
                if self.knowsNetwork { self.forgetAll() }
                self.knowsNetwork = true
            }
        }
        monitor.start(queue: .main)
        self.monitor = monitor
    }

    private func keep(_ route: BoxRoute, _ address: String) { kept[address] = (route, now().addingTimeInterval(Self.keptFor)) }

    // MARK: - Looking

    private enum Event: Sendable { case six(Bool), four(Bool), headStartOver }

    nonisolated private static func verdict(_ events: AsyncStream<Event>) async -> BoxRoute? {
        var six: Bool?, four: Bool?, isOver = false
        for await event in events {
            switch event {
            case .six(let answered): six = answered
            case .four(let answered): four = answered
            case .headStartOver: isOver = true
            }
            if six == true { return .ipv6 }
            if four == true, isOver || six == false { return .ipv4 }
            if four == false, six == false { return nil }
        }
        return nil
    }

    /// Tells the first failure at once, and goes on trying until the patience is over.
    nonisolated private static func keepTrying(_ tell: AsyncStream<Event>.Continuation, _ answers: @Sendable (Double) async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(patience)
        while !Task.isCancelled, end.timeIntervalSinceNow > 0 {
            let answered = await answers(end.timeIntervalSinceNow)
            tell.yield(.six(answered))
            if answered { return true }
            try? await Task.sleep(for: .seconds(0.5))
        }
        return false
    }

    /// A TCP connection that is closed again as soon as it stands.
    @Sendable nonisolated static func connects(host: String, port: Int, seconds: Double) async -> Bool {
        guard seconds > 0, let number = UInt16(exactly: port), let port = NWEndpoint.Port(rawValue: number) else { return false }
        let parameters = NWParameters.tcp
        // ssh knows no proxies either.
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let answer = Once()
        return await withTaskCancellationHandler {
            let answered = await withCheckedContinuation { continuation in
                answer.wait(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: answer.give(true)
                    // Refused, or no way there: it would wait for the network to change.
                    case .waiting, .failed, .cancelled: answer.give(false)
                    default: break
                    }
                }
                let queue = DispatchQueue(label: "tako.route")
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + seconds) { answer.give(false) }
            }
            connection.cancel()
            return answered
        } onCancel: {
            answer.give(false)
        }
    }

    /// The first answer counts, also one that comes before anyone waits for it.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        private var given: Bool?

        func wait(_ continuation: CheckedContinuation<Bool, Never>) {
            let early: Bool? = lock.withLock {
                if given == nil { self.continuation = continuation }
                return given
            }
            if let early { continuation.resume(returning: early) }
        }

        func give(_ answer: Bool) {
            let waiting: CheckedContinuation<Bool, Never>? = lock.withLock {
                guard given == nil else { return nil }
                given = answer
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: answer)
        }
    }
}
