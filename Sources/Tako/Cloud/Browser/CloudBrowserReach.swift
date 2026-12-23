import Darwin
import Foundation

/// An IPv4 or IPv6 address as numbers. An IPv6 address that only wraps an IPv4 one is kept as
/// that IPv4 address, so there is one way to write each and the rules below can't be sidestepped.
struct IPAddress: Hashable, Sendable, CustomStringConvertible {
    let bytes: [UInt8]

    init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = Self.unwrapped(bytes)
    }

    /// Only the plain forms ("192.168.1.1", "fe80::1", "[::1]"): anything else is a name to look up.
    init?(_ text: String) {
        let text = text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()) : text
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            self.init(bytes: withUnsafeBytes(of: &v4) { Array($0) })
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            self.init(bytes: withUnsafeBytes(of: &v6) { Array($0) })
        } else {
            return nil
        }
    }

    init?(_ address: UnsafePointer<sockaddr>) {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            self.init(bytes: withUnsafeBytes(of: &value) { Array($0) })
        case AF_INET6:
            var value = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            self.init(bytes: withUnsafeBytes(of: &value) { Array($0) })
        default: return nil
        }
    }

    static let localhost = IPAddress("127.0.0.1")!

    var isV4: Bool { bytes.count == 4 }

    var description: String {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        _ = bytes.withUnsafeBytes { inet_ntop(isV4 ? AF_INET : AF_INET6, $0.baseAddress, &text, socklen_t(text.count)) }
        return String(cString: text)
    }

    /// The IPv4 address inside ::a.b.c.d, ::ffff:a.b.c.d (mapped), ::ffff:0:a.b.c.d (translated) and
    /// 64:ff9b::a.b.c.d (NAT64, which a network without IPv4 hands out for real addresses).
    private static func unwrapped(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count == 16 else { return bytes }
        let head = Array(bytes[0..<12]), tail = Array(bytes[12...])
        let zeros = [UInt8](repeating: 0, count: 8)
        if head == zeros + [0, 0, 0xff, 0xff] || head == zeros + [0xff, 0xff, 0, 0] { return tail }
        if head == zeros + [0, 0, 0, 0], tail != [0, 0, 0, 0], tail != [0, 0, 0, 1] { return tail }
        if head == [0x00, 0x64, 0xff, 0x9b] + zeros { return tail }
        return bytes
    }

    func isIn(_ network: IPAddress, _ prefix: Int) -> Bool {
        guard bytes.count == network.bytes.count else { return false }
        for index in 0..<bytes.count {
            let bits = min(8, max(0, prefix - index * 8))
            guard bits > 0 else { return true }
            let mask = UInt8(truncatingIfNeeded: 0xff00 >> bits)
            if bytes[index] & mask != network.bytes[index] & mask { return false }
        }
        return true
    }

    /// This machine itself, however it is written.
    var isLoopback: Bool {
        isV4 ? bytes[0] == 127 || bytes == [0, 0, 0, 0] : bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
    }

    /// Where machines hand out credentials to whatever runs on them (169.254.169.254 and its kin).
    /// Never opened, not even by the user's click.
    var isLinkLocal: Bool { isV4 ? bytes[0] == 169 && bytes[1] == 254 : bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 }

    /// An address of the open internet. For IPv6 that is one range, less the parts of it that
    /// carry another address inside (6to4, Teredo) or are for documentation.
    var isPublic: Bool {
        let refused = isV4 ? Self.privateV4 : Self.privateV6
        guard isV4 || bytes[0] & 0xe0 == 0x20 else { return false }
        return !refused.contains { isIn($0.0, $0.1) }
    }

    private static let privateV4 = networks([
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
        "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
        // Azure's address for its machines' own metadata, though the range is public.
        "168.63.129.16/32",
    ])
    private static let privateV6 = networks(["2001::/23", "2001:db8::/32", "2002::/16", "3fff::/20"])

    private static func networks(_ list: [String]) -> [(IPAddress, Int)] {
        list.compactMap { text in
            let parts = text.split(separator: "/")
            return IPAddress(String(parts[0])).map { ($0, Int(parts[1])!) }
        }
    }
}

/// The networks this Mac is on. Home networks give every machine a public IPv6 address, so the
/// neighbours, and this Mac itself, can't be told from the internet by the address alone.
struct OwnNetworks: Sendable {
    var networks: [(address: IPAddress, prefix: Int)]
    /// Asked for only when an IPv6 address is to be judged. May block.
    var translated: @Sendable () -> [TranslatedNetwork] = { [] }

