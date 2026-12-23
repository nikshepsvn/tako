import Darwin
import Foundation

/// A TCP port one of a box's agents listens on, as the poll found it (`BoxSnapshot`). The box
/// decides what it says here, so only a plain number on an address that `localhost` reaches there
/// is ever taken from it, and nothing of its text goes any further than a comparison.
struct BoxListener: Hashable, Sendable {
    /// Whose it is: the agent's tmux session, or its Tako session id when the process has left the
    /// agent's process tree (`nohup`, `setsid`) but still has its environment.
    var owner: String
    var port: UInt16
    /// Answers on the box's `::1` only.
    var ipv6Only: Bool

    init(owner: String, port: UInt16, ipv6Only: Bool = false) {
        self.owner = owner
        self.port = port
        self.ipv6Only = ipv6Only
    }

    /// `address` as `ss` prints it: "127.0.0.1:5173", "*:3000", "[::1]:5173", "127.0.0.1%lo:80".
    init?(owner: String, address: String) {
        guard let colon = address.lastIndex(of: ":"), let port = Self.port(address[address.index(after: colon)...]) else { return nil }
        let host = address[..<colon].split(separator: "%", maxSplits: 1).first.map { $0.filter { $0 != "[" && $0 != "]" } } ?? ""
        switch host {
        // "*" and "::ffff:…" are IPv6 sockets that take IPv4 as well.
        case "127.0.0.1", "0.0.0.0", "*", "::ffff:127.0.0.1", "::ffff:0.0.0.0": self.init(owner: owner, port: port)
        case "::1", "::": self.init(owner: owner, port: port, ipv6Only: true)
        default: return nil
        }
    }

    /// Digits only (`UInt16("+80")` is 80), no system port, and never the bridge's own.
    static func port(_ text: Substring) -> UInt16? {
        guard (4...5).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }), text.first != "0",
              let port = UInt16(text), port >= 1024, port != ControlLink.boxPort else { return nil }
        return port
    }
}

/// One port of a box opened on this Mac, because the user or an agent opened its page.
struct PortForward: Hashable, Sendable {
    enum Action: String, Sendable { case forward, cancel }

    var remote: UInt16
    var local: UInt16
    var ipv6Only = false

    /// ssh's `-L`: on this Mac's loopback only, never its network.
    var spec: String { "127.0.0.1:\(local):\(ipv6Only ? "[::1]" : "127.0.0.1"):\(remote)" }
}

/// Which port of this Mac a box's port gets.
enum LocalPorts {
    /// Whether nothing on this Mac holds `port` on any address `localhost` may mean. ssh doesn't
    /// tell: it takes 127.0.0.1 beside a server on 0.0.0.0 and answers in its place. Asked by
    /// binding, never by connecting, so no server notices.
    static func isFree(_ port: UInt16) -> Bool { canBind("127.0.0.1", port) && !isShared(port) }

    /// Whether a server of this Mac has come to a port Tako forwards: it can, on 0.0.0.0 or ::1,
    /// and then which of the two `localhost` opens is chance.
    static func isShared(_ port: UInt16) -> Bool { !["0.0.0.0", "::1", "::"].allSatisfy { canBind($0, port) } }

    /// The port it had before, else the box's own number, else the next one that will do; never one
    /// that programs of this Mac look for a service on.
    static func pick(for remote: UInt16, last: UInt16?, mayUse: (UInt16) -> Bool) -> UInt16? {
        let next = (1...200).compactMap { UInt16(exactly: Int(remote) + $0) }
        return ([last, remote].compactMap { $0 } + next).first { !isWellKnown($0) && mayUse($0) }
    }

    /// One nobody could guess or have used before, from those macOS hands out.
    static func random(mayUse: (UInt16) -> Bool) -> UInt16? {
        for _ in 0..<50 {
            if let port = OwnPorts.free().flatMap(UInt16.init(exactly:)), !isWellKnown(port), mayUse(port) { return port }
        }
        return nil
    }

    /// Where local tools expect a database, a cache, a queue, Docker, a model or a debugger, and
    /// send it passwords and data without asking who answers.
    static func isWellKnown(_ port: UInt16) -> Bool { port < 1024 || services.contains(port) }

