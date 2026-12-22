import Darwin
import Foundation
import XCTest
@testable import Tako

/// Dev servers on a box, opened on this Mac: what the poll reads out of `ss`, which port of this
/// Mac each gets, the ssh commands, and what is left after a reconnect, a close or a stop.
final class BoxPortsTests: XCTestCase {
    private var root: URL!
    private var bin: URL { root.appendingPathComponent("bin") }
    private let box = "bx_abcd2345"

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("box-ports-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    override func tearDown() {
        ForwardedPorts.set([:], box: box)
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func stub(_ name: String, _ body: String) throws {
        let url = bin.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body.replacingOccurrences(of: "$ROOT", with: root.path) + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func look() throws -> BoxSnapshot {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", BoxSnapshot.script(work: false)]
        task.environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": root.path, "TAKO_PROC_DIR": root.path + "/proc"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return try XCTUnwrap(BoxSnapshot(String(decoding: data, as: UTF8.self)))
    }

    // MARK: - What the box says

    func testThePollFindsEachAgentsListeningPorts() throws {
        try stub("tmux", #"printf 'pane tako-a 0 1000 100\npane tako-b 0 990 200\n'"#)
        // sshd, DNS, Docker and the bridge's tunnel belong to other users: ss names no process.
        try stub("ss", #"""
        cat <<'END'
        LISTEN 0      4096   127.0.0.53%lo:53         0.0.0.0:*
        LISTEN 0      128          0.0.0.0:22         0.0.0.0:*
        LISTEN 0      128        127.0.0.1:47830      0.0.0.0:*
        LISTEN 0      4096         0.0.0.0:5432       0.0.0.0:*
        LISTEN 0      511        127.0.0.1:5173       0.0.0.0:*    users:(("node",pid=101,fd=23))
        LISTEN 0      511                *:3000             *:*    users:(("next-server (v1",pid=201,fd=19),("node",pid=200,fd=19))
        LISTEN 0      511            [::1]:4321          [::]:*    users:(("node",pid=101,fd=24))
        LISTEN 0      5            0.0.0.0:8000       0.0.0.0:*    users:(("python3",pid=300,fd=3))
        LISTEN 0      5            0.0.0.0:9000       0.0.0.0:*    users:(("python3",pid=400,fd=3))
        END
        """#)
        let session = "0F0E0D0C-0000-4000-8000-000000000001"
        for (pid, parent, environ) in [(100, 1, ""), (101, 100, ""), (200, 1, ""), (201, 200, ""),
                                       (300, 1, "A=1\0HT_SESSION_ID=\(session)\0B=2\0"), (400, 1, "HT_SESSION_IDS=no\0")] {
            let folder = root.appendingPathComponent("proc/\(pid)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "\(pid) (x) S \(parent) 1 1 0 0 0 0 0 0 0 10 0 0 0 0\n".write(to: folder.appendingPathComponent("stat"), atomically: true, encoding: .utf8)
            try environ.write(to: folder.appendingPathComponent("environ"), atomically: true, encoding: .utf8)
        }
        let snapshot = try look()
        XCTAssertEqual(snapshot.listeners, [.init(owner: "tako-a", port: 5173), .init(owner: "tako-b", port: 3000),
                                            .init(owner: "tako-a", port: 4321, ipv6Only: true), .init(owner: session, port: 8000)])
        XCTAssertEqual(snapshot.panes["tako-a"], .init(alive: true, activity: 1000, ticks: 20), "the CPU count is as it was")
    }

    func testABoxThatCannotSayIsNotABoxWithoutPorts() throws {
        try stub("tmux", "printf 'pane tako-a 0 1000 100\\n'")
        try stub("ss", "exit 1")
        XCTAssertNil(try look().listeners)
        try stub("ss", "exit 0")
        XCTAssertEqual(try look().listeners, [])
    }

    func testOnlyPlainPortNumbersOnLoopbackAreTaken() {
        func port(_ address: String) -> UInt16? { BoxListener(owner: "a", address: address)?.port }
        XCTAssertEqual(port("127.0.0.1:5173"), 5173)
        XCTAssertEqual(port("127.0.0.1%lo:5173"), 5173)
        XCTAssertEqual(port("[::ffff:127.0.0.1]:8080"), 8080)
        XCTAssertEqual(port("*:65535"), 65535)
        XCTAssertEqual(BoxListener(owner: "a", address: "[::]:3000")?.ipv6Only, true)
        for bad in ["127.0.0.1:80", "127.0.0.1:65536", "127.0.0.1:+5173", "127.0.0.1:05173", "127.0.0.1:", "127.0.0.1:5173x", "127.0.0.1:５１７３",
                    "127.0.0.1:47830", "10.0.0.4:5173", "127.0.0.1:5173:evil:22", "-oProxyCommand=x:5173", "5173", ""] {
            XCTAssertNil(port(bad), bad)
        }
        let flood = "now 5\nlistening\n" + (0..<5000).map { "port a 127.0.0.1:\(2000 + $0)\n" }.joined()
        XCTAssertEqual(BoxSnapshot(flood)?.listeners?.count, 256)
    }

    /// A server that listens and does nothing is no reason to keep paying.
    func testAListeningPortDoesNotCountAsWork() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var pulse = AgentPulse()
        for step in 0..<10 {
            let snapshot = try XCTUnwrap(BoxSnapshot("now \(5000 + step * 15)\nlistening\npane tako-a 0 5000 700\nport tako-a 127.0.0.1:5173\n"))
            XCTAssertEqual(snapshot.listeners?.count, 1)
            pulse.note(try XCTUnwrap(snapshot.panes["tako-a"]), boxNow: snapshot.now, at: start.addingTimeInterval(Double(step) * 15))
        }
        XCTAssertEqual(BoxActivity(state: .idle, lastHook: start, stateChanged: start, pulse: pulse, now: start.addingTimeInterval(135)),
                       BoxActivity(hasPanes: true, working: false, lastSign: start))
    }

    // MARK: - Ports of this Mac

    private func listen(_ host: String, v6Only: Bool = false) throws -> (fd: Int32, port: UInt16) {
        var hints = addrinfo(), found: UnsafeMutablePointer<addrinfo>?
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, "0", &hints, &found) == 0, let info = found?.pointee else { throw POSIXError(.EINVAL) }
        defer { freeaddrinfo(found) }
        let fd = socket(info.ai_family, SOCK_STREAM, 0)
        var only: Int32 = v6Only ? 1 : 0
        if info.ai_family == AF_INET6 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size)) }
        var storage = sockaddr_storage()
        var size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let port: UInt16? = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard Darwin.bind(fd, info.ai_addr, info.ai_addrlen) == 0, Darwin.listen(fd, 5) == 0, getsockname(fd, address, &size) == 0 else { return nil }
                // The port sits at the same place in both address families.
                return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
        }
        return (fd, try XCTUnwrap(port))
    }

    func testAPortHeldOnAnyLocalAddressIsTaken() throws {
        for (host, v6Only, shared) in [("127.0.0.1", false, false), ("0.0.0.0", false, true), ("::1", true, true), ("::", false, true), ("::", true, true)] {
            let server = try listen(host, v6Only: v6Only)
            XCTAssertFalse(LocalPorts.isFree(server.port), "\(host) only6=\(v6Only)")
            XCTAssertEqual(LocalPorts.isShared(server.port), shared, "\(host) only6=\(v6Only)")
            close(server.fd)
            XCTAssertTrue(LocalPorts.isFree(server.port), "\(host) closed")
        }
    }

    func testThePortKeepsItsNumberWhenItCan() {
        XCTAssertEqual(LocalPorts.pick(for: 5173, last: nil) { _ in true }, 5173)
        XCTAssertEqual(LocalPorts.pick(for: 5173, last: nil) { $0 > 5174 }, 5175)
        XCTAssertEqual(LocalPorts.pick(for: 5173, last: 5180) { _ in true }, 5180, "where the browser's tabs still point")
        XCTAssertEqual(LocalPorts.pick(for: 65535, last: nil) { $0 != 65535 }, nil)
    }

    // MARK: - Forwarding

    @MainActor private final class Mac {
        var taken: Set<UInt16> = []
        var shared: Set<UInt16> = []
        var refuses: Set<UInt16> = []
        var log: [String] = []
        lazy var forwarder = PortForwarder(isFree: { [unowned self] in !taken.contains($0) }, isShared: { [unowned self] in shared.contains($0) },
                                           isReserved: { $0 == 9339 }, run: { [unowned self] action, forward in
            log.append(action.rawValue + " " + forward.spec)
            await Task.yield()
            return action == .cancel || !refuses.contains(forward.local)
        }, changed: {})

        func poll(_ ports: [UInt16]) async -> [UInt16: UInt16] {
            forwarder.want(ports.map { BoxListener(owner: "a", port: $0) })
            return await settled()
        }

        func settled() async -> [UInt16: UInt16] {
            for _ in 0..<500 { await Task.yield() }
            return Dictionary(uniqueKeysWithValues: forwarder.ready.map { ($0.remote, $0.local) })
        }
    }

    @MainActor
    func testTakenNumbersGoToTheNextFreeOne() async {
        let mac = Mac()
        mac.taken = [5173, 9341]
        let first = await mac.poll([5173, 5174, 9339])
        XCTAssertEqual(first, [5173: 5175, 5174: 5174, 9339: 9340], "5174 keeps its own number, and the browser's DevTools port is nobody's")
        let again = await mac.poll([5173, 5174, 9339])
        XCTAssertEqual(again, first)
        XCTAssertEqual(mac.log.count, 3, "nothing to do, nothing run")
        let closed = await mac.poll([5174])
        XCTAssertEqual(closed, [5174: 5174])
        XCTAssertEqual(mac.log.suffix(2), ["cancel 127.0.0.1:5175:127.0.0.1:5173", "cancel 127.0.0.1:9340:127.0.0.1:9339"])
        mac.taken = []
        let back = await mac.poll([5173, 5174])
        XCTAssertEqual(back, [5173: 5175, 5174: 5174], "a restarted server is where it was")
    }

    @MainActor
    func testABoxGetsAtMostSoManyPorts() async {
        let mac = Mac()
        let many: [UInt16] = Array(40_000..<40_040) + Array(3000..<3005)
        let open = await mac.poll(many)
        XCTAssertEqual(open.count, PortForwarder.limit)
        XCTAssertEqual(mac.forwarder.leftOut, 45 - PortForwarder.limit)
        XCTAssertTrue((UInt16(3000)..<3005).allSatisfy { open[$0] != nil }, "dev servers come before a test runner's own ports")
    }

    @MainActor
    func testAServerOfThisMacGetsItsNumberBack() async {
        let mac = Mac()
        _ = await mac.poll([3000])
        mac.shared = [3000]
        let moved = await mac.poll([3000])
        XCTAssertEqual(moved, [3000: 3001])
        XCTAssertEqual(mac.log.suffix(2), ["cancel 127.0.0.1:3000:127.0.0.1:3000", "forward 127.0.0.1:3001:127.0.0.1:3000"])
    }

    @MainActor
    func testARefusedForwardIsTriedElsewhereOnTheNextPoll() async {
        let mac = Mac()
        mac.refuses = [3000]
        let first = await mac.poll([3000])
        XCTAssertEqual(first, [:])
        XCTAssertEqual(mac.log, ["forward 127.0.0.1:3000:127.0.0.1:3000", "cancel 127.0.0.1:3000:127.0.0.1:3000"], "once, and not left half open")
        let second = await mac.poll([3000])
        XCTAssertEqual(second, [3000: 3001])
    }

    @MainActor
    func testAnAnswerAboutTheOldConnectionIsNotBelieved() async {
        let mac = Mac()
        mac.forwarder.want([BoxListener(owner: "a", port: 3000)])
        while mac.log.isEmpty { await Task.yield() }
        mac.forwarder.dropped()
        let after = await mac.settled()
        XCTAssertEqual(after, [:])
        let back = await mac.poll([3000])
        XCTAssertEqual(back, [3000: 3000])
    }

    // MARK: - Over the link

    /// ssh stand-in: the master makes its socket and stays; `-O` commands are written down.
    @MainActor
    func testForwardsComeBackAfterAReconnectAndGoWithTheLink() async throws {
        try stub("ssh", #"""
        case "$*" in
          *" -N "*) for a; do case "$a" in ControlPath=*) touch "${a#ControlPath=}" ;; esac; done; exec /bin/sleep 60 ;;
          *" -O "*) for a; do printf '%s|' "$a"; done >> "$ROOT/ssh.log"; echo >> "$ROOT/ssh.log" ;;
        esac
        """#)
        let endpoint = BoxEndpoint(boxID: box, user: "user", ipv6: "2001:db8::2d", host4: nil, port4: nil,
                                   hostKeyAlias: "tako-" + box, knownHostsPath: "/dev/null")
        let socket = root.path + "/s.sock"
        var connections = 0
        let link = ControlLink(endpoint: endpoint, configPath: "/none", socketPath: socket, localPort: { 1 },
                               ssh: bin.appendingPathComponent("ssh").path) { connections += 1 }
        let ports = CloudPorts { _, action, forward in await link.forward(action, forward) }
        link.onDrop = { ports.dropped(box: self.box) }
        defer { link.stop() }
        // Numbers nothing on this Mac holds, as the system would hand them out.
        let held = try [listen("127.0.0.1"), listen("127.0.0.1")]
        let (web, api) = (held[0].port, held[1].port)
        held.forEach { close($0.fd) }
        var card: [Int] = [], other: [Int] = []
        let agents = [CloudPorts.Agent(id: UUID(), names: ["tako-a"], show: { card = $0 }), .init(id: UUID(), names: ["tako-b", "B"], show: { other = $0 })]
        let listeners = [BoxListener(owner: "tako-a", port: web), .init(owner: "B", port: api, ipv6Only: true), .init(owner: "someone", port: 3000)]
        func look() { ports.look(listeners, box: box, project: "/r/web", name: "Web Shop", agents: agents) }
        func until(_ what: () -> Bool) async throws { for _ in 0..<150 where !what() { try await Task.sleep(nanoseconds: 100_000_000) } }

        link.start()
        try await until { link.connected }
        look()
        try await until { !card.isEmpty && !other.isEmpty }
        XCTAssertEqual(card, [Int(web)])
        XCTAssertEqual(other, [Int(api)])
        XCTAssertEqual(ForwardedPorts.entry(Int(web)), .init(remote: Int(web), host: "web-shop-box.localhost"))
        func line(_ action: String, _ port: UInt16, _ target: String) -> String {
            "-F|/none|-o|BatchMode=yes|-o|ControlPath=\(socket)|-O|\(action)|-L|127.0.0.1:\(port):\(target):\(port)|tako-\(box)|"
        }
        func log() -> [String] { ((try? String(contentsOf: root.appendingPathComponent("ssh.log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        XCTAssertEqual(Set(log()), [line("forward", web, "127.0.0.1"), line("forward", api, "[::1]")])

        link.reconnect()
        try await until { !link.connected }
        XCTAssertEqual(card, [], "a dead link opens nothing, and the card says so")
        XCTAssertNil(ForwardedPorts.entry(Int(web)))
        try await until { connections == 2 }
        look()
        try await until { !card.isEmpty && !other.isEmpty }
        XCTAssertEqual(card, [Int(web)])
        XCTAssertEqual(log().count, 4)

        ports.closed(agents[1].id)
        try await until { log().count == 5 }
        XCTAssertEqual(log().last, line("cancel", api, "[::1]"))
        ports.look(listeners, box: box, project: "/r/web", name: "Web Shop", agents: [])
        XCTAssertEqual(card, [], "its agent ended")
        try await until { log().count == 6 }
        XCTAssertEqual(log().last, line("cancel", web, "127.0.0.1"))

        look()
        try await until { !card.isEmpty }
        link.stop()
        XCTAssertEqual(card, [], "the box stopped")
        XCTAssertNil(ForwardedPorts.entry(Int(web)))
    }

    // MARK: - Pages from a box

    func testPagesFromABoxGetANameOfTheirOwnAndNoTrust() {
        XCTAssertEqual(ForwardedPorts.host(project: "My.App_2"), "my-app-2-box.localhost")
        XCTAssertEqual(ForwardedPorts.host(project: "é/../"), "box.localhost")
        XCTAssertTrue(HookServer.originAllowed(["origin": "http://localhost:5174"]))
        ForwardedPorts.set([5174: .init(remote: 5173, host: "web-box.localhost"), 3000: .init(remote: 3000, host: "web-box.localhost")], box: box)
        for origin in ["http://localhost:5174", "http://127.0.0.1:5174", "http://web-box.localhost:5174"] {
            XCTAssertFalse(HookServer.originAllowed(["origin": origin]), origin)
        }
        XCTAssertTrue(HookServer.originAllowed(["origin": "http://localhost:4000"]))
        // Data sent there leaves this Mac.
        func risk(_ address: String) -> String? { RiskyRequest.reason(tool: "Bash", request: "curl -d a=1 \(address)", workspace: nil) }
        for address in ["http://localhost:5174/api", "localhost:5174", "http://web-box.localhost:5174", "http://127.0.0.1:3000?x=1"] {
            XCTAssertNotNil(risk(address), address)
        }
        for address in ["http://localhost:4000/api", "localhost:4000", "http://localhost/api"] { XCTAssertNil(risk(address), address) }
        XCTAssertEqual(DevServer(port: 5174).label, ":5173 → 5174")
        XCTAssertEqual(DevServer(port: 5174).url?.absoluteString, "http://web-box.localhost:5174")
        XCTAssertTrue(DevServer(port: 5174).help.hasSuffix("5173 on the box, 5174 here"))
        XCTAssertEqual(DevServer(port: 3000).label, ":3000")
        // What a box agent's browser may reach here: its own box's forwards.
        let agent = UUID()
        ForwardedPorts.set([5174: .init(remote: 5173, host: "web-box.localhost")], box: box, project: "/r/web", agents: [agent])
        ForwardedPorts.set([5175: .init(remote: 5173, host: "api-box.localhost")], box: "bx_other", project: "/r/api")
        XCTAssertEqual(ForwardedPorts.box(agent: agent), box)
        XCTAssertEqual(ForwardedPorts.box(project: "/r/web"), box)
        XCTAssertEqual(ForwardedPorts.local(for: 5173, box: box), 5174)
        XCTAssertNil(ForwardedPorts.local(for: 5174, box: box))
        XCTAssertTrue(ForwardedPorts.leads(5174, to: box))
        XCTAssertFalse(ForwardedPorts.leads(5175, to: box), "another box's")
        ForwardedPorts.set([5176: .init(remote: 80, host: "x")], box: "bx_other", project: "/r/web")
        XCTAssertNil(ForwardedPorts.box(project: "/r/web"), "two boxes: only the agent tells which")
        ForwardedPorts.set([:], box: "bx_other")
        XCTAssertEqual(DevServer(port: 4000).url?.absoluteString, "http://localhost:4000", "one of this Mac's is as before")
        XCTAssertEqual(DevServer(port: 4000).help, "Open http://localhost:4000")
    }
}
