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
    /// Thrown once each, by the call's name ("info", "resume", "stop", "extend", "create", "sshkey",
    /// "start", "list"), before that call does anything.
    var failures: [String: [BoxError]] = [:]
    /// The create reaches boat and makes the box, but its answer is lost.
    var losesCreateAnswer = false
    /// Awaited inside `stop`, to catch a launch in the middle of one.
    var whileStopping: (@Sendable () async -> Void)?
    var requests: [BoxCreateRequest] = []
    private var byKey: [String: String] = [:]
    /// What a started command answers, poll by poll; nil while it runs.
    var results: [BoxCommandResult?] = []
    /// Answers a command by what it runs; nil leaves it to the rest.
    var onRun: (@Sendable (_ script: String, _ env: [String: String], _ stdin: String?) async throws -> BoxCommandResult?)?
    var hostKey: String? = "ssh-ed25519 AAAAhost"
    var created = 0
    /// boat's numbers for the account; a key that can't read them gets nil. Starts are included unless a test says otherwise.
    var onLimits: @Sendable () async throws -> BoxAccountLimits? = { BoxAccountLimits(nextStartDollars: 0) }
    func limits() async throws -> BoxAccountLimits? { try await onLimits() }

    var calls: [String] { lock.withLock { _calls } }
    private func record(_ call: String) { lock.withLock { _calls.append(call) } }
    private func fail(_ name: String) throws {
        let error = lock.withLock { () -> BoxError? in
            guard let next = failures[name]?.first else { return nil }
            failures[name]?.removeFirst()
            return next
        }
        if let error { throw error }
    }
    func count(_ prefix: String) -> Int { calls.filter { $0.hasPrefix(prefix) }.count }

    func create(_ request: BoxCreateRequest) async throws -> BoxInfo {
        record("create \(request.name) ttl=\(request.ttlSeconds) labels=\(request.labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
        lock.withLock { requests.append(request) }
        try await Task.sleep(nanoseconds: 20_000_000)
        try fail("create")
        if let createError { throw createError }
        // boat answers a repeated key with the box the first request made.
        if let id = lock.withLock({ byKey[request.idempotencyKey] }) { return try await info(id) }
        let id = lock.withLock { () -> String in
            created += 1
            return "bx_new\(["a", "b", "c", "d", "e", "f", "g", "h"][created - 1])2345"
        }
        let box = BoxInfo(id: id, name: request.name, state: .provisioning, ip: nil, sshEndpoint: nil, ttlSeconds: request.ttlSeconds, labels: request.labels)
        lock.withLock {
            byKey[request.idempotencyKey] = id
            boxes[id] = BoxInfo(id: id, name: request.name, state: .ready, ip: "2001:db8::7", sshEndpoint: "203.0.113.9:22007",
                                ttlSeconds: request.ttlSeconds, labels: request.labels)
            upcoming[id] = [.provisioning]
        }
        if losesCreateAnswer {
            losesCreateAnswer = false
            throw BoxError.timedOut("boat")
        }
        return box
    }

    func info(_ id: String) async throws -> BoxInfo {
        record("info \(id)")
        try fail("info")
        return try lock.withLock {
            guard var box = boxes[id] else { throw BoxError.notFound("sandboxes/\(id)") }
            if var next = upcoming[id], !next.isEmpty {
                box.state = next.removeFirst()
                upcoming[id] = next
            }
            return box
        }
    }

    func resume(_ id: String, ttlSeconds: Int, size: BoxSize?) async throws {
        record("resume \(id) ttl=\(ttlSeconds)" + (size.map { " size=\($0.rawValue)" } ?? ""))
        try fail("resume")
        lock.withLock {
            boxes[id]?.state = .ready
            upcoming[id] = [.provisioning]
        }
    }

    func stop(_ id: String) async throws {
        record("stop \(id)")
        try fail("stop")
        await whileStopping?()
        lock.withLock { boxes[id]?.state = .archived }
    }

    /// A copy is a new box that starts from another one.
    func fork(_ id: String, _ request: BoxCreateRequest) async throws -> BoxInfo {
        record("fork \(id)")
        try fail("fork")
        guard lock.withLock({ boxes[id]?.state == .archived }) else { throw BoxError.conflict(code: "not_stopped", message: "still running") }
        return try await create(request)
    }

    func extend(_ id: String, ttlSeconds: Int) async throws {
        record("extend \(id) ttl=\(ttlSeconds)")
        try fail("extend")
    }

    func delete(_ id: String) async throws { record("delete \(id)") }

    func list(label: String, value: String) async throws -> [BoxInfo] {
        record("list \(label)=\(value)")
        try fail("list")
        return lock.withLock { boxes.values.filter { $0.labels[label] == value }.sorted { $0.id < $1.id } }
    }

    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess {
        record("sshkey \(id)")
        try fail("sshkey")
        let box = lock.withLock { boxes[id] }
        return BoxAccess(user: "user", ip: box?.ip, sshEndpoint: box?.sshEndpoint, hostKey: hostKey)
    }

    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult {
        record("run \(id)")
        try fail("run")
        if let result = try await onRun?(command, env, stdin) { return result }
        return BoxCommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    }

    func start(_ id: String, command: String, env: [String: String], stdin: String?) async throws -> Int {
        record("start \(id)")
        try fail("start")
        if let result = try await onRun?(command, env, stdin) { lock.withLock { results = [result] } }
        return 7
    }

    func status(_ id: String, process: Int) async throws -> BoxCommandStatus {
        record("result \(process)")
        let next = lock.withLock { results.count > 1 ? results.removeFirst() : results.first ?? nil }
        return next.map(BoxCommandStatus.done) ?? .running(stdout: "bootstrapped\nstep: Cloning the project\n")
    }

    func cancel(_ id: String, process: Int) async throws { record("cancel \(process)") }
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

    private func manager(idle: Int = 20, silent: Int = 60, dollars: Double = 1, mac: String = "mac1") -> BoxManager {
        let clock = clock!
        return BoxManager(provider: provider, directory: directory, now: { clock.now }, pause: { _ in },
                          limits: { BoxLimits(idleMinutes: idle, silentMinutes: silent, dailyDollars: dollars) },
                          publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: mac)
    }

    /// Not async, so these are the plain `setUp` and `tearDown`.
    private func startOver() {
        tearDown()
        setUp()
    }

    /// A heartbeat with the project's pane open and its agent at rest.
    private func idle(_ sign: Date? = nil) -> [String: BoxActivity] { [project.key: BoxActivity(lastSign: sign)] }
    /// An agent at work, seen to be so just now.
    private func busy() -> [String: BoxActivity] { [project.key: BoxActivity(working: true, lastSign: clock.now)] }

    /// A pane was closed: its agent is written down until a setup has ended it.
    func testAClosedPanesAgentIsWrittenDownUntilItEnds() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        for name in ["tako-one", "tako-two", "tako-one"] { await manager.endLater(name, project: project) }
        var ended = await manager.record(for: project)?.ended
        XCTAssertEqual(ended, ["tako-two", "tako-one"])
        await manager.ended(["tako-one"], project: project)
        ended = await manager.record(for: project)?.ended
        XCTAssertEqual(ended, ["tako-two"])
    }

    func testCreatesAMissingBoxWaitsForItAndPinsItsHostKey() async throws {
        let manager = manager()
        let endpoint = try await manager.ensureRunning(project, .start)
        XCTAssertEqual(provider.calls.first, "list tako-project=\(project.key)", "a lost record is looked up by label first")
        XCTAssertTrue(provider.calls.contains("create tako-web ttl=1200 labels=tako=1,tako-mac=mac1,tako-project=\(project.key)"))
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
            _ = try await manager.ensureRunning(project, .attach)
            XCTFail("no box, and nobody asked for one")
        } catch { XCTAssertEqual(error as? BoxError, .stopped) }
        XCTAssertFalse(provider.calls.contains { $0.hasPrefix("create") })
        _ = try await manager.ensureRunning(project, .start)
        provider.boxes["bx_newa2345"]?.state = .archived
        do {
            _ = try await manager.ensureRunning(project, .attach)
            XCTFail("a stopped box stays stopped")
        } catch { XCTAssertEqual(error as? BoxError, .stopped) }
        XCTAssertFalse(provider.calls.contains { $0.hasPrefix("resume") })
        let up = await manager.isUp(project)
        XCTAssertEqual(up, false)
        // Pressing Return is asking.
        _ = try await manager.ensureRunning(project, .start)
        XCTAssertTrue(provider.calls.contains { $0.hasPrefix("resume") })
        // A box already up is simply reached.
        _ = try await manager.ensureRunning(project, .attach)
    }

    func testNoBoxIsCreatedWithoutAnSSHKey() async throws {
        let manager = BoxManager(provider: provider, directory: directory, pause: { _ in }, publicKey: { nil })
        do {
            _ = try await manager.ensureRunning(project, .start)
            XCTFail("the box would be unreachable")
        } catch { XCTAssertTrue("\(error)".contains("No SSH key")) }
        XCTAssertEqual(provider.calls, [])
    }

    /// A stopped box may keep its memory for a while, so what was sent there goes first.
    func testABoxIsClearedBeforeItIsStopped() async throws {
        let provider = provider!
        let seen = LockedCalls()
        let manager = BoxManager(provider: provider, directory: directory, pause: { _ in }, publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1",
                                 beforeStop: { box in seen.add(["clear \(box)"] + provider.calls.filter { $0.hasPrefix("stop") }); return true })
        _ = try await manager.ensureRunning(project, .start)
        try await manager.stop(project)
        let record = await manager.record(for: project)
        XCTAssertEqual(record?.credentialsCleared, true)
        XCTAssertEqual(seen.all, ["clear bx_newa2345"], "before boat was told")
        XCTAssertTrue(provider.calls.contains("stop bx_newa2345"))
    }

    func testUnverifiedCredentialCleanupStillStopsAndWarns() async throws {
        let boxes = BoxManager(provider: provider, directory: directory, pause: { _ in },
                               publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1", beforeStop: { _ in false })
        _ = try await boxes.ensureRunning(project, .start)
        try await boxes.stop(project)
        let record = await boxes.record(for: project)
        XCTAssertEqual(record?.credentialsCleared, false)
        XCTAssertTrue(provider.calls.contains("stop bx_newa2345"))
    }

    private final class LockedCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        var all: [String] { lock.withLock { calls } }
        func add(_ more: [String]) { lock.withLock { calls += more } }
    }

    func testResumesAStoppedBoxOnce() async throws {
        let first = manager()
        _ = try await first.ensureRunning(project, .start)
        provider.boxes["bx_newa2345"]?.state = .archived
        // A resume replaces the host key.
        provider.hostKey = "ssh-ed25519 AAAAnewhost"
        let second = manager()
        _ = try await second.ensureRunning(project, .start)
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("resume") }, ["resume bx_newa2345 ttl=1200"])
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("create") }.count, 1, "never a second box")
        let knownHosts = try String(contentsOf: directory.appendingPathComponent("known_hosts"), encoding: .utf8)
        XCTAssertEqual(knownHosts, "tako-bx_newa2345 ssh-ed25519 AAAAnewhost\n", "the alias's line is replaced, not added to")
    }

    func testResumeRefreshesKeyInTheSameAppAtTheSameAddress() async throws {
        let boxes = manager()
        let first = try await boxes.ensureRunning(project, .start)
        provider.boxes[first.boxID]?.state = .archived
        provider.hostKey = "ssh-ed25519 AAAAnewhost"
        let second = try await boxes.ensureRunning(project, .start, fresh: false)
        XCTAssertEqual(first, second)
        let saved = try String(contentsOf: directory.appendingPathComponent("known_hosts"), encoding: .utf8)
        XCTAssertEqual(saved, "tako-bx_newa2345 ssh-ed25519 AAAAnewhost\n")
    }

    func testUnreadablePinsPreventConnectionAndArePreserved() async throws {
        let boxes = manager()
        let file = directory.appendingPathComponent("known_hosts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let invalid = Data([0xff, 0xfe, 0xff])
        try invalid.write(to: file)
        do {
            _ = try await boxes.ensureRunning(project, .start)
            XCTFail("expected an SSH key storage failure")
        } catch { XCTAssertTrue("\(error)".contains("known_hosts")) }
        XCTAssertEqual(try Data(contentsOf: file), invalid)
    }

    func testRecreatesWhenTheRecordedBoxIsGone() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        provider.boxes = [:]
        let endpoint = try await manager.ensureRunning(project, .start)
        XCTAssertEqual(endpoint.boxID, "bx_newb2345")
        let record = await manager.record(for: project)
        XCTAssertEqual(record?.boxID, "bx_newb2345")
    }

    func testConcurrentAttachesShareOneStart() async throws {
        let manager = manager()
        async let first = manager.ensureRunning(project, .start)
        async let second = manager.ensureRunning(project, .start)
        let ids = try await [first.boxID, second.boxID]
        XCTAssertEqual(ids, ["bx_newa2345", "bx_newa2345"])
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("create") }.count, 1)
    }

    func testLimitErrorsReachTheCallerUnchanged() async {
        provider.createError = .limit(code: "limit_reached", message: "2 active sandboxes", retryAfter: nil)
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("expected the limit")
        } catch {
            XCTAssertEqual(error as? BoxError, .limit(code: "limit_reached", message: "2 active sandboxes", retryAfter: nil))
        }
    }

    func testRefusesToConnectWithoutAHostKey() async {
        provider.hostKey = nil
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue("\(error)".contains("unpinned"))
        }
    }

    func testStopsAfterTheIdleMinutesAndNotBefore() async throws {
        let manager = manager(idle: 20)
        _ = try await manager.ensureRunning(project, .start)
        clock.advance(minutes: 19)
        var stopped = await manager.heartbeat(idle()).stopped
        XCTAssertTrue(stopped.isEmpty)
        XCTAssertFalse(provider.calls.contains("stop bx_newa2345"))
        clock.advance(minutes: 1.5)
        stopped = await manager.heartbeat(idle()).stopped
        XCTAssertEqual(stopped, [project.key: .idle(minutes: 20)])
        XCTAssertTrue(provider.calls.contains("stop bx_newa2345"))
        let running = await manager.running
        XCTAssertTrue(running.isEmpty)
    }

    func testWakeGraceDefersIdleAndSilentStopsWithoutResettingActivity() async throws {
        let manager = manager()
        let other = CloudProject(root: "/Users/me/Code/api", name: "api")
        _ = try await manager.ensureRunning(project, .start)
        _ = try await manager.ensureRunning(other, .start)
        _ = await manager.extend([project.key, other.key], ttlSeconds: BoxManager.maxTTL)
        let stale = [project.key: BoxActivity(lastSign: clock.now), other.key: BoxActivity(working: true, lastSign: clock.now)]
        clock.advance(minutes: 65)
        manager.didWake(at: clock.now)
        let first = await manager.heartbeat(stale)
        XCTAssertTrue(first.stopped.isEmpty)
        XCTAssertTrue(first.warnings.isEmpty)
        clock.advance(minutes: 1)
        let reconnecting = await manager.heartbeat(stale)
        XCTAssertTrue(reconnecting.stopped.isEmpty)
        clock.advance(minutes: 1)
        let after = await manager.heartbeat(stale)
        XCTAssertEqual(after.stopped, [project.key: .idle(minutes: 20), other.key: .silent(minutes: 60)])
    }

    func testWakeGraceKeepsDailyAndSwarmLimits() async throws {
        for capped in [false, true] {
            if capped { startOver() }
            let time = clock!, limit = 0.012 // Twenty minutes of a default box.
            let caps = capped ? [project.projectKey: SpendCap(dollars: limit, since: time.now)] : [:]
            let manager = BoxManager(provider: provider, directory: directory, now: { time.now }, pause: { _ in },
                                     limits: { BoxLimits(dailyDollars: capped ? 1 : limit, caps: caps) },
                                     publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1")
            _ = try await manager.ensureRunning(project, .start)
            time.advance(minutes: 19.5)
            manager.didWake(at: time.now)
            let report = await manager.heartbeat(busy())
            let reason: BoxStop = capped ? .swarmLimit(dollars: limit) : .dailyLimit(dollars: limit)
            XCTAssertEqual(report.stopped, [project.key: reason])
        }
    }

    func testWakeGraceDoesNotKeepAnAbandonedBox() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        _ = await manager.heartbeat([:])
        clock.advance(minutes: 3)
        manager.didWake(at: clock.now)
        let report = await manager.heartbeat([:])
        XCTAssertEqual(report.stopped, [project.key: .noPanes])
    }

    func testActiveProjectsAreExtendedAndKeptRunning() async throws {
        let manager = manager(idle: 20)
        _ = try await manager.ensureRunning(project, .start)
        for _ in 0..<40 {
            clock.advance(minutes: 1)
            let stopped = await manager.heartbeat(busy()).stopped
            XCTAssertTrue(stopped.isEmpty)
        }
        XCTAssertEqual(provider.calls.filter { $0 == "extend bx_newa2345 ttl=1200" }.count, 40)
        XCTAssertFalse(provider.calls.contains("stop bx_newa2345"))
        // Idle from the last activity, not from the start.
        clock.advance(minutes: 10)
        let early = await manager.heartbeat(idle()).stopped
        XCTAssertTrue(early.isEmpty)
        clock.advance(minutes: 11)
        let late = await manager.heartbeat(idle()).stopped
        XCTAssertEqual(late, [project.key: .idle(minutes: 20)])
    }

    func testABoxThatStoppedItselfIsReported() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        provider.boxes["bx_newa2345"]?.state = .archived
        let stoppedAt = clock.now.addingTimeInterval(-12 * 86_400)
        provider.boxes["bx_newa2345"]?.stoppedAt = stoppedAt
        let stopped = await manager.heartbeat(busy()).stopped
        let record = await manager.record(for: project)
        XCTAssertEqual(record?.stoppedAt, stoppedAt)
        XCTAssertEqual(stopped, [project.key: .itself])
        XCTAssertFalse(provider.calls.contains("stop bx_newa2345"), "already stopped; nothing to send")
    }

    func testTTLStaysInsideTheTrialCap() async {
        let long = await manager(idle: 500).ttlSeconds
        let short = await manager(idle: 1).ttlSeconds
        XCTAssertEqual(long, 7200)
        XCTAssertEqual(short, 300)
    }

    // MARK: - Limits

    /// The daily limit counts from Tako's own ledger: with boat unreachable it still stops asking.
    func testNoBoxRunsPastTodaysLimitEvenWhenBoatNeverAnswers() async throws {
        // Half an hour of a default box.
        let manager = manager(idle: 20, dollars: 0.018)
        _ = try await manager.ensureRunning(project, .start)
        var report = BoxReport()
        for _ in 0..<40 where report.stopped.isEmpty {
            clock.advance(minutes: 1)
            provider.failures["info"] = [.transport("offline")]
            report = await manager.heartbeat(busy())
        }
        XCTAssertEqual(report.stopped, [project.key: .dailyLimit(dollars: 0.018)])
        XCTAssertEqual(provider.count("stop"), 1)
        let ledger = await manager.ledger
        XCTAssertLessThanOrEqual(ledger.spentToday(now: clock.now), 0.018)
        // Every grant ended inside the limit, so it holds without that stop too.
        let grants = provider.calls.filter { $0.hasPrefix("extend") }.compactMap { Int($0.split(separator: "=").last ?? "") }
        XCTAssertEqual(grants.first, 1200)
        XCTAssertLessThan(try XCTUnwrap(grants.last), 200, "the last grants shrink to what is left")
        do {
            _ = try await manager.ensureRunning(project, .start)
            XCTFail("the limit also refuses a new start")
        } catch BoxError.dailyLimit { }
        // Tomorrow it runs again, also after a restart of Tako.
        clock.advance(minutes: 24 * 60)
        _ = try await self.manager(dollars: 0.018).ensureRunning(project, .start)
    }

    func testTheLimitIsKnownToAFreshTako() async throws {
        _ = try await manager().ensureRunning(project, .start)
        clock.advance(minutes: 10)
        let ledger = await manager().ledger
        XCTAssertEqual(ledger.spentToday(now: clock.now), 0.006, accuracy: 0.0001)
        // The Mac was off: the run ends at the auto-stop boat was given, not now.
        clock.advance(minutes: 600)
        let spent = ledger.runs.reduce(0) { $0 + $1.stopped(by: clock.now).timeIntervalSince($1.start) }
        XCTAssertEqual(spent, 1200)
    }

    func testTwoBoxesShareOneLimit() async throws {
        let other = CloudProject(root: "/Users/me/Code/api", name: "api")
        let manager = manager(idle: 20, dollars: 0.018)
        _ = try await manager.ensureRunning(project, .start)
        _ = try await manager.ensureRunning(other, .start)
        XCTAssertEqual(provider.requests.map(\.ttlSeconds), [1200, 600], "20 of the 30 minutes are already promised")
    }

    func testAnAgentThatOnlyClaimsToWorkIsStoppedAndAWorkingOneIsNot() async throws {
        let manager = manager(idle: 20, silent: 60)
        _ = try await manager.ensureRunning(project, .start)
        let started = clock.now
        var report = BoxReport()
        var warnedAt: Double?
        var minutes = 0.0
        while report.stopped.isEmpty, minutes < 90 {
            clock.advance(minutes: 1)
            minutes += 1
            report = await manager.heartbeat([project.key: BoxActivity(working: true, lastSign: started)])
            if let warning = report.warnings[project.key] {
                XCTAssertNil(warnedAt, "said once")
                XCTAssertEqual(warning, BoxWarning(reason: .silent(minutes: 60), minutesLeft: 10))
                warnedAt = minutes
            }
        }
        XCTAssertEqual(report.stopped, [project.key: .silent(minutes: 60)])
        XCTAssertEqual(minutes, 60)
        XCTAssertEqual(warnedAt, 50)
        _ = try await manager.ensureRunning(project, .start)
        for _ in 0..<300 {
            clock.advance(minutes: 1)
            let report = await manager.heartbeat(busy())
            XCTAssertEqual(report, BoxReport(), "five hours of real work are left alone")
        }
    }

    func testAFailedStopIsTriedAgain() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        clock.advance(minutes: 21)
        provider.failures["stop"] = [.http(status: 500, code: "x", message: "y")]
        var report = await manager.heartbeat(idle())
        XCTAssertEqual(report.stopped, [:], "not stopped, and not said to be")
        clock.advance(minutes: 1)
        report = await manager.heartbeat(idle())
        XCTAssertEqual(report.stopped, [project.key: .idle(minutes: 20)])
    }

    // MARK: - Ways a box could outlive its use

    func testABoxWithNoPaneLeftIsStopped() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        clock.advance(minutes: 1)
        var report = await manager.heartbeat([:])
        XCTAssertEqual(report.stopped, [:])
        clock.advance(minutes: 2)
        report = await manager.heartbeat([:])
        XCTAssertEqual(report.stopped, [project.key: .noPanes])
    }

    func testABoxWhoseStartFailedHalfwayIsStillStopped() async throws {
        let manager = manager()
        provider.failures["sshkey"] = [.http(status: 500, code: "x", message: "y")]
        do {
            _ = try await manager.ensureRunning(project, .start)
            XCTFail("expected the failure")
        } catch {}
        let running = await manager.running
        XCTAssertEqual(running, [project.key], "it runs, so it is watched")
        _ = await manager.heartbeat([:])
        clock.advance(minutes: 3)
        let report = await manager.heartbeat([:])
        XCTAssertEqual(report.stopped, [project.key: .noPanes])
    }

    func testABoxLeftByTheLastTakoIsStopped() async throws {
        _ = try await manager().ensureRunning(project, .start)
        XCTAssertTrue(BoxManager.hasOpenRuns(in: directory, now: clock.now))
        let next = manager()
        _ = await next.heartbeat([:])
        clock.advance(minutes: 3)
        let report = await next.heartbeat([:])
        XCTAssertEqual(report.stopped, [project.key: .noPanes])
        XCTAssertFalse(BoxManager.hasOpenRuns(in: directory, now: clock.now))
    }

    func testStraysOfThisMacAreStoppedAndNobodyElses() async throws {
        func box(_ id: String, mac: String?) -> BoxInfo {
            var labels = ["tako": "1", BoxManager.labelKey: "0123456789abcdef"]
            labels[BoxManager.macKey] = mac
            return BoxInfo(id: id, name: id, state: .ready, labels: labels)
        }
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        provider.boxes["bx_stray234"] = box("bx_stray234", mac: "mac1")
        provider.boxes["bx_other234"] = box("bx_other234", mac: "mac2")
        provider.boxes["bx_nomac234"] = box("bx_nomac234", mac: nil)
        _ = await manager.heartbeat(busy())
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("stop") }, ["stop bx_stray234"])
    }

    /// The same project on two Macs of one account: each has its own box.
    func testAnotherMacsBoxIsNeverUsed() async throws {
        _ = try await manager(mac: "mac2").ensureRunning(project, .start)
        try FileManager.default.removeItem(at: directory)
        let endpoint = try await manager(mac: "mac1").ensureRunning(project, .start)
        XCTAssertEqual(endpoint.boxID, "bx_newb2345")
    }

    func testARunningDuplicateIsPreferredToAStoppedOne() async throws {
        let labels = [BoxManager.labelKey: project.key, BoxManager.macKey: "mac1"]
        provider.boxes["bx_aaaaaaaa"] = BoxInfo(id: "bx_aaaaaaaa", name: "a", state: .archived, ip: "2001:db8::1", labels: labels)
        provider.boxes["bx_bbbbbbbb"] = BoxInfo(id: "bx_bbbbbbbb", name: "b", state: .ready, ip: "2001:db8::2", labels: labels)
        let endpoint = try await manager().ensureRunning(project, .start)
        XCTAssertEqual(endpoint.boxID, "bx_bbbbbbbb")
    }

    /// A launch in the middle of an idle stop waits for it, then starts the box again.
    func testALaunchDuringAStopGetsARunningBox() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        clock.advance(minutes: 21)
        let project = project
        let launch = LockedTask()
        provider.whileStopping = {
            launch.task = Task { try await manager.ensureRunning(project, .start) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = await manager.heartbeat(idle())
        provider.whileStopping = nil
        _ = try await launch.task?.value
        XCTAssertEqual(provider.boxes["bx_newa2345"]?.state, .ready)
        XCTAssertEqual(provider.count("resume"), 1)
        let running = await manager.running
        XCTAssertEqual(running, [project.key])
    }

    private final class LockedTask: @unchecked Sendable { var task: Task<BoxEndpoint, Error>? }

    // MARK: - Temporary errors and lost answers

    func testTemporaryAnswersAreWaitedOut() async throws {
        provider.failures = ["create": [.temporary(code: "no_ready_machine", message: "", retryAfter: 2)],
                             "info": [.temporary(code: "sandbox_starting", message: "", retryAfter: nil), .transport("blip")],
                             "sshkey": [.temporary(code: "ssh_host_key_unavailable", message: "", retryAfter: nil)]]
        _ = try await manager().ensureRunning(project, .start)
        XCTAssertEqual(provider.created, 1)
        XCTAssertEqual(Set(provider.requests.map(\.idempotencyKey)).count, 1)
    }

    func testTemporaryAnswersHaveAnEnd() async {
        provider.failures["create"] = Array(repeating: .temporary(code: "no_ready_machine", message: "", retryAfter: 30), count: 50)
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("expected it to give up")
        } catch { XCTAssertEqual((error as? BoxError)?.isTemporary, true) }
        XCTAssertEqual(provider.count("create"), 4, "90 seconds of waiting, 30 at a time")
    }

    func testALostCreateAnswerNeverMakesASecondBox() async throws {
        provider.losesCreateAnswer = true
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("the answer was lost")
        } catch {}
        // Return, in a new Tako: the same request again.
        _ = try await manager().ensureRunning(project, .start)
        XCTAssertEqual(provider.created, 1)
        // A refusal is final: the next request is a new one.
        let other = CloudProject(root: "/Users/me/Code/api", name: "api")
        let manager = manager()
        provider.failures["create"] = [.limit(code: "limit_reached", message: "", retryAfter: nil)]
        _ = try? await manager.ensureRunning(other, .start)
        _ = try await manager.ensureRunning(other, .start)
        XCTAssertEqual(Set(provider.requests.suffix(2).map(\.idempotencyKey)).count, 2)
        let ledger = await manager.ledger
        XCTAssertEqual(ledger.runs.filter { $0.end == nil }.count, 2, "the refused one costs nothing")
    }

    // MARK: - Boxes that are gone

    func testABoxWithWorkOnItIsReplacedOnlyWhenTheUserSaysSo() async throws {
        let gone: [(String, (FakeBoxProvider) -> Void)] = [
            ("no longer has it", { $0.boxes = [:] }),
            ("deleted its disk", { $0.boxes["bx_newa2345"]?.dataExpiredAt = Date(); $0.boxes["bx_newa2345"]?.state = .archived }),
            ("deleted its disk", {
                $0.boxes["bx_newa2345"]?.state = .archived
                $0.failures["resume"] = [.conflict(code: "snapshot_data_expired", message: "")]
            }),
            ("cancelled it", { $0.boxes["bx_newa2345"]?.state = .cancelled }),
        ]
        for (reason, breakIt) in gone {
            startOver()
            let manager = manager()
            _ = try await manager.ensureRunning(project, .start)
            await manager.markBootstrapped(project, version: 1)
            await manager.note(BoxWork(unpushed: 3, changed: 1, checkedAt: clock.now), project: project.key)
            breakIt(provider)
            for ask in [BoxManager.Ask.start, .start] {
                do {
                    _ = try await manager.ensureRunning(project, ask)
                    XCTFail("replaced without a word: \(reason)")
                } catch BoxError.lost(let message) {
                    XCTAssertTrue(message.contains(reason), message)
                    XCTAssertTrue(message.contains("3 unpushed commits and 1 changed file"), message)
                }
            }
            XCTAssertEqual(provider.created, 1)
            let endpoint = try await manager.ensureRunning(project, .replace)
            XCTAssertEqual(endpoint.boxID, "bx_newb2345", reason)
        }
    }

    func testABoxThatCannotStartFailsSoonAndSaysWhy() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        provider.boxes["bx_newa2345"]?.state = .error
        provider.boxes["bx_newa2345"]?.failure = "disk is full"
        provider.failures["resume"] = [.conflict(code: "sandbox_resuming", message: "")]
        let before = provider.count("info")
        do {
            _ = try await manager.ensureRunning(project, .start)
            XCTFail("expected the failure")
        } catch { XCTAssertTrue("\(error)".contains("disk is full"), "\(error)") }
        XCTAssertLessThan(provider.count("info") - before, 20)
    }

    // MARK: - What Tako can't read or trust

    func testAnUnreadableLedgerStartsNothing() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: directory.appendingPathComponent("usage.json"))
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("its boxes could no longer be counted")
        } catch { XCTAssertTrue("\(error)".contains("usage.json"), "\(error)") }
        XCTAssertEqual(provider.calls, [])
    }

    func testAddressesThatCouldChangeTheSSHConfigAreRefused() async throws {
        let evil = "x\n  ProxyCommand touch /tmp/no"
        for (ip, endpoint, key) in [(evil, "203.0.113.9:22", "ssh-ed25519 AAAA"), ("2001:db8::1", "\(evil):22", "ssh-ed25519 AAAA"),
                                    ("2001:db8::1", "203.0.113.9:99999", "ssh-ed25519 AAAA"), ("2001:db8::1", "203.0.113.9:22", "ssh-ed25519 AAAA\nother ssh-rsa BBBB")] {
            startOver()
            _ = try await manager().ensureRunning(project, .start)
            provider.boxes["bx_newa2345"]?.ip = ip
            provider.boxes["bx_newa2345"]?.sshEndpoint = endpoint
            provider.hostKey = key
            do {
                _ = try await manager().ensureRunning(project, .start)
                XCTFail("accepted \(ip) \(endpoint) \(key)")
            } catch { XCTAssertFalse("\(error)".contains("ProxyCommand"), "\(error)") }
        }
        XCTAssertTrue(BoxText.isUser("user") && BoxText.isHost("box-1.boat.dev") && BoxText.isHost("2001:db8::2d"))
        for bad in ["a b", "a\nb", "-oProxyCommand=x", "a\n", ""] { XCTAssertFalse(BoxText.isUser(bad) || BoxText.isHost(bad), bad) }
        XCTAssertEqual(BoxText.hostKey("ssh-ed25519 AAAAhost root@box\n"), "ssh-ed25519 AAAAhost")
        XCTAssertEqual(BoxText.printable("a\u{1B}]52;c;x\u{07}b\nc"), "a]52;c;xb c")
    }

    // MARK: - Setup

    func testALongSetupIsStartedOnceAndWaitedFor() async throws {
        let setup = BoxSetup(provider: provider, boxID: "bx_abcd2345", pause: { _ in })
        let done = BoxCommandResult(exitCode: 0, stdout: "created\n", stderr: "", timedOut: false)
        provider.results = [nil, nil, nil, done]
        provider.failures["start"] = [.temporary(code: "sandbox_starting", message: "", retryAfter: nil)]
        let result = try await setup.run("x", env: [:], stdin: "", isSetUp: false)
        XCTAssertEqual(result, done)
        XCTAssertEqual(provider.count("result"), 4)
        provider.results = [nil]
        do {
            _ = try await setup.run("x", env: [:], stdin: "", isSetUp: false)
            XCTFail("expected the time limit")
        } catch { XCTAssertTrue("\(error)".contains("60 minutes"), "\(error)") }
        XCTAssertEqual(provider.count("cancel"), 1, "nothing is left running behind it")
        XCTAssertEqual(provider.count("run"), 0)
        _ = try await setup.run("x", env: [:], stdin: "", isSetUp: true)
        XCTAssertEqual(provider.count("run"), 1, "a box that is set up takes one request")
    }

    // MARK: - Doctor

    func testTheDoctorNamesWhatIsMissingAndWhatIsAtRisk() {
        var facts = CloudDoctor.Facts(now: clock.now)
        XCTAssertTrue(CloudDoctor.lines(facts)[0].hasPrefix("! cloud: no boat API key"))
        facts.hasBoatKey = true
        facts.hasSSHKey = true
        var record = BoxRecord(boxID: "bx_abcd2345", work: BoxWork(unpushed: 2, changed: 0, checkedAt: clock.now))
        record.stoppedAt = clock.now.addingTimeInterval(-12 * 86_400)
        facts.records = ["k": record]
        var ledger = BoxLedger()
        ledger.open(box: "bx_abcd2345", project: "k", until: clock.now.addingTimeInterval(600), multiplier: 2, now: clock.now)
        facts.ledger = ledger
        let lines = CloudDoctor.lines(facts)
        XCTAssertTrue(lines[0].hasPrefix("✓"))
        XCTAssertTrue(lines[2].contains("$0.00 of $1.00 used today, 1 box running"), lines[2])
        XCTAssertEqual(lines[3], "! cloud: box bx_abcd2345 holds 2 unpushed commits, and boat may delete its disk in 2 days. Open the project and push it")
        facts.ledger = nil
        XCTAssertTrue(CloudDoctor.lines(facts)[2].hasPrefix("!"))
    }

    // MARK: - While Tako is still coming up, and what isn't known

    /// A relaunch hasn't brought its panes back yet: a box without them may have agents at work.
    func testNothingButTheDailyLimitStopsABoxBeforeTheLastRunIsBack() async throws {
        _ = try await manager(dollars: 0.0108).ensureRunning(project, .start)
        let next = manager(idle: 2, dollars: 0.0108)
        for _ in 0..<10 {
            clock.advance(minutes: 1)
            let report = await next.heartbeat([:], settled: false)
            XCTAssertEqual(report, BoxReport())
        }
        XCTAssertEqual(provider.count("stop") + provider.count("list tako-mac"), 0)
        let settled = await next.heartbeat(idle())
        XCTAssertEqual(settled.stopped, [:], "its idle time starts now")
        // 18 minutes of a box are $0.0108: the limit holds however long the restore takes.
        clock.advance(minutes: 7.5)
        let limit = await next.heartbeat([:], settled: false)
        XCTAssertEqual(limit.stopped, [project.key: .dailyLimit(dollars: 0.0108)])
        XCTAssertEqual(provider.count("stop"), 1)
    }

    func testAFileThatIsThereButCantBeReadIsNotAnEmptyOne() async throws {
        let url = directory.appendingPathComponent(CloudFile.usage)
        XCTAssertFalse(BoxManager.hasOpenRuns(in: directory, now: clock.now), "no file, no runs")
        // Reading a folder fails for everyone; permissions wouldn't stop root.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try CloudFile.read(url, empty: BoxLedger()))
        XCTAssertTrue(BoxManager.hasOpenRuns(in: directory, now: clock.now), "can't say, so somebody looks")
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("counted as nothing spent")
        } catch { XCTAssertTrue("\(error)".contains("usage.json"), "\(error)") }
        XCTAssertEqual(provider.calls, [])

        try FileManager.default.removeItem(at: url)
        _ = try await manager().ensureRunning(project, .start)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        guard getuid() != 0 else { return }
        do {
            _ = try await manager().ensureRunning(project, .start)
            XCTFail("counted as nothing spent")
        } catch { XCTAssertTrue("\(error)".contains("usage.json"), "\(error)") }
    }

    func testAStateThatIsNotAStopKeepsTheBoxWatchedAndCounted() async throws {
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        for state in [BoxState.unknown, .error, .archiving] {
            provider.boxes["bx_newa2345"]?.state = state
            clock.advance(minutes: 1)
            let report = await manager.heartbeat(busy())
            XCTAssertEqual(report, BoxReport(), state.rawValue)
            let running = await manager.running
            XCTAssertEqual(running, [project.key], state.rawValue)
            let ledger = await manager.ledger
            XCTAssertNotNil(ledger.openRun("bx_newa2345", at: clock.now), state.rawValue)
        }
        // An error is a stop once boat says since when.
        provider.boxes["bx_newa2345"]?.state = .error
        provider.boxes["bx_newa2345"]?.stoppedAt = clock.now
        clock.advance(minutes: 1)
        let report = await manager.heartbeat(busy())
        XCTAssertEqual(report.stopped, [project.key: .itself])
    }

    /// The second agent of a project joins the start the user agreed to for the first.
    func testAnAttachJoinsAStartUnderWay() async throws {
        let manager = manager()
        async let started = manager.ensureRunning(project, .start)
        while provider.count("create") == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        let joined = try await manager.ensureRunning(project, .attach)
        let first = try await started
        XCTAssertEqual(joined, first)
        XCTAssertEqual(provider.created, 1)
    }
}