    /// A home is given up to a /48 and splits it among its networks, of which this Mac sees one.
    private static let homePrefix = 48

    func covers(_ address: IPAddress) -> Bool {
        networks.contains { address.isIn($0.address, $0.address.isV4 || !$0.address.isPublic ? $0.prefix : min($0.prefix, Self.homePrefix)) }
    }

    /// The address a connection to this one ends at, as far as this network tells.
    func leads(_ address: IPAddress) -> IPAddress {
        guard !address.isV4 else { return address }
        return translated().lazy.compactMap { $0.inner(address) }.first ?? address
    }

    @Sendable static func current() -> OwnNetworks {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return OwnNetworks(networks: []) }
        defer { freeifaddrs(list) }
        var found: [(IPAddress, Int)] = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let interface = entry?.pointee, let raw = interface.ifa_addr, let address = IPAddress(raw) else { continue }
            let width = address.bytes.count * 8
            // An IPv4 netmask's sockaddr may carry no family, so its length is read off the address's.
            var prefix = width
            if let mask = interface.ifa_netmask {
                let offset = address.isV4 ? MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)! : MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr)!
                let length = max(0, min(Int(mask.pointee.sa_len) - offset, address.bytes.count))
                let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(mask) + offset, count: length)
                prefix = bytes.reduce(0) { $0 + $1.nonzeroBitCount }
            }
            // The whole internet on one interface (a VPN written that way) says nothing about it.
            found.append((address, prefix == 0 ? width : prefix))
        }
        let own = found.map(\.0)
        if let router = RouterAddress.shared.current() { found.append((router, 32)) }
        return OwnNetworks(networks: found, translated: { TranslatedNetwork.current(on: own) })
    }
}

/// Where the browser of a box's agents may connect, decided for every connection Chromium makes
/// for it: each page, redirect, script, image, socket and worker comes through here by name and
/// port (CloudBrowserProxy), and connects to exactly the address that was checked.
///
/// A box runs whatever its packages bring, so its browser gets the internet, as the box itself has
/// it, and the dev servers of that same box. Not this Mac, its network, or what it alone can see.
struct CloudBrowserReach: Sendable {
    enum Verdict: Equatable, Sendable {
        /// Any of these addresses, at the port asked for.
        case open([IPAddress])
        /// This port of this Mac, which Tako forwards to the box.
        case box(UInt16)
        case refused(Refusal)
    }

    enum Refusal: Equatable, Hashable, Sendable {
        /// `localhost` at a port the box's agents don't listen on, as far as Tako has seen.
        case notOnBox(UInt16)
        /// This Mac's network, or an address that is nobody's on the internet.
        case local(host: String, IPAddress, UInt16)
        case notFound(host: String)
    }

    /// An address the user opened with a click, by number: a name could point elsewhere tomorrow.
    struct Grant: Hashable, Sendable { var address: IPAddress; var port: UInt16 }

    /// This Mac's port that leads to `port` of the box, or nil. May block, as a name lookup does.
    var forward: @Sendable (_ port: UInt16) -> UInt16?
    var lookUp: @Sendable (_ host: String) -> [IPAddress] = Self.resolve
    var ownNetworks: @Sendable () -> OwnNetworks = OwnNetworks.current
    var grants: @Sendable () -> Set<Grant> = { [] }
    /// Ports Tako itself listens on.
    var isTakos: @Sendable (_ port: UInt16) -> Bool

    /// May block on a name lookup.
    func verdict(host: String, port: UInt16) -> Verdict {
        let name = Self.plain(host)
        // On the box, `localhost` is the box.
        if name == "localhost" || name.hasSuffix(".localhost") { return loopback(port) }
        let address = IPAddress(name)
        // Not even looked up: a name that is there is refused in milliseconds and one that isn't in
        // seconds, and by that a page could learn what this network has.
        if address == nil, Self.isOnlyLocal(name) { return .refused(.notFound(host: host)) }
        let addresses = address.map { [$0] } ?? lookUp(name)
        guard let first = addresses.first else { return .refused(.notFound(host: host)) }
        // A name for the machine itself, such as app.lvh.me: the box's, too.
        if addresses.allSatisfy(\.isLoopback) { return loopback(port) }
        let own = ownNetworks(), granted = grants()
        let open = addresses.filter { address in
            let end = own.leads(address)
            if end.isPublic, !own.covers(end) { return true }
            return granted.contains(Grant(address: end, port: port)) && mayBeGranted(end, port)
        }
        return open.isEmpty ? .refused(.local(host: host, own.leads(addresses.first { !$0.isLoopback } ?? first), port)) : .open(open)
    }

