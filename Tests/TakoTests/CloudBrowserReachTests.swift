import XCTest
@testable import Tako

/// Where a cloud agent's browser may connect: decided by address, for every connection, in the
/// proxy it can't go around.
final class CloudBrowserReachTests: XCTestCase {
    private func reach(names: [String: [String]] = [:], grants: Set<CloudBrowserReach.Grant> = []) -> CloudBrowserReach {
        CloudBrowserReach(
            // The box's 3000 is forwarded as this Mac's 41000.
            forward: { $0 == 3000 ? 41_000 : nil },
            lookUp: { host in (names[host] ?? []).compactMap { IPAddress($0) } },
            ownNetworks: { OwnNetworks(networks: [(IPAddress("2600:1700:1:2::1")!, 64), (IPAddress("81.2.69.10")!, 24)]) },
            grants: { grants },
            isTakos: { $0 == 9339 })
    }

    func testEveryKindOfPrivateAddressIsRefused() {
        let refused = [
            "10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.1.1", "100.64.0.1", "0.1.2.3", "192.0.0.1", "198.18.0.1",
            "224.0.0.251", "239.255.255.250", "255.255.255.255", "240.0.0.1",
            // Clouds' addresses for a machine's own credentials.
            "169.254.169.254", "169.254.170.2", "100.100.100.200", "168.63.129.16", "fd00:ec2::254",
            "fe80::1", "fc00::1", "fdab::1", "ff02::1", "2001:db8::1", "2001:0:1::1",
            // An IPv4 address inside an IPv6 one.
            "::ffff:192.168.1.1", "[::ffff:10.0.0.1]", "::192.168.1.1", "64:ff9b::a9fe:a9fe", "2002:c0a8:0101::1",
            // This Mac's own networks, though their addresses are public.
            "2600:1700:1:2::9", "81.2.69.77",
        ]
        for address in refused {
            guard case .refused(.local) = reach().verdict(host: address, port: 80) else { return XCTFail("\(address) was let through") }
        }
    }

    func testThePublicInternetIsOpen() {
        for address in ["93.184.216.34", "1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111", "64:ff9b::5db8:d822"] {
            guard case .open = reach().verdict(host: address, port: 443) else { return XCTFail("\(address) was refused") }
        }
    }

    func testLocalhostIsTheBoxHoweverItIsWritten() {
        let names = ["app.lvh.test": ["127.0.0.1", "::1"]]
        for host in ["localhost", "LOCALHOST.", "app.localhost", "127.0.0.1", "127.8.8.8", "::1", "[::1]", "0.0.0.0", "::", "::ffff:127.0.0.1", "app.lvh.test"] {
            XCTAssertEqual(reach(names: names).verdict(host: host, port: 3000), .box(41_000), host)
            // Not this Mac's: Chromium's DevTools, or any server of the user's.
            for port: UInt16 in [9339, 5432, 41_001] { XCTAssertEqual(reach(names: names).verdict(host: host, port: port), .refused(.notOnBox(port)), host) }
        }
    }

    func testANameIsJudgedByWhatItResolvesTo() {
        let names = ["router.test": ["192.168.1.1"], "metadata.test": ["169.254.169.254"], "mixed.test": ["10.0.0.1", "93.184.216.34"], "sly.test": ["127.0.0.1", "192.168.1.1"]]
        for host in ["router.test", "metadata.test", "sly.test"] {
            guard case .refused(.local) = reach(names: names).verdict(host: host, port: 80) else { return XCTFail(host) }
        }
        XCTAssertEqual(reach(names: names).verdict(host: "mixed.test", port: 80), .open([IPAddress("93.184.216.34")!]), "only the address that passed is dialled")
        XCTAssertEqual(reach().verdict(host: "nowhere.test", port: 80), .refused(.notFound(host: "nowhere.test")))
    }

    func testAClickOpensOneAddressAndNeverTheOnesThatMatterMost() {
        let router = CloudBrowserReach.Refusal.local(host: "router.test", IPAddress("192.168.1.1")!, 80)
        let grant = reach().grant(for: router)
        XCTAssertEqual(grant, .init(address: IPAddress("192.168.1.1")!, port: 80))
        let open = reach(grants: [grant!])
        XCTAssertEqual(open.verdict(host: "192.168.1.1", port: 80), .open([IPAddress("192.168.1.1")!]))
        XCTAssertNotEqual(open.verdict(host: "192.168.1.1", port: 22), .open([IPAddress("192.168.1.1")!]))
        XCTAssertNotEqual(open.verdict(host: "192.168.1.2", port: 80), .open([IPAddress("192.168.1.2")!]))
        XCTAssertNil(reach().grant(for: .local(host: "x", IPAddress("169.254.169.254")!, 80)), "metadata can't be opened")
        XCTAssertNil(reach().grant(for: .notOnBox(9339)), "Tako's own listeners can't be opened")
        XCTAssertEqual(reach(grants: [.init(address: .localhost, port: 9339)]).verdict(host: "localhost", port: 9339), .refused(.notOnBox(9339)))
        XCTAssertEqual(reach(grants: [.init(address: .localhost, port: 5432)]).verdict(host: "localhost", port: 5432), .open([.localhost]))
    }