    private static let services: Set<UInt16> = [
        // SQL databases and their poolers: SQL Server, Oracle, Firebird, MySQL, PostgreSQL, CockroachDB, Supabase.
        1433, 1434, 1521, 3050, 3306, 3307, 33060, 5432, 5433, 6432, 26257, 54321, 54322,
        // Other stores: CouchDB, Redis, Neo4j, InfluxDB, ClickHouse, ArangoDB, Cassandra, Elasticsearch,
        // memcached, MongoDB, RethinkDB, Qdrant, Milvus, Meilisearch, Typesense.
        5984, 6379, 6380, 16379, 26379, 7474, 7687, 8086, 8123, 9000, 8529, 7199, 9042, 9200, 9300,
        11211, 27017, 27018, 27019, 28015, 29015, 6333, 6334, 19530, 7700, 8108,
        // Queues and coordination: MQTT, NATS, AMQP, RabbitMQ's console, Kafka, ActiveMQ, ZooKeeper, etcd, Consul, Vault.
        1883, 8883, 4222, 5671, 5672, 15672, 9092, 9093, 9094, 61613, 61616, 2181, 2379, 2380, 8500, 8200,
        // Docker, Kubernetes, LocalStack; Ollama and LM Studio.
        2375, 2376, 2377, 6443, 10250, 4566, 11434, 1234,
        // Debuggers: Delve, Erlang, Java, adb, Python, Node, Xdebug, Chrome.
        2345, 4369, 5005, 5037, 5678, 5858, 9229, 9230, 9003, 9222,
        // Ways into a machine: SOCKS, NFS, SSH, remote desktop, screen sharing.
        1080, 2049, 2222, 3389, 5900,
    ]

    /// SO_REUSEADDR, as ssh does: connections that just closed don't count, a listener still does.
    private static func canBind(_ host: String, _ port: UInt16) -> Bool {
        let v6 = host.contains(":")
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        // Without IPv6 on this Mac nothing listens there.
        guard fd >= 0 else { return v6 }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var result: Int32
        if v6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            inet_pton(AF_INET6, host, &addr.sin6_addr)
            result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            inet_pton(AF_INET, host, &addr.sin_addr)
            result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        return result == 0 || errno == EADDRNOTAVAIL
    }
}

/// The forwards of one box that somebody asked for, one ssh command at a time over the bridge
/// link's connection. A port that only listens there gets nothing here: a number of this Mac that
/// leads to a box is one that a local program may send a password to, or want for itself.
/// The connection takes its forwards with it when it ends; the next poll after a reconnect puts
/// them back, on the same numbers where those are still free.
@MainActor
final class PortForwarder {
    /// Room for a dozen agents with a page and an API each. A box doesn't get all of this Mac's.
    nonisolated static let limit = 32
    /// How many numbers one opening tries when ssh won't take one.
    private static let tries = 3

    enum Numbers {
        /// The box's own where they are free: the user reads and types them.
        case likeTheBox
        /// For the cloud browser, whose pages see the box's number anyway. On this Mac nobody asked
        /// for the port, and on a known number the user's own browser would open the box's page
        /// there, and send it what it keeps for `localhost`.
        case random
    }

    private let numbers: Numbers
    private let run: @MainActor (PortForward.Action, PortForward) async -> Bool
    private let isFree: (UInt16) -> Bool
    private let isShared: (UInt16) -> Bool
    /// Ports of this Mac that are spoken for though nothing listens on them yet.
    private let isReserved: @MainActor (UInt16) -> Bool
    private let changed: @MainActor () -> Void

    /// Forwards ssh holds, by the box's port.
    private var held: [UInt16: PortForward] = [:]
    /// What the box's agents listen on, and whether each is on IPv6 only.
    private var listening: [UInt16: Bool] = [:]
    /// The box's ports somebody opened, until their server ends or the user closes them.
    private var asked: Set<UInt16> = []
    /// The Mac's port each had last.
    private var last: [UInt16: UInt16] = [:]
    /// What failed since the last poll is left until the next one.
    private var failed: Set<UInt16> = []
    /// Ports of this Mac ssh wouldn't take.
    private var refused: Set<UInt16> = []
    /// Counts connections, so an answer about an old one isn't taken for the new one.
    private var connection = 0
    private var work: Task<Void, Never>?

    init(numbers: Numbers = .likeTheBox, isFree: @escaping (UInt16) -> Bool = LocalPorts.isFree, isShared: @escaping (UInt16) -> Bool = LocalPorts.isShared,
         isReserved: @escaping @MainActor (UInt16) -> Bool = { _ in false },
         run: @escaping @MainActor (PortForward.Action, PortForward) async -> Bool, changed: @escaping @MainActor () -> Void) {
        self.numbers = numbers
        self.isFree = isFree
        self.isShared = isShared
        self.isReserved = isReserved
        self.run = run
        self.changed = changed
    }

