import Foundation
import XCTest
@testable import Tako

/// Which address of a box gets taken: with real sockets against a listener and an address that
/// swallows everything, and the link's part with a stand-in for ssh.
@MainActor
final class BoxRoutesTests: XCTestCase {
    /// TEST-NET-1 belongs to nobody. Where a network refuses it at once instead, IPv4 is only taken sooner.
    private let blackHole = "192.0.2.1"
    private var open: [Int32] = []
    private var folders: [URL] = []

    override func tearDown() async throws {
        open.forEach { close($0) }
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func box(_ ipv6: String?, _ host4: String?, _ port4: Int = 22) -> BoxEndpoint {
        BoxEndpoint(boxID: "bx_abcd2345", user: "user", ipv6: ipv6, host4: host4, port4: port4, hostKeyAlias: "tako-bx_abcd2345", knownHostsPath: "/dev/null")
    }

    /// Bound on 127.0.0.1, or on ::1 at `port`.
    private func listener(on6 port: Int? = nil) throws -> Int {
        let fd = socket(port == nil ? AF_INET : AF_INET6, SOCK_STREAM, 0)
        open.append(fd)
        var four = sockaddr_in(), six = sockaddr_in6()
        four.sin_family = sa_family_t(AF_INET)
        four.sin_addr.s_addr = inet_addr("127.0.0.1")
        six.sin6_family = sa_family_t(AF_INET6)
        six.sin6_addr = in6addr_loopback
        six.sin6_port = in_port_t(port ?? 0).bigEndian
        let isBound = port == nil
            ? withUnsafePointer(to: &four) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            : withUnsafePointer(to: &six) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        guard isBound == 0, Darwin.listen(fd, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        if let port { return port }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &four) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        return Int(UInt16(bigEndian: four.sin_port))
    }

    /// Answers over IPv6 `after` seconds, or never; over IPv4 at once. Counts the tries.
    private final class Net: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        private var sixAfter: Double?
        private let four: Bool
        init(sixAfter: Double?, four: Bool = true) { (self.sixAfter, self.four) = (sixAfter, four) }
        var tries: [String] { lock.withLock { asked } }
        func set(sixAfter: Double?) { lock.withLock { self.sixAfter = sixAfter } }
        var answers: BoxRoutes.Answers { { host, _, seconds in await self.answer(host, seconds) } }
        private func answer(_ host: String, _ seconds: Double) async -> Bool {
            let after: Double? = lock.withLock { asked.append(host); return sixAfter }
            guard host.contains(":") else { return four }
            try? await Task.sleep(for: .seconds(min(after ?? seconds, seconds)))
            return after != nil && !Task.isCancelled
        }
    }

    // MARK: - Real sockets

    func testAnAddressThatSwallowsEverythingCostsHalfASecond() async throws {
        let routes = BoxRoutes(), endpoint = box(blackHole, "127.0.0.1", try listener()), start = Date()
        let route = await routes.find(endpoint)
        XCTAssertEqual(route, .ipv4)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(routes.known(endpoint), .ipv4)
    }

    func testIPv6IsTakenWhenBothAnswer() async throws {
        let port = try listener()
        let six = try listener(on6: port), routes = BoxRoutes(port6: six)
        let route = await routes.find(box("::1", "127.0.0.1", port))
        XCTAssertEqual(route, .ipv6)
    }

    func testARefusedConnectionIsNoAnswer() async throws {
        let port = try listener()
        // Nothing listens on ::1 there.
        let refused = await BoxRoutes.connects(host: "::1", port: port, seconds: 5)
        let stands = await BoxRoutes.connects(host: "127.0.0.1", port: port, seconds: 5)
        XCTAssertFalse(refused)
        XCTAssertTrue(stands)
        let start = Date(), swallowed = await BoxRoutes.connects(host: blackHole, port: 22, seconds: 0.3)
        XCTAssertFalse(swallowed)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    // MARK: - What is remembered

    func testAnAnswerIsKeptForTenMinutesOnTheSameNetwork() async {
        let net = Net(sixAfter: 0), endpoint = box("2001:db8::1", "203.0.113.9")
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let routes = BoxRoutes(now: { now }, answers: net.answers)
        // Two who ask at once share one look.
        async let one = routes.find(endpoint)
        async let two = routes.find(endpoint)
        let both = await [one, two]
        XCTAssertEqual(both, [.ipv6, .ipv6])
        now += BoxRoutes.keptFor - 1
        _ = await routes.find(endpoint)
        XCTAssertEqual(net.tries.filter { $0.contains(":") }.count, 1)
        now += 2
        XCTAssertNil(routes.known(endpoint))
        _ = await routes.find(endpoint)
        XCTAssertEqual(net.tries.filter { $0.contains(":") }.count, 2)
        XCTAssertNil(routes.known(box("2001:db8::2", "203.0.113.9")), "another box is looked at by itself")
        routes.forgetAll()
        XCTAssertNil(routes.known(endpoint))
    }

    func testWhatWasFoundOnTheOldNetworkIsNotKept() async throws {
        let net = Net(sixAfter: 0.3), endpoint = box("2001:db8::1", "203.0.113.9")
        let routes = BoxRoutes(answers: net.answers)
        let look = Task { await routes.find(endpoint) }
        try await Task.sleep(for: .seconds(0.1))
        routes.forgetAll()
        _ = await look.value
        XCTAssertNil(routes.known(endpoint))
    }

    /// One lost packet, or a box that was made a moment ago, doesn't cost its panes mosh.
    func testIPv6ThatAnswersLateIsTakenTheNextTime() async throws {
        let net = Net(sixAfter: 1.2), endpoint = box("2001:db8::1", "203.0.113.9")
        let routes = BoxRoutes(answers: net.answers)
        let first = await routes.find(endpoint)
        XCTAssertEqual(first, .ipv4)
        for _ in 0..<50 where routes.known(endpoint) != .ipv6 { try await Task.sleep(for: .seconds(0.1)) }
        XCTAssertEqual(routes.known(endpoint), .ipv6)
    }

    func testNothingIsChosenWithoutAChoiceOrAnAnswer() async {
        let net = Net(sixAfter: 0)
        let routes = BoxRoutes(answers: net.answers)
        let alone = await [routes.find(box("2001:db8::1", nil)), routes.find(box(nil, "203.0.113.9"))]
        XCTAssertEqual(alone, [nil, nil])
        XCTAssertEqual(net.tries, [])
        let dead = BoxRoutes(answers: { _, _, _ in false }), endpoint = box("2001:db8::1", "203.0.113.9"), start = Date()
        let none = await dead.find(endpoint)
        XCTAssertNil(none)
        XCTAssertNil(dead.known(endpoint))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "both said no")
    }