    func testTheWholeHomeIsTheUsersOwn() {
        // This Mac is on one /64 of the home's; its router has another, and a public IPv4 address.
        let translated = TranslatedNetwork(answer: IPAddress("2600:1700:64::c000:aa")!)
        var reach = reach()
        reach.ownNetworks = {
            OwnNetworks(networks: [(IPAddress("2600:1700:aa:bb00::5")!, 64), (IPAddress("192.168.1.5")!, 24), (IPAddress("73.20.30.40")!, 32)],
                        translated: { [translated].compactMap { $0 } })
        }
        for address in ["2600:1700:aa:bb00::9", "2600:1700:aa:bb01::9", "73.20.30.40", "2600:1700:64::c0a8:101", "2600:1700:64::4914:1e28",
                        "2600:1700:64::7f00:1", "2600:1700:64::a9fe:a9fe"] {
            guard case .refused(.local) = reach.verdict(host: address, port: 80) else { XCTFail("\(address) was let through"); continue }
        }
        for address in ["2600:1700:ab::1", "73.20.30.41", "2600:1700:64::5db8:d822"] {
            XCTAssertEqual(reach.verdict(host: address, port: 80), .open([IPAddress(address)!]), address)
        }
        // What is asked about, and opened, is where it leads.
        guard case .refused(let metadata) = reach.verdict(host: "2600:1700:64::a9fe:a9fe", port: 80) else { return XCTFail("let through") }
        XCTAssertNil(reach.grant(for: metadata))
        reach.grants = { [.init(address: IPAddress("192.168.1.1")!, port: 80)] }
        XCTAssertEqual(reach.verdict(host: "2600:1700:64::c0a8:101", port: 80), .open([IPAddress("2600:1700:64::c0a8:101")!]))
    }

    /// The examples of RFC 6052, 2.4, for 192.0.2.33.
    func testAnAddressInsideAnotherIsFoundWhateverThePrefix() {
        let examples = [("2001:db8:c000:aa::", "2001:db8:c000:221::"), ("2001:db8:1c0:0:aa::", "2001:db8:1c0:2:21::"),
                        ("2001:db8:122:c000:0:aa00::", "2001:db8:122:c000:2:2100::"), ("2001:db8:122:3c0:0:aa::", "2001:db8:122:3c0:0:221::"),
                        ("2001:db8:122:344:c0:0:aa00::", "2001:db8:122:344:c0:2:2100::"), ("2001:db8:122:344::c000:aa", "2001:db8:122:344::192.0.2.33")]
        for (answer, address) in examples {
            let network = IPAddress(answer).flatMap { TranslatedNetwork(answer: $0) }
            XCTAssertEqual(IPAddress(address).flatMap { network?.inner($0) }?.description, "192.0.2.33", address)
        }
        XCTAssertNil(TranslatedNetwork(answer: IPAddress("2606:4700::1111")!))
    }

    /// `nas.local` was refused in 4 ms where there is one and in 5 s where there isn't.
    func testANameOnlyThisNetworkKnowsIsNotEvenLookedUp() {
        nonisolated(unsafe) var asked: [String] = []
        var reach = reach()
        reach.lookUp = { asked.append($0); return [] }
        for host in ["nas.local", "NAS.Local.", "local", "router", "router.", "printer.lan", "x.home.arpa", "db.corp", "a.b.internal", "fritz.box", "2130706433",
                     "speedport.ip", "Speedport.IP.", "dsldevice.attlocal.net", "attlocal.net", "www.routerlogin.net", "tplinkwifi.net"] {
            XCTAssertEqual(reach.verdict(host: host, port: 80), .refused(.notFound(host: host)))
        }
        XCTAssertEqual(asked, [])
        for host in ["example.com", "local.example.com", "notlocal", "thelocal.se", "x.notlan.test", "notattlocal.net"] { _ = reach.verdict(host: host, port: 80) }
        XCTAssertEqual(asked, ["example.com", "local.example.com", "thelocal.se", "x.notlan.test", "notattlocal.net"])
        XCTAssertEqual(reach.verdict(host: "app.localhost", port: 3000), .box(41_000), "the box's own")
    }