    /// Endings no name of the internet has: kept for local use, or what routers and companies call
    /// their own machines. A single word is completed by the network's own domain.
    private static let localEndings = [
        "local", "localdomain", "localnet", "home.arpa", "internal", "intranet", "private", "corp", "home", "lan",
        // Names routers answer themselves, or give the machines behind them.
        "fritz.box", "fritz.nas", "speedport.ip", "easy.box", "o2.box", "congstar.box", "attlocal.net", "2wire.net", "mshome.net", "mynetworksettings.com",
        "routerlogin.net", "routerlogin.com", "orbilogin.net", "orbilogin.com", "mywifiext.net", "router.asus.com", "asusrouter.com", "linksyssmartwifi.com",
        "tplinkwifi.net", "tplinklogin.net", "tplinkmodem.net", "tplinkrepeater.net", "tplinkextender.net", "miwifi.com", "mafreebox.freebox.fr", "mabbox.bytel.fr",
    ]

    static func isOnlyLocal(_ name: String) -> Bool {
        !name.contains(".") || localEndings.contains { name == $0 || name.hasSuffix("." + $0) }
    }

    /// Whether `verdict` asks this Mac's network about the host, so that the time it takes says something.
    static func isLookedUp(_ host: String) -> Bool {
        let name = plain(host)
        return name != "localhost" && !name.hasSuffix(".localhost") && IPAddress(name) == nil && !isOnlyLocal(name)
    }

    private static func plain(_ host: String) -> String {
        var name = host.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }

    private func loopback(_ port: UInt16) -> Verdict {
        if let local = forward(port) { return .box(local) }
        if grants().contains(Grant(address: .localhost, port: port)), mayBeGranted(.localhost, port) { return .open([.localhost]) }
        return .refused(.notOnBox(port))
    }

    /// What a refusal could be opened to, if the user may open it at all.
    func grant(for refusal: Refusal) -> Grant? {
        let grant: Grant
        switch refusal {
        case .notOnBox(let port): grant = Grant(address: .localhost, port: port)
        case .local(_, let address, let port): grant = Grant(address: address, port: port)
        case .notFound: return nil
        }
        return mayBeGranted(grant.address, grant.port) ? grant : nil
    }

    private func mayBeGranted(_ address: IPAddress, _ port: UInt16) -> Bool {
        if address.isLinkLocal { return false }
        // Tako listens on loopback, but a wildcard listener also answers on the Mac's other addresses.
        return !isTakos(port)
    }

    /// Every address the name has. Blocks.
    @Sendable static func resolve(_ host: String) -> [IPAddress] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var found: [IPAddress] = []
        for entry in sequence(first: list, next: { $0?.pointee.ai_next }) {
            guard let raw = entry?.pointee.ai_addr, let address = IPAddress(raw), !found.contains(address) else { continue }
            found.append(address)
        }
        return found
    }
}

extension CloudBrowserReach.Refusal {
    /// For the agent, whose tool shows only that the connection failed. Names nothing it didn't ask for.
    var explanation: String {
        switch self {
        case .notOnBox(let port):
            return "localhost:\(port) was not opened: in this browser localhost is your box, and Tako sees no server of an agent on port \(port) there. "
                + "Start it, or give Tako some seconds to notice one you just started. The user's Mac has its own localhost, which you can't reach"
        // One answer for both: which names this network has, and where, is not the box's to know.
        case .local(let host, _, _), .notFound(let host):
            return "\(host.prefix(100)) was not opened: it isn't an address on the internet. A browser of a cloud agent opens the internet "
                + "and its own box, and nothing on the user's network"
        }
    }

    /// For the user's menu.
    var address: String {
        switch self {
        case .notOnBox(let port): return "localhost:\(port) on this Mac"
        case .local(_, let address, let port): return address.isV4 ? "\(address):\(port)" : "[\(address)]:\(port)"
        case .notFound(let host): return host
        }
    }
}