    // MARK: - The link

    /// An ssh whose IPv6 dial does `six`, and whose IPv4 one signs in; with `cutOff`, the first of
    /// those ends a second and a half later. Each dial is written down.
    private func ssh(six: String, cutOff: Bool = false) throws -> (path: String, dials: () -> [String], socket: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rt-" + UUID().uuidString.prefix(8))
        folders.append(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ssh = folder.appendingPathComponent("ssh"), log = folder.appendingPathComponent("log"), socket = folder.appendingPathComponent("s").path
        let signIn = ": > '\(socket)'; exec /bin/sleep 60"
        try """
        #!/bin/sh
        case "$*" in
          *" -N "*-4) echo four >> '\(log.path)'
            if \(cutOff) && [ "$(grep -c four '\(log.path)')" = 1 ]; then : > '\(socket)'; /bin/sleep 1.5; rm -f '\(socket)'; exit 255; fi
            \(signIn) ;;
          *" -N "*) echo six >> '\(log.path)'; \(six == "works" ? signIn : six) ;;
        esac
        """.write(to: ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        return (ssh.path, { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }, socket)
    }

    /// Seconds until a link is up, which includes the two it is watched for.
    private func connect(_ ssh: (path: String, dials: () -> [String], socket: String), _ routes: BoxRoutes) async throws -> (link: ControlLink, seconds: Double) {
        let link = ControlLink(endpoint: box("2001:db8::1", "203.0.113.9"), configPath: "/none", socketPath: ssh.socket, localPort: { 1 },
                               ssh: ssh.path, routes: routes) {}
        let start = Date()
        link.start()
        for _ in 0..<200 where !link.connected { try await Task.sleep(for: .seconds(0.05)) }
        XCTAssertTrue(link.connected)
        return (link, Date().timeIntervalSince(start))
    }

    func testALinkDoesNotWaitForSSHToGiveUpOnIPv6() async throws {
        let ssh = try ssh(six: "exec /bin/sleep 10"), net = Net(sixAfter: nil)
        let (link, seconds) = try await connect(ssh, BoxRoutes(answers: net.answers))
        defer { link.stop() }
        // On a busy Mac the first one may be ended before it wrote anything.
        XCTAssertEqual(ssh.dials().last, "four")
        XCTAssertLessThan(seconds, 7)
        XCTAssertTrue(link.alias.hasSuffix("-4"))
    }

    func testALinkOverIPv6IsDialedOnceAndAtOnce() async throws {
        let ssh = try ssh(six: "works"), net = Net(sixAfter: 0)
        let (link, _) = try await connect(ssh, BoxRoutes(answers: net.answers))
        defer { link.stop() }
        XCTAssertEqual(ssh.dials(), ["six"])
    }

    func testAKnownRouteIsDialedFirst() async throws {
        let ssh = try ssh(six: "exec /bin/sleep 10"), net = Net(sixAfter: nil), routes = BoxRoutes(answers: net.answers)
        _ = await routes.find(box("2001:db8::1", "203.0.113.9"))
        let (link, _) = try await connect(ssh, routes)
        defer { link.stop() }
        XCTAssertEqual(ssh.dials(), ["four"])
    }

    func testAnIPv4LinkThatWasCutOffIsDialedThereAgain() async throws {
        let ssh = try ssh(six: "exec /bin/sleep 10", cutOff: true), net = Net(sixAfter: nil), routes = BoxRoutes(answers: net.answers)
        _ = await routes.find(box("2001:db8::1", "203.0.113.9"))
        let (link, _) = try await connect(ssh, routes)
        defer { link.stop() }
        XCTAssertEqual(ssh.dials(), ["four", "four"])
    }

    /// Something answers on IPv6, but ssh can't sign in there.
    func testAFailedDialTakesTheOtherAddressWhateverAnswers() async throws {
        let ssh = try ssh(six: "echo 'Connection timed out during banner exchange' >&2; exit 255"), net = Net(sixAfter: 0)
        let (link, _) = try await connect(ssh, BoxRoutes(answers: net.answers))
        defer { link.stop() }
        XCTAssertEqual(ssh.dials(), ["six", "four"])
    }
}