    func testARefusalTellsTheBoxNothingOfTheNetwork() {
        let known = reach(names: ["nas.company.test": ["192.168.1.23"]]).verdict(host: "nas.company.test", port: 80)
        let unknown = reach().verdict(host: "nas.company.test", port: 80)
        guard case .refused(let here) = known, case .refused(let nowhere) = unknown else { return XCTFail("let through") }
        XCTAssertFalse(here.explanation.contains("192.168"), here.explanation)
        XCTAssertEqual(here.explanation, nowhere.explanation, "whether the name exists isn't told either")
        XCTAssertEqual(here.address, "192.168.1.23:80", "the user's menu says what they would open")
    }

    // MARK: - The proxy, over real sockets

    /// A page's redirect or script is another connection, so it meets the same rules.
    func testTheProxyDialsOnlyWhatWasCheckedAndRemembersWhatItRefused() async throws {
        let server = try EchoServer()
        defer { server.stop() }
        let answers = Answers([["127.0.0.1"], ["192.168.1.1"]])
        let reach = CloudBrowserReach(forward: { $0 == 3000 ? server.port : nil }, lookUp: { _ in answers.next() },
                                      ownNetworks: { OwnNetworks(networks: []) }, isTakos: { _ in false })
        let proxy = CloudBrowserProxy(reach: reach)
        let started = await proxy.start()
        let port = try XCTUnwrap(started)
        defer { proxy.stop() }

        XCTAssertEqual(try Socks.connect(port, "localhost", 3000), 0)
        XCTAssertEqual(try Socks.connect(port, "localhost", server.port), 2, "this Mac's own number, which leads to no box")
        XCTAssertEqual(try Socks.connect(port, "10.0.0.1", 80), 2)
        // A name that changes its mind is looked up, and judged, each time.
        XCTAssertEqual(try Socks.connect(port, "rebind.test", 3000), 0)
        XCTAssertEqual(try Socks.connect(port, "rebind.test", 3000), 2)
        XCTAssertEqual(try Socks.connect(port, "nowhere.test", 80), 2, "no such name is told no differently")
        XCTAssertEqual(try Socks.connect(port, "localhost", 3000, command: 3), 7, "no UDP")
        for _ in 0..<50 where server.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(server.count, 2)
        XCTAssertEqual(proxy.refused(since: .distantPast).count, 4)
        XCTAssertTrue(proxy.refused(since: Date()).isEmpty)
    }

    /// No list has every name a network may know, so neither may the time tell.
    func testHowLongARefusalTakesTellsNothing() async throws {
        let reach = CloudBrowserReach(forward: { _ in nil }, lookUp: { host in
            // As a router answers for a machine of its own, and for a name it has to ask others about.
            guard host != "nas.company.test" else { return [IPAddress("192.168.1.23")!] }
            usleep(400_000)
            return []
        }, ownNetworks: { OwnNetworks(networks: []) }, isTakos: { _ in false })
        let proxy = CloudBrowserProxy(reach: reach)
        let started = await proxy.start()
        let port = try XCTUnwrap(started)
        defer { proxy.stop() }
        func seconds(_ host: String) throws -> TimeInterval {
            let start = Date()
            XCTAssertEqual(try Socks.connect(port, host, 80), 2)
            return Date().timeIntervalSince(start)
        }
        let known = try seconds("nas.company.test"), unknown = try seconds("nowhere.company.test")
        XCTAssertGreaterThan(known, 0.95)
        XCTAssertEqual(known, unknown, accuracy: 0.2)
        XCTAssertLessThan(try seconds("192.168.1.23"), 0.5, "an address isn't looked up")
        XCTAssertEqual(CloudBrowserProxy.untilTold(after: 0.25), 0.75, accuracy: 0.001)
        XCTAssertEqual(CloudBrowserProxy.untilTold(after: 5.25), 0.75, accuracy: 0.001)
    }

    /// The end of a page often comes in one piece with the end of its connection.
    func testEveryByteArrivesAndNothingStaysOpen() async throws {
        let server = try EchoServer()
        defer { server.stop() }
        let proxy = CloudBrowserProxy(reach: CloudBrowserReach(forward: { $0 == 3000 ? server.port : nil }, isTakos: { _ in false }))
        let started = await proxy.start()
        let port = try XCTUnwrap(started)
        defer { proxy.stop() }
        for _ in 0..<20 { XCTAssertEqual(try Socks.readAll(port, "localhost", 3000), EchoServer.page) }
        for _ in 0..<50 where proxy.openCount > 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(proxy.openCount, 0)
    }
}