    /// The forwards that work now, by the box's port.
    var ready: [PortForward] { held.values.filter { fits($0) }.sorted { $0.remote < $1.remote } }

    /// What the agents listen on, from one poll. Closes what ended, and opens nothing new.
    func listens(_ listeners: [BoxListener]) {
        listening = [:]
        // One that also answers on IPv4 is reached there.
        for listener in listeners { listening[listener.port] = (listening[listener.port] ?? true) && listener.ipv6Only }
        asked.formIntersection(listening.keys)
        failed = []
        // A server of this Mac moved in beside one: that number is the Mac's.
        for forward in held.values where isShared(forward.local) { refused.insert(forward.local) }
        changed()
        settle()
    }

    /// Opens one of the box's ports here. Nil when nothing listens on it, the box has its share of
    /// this Mac's ports, or ssh says no.
    func open(_ remote: UInt16) async -> PortForward? {
        guard listening[remote] != nil, asked.contains(remote) || asked.count < Self.limit else { return nil }
        asked.insert(remote)
        for _ in 0..<Self.tries {
            failed.remove(remote)
            settle()
            await work?.value
            if let forward = held[remote], fits(forward) { return forward }
            // Its server ended or the user closed it meanwhile.
            guard asked.contains(remote), listening[remote] != nil else { return nil }
        }
        close(remote)
        return nil
    }

    func closeAll() {
        asked = []
        failed = []
        changed()
        settle()
    }

    func close(_ remote: UInt16) {
        asked.remove(remote)
        failed.remove(remote)
        changed()
        settle()
    }

    /// The connection ended, and every forward with it. What was open is opened again once the box
    /// is back and still listens.
    func dropped() {
        connection += 1
        held = [:]
        listening = [:]
        refused = []
        changed()
    }

    /// The box stopped, and its servers with it.
    func ended() {
        asked = []
        dropped()
    }

    private func isWanted(_ remote: UInt16) -> Bool { asked.contains(remote) && listening[remote] != nil }

    private func fits(_ forward: PortForward) -> Bool {
        isWanted(forward.remote) && listening[forward.remote] == forward.ipv6Only && !refused.contains(forward.local)
    }

    private func settle() {
        guard work == nil, next() != nil else { return }
        work = Task {
            await runAll()
            work = nil
        }
    }

    private func runAll() async {
        while let (action, forward) = next() {
            let current = connection
            let done = await run(action, forward)
            // Taken after all, or no answer in time: ask for it back, in case it is there.
            if action == .forward, !done, current == connection { _ = await run(.cancel, forward) }
            guard current == connection else { continue }
            switch (action, done) {
            case (.forward, true):
                held[forward.remote] = forward
                last[forward.remote] = forward.local
            case (.cancel, true): held[forward.remote] = nil
            case (.forward, false):
                failed.insert(forward.remote)
                refused.insert(forward.local)
            case (.cancel, false): failed.insert(forward.remote)
            }
            changed()
        }
    }

    /// Closing comes first: it frees numbers.
    private func next() -> (PortForward.Action, PortForward)? {
        let stale = held.values.filter { !fits($0) && !failed.contains($0.remote) }.min { $0.remote < $1.remote }
        if let stale { return (.cancel, stale) }
        for remote in asked.sorted() where isWanted(remote) && held[remote] == nil && !failed.contains(remote) {
            guard let local = number(for: remote) else { continue }
            return (.forward, PortForward(remote: remote, local: local, ipv6Only: listening[remote] ?? false))
        }
        return nil
    }

    private func number(for remote: UInt16) -> UInt16? {
        switch numbers {
        case .likeTheBox: LocalPorts.pick(for: remote, last: last[remote]) { mayUse($0, for: remote) }
        case .random: LocalPorts.random { mayUse($0, for: remote) }
        }
    }

    /// The box's own number is left to the port that has it there, open or not.
    private func mayUse(_ local: UInt16, for remote: UInt16) -> Bool {
        (local == remote || listening[local] == nil) && !refused.contains(local) && !held.values.contains { $0.local == local }
            && !isReserved(local) && isFree(local)
    }
}
