import Foundation
import XCTest
@testable import Tako

/// A boat stand-in: boxes in memory, every call recorded, scripted states for `info`.
final class FakeBoxProvider: BoxProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var boxes: [String: BoxInfo] = [:]
    /// States `info` walks through per box before settling on the box's own state.
    var upcoming: [String: [BoxState]] = [:]
    var createError: BoxError?
    var hostKey: String? = "ssh-ed25519 AAAAhost"
    var created = 0

    var calls: [String] { lock.withLock { _calls } }
    private func record(_ call: String) { lock.withLock { _calls.append(call) } }

    func create(_ request: BoxCreateRequest) async throws -> BoxInfo {
        record("create \(request.name) ttl=\(request.ttlSeconds) labels=\(request.labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
        try await Task.sleep(nanoseconds: 20_000_000)
        if let createError { throw createError }
        let id = lock.withLock { () -> String in
            created += 1
            return "bx_new\(["a", "b", "c", "d"][created - 1])2345"
        }
        let box = BoxInfo(id: id, name: request.name, state: .provisioning, ip: nil, sshEndpoint: nil, ttlSeconds: request.ttlSeconds)
        lock.withLock {
            boxes[id] = BoxInfo(id: id, name: request.name, state: .ready, ip: "2001:db8::7", sshEndpoint: "203.0.113.9:22007",
                                ttlSeconds: request.ttlSeconds)
            upcoming[id] = [.provisioning]
        }
        return box
    }

    func info(_ id: String) async throws -> BoxInfo {
        record("info \(id)")
        return try lock.withLock {
            guard var box = boxes[id] else { throw BoxError.notFound("sandboxes/\(id)") }
            if var next = upcoming[id], !next.isEmpty {
                box.state = next.removeFirst()
                upcoming[id] = next
            }
            return box
        }
    }

    func resume(_ id: String, ttlSeconds: Int) async throws {
        record("resume \(id) ttl=\(ttlSeconds)")
        lock.withLock {
            boxes[id]?.state = .ready
            upcoming[id] = [.provisioning]
        }
    }

    func stop(_ id: String) async throws {
        record("stop \(id)")
        lock.withLock { boxes[id]?.state = .archived }
    }

    func fork(_ id: String) async throws -> BoxInfo { throw BoxError.command("unused") }

    func extend(_ id: String, ttlSeconds: Int) async throws { record("extend \(id) ttl=\(ttlSeconds)") }

    func delete(_ id: String) async throws { record("delete \(id)") }

    func list(label: String, value: String) async throws -> [BoxInfo] {
        record("list \(label)=\(value)")
        return []
    }

    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess {
        record("sshkey \(id)")
        let box = lock.withLock { boxes[id] }
        return BoxAccess(user: "user", ip: box?.ip, sshEndpoint: box?.sshEndpoint, hostKey: hostKey)
    }

    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult {
        record("run \(id)")
        return BoxCommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(minutes: Double) { lock.withLock { current += minutes * 60 } }
}

final class BoxManagerTests: XCTestCase {
    private var directory: URL!
    private var provider: FakeBoxProvider!
    private var clock: TestClock!
    private let project = CloudProject(root: "/Users/me/Code/web", name: "web")

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("box-manager-\(UUID().uuidString)")
        provider = FakeBoxProvider()
        clock = TestClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func manager(idle: Int = 20) -> BoxManager {
        let clock = clock!
        return BoxManager(provider: provider, directory: directory, now: { clock.now }, pause: { _ in },
                          idleMinutes: { idle }, publicKey: { "ssh-ed25519 AAAApub me@mac" })
    }

    func testCreatesAMissingBoxWaitsForItAndPinsItsHostKey() async throws {
        let manager = manager()
        let endpoint = try await manager.ensureRunning(project, mayStart: true)
        XCTAssertEqual(provider.calls.first, "list tako-project=\(project.key)", "a lost record is looked up by label first")
        XCTAssertTrue(provider.calls.contains("create tako-web ttl=1200 labels=tako=1,tako-project=\(project.key)"))
        XCTAssertTrue(provider.calls.contains("info bx_newa2345"), "polls until the new box is up")
        XCTAssertEqual(provider.calls.last, "sshkey bx_newa2345")
        XCTAssertEqual(endpoint, BoxEndpoint(boxID: "bx_newa2345", user: "user", ipv6: "2001:db8::7", host4: "203.0.113.9",
                                             port4: 22007, hostKeyAlias: "tako-bx_newa2345",
                                             knownHostsPath: directory.appendingPathComponent("known_hosts").path))
        let knownHosts = try String(contentsOf: directory.appendingPathComponent("known_hosts"), encoding: .utf8)
        XCTAssertEqual(knownHosts, "tako-bx_newa2345 ssh-ed25519 AAAAhost\n")
        let reloaded = await self.manager().record(for: project)
        XCTAssertEqual(reloaded, BoxRecord(boxID: "bx_newa2345", bootstrapVersion: nil), "the project → box mapping is saved")
    }

    /// A reattach or a restore must never start a machine: only the user does.
    func testWithoutBeingAskedItNeverResumesOrCreatesABox() async throws {
        let manager = manager()
        do {
            _ = try await manager.ensureRunning(project, mayStart: false)
            XCTFail("no box, and nobody asked for one")
        } catch { XCTAssertEqual(error as? BoxError, .stopped) }
        XCTAssertFalse(provider.calls.contains { $0.hasPrefix("create") })
        _ = try await manager.ensureRunning(project, mayStart: true)
        provider.boxes["bx_newa2345"]?.state = .archived
        do {
            _ = try await manager.ensureRunning(project, mayStart: false)
            XCTFail("a stopped box stays stopped")
        } catch { XCTAssertEqual(error as? BoxError, .stopped) }
        XCTAssertFalse(provider.calls.contains { $0.hasPrefix("resume") })
        let up = await manager.isUp(project)
        XCTAssertEqual(up, false)
        // Pressing Return is asking.
        _ = try await manager.ensureRunning(project, mayStart: true)
        XCTAssertTrue(provider.calls.contains { $0.hasPrefix("resume") })
        // A box already up is simply reached.
        _ = try await manager.ensureRunning(project, mayStart: false)
    }

    func testNoBoxIsCreatedWithoutAnSSHKey() async throws {
        let manager = BoxManager(provider: provider, directory: directory, pause: { _ in }, publicKey: { nil })
        do {
            _ = try await manager.ensureRunning(project, mayStart: true)
            XCTFail("the box would be unreachable")
        } catch { XCTAssertTrue("\(error)".contains("No SSH key")) }
        XCTAssertEqual(provider.calls, [])
    }

    func testResumesAStoppedBoxOnce() async throws {
        let first = manager()
        _ = try await first.ensureRunning(project, mayStart: true)
        provider.boxes["bx_newa2345"]?.state = .archived
        // A resume replaces the host key.
        provider.hostKey = "ssh-ed25519 AAAAnewhost"
        let second = manager()
        _ = try await second.ensureRunning(project, mayStart: true)
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("resume") }, ["resume bx_newa2345 ttl=1200"])
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("create") }.count, 1, "never a second box")
        let knownHosts = try String(contentsOf: directory.appendingPathComponent("known_hosts"), encoding: .utf8)
        XCTAssertEqual(knownHosts, "tako-bx_newa2345 ssh-ed25519 AAAAnewhost\n", "the alias's line is replaced, not added to")
    }

    func testRecreatesWhenTheRecordedBoxIsGone() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, mayStart: true)
        provider.boxes = [:]
        let endpoint = try await manager.ensureRunning(project, mayStart: true)
        XCTAssertEqual(endpoint.boxID, "bx_newb2345")
        let record = await manager.record(for: project)
        XCTAssertEqual(record?.boxID, "bx_newb2345")
    }

    func testConcurrentAttachesShareOneStart() async throws {
        let manager = manager()
        async let first = manager.ensureRunning(project, mayStart: true)
        async let second = manager.ensureRunning(project, mayStart: true)
        let ids = try await [first.boxID, second.boxID]
        XCTAssertEqual(ids, ["bx_newa2345", "bx_newa2345"])
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("create") }.count, 1)
    }

    func testLimitErrorsReachTheCallerUnchanged() async {
        provider.createError = .limit(code: "limit_reached", message: "2 active sandboxes", retryAfter: nil)
        do {
            _ = try await manager().ensureRunning(project, mayStart: true)
            XCTFail("expected the limit")
        } catch {
            XCTAssertEqual(error as? BoxError, .limit(code: "limit_reached", message: "2 active sandboxes", retryAfter: nil))
        }
    }

    func testRefusesToConnectWithoutAHostKey() async {
        provider.hostKey = nil
        do {
            _ = try await manager().ensureRunning(project, mayStart: true)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue("\(error)".contains("unpinned"))
        }
    }

    func testStopsAfterTheIdleMinutesAndNotBefore() async throws {
        let manager = manager(idle: 20)
        _ = try await manager.ensureRunning(project, mayStart: true)
        clock.advance(minutes: 19)
        var stopped = await manager.heartbeat(active: [])
        XCTAssertTrue(stopped.isEmpty)
        XCTAssertFalse(provider.calls.contains("stop bx_newa2345"))
        clock.advance(minutes: 1.5)
        stopped = await manager.heartbeat(active: [])
        XCTAssertEqual(stopped, [project.key])
        XCTAssertTrue(provider.calls.contains("stop bx_newa2345"))
        let running = await manager.running
        XCTAssertTrue(running.isEmpty)
    }

    func testActiveProjectsAreExtendedAndKeptRunning() async throws {
        let manager = manager(idle: 20)
        _ = try await manager.ensureRunning(project, mayStart: true)
        for _ in 0..<40 {
            clock.advance(minutes: 1)
            let stopped = await manager.heartbeat(active: [project.key])
            XCTAssertTrue(stopped.isEmpty)
        }
        XCTAssertEqual(provider.calls.filter { $0 == "extend bx_newa2345 ttl=1200" }.count, 40)
        XCTAssertFalse(provider.calls.contains("stop bx_newa2345"))
        // Idle from the last activity, not from the start.
        clock.advance(minutes: 10)
        let early = await manager.heartbeat(active: [])
        XCTAssertTrue(early.isEmpty)
        clock.advance(minutes: 11)
        let late = await manager.heartbeat(active: [])
        XCTAssertEqual(late, [project.key])
    }

    func testABoxThatStoppedItselfIsReported() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, mayStart: true)
        provider.boxes["bx_newa2345"]?.state = .archived
        let stopped = await manager.heartbeat(active: [project.key])
        XCTAssertEqual(stopped, [project.key])
        XCTAssertFalse(provider.calls.contains("stop bx_newa2345"), "already stopped; nothing to send")
    }

    func testTTLStaysInsideTheTrialCap() async {
        let long = await manager(idle: 500).ttlSeconds
        let short = await manager(idle: 1).ttlSeconds
        XCTAssertEqual(long, 7200)
        XCTAssertEqual(short, 300)
    }
}