/// Gives each lookup the next answer.
private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var left: [[String]]
    init(_ answers: [[String]]) { left = answers }
    func next() -> [IPAddress] { lock.withLock { left.isEmpty ? [] : left.removeFirst() }.compactMap { IPAddress($0) } }
}

/// Counts who connects, and answers in two pieces, the second with its end.
private final class EchoServer: @unchecked Sendable {
    static let page = "head " + String(repeating: "body ", count: 40_000)
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var accepted = 0
    var count: Int { lock.withLock { accepted } }

    init() throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = self.fd
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard bound, listen(fd, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while case let client = accept(fd, nil, nil), client >= 0 {
                self?.lock.withLock { self?.accepted += 1 }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let bytes = Array(Self.page.utf8)
                _ = bytes[..<5].withUnsafeBytes { write(client, $0.baseAddress!, $0.count) }
                usleep(3_000)
                var sent = 5
                while sent < bytes.count, case let n = bytes[sent...].withUnsafeBytes({ write(client, $0.baseAddress!, $0.count) }), n > 0 { sent += n }
                close(client)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}

private enum Socks {
    /// The proxy's reply code for a request by name, or by number when `host` is one.
    static func connect(_ proxy: UInt16, _ host: String, _ port: UInt16, command: UInt8 = 1) throws -> UInt8 {
        try open(proxy, host, port, command: command) { _ in }
    }

    static func readAll(_ proxy: UInt16, _ host: String, _ port: UInt16) throws -> String {
        var all = Data()
        _ = try open(proxy, host, port, command: 1) { fd in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let n = read(fd, &buffer, buffer.count), n > 0 { all.append(contentsOf: buffer[..<n]) }
        }
        return String(decoding: all, as: UTF8.self)
    }

    private static func open(_ proxy: UInt16, _ host: String, _ port: UInt16, command: UInt8, _ then: (Int32) -> Void) throws -> UInt8 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = proxy.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard connected else { throw POSIXError(.ECONNREFUSED) }
        func ask(_ bytes: [UInt8], _ count: Int) throws -> [UInt8] {
            _ = write(fd, bytes, bytes.count)
            var reply = [UInt8](repeating: 0, count: count), got = 0
            while got < count {
                let n = reply.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
                guard n > 0 else { throw POSIXError(.ECONNRESET) }
                got += n
            }
            return reply
        }
        _ = try ask([5, 1, 0], 2)
        let target: [UInt8] = IPAddress(host).map { [$0.isV4 ? 1 : 4] + $0.bytes } ?? [3, UInt8(host.utf8.count)] + Array(host.utf8)
        let reply = try ask([5, command, 0] + target + [UInt8(port >> 8), UInt8(port & 0xff)], 10)[1]
        if reply == 0 { then(fd) }
        return reply
    }
}

final class CloudBrowserPortsTests: XCTestCase {
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var ports: [UInt16] = [], date = Date(timeIntervalSince1970: 0)
        var count: Int { lock.withLock { ports.count } }
        var now: Date { get { lock.withLock { date } } set { lock.withLock { date = newValue } } }
        func note(_ port: UInt16) { lock.withLock { ports.append(port) } }
    }

    func testANoHoldsForAMomentAndAYesIsAskedAgain() {
        let asked = Asked()
        let ports = CloudBrowserPorts(now: { asked.now }) { asked.note($0); return $0 == 3000 ? 41_000 : nil }
        XCTAssertNil(ports.lead(to: 5173))
        XCTAssertNil(ports.lead(to: 5173))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(ports.lead(to: 3000), 41_000, "another port isn't held back")
        asked.now = Date(timeIntervalSince1970: 3)
        XCTAssertNil(ports.lead(to: 5173))
        XCTAssertEqual(asked.count, 3)
        // Closed meanwhile, its number may be anybody's: a yes is never remembered.
        XCTAssertEqual(ports.lead(to: 3000), 41_000)
        XCTAssertEqual(asked.count, 4)
    }

    func testAskingAtOnceWaitsForOneAnswer() {
        let asked = Asked()
        let ports = CloudBrowserPorts { asked.note($0); usleep(100_000); return nil }
        let start = Date()
        DispatchQueue.concurrentPerform(iterations: 4) { _ in XCTAssertNil(ports.lead(to: 5173)) }
        XCTAssertEqual(asked.count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }
}
