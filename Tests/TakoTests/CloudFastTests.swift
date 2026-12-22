import Foundation
import XCTest
@testable import Tako

/// How a cloud start is put together: what overlaps, what is shared by agents started together,
/// the prepared box, sizes, the daily limit's warnings and the timings. All of it against
/// `FakeBoxProvider`; nothing here can reach boat.
final class CloudFastTests: XCTestCase {
    private var directory: URL!
    private var provider: FakeBoxProvider!
    private var clock: TestClock!
    private let told = Told()

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-fast-\(UUID().uuidString)")
        provider = FakeBoxProvider()
        clock = TestClock()
        told.clear()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [BoxProgress] = []
        func add(_ item: BoxProgress) { lock.withLock { items.append(item) } }
        func clear() { lock.withLock { items = [] } }
        var steps: [String] { lock.withLock { items.compactMap { if case .step(let text) = $0 { return text } else { return nil } } } }
        var notes: [String] { lock.withLock { items.compactMap { if case .note(let text) = $0 { return text } else { return nil } } } }
    }

    /// Names in the order they were added, from any thread.
    private final class Trail: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
        func index(_ name: String) -> Int { all.firstIndex(of: name) ?? -1 }
    }

    /// Opens once; those who wait before that go on together.
    private actor Door {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
        func pass() async {
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }
    }

    private func manager(dollars: Double = 1, sizes: [String: BoxSize] = [:]) -> BoxManager {
        let clock = clock!, told = told
        return BoxManager(provider: provider, directory: directory, now: { clock.now }, pause: { _ in },
                          limits: { BoxLimits(dailyDollars: dollars, sizes: sizes) },
                          publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1", tell: { _, progress in told.add(progress) })
    }

    private func project(_ name: String) -> CloudProject { CloudProject(root: "/Users/me/Code/\(name)", name: name) }

    private func plan(_ agent: Int, _ name: String = "web") -> CloudSessionPlan {
        CloudSessionPlan(sessionID: "S\(agent)", tmuxSession: "tako-agent\(agent)", projectRoot: "/Users/me/Code/\(name)", projectName: name,
                         repoURL: "https://github.com/me/\(name).git", remoteDir: "", command: "exec claude")
    }

    private func request(_ agent: Int, _ name: String = "web", link: @escaping @Sendable (BoxEndpoint) async throws -> Void = { _ in }) -> BoxStart.Request {
        BoxStart.Request(plan: plan(agent, name), ask: .start, signIns: { BoxStart.SignIns(token: "t", secrets: [:]) }, link: link)
    }

    private static func result(_ stdout: String, _ code: Int = 0) -> BoxCommandResult {
        BoxCommandResult(exitCode: code, stdout: stdout, stderr: "", timedOut: false)
    }

    private static func isFull(_ script: String) -> Bool { !script.contains("] || exit \(BoxBootstrap.notReady)") }

    // MARK: - Order

    /// Sign-ins begin before the box is up, and the setup doesn't wait for the ssh key or the link.
    func testStepsThatDoNotNeedEachOtherOverlap() async throws {
        let trail = Trail(), setupRuns = Door(), boxAsked = Door()
        provider.onRun = { _, _, _ in
            trail.add("setup")
            await setupRuns.open()
            return Self.result("box-ready\ncreated\n")
        }
        var one = request(1) { _ in
            // Were the setup started after the link, this would wait forever.
            await setupRuns.pass()
            trail.add("linked")
        }
        // Were the sign-ins asked for first and waited for, the box would never be.
        one.signIns = {
            await boxAsked.pass()
            trail.add("signed in")
            return BoxStart.SignIns(token: "t", secrets: [:])
        }
        one.carry = { _ in trail.add("carry") }
        one.tell = { progress in if progress == .step("Setting up the agent on the box") { Task { await boxAsked.open() } } }
        let boxes = manager()
        let ready = try await BoxStart(boxes: boxes, provider: provider, gate: SetupGate(), pause: { _ in }).run(one)
        XCTAssertEqual(ready.kind, .created)
        XCTAssertTrue(trail.index("signed in") < trail.index("setup") && trail.index("carry") < trail.index("setup"), "\(trail.all)")
        XCTAssertTrue(trail.index("setup") < trail.index("linked"), "\(trail.all)")
        let version = await boxes.record(for: project("web"))?.bootstrapVersion
        XCTAssertEqual(version, BoxBootstrap.version)
    }

    func testAWarmStartAsksBoatForNothingButTheSetup() async throws {
        provider.onRun = { _, _, _ in Self.result("box-ready\ncreated\n") }
        let boxes = manager(), gate = SetupGate()
        let start = BoxStart(boxes: boxes, provider: provider, gate: gate, pause: { _ in })
        let first = try await start.run(request(1))
        await boxes.noteUp(first.endpoint.boxID)
        let before = provider.calls.count
        let second = try await start.run(request(2))
        XCTAssertEqual(Array(provider.calls.dropFirst(before)), ["run \(first.endpoint.boxID)"])
        XCTAssertEqual(second.kind, .running)

        // Not heard from for a while, or the last answer was no good: boat is asked again.
        clock.advance(minutes: 1)
        _ = try await start.run(request(3))
        XCTAssertEqual(provider.count("info"), 3)
        XCTAssertEqual(provider.count("sshkey"), 1, "the box hasn't restarted")
        var again = request(3)
        again.fresh = true
        _ = try await start.run(again)
        XCTAssertEqual(provider.count("sshkey"), 2)
    }

    func testAStoppedBoxIsReachedAnew() async throws {
        let boxes = manager()
        let endpoint = try await boxes.ensureRunning(project("web"), .start)
        await boxes.noteUp(endpoint.boxID)
        try await boxes.stop(project("web"))
        do {
            _ = try await boxes.ensureRunning(project("web"), .attach)
            XCTFail("the box is stopped")
        } catch { XCTAssertEqual(error as? BoxError, .stopped) }
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(provider.count("sshkey"), 2, "its host key and address may have changed")
    }

    // MARK: - Many agents

    func testTwelveAgentsStartedAtOnceSetTheBoxUpOnce() async throws {
        let trail = Trail()
        provider.onRun = { script, env, _ in
            let full = Self.isFull(script)
            trail.add(full ? "full" : "light")
            if full { try await Task.sleep(nanoseconds: 50_000_000) }
            trail.add("done " + (env["TAKO_SESSION"] ?? ""))
            return Self.result("box-ready\ncreated\n")
        }
        let boxes = manager(), links = Trail()
        let start = BoxStart(boxes: boxes, provider: provider, gate: SetupGate(), pause: { _ in })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for agent in 1...12 {
                let one = request(agent) { links.add($0.boxID) }
                group.addTask { _ = try await start.run(one) }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(provider.count("create"), 1)
        XCTAssertEqual(provider.count("sshkey"), 1)
        XCTAssertEqual(trail.all.filter { $0 == "full" }.count, 1, "\(trail.all)")
        XCTAssertEqual(trail.all.filter { $0 == "light" }.count, 11)
        XCTAssertTrue((trail.all.firstIndex(of: "light") ?? 0) > 1, "the others wait for the box")
        XCTAssertEqual(Set(trail.all.filter { $0.hasPrefix("done ") }).count, 12, "each has its own session")
        XCTAssertEqual(Set(links.all).count, 1)
    }

    func testASetupThatFailsForTheBoxFailsForAllAndAnAgentsOwnTroubleIsItsOwn() async throws {
        let gate = SetupGate(), trail = Trail()
        @Sendable func run(_ agent: Int, _ answer: BoxCommandResult) async -> Result<BoxCommandResult, Error> {
            do {
                return .success(try await gate.run(box: "b", stamp: "s", known: false, light: {
                    trail.add("light")
                    return Self.result("created\n")
                }, full: {
                    trail.add("full")
                    try await Task.sleep(nanoseconds: 50_000_000)
                    return answer
                }))
            } catch { return .failure(error) }
        }
        let broken = Self.result("", 1)
        async let one = run(1, broken)
        async let two = run(2, broken)
        async let three = run(3, broken)
        let failed = await [one, two, three].filter { result in (try? result.get().succeeded) != true }
        XCTAssertEqual(failed.count, 3)
        XCTAssertEqual(trail.all, ["full"], "nobody repeats what has just failed")
        let own = Self.result("box-ready\n", 1)
        _ = await run(4, own)
        let next = await run(5, own)
        XCTAssertEqual(try next.get().succeeded, true)
        XCTAssertEqual(trail.all, ["full", "full", "light"])
    }

    func testABoxThatForgotItsSetupGetsItAgain() async throws {
        let gate = SetupGate(), trail = Trail()
        let forgets = Trail()
        func run() async throws -> BoxCommandResult {
            try await gate.run(box: "b", stamp: "s", known: true, light: {
                trail.add("light")
                return forgets.all.isEmpty ? Self.result("", BoxBootstrap.notReady) : Self.result("created\n")
            }, full: {
                trail.add("full")
                forgets.add("no longer")
                return Self.result("box-ready\ncreated\n")
            })
        }
        _ = try await run()
        _ = try await run()
        XCTAssertEqual(trail.all, ["light", "full", "light"])
    }

    @MainActor
    func testOneLookAtABoxServesEveryoneWhoAsks() async throws {
        let dir = directory!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ssh = dir.appendingPathComponent("ssh"), log = dir.appendingPathComponent("log").path, socket = dir.appendingPathComponent("s").path
        let body = "#!/bin/sh\ncase \"$*\" in *' -N '*) : > '\(socket)'; exec sleep 30 ;; esac\necho look >> '\(log)'\nsleep 0.3\necho now 5\n"
        try body.write(to: ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        let endpoint = BoxEndpoint(boxID: "bx_abcd2345", user: "user", ipv6: nil, host4: "203.0.113.9", port4: 22, hostKeyAlias: "a", knownHostsPath: "/dev/null")
        let link = ControlLink(endpoint: endpoint, configPath: "/dev/null", socketPath: socket, localPort: { 1 }, ssh: ssh.path) {}
        link.start()
        defer { link.stop() }
        for _ in 0..<200 where !link.connected { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(link.connected)
        for _ in 0..<12 { link.start() }
        let looks = (0..<12).map { _ in Task { await link.poll() } }
        for look in looks {
            let snapshot = await look.value
            XCTAssertEqual(snapshot?.now, 5)
        }
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8), "look\n", "twelve agents, one ssh session")
    }

    // MARK: - The prepared box

    private func answerGolden(_ look: String = "checked\n") {
        provider.onRun = { script, env, stdin in
            if script == GoldenBox.check { return Self.result(look) }
            // Nothing of the user's goes to it.
            XCTAssertTrue(env.isEmpty && (stdin ?? "").isEmpty)
            return Self.result("prepared\n")
        }
    }

    func testTheSecondProjectMakesThePreparedBoxAndIsCopiedFromIt() async throws {
        answerGolden()
        let boxes = manager()
        _ = try await boxes.ensureRunning(project("one"), .start)
        XCTAssertEqual(provider.created, 1, "a single project never waits for it")
        let second = try await boxes.ensureRunning(project("two"), .start)
        let record = await boxes.record(for: GoldenBox.project)
        let golden = try XCTUnwrap(record)
        XCTAssertEqual(golden.golden?.tools, GoldenBox.tools)
        XCTAssertEqual(provider.boxes[golden.boxID]?.state, .archived)
        XCTAssertTrue(told.steps.contains(GoldenBox.step))
        let kind = await boxes.startKind(project("two"))
        XCTAssertEqual(kind, .copied)

        let calls = provider.calls
        let order = ["start \(golden.boxID)", "run \(golden.boxID)", "stop \(golden.boxID)", "fork \(golden.boxID)", "sshkey \(second.boxID)"]
        XCTAssertEqual(order.compactMap { calls.firstIndex(of: $0) }, order.compactMap { calls.firstIndex(of: $0) }.sorted(), "\(calls)")
        XCTAssertEqual(order.filter(calls.contains), order)
        XCTAssertFalse(calls.contains("sshkey \(golden.boxID)"), "nobody signs in to it")
        XCTAssertEqual(provider.boxes[second.boxID]?.labels["tako-project"], project("two").key)

        // It is paid for and counted like any box, and the third project only copies it.
        let runs = await boxes.ledger.runs
        XCTAssertEqual(Set(runs.map(\.project)), [project("one").key, project("two").key, GoldenBox.project.key])
        XCTAssertNotNil(runs.first { $0.project == GoldenBox.project.key }?.end)
        let before = provider.calls.count
        _ = try await boxes.ensureRunning(project("three"), .start)
        XCTAssertEqual(provider.calls.dropFirst(before).filter { $0.hasPrefix("fork") || $0.hasPrefix("start") || $0.hasPrefix("resume") }, ["fork \(golden.boxID)"])
    }

    func testABoxWithSomethingOnItIsNeverCopied() async throws {
        answerGolden("found ~/.netrc\nchecked\n")
        let boxes = manager()
        _ = try await boxes.ensureRunning(project("one"), .start)
        _ = try await boxes.ensureRunning(project("two"), .start)
        _ = try await boxes.ensureRunning(project("three"), .start)
        XCTAssertEqual(provider.count("fork"), 0)
        XCTAssertTrue(told.notes.first?.contains("~/.netrc") == true, "\(told.notes)")
        XCTAssertEqual(told.notes.count, 1, "it isn't tried again for a week")
        let golden = await boxes.record(for: GoldenBox.project)
        XCTAssertEqual(provider.boxes[golden?.boxID ?? ""]?.state, .archived, "and it doesn't stay on")
        // A look that didn't finish is no clean bill.
        XCTAssertNotNil(GoldenBox.problem(in: Self.result("")))
        XCTAssertNotNil(GoldenBox.problem(in: Self.result("checked\n", 1)))
        XCTAssertNil(GoldenBox.problem(in: Self.result("checked\n")))
    }

    func testACopyThatFailsBecomesANormalBoxAndSaysSo() async throws {
        answerGolden()
        let boxes = manager()
        _ = try await boxes.ensureRunning(project("one"), .start)
        provider.failures["fork"] = [.http(status: 400, code: "bad_fork", message: "no")]
        let two = try await boxes.ensureRunning(project("two"), .start)
        XCTAssertEqual(provider.count("fork"), 1)
        XCTAssertTrue(told.notes.contains { $0.contains("couldn't be copied") && $0.contains("from scratch") }, "\(told.notes)")
        let kind = await boxes.startKind(project("two"))
        XCTAssertEqual(kind, .created)
        let record = await boxes.record(for: project("two"))
        XCTAssertEqual(record?.boxID, two.boxID)
        let open = await boxes.ledger.runs.filter { $0.end == nil }.map(\.box)
        XCTAssertEqual(open.count, 2, "the refused copy costs nothing: \(open)")
    }

    func testALimitOfBoatsIsNotTriedAroundWithAnotherBox() async throws {
        answerGolden()
        let boxes = manager()
        _ = try await boxes.ensureRunning(project("one"), .start)
        _ = try await boxes.ensureRunning(project("two"), .start)
        let created = provider.created
        provider.failures["fork"] = [.limit(code: "rate_limited", message: "slow down", retryAfter: 60)]
        do {
            _ = try await boxes.ensureRunning(project("three"), .start)
            XCTFail("expected boat's limit")
        } catch { XCTAssertTrue("\(error)".contains("slow down"), "\(error)") }
        XCTAssertEqual(provider.created, created)
    }

    func testWhenThePreparedBoxIsDue() {
        let now = clock.now, day = 86_400.0
        func record(_ tools: String = GoldenBox.tools, unfit: String? = nil, age: Double = 1, expired: Bool? = nil) -> BoxRecord {
            BoxRecord(boxID: "bx_abcd2345", stoppedAt: now.addingTimeInterval(-age * day), expired: expired,
                      golden: GoldenBox.State(tools: tools, unfit: unfit, since: unfit == nil ? nil : now.addingTimeInterval(-age * day)))
        }
        XCTAssertEqual(GoldenBox.use(nil, projects: 0, now: now), .skip)
        XCTAssertEqual(GoldenBox.use(nil, projects: 1, now: now), .prepare)
        XCTAssertEqual(GoldenBox.use(record(), projects: 1, now: now), .copy)
        XCTAssertEqual(GoldenBox.use(record("older"), projects: 1, now: now), .prepare, "the tools changed")
        XCTAssertEqual(GoldenBox.use(record(age: 13), projects: 1, now: now), .prepare, "boat deletes its disk after 14 days")
        XCTAssertEqual(GoldenBox.use(record(expired: true), projects: 1, now: now), .prepare)
        XCTAssertEqual(GoldenBox.use(record(unfit: "x"), projects: 1, now: now), .skip)
        XCTAssertEqual(GoldenBox.use(record(unfit: "x", age: 8), projects: 1, now: now), .prepare)
    }

    /// The real check, in a fake home.
    func testTheCheckFindsSignInsTokensAndProjectsAndNamesOnlyTheirPlaces() throws {
        let home = directory.appendingPathComponent("home"), shm = directory.appendingPathComponent("shm")
        for dir in [home, shm, home.appendingPathComponent("work"), home.appendingPathComponent(".tako/sessions"), home.appendingPathComponent(".ascii")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        func put(_ path: String, _ text: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        func look(_ env: [String: String] = [:]) throws -> BoxCommandResult {
            let process = Process(), out = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", GoldenBox.check]
            process.environment = env.merging(["HOME": home.path, "TAKO_SHM_DIR": shm.path, "PATH": "/usr/bin:/bin"]) { $1 }
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return BoxCommandResult(exitCode: Int(process.terminationStatus), stdout: String(decoding: data, as: UTF8.self), stderr: "", timedOut: false)
        }
        // What Tako puts there and what boat has there pass.
        for file in RemoteAgentConfig(port: 47_830, home: home.path).files() { try put(String(file.path.dropFirst(home.path.count + 1)), file.contents) }
        try put(".ascii/playbook.json", #"{"key": "sk-ant-REDACTED"}"#)
        let clean = try look()
        XCTAssertNil(GoldenBox.problem(in: clean), clean.stdout)

        let token = "ghp_" + String(repeating: "a", count: 36)
        try put(".config/gh/hosts.yml", "oauth_token: x")
        try put(".config/tool/settings", "key=" + token)
        try put("work/web/README", "hi")
        try "x".write(to: shm.appendingPathComponent("tako-tako-1.env"), atomically: true, encoding: .utf8)
        let found = try look(["GH_TOKEN": token]).stdout
        for part in ["found ~/.config/gh/hosts.yml", "found a secret in ~/.config/tool/settings", "found files in ~/work", "tako-tako-1.env", "found the variable GH_TOKEN"] {
            XCTAssertTrue(found.contains(part), "\(part) in \(found)")
        }
        XCTAssertFalse(found.contains(token), "names only")
        XCTAssertFalse(GoldenBox.install(files: []).contains("TOKEN"), "and nothing brings one")
    }

    // MARK: - Sizes and the daily limit

    func testAChosenSizeIsAskedForAndCountedAtItsPrice() async throws {
        let web = project("web")
        let boxes = manager(sizes: [web.key: .large])
        _ = try await boxes.ensureRunning(web, .start)
        XCTAssertEqual(provider.requests.first?.size, .large)
        let runs = await boxes.ledger.runs
        XCTAssertEqual(runs.map(\.multiplier), [2])
        try await boxes.stop(web)
        provider.failures["resume"] = [.limit(code: "machine_class_plan_required", message: "needs a plan", retryAfter: nil)]
        do {
            _ = try await boxes.ensureRunning(web, .start)
            XCTFail("expected boat's refusal")
        } catch { XCTAssertTrue("\(error)".contains("needs a plan") && "\(error)".contains("Run menu"), "\(error)") }
        XCTAssertEqual(provider.calls.last { $0.hasPrefix("resume") }?.hasSuffix("size=large"), true, "no other size is tried")
        XCTAssertEqual(BoxSize.large.facts, "8 CPUs, 16 GB, $0.072 an hour")
        XCTAssertNil(BoxSize.xlarge.next)
    }

    func testTheLimitIsAnnouncedAnHourAndTenMinutesAhead() async throws {
        let web = project("web"), clock = clock!
        // Two hours of one box.
        let boxes = manager(dollars: 0.072)
        _ = try await boxes.ensureRunning(web, .start)
        var said: [Int] = []
        for _ in 0..<119 {
            clock.advance(minutes: 1)
            let report = await boxes.heartbeat([web.key: BoxActivity(working: true, lastSign: clock.now)])
            if let ahead = report.limit { said.append(ahead.minutesLeft) }
        }
        XCTAssertEqual(said.count, 2, "\(said)")
        XCTAssertTrue((58...60).contains(said.first ?? 0) && (8...10).contains(said.last ?? 0), "\(said)")
        let ahead = LimitAhead(minutesLeft: 60, spent: 0.9, limit: 1, boxes: 5)
        XCTAssertTrue(ahead.body.contains("$0.90 of today's $1.00") && ahead.body.contains("5 boxes are running"), ahead.body)
    }

    func testRaisingTheLimitCountsForOneDayAndOnce() {
        let defaults = UserDefaults.standard, old = defaults.object(forKey: CloudSettings.raisedKey)
        defer { defaults.set(old, forKey: CloudSettings.raisedKey) }
        defaults.removeObject(forKey: CloudSettings.raisedKey)
        let now = clock.now, base = CloudSettings.dailyDollars
        XCTAssertEqual(CloudSettings.todaysDollars(now: now), base)
        XCTAssertEqual(CloudSettings.raiseToday(from: base, offered: now, now: now), base * 2)
        XCTAssertNil(CloudSettings.raiseToday(from: base, offered: now, now: now), "a second press on the same offer")
        XCTAssertEqual(CloudSettings.todaysDollars(now: now), base * 2)
        let tomorrow = now.addingTimeInterval(86_400)
        XCTAssertEqual(CloudSettings.todaysDollars(now: tomorrow), base)
        XCTAssertNil(CloudSettings.raiseToday(from: base, offered: now, now: tomorrow), "yesterday's banner")
    }

    // MARK: - The pane

    /// The real attach loop: it shows what Tako is doing on one line, with notes above it, and is
    /// attached within a moment of the answer.
    @MainActor
    func testThePaneShowsEachStepAndAttachesAtOnce() async throws {
        for name in ["requests", "sessions"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = directory.appendingPathComponent("tako-cloud-attach"), sessions = directory.appendingPathComponent("sessions")
        try CloudTransport.attachScript.write(to: script, atomically: true, encoding: .utf8)
        let id = UUID().uuidString, process = Process(), input = Pipe(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, id, "start"]
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        // Tako was busy with it before the pane had anything to ask.
        let feed = PaneFeed(sessionID: id, project: "p", directory: sessions)
        feed.show("Starting the box")
        feed.note("Two files stay on this Mac.")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sessions.path), [])
        try process.run()
        let request = directory.appendingPathComponent("requests/\(id)")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: request.path) { try await Task.sleep(nanoseconds: 50_000_000) }
        let nonce = String(try String(contentsOf: request, encoding: .utf8).split(separator: " ")[0])
        try FileManager.default.removeItem(at: request)
        feed.open(nonce)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        feed.show("Setting up the agent on the box")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let mark = directory.appendingPathComponent("attached-at").path
        let ready = "TAKO_BOX='b'\nTAKO_MOSH=''\nTAKO_SSH=\(shellQuote("touch '\(mark)'"))\n"
        try ready.write(to: sessions.appendingPathComponent("\(id).ready.\(nonce)"), atomically: true, encoding: .utf8)
        let answered = Date()
        while !FileManager.default.fileExists(atPath: mark), Date().timeIntervalSince(answered) < 10 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(Date().timeIntervalSince(answered) < 3, "it took \(Date().timeIntervalSince(answered)) s")
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(output.contains("Two files stay on this Mac."), output)
        XCTAssertTrue(output.contains("Starting the box... 1 s") && output.contains("Setting up the agent on the box... "), output)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sessions.path).filter { $0.contains(".step.") }, [])
    }

    // MARK: - Memory and timings

    func testAShortBoxIsSaidWithNumbers() throws {
        let snapshot = try XCTUnwrap(BoxSnapshot("now 5\nmem 8000 600\npane tako-a 0 1 2\n"))
        let memory = try XCTUnwrap(snapshot.memory)
        XCTAssertTrue(memory.isShort(was: false))
        XCTAssertFalse(BoxMemory(totalMB: 8000, availableMB: 1000).isShort(was: false))
        XCTAssertTrue(BoxMemory(totalMB: 8000, availableMB: 1000).isShort(was: true), "it doesn't blink")
        XCTAssertEqual(BoxRoom.card(memory, agents: 12), "Box low on memory: 0.6 of 7.8 GB free, 12 agents")
        XCTAssertTrue(BoxRoom.advice(memory, agents: 12, size: nil).contains("Large box (8 CPUs, 16 GB, $0.072 an hour, needs boat's $100 plan)"))
        XCTAssertNil(BoxSnapshot("now 5\nmem x 600\n")?.memory)
    }

    func testAStartIsTimedByNamesAndMillisecondsOnly() async throws {
        let clock = clock!
        let watch = StartClock(now: { clock.now })
        await watch.time(.box) { clock.advance(minutes: 0.05) }
        await watch.time(.setup) { clock.advance(minutes: 0.02) }
        let ready = clock.now
        let entry = watch.finished(.resumed, ready: ready, attached: ready.addingTimeInterval(1), prompt: ready.addingTimeInterval(2.5))
        XCTAssertEqual(entry.total, 6700)
        XCTAssertEqual(entry.steps, ["box": 3000, "setup": 1200, "attach": 1000, "prompt": 1500])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for _ in 0..<60 { StartTimes.add(entry, in: directory) }
        let saved: StartTimes = try CloudFile.read(directory.appendingPathComponent(StartTimes.file), empty: StartTimes())
        XCTAssertEqual(saved.starts.count, StartTimes.kept)
        XCTAssertEqual(saved.line, "last start took 6.7 s to the prompt on a stopped box; slowest step: box, 3.0 s. Median: 6.7 s on a stopped box (50)")
        XCTAssertNil(StartTimes().line)
    }
}
