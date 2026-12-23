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

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet: Bool
        init(_ isSet: Bool) { self.isSet = isSet }
        var value: Bool {
            get { lock.withLock { isSet } }
            set { lock.withLock { isSet = newValue } }
        }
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
    /// The box's own part, sent while this Mac still looks at what goes along.
    private static func isBoxOnly(_ script: String) -> Bool { script.contains("\"$shm/tako-step-$s\"; exit 0") }

    // MARK: - Order

    /// Sign-ins begin before the box is up, and the setup doesn't wait for the ssh key or the link.
    func testStepsThatDoNotNeedEachOtherOverlap() async throws {
        let trail = Trail(), setupRuns = Door(), boxAsked = Door()
        provider.onRun = { script, env, _ in
            if Self.isBoxOnly(script) { return Self.result("took: clone 900\nnote: about the box\nbox-ready\n") }
            trail.add("setup")
            XCTAssertEqual(env["TAKO_CARRY"], "env:abc:1", "the setup puts in place what was sent")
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
        let said = Told()
        one.carry = { _ in
            await boxAsked.open()
            trail.add("carry")
            XCTAssertEqual(said.steps, ["Starting the box"], "the box has nothing to set up yet")
            return ["TAKO_CARRY": "env:abc:1"]
        }
        one.tell = { said.add($0) }
        let boxes = manager()
        let ready = try await BoxStart(boxes: boxes, provider: provider, gate: SetupGate(), pause: { _ in }).run(one)
        XCTAssertEqual(ready.kind, .created)
        XCTAssertTrue(trail.index("signed in") < trail.index("setup") && trail.index("carry") < trail.index("setup"), "\(trail.all)")
        XCTAssertTrue(trail.index("setup") < trail.index("linked"), "\(trail.all)")
        XCTAssertEqual(said.steps, ["Starting the box", "Setting up the agent on the box", "Opening the agent"])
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
        XCTAssertEqual(trail.all.filter { $0 == "light" }.count, 12, "whoever had the clone made still has its own part to do")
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

    /// Sharing may end between the click and the setup; what goes to the box is decided last.
    func testASignInIsCheckedRightBeforeItIsSent() async throws {
        let sent = Trail()
        provider.onRun = { script, env, stdin in
            if Self.isBoxOnly(script) {
                XCTAssertEqual(Set(env.keys), ["TAKO_REPO_NAME", "TAKO_REPO_URL", "TAKO_SESSION", "TAKO_HOME", "GH_TOKEN"], "the clone needs no more")
                XCTAssertEqual(stdin, "")
                return Self.result("box-ready\n")
            }
            sent.add(env["TAKO_LOGIN"] ?? "sent")
            return Self.result("box-ready\ncreated\n")
        }
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        var one = request(1, "web")
        one.signIns = { BoxStart.SignIns(token: "t", secrets: ["GH_TOKEN": "g", "CLAUDE_CODE_OAUTH_TOKEN": "c"], account: BoxSignIn(kind: .codex, account: "a", way: .sent)) }
        one.lastCheck = { signIn, box in
            sent.add("checked \(box.hasPrefix("bx_"))")
            return signIn.map { BoxSignIn(kind: $0.kind, account: $0.account, way: .box) }
        }
        _ = try await start.run(one)
        XCTAssertEqual(sent.all, ["checked true", "codex"])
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

    /// Project "one" has a box, and the base box was made after it.
    private func prepared(_ boxes: BoxManager) async throws -> BoxRecord {
        _ = try await boxes.ensureRunning(project("one"), .start)
        await boxes.prepareBase()
        let record = await boxes.record(for: GoldenBox.project)
        return try XCTUnwrap(record)
    }

    func testThePreparedBoxIsMadeCleanedStoppedAndThenCopied() async throws {
        answerGolden()
        let boxes = manager()
        await boxes.prepareBase()
        XCTAssertEqual(provider.created, 0, "with no other box there is nothing to speed up")
        let golden = try await prepared(boxes)
        XCTAssertEqual(golden.golden?.tools, GoldenBox.tools)
        XCTAssertEqual(provider.boxes[golden.boxID]?.state, .archived)
        XCTAssertFalse(provider.calls.contains("sshkey \(golden.boxID)"), "nobody signs in to it")
        // Paid for and counted like any box, and over.
        let run = await boxes.ledger.runs.first { $0.project == GoldenBox.project.key }
        XCTAssertNotNil(run?.end)

        let before = provider.calls.count
        let two = try await boxes.ensureRunning(project("two"), .start)
        XCTAssertEqual(provider.calls.dropFirst(before).filter { $0.hasPrefix("fork") || $0.hasPrefix("start") || $0.hasPrefix("resume") }, ["fork \(golden.boxID)"])
        XCTAssertEqual(provider.boxes[two.boxID]?.labels["tako-project"], project("two").key)
        let kind = await boxes.startKind(project("two"))
        XCTAssertEqual(kind, .copied)
        // A project's second box is a copy too.
        var second = project("one")
        second.box = 2
        _ = try await boxes.ensureRunning(second, .start)
        XCTAssertEqual(provider.count("fork"), 2)
        let calls = provider.calls.count
        await boxes.prepareBase()
        XCTAssertEqual(provider.calls.count, calls, "it is there already")
    }

    func testNobodyWaitsWhileItIsBeingPrepared() async throws {
        let begun = Door(), mayFinish = Door()
        provider.onRun = { script, _, _ in
            if script == GoldenBox.check { return Self.result("checked\n") }
            if script != GoldenBox.scrub {
                await begun.open()
                await mayFinish.pass()
            }
            return Self.result("prepared\n")
        }
        let boxes = manager()
        _ = try await boxes.ensureRunning(project("one"), .start)
        let preparing = Task { await boxes.prepareBase() }
        await begun.pass()
        // Were this to wait for the base box, it would wait forever.
        _ = try await boxes.ensureRunning(project("two"), .start)
        let kind = await boxes.startKind(project("two")), isPreparing = await boxes.isPreparing
        XCTAssertEqual(kind, .created)
        XCTAssertTrue(isPreparing)
        // Nor does the minute's look, or the sweep, take it for a box nobody uses.
        clock.advance(minutes: 5)
        _ = await boxes.heartbeat([project("one").key: BoxActivity(working: true, lastSign: clock.now)])
        XCTAssertEqual(provider.count("stop"), 0)
        await mayFinish.open()
        await preparing.value
        XCTAssertEqual(provider.count("fork"), 0)
        let golden = await boxes.record(for: GoldenBox.project)?.golden
        XCTAssertEqual(golden?.tools, GoldenBox.tools)
    }

    func testFiveBoxesStartedTogetherAreMadeFromScratchAndOneIsPrepared() async throws {
        let install = Self.install
        provider.onRun = { script, _, _ in
            Self.result(script == GoldenBox.check ? "checked\n" : script == install || script == GoldenBox.scrub ? "prepared\n" : "box-ready\ncreated\n")
        }
        let boxes = manager(), start = BoxStart(boxes: boxes, provider: provider, gate: SetupGate(), pause: { _ in })
        try await withThrowingTaskGroup(of: StartKind.self) { group in
            for agent in 1...5 {
                var one = request(agent, "web\(agent)")
                one.mayPrepareBase = true
                let request = one
                group.addTask { try await start.run(request).kind }
            }
            for try await kind in group { XCTAssertEqual(kind, .created) }
        }
        for _ in 0..<500 {
            if await boxes.record(for: GoldenBox.project)?.golden != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(provider.created, 6, "\(provider.calls)")
        XCTAssertEqual(provider.count("fork"), 0)
    }

    private static let install = GoldenBox.install(files: RemoteAgentConfig(port: ControlLink.boxPort, home: BoxStart.home).files())

    func testAStartWhoseQuestionDidNotNameItPreparesNothing() async throws {
        provider.onRun = { _, _, _ in Self.result("box-ready\ncreated\n") }
        let boxes = manager(), start = BoxStart(boxes: boxes, provider: provider, gate: SetupGate(), pause: { _ in })
        for agent in 1...3 { _ = try await start.run(request(agent, "web\(agent)")) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let record = await boxes.record(for: GoldenBox.project)
        XCTAssertNil(record)
        XCTAssertEqual(provider.created, 3)
    }

    func testItIsNotMadeWhenTodaysLimitIsNearlyUsed() async throws {
        answerGolden()
        // Room for the project's own box and a few minutes.
        let boxes = manager(dollars: 0.02)
        _ = try await boxes.ensureRunning(project("one"), .start)
        await boxes.prepareBase()
        XCTAssertEqual(provider.created, 1)
    }

    /// Tako ended in the middle: the next one neither copies nor keeps what is there.
    func testAHalfMadeOneIsNotUsedAfterARestart() async throws {
        let stuck = Door(), begun = Door()
        provider.onRun = { script, _, _ in
            if script == GoldenBox.check { return Self.result("checked\n") }
            await begun.open()
            await stuck.pass()
            return Self.result("prepared\n")
        }
        let before = manager()
        _ = try await before.ensureRunning(project("one"), .start)
        let task = Task { await before.prepareBase() }
        await begun.pass()

        let after = manager()
        _ = try await after.ensureRunning(project("two"), .start)
        XCTAssertEqual(provider.count("fork"), 0)
        let kind = await after.startKind(project("two"))
        XCTAssertEqual(kind, .created)
        let half = await after.record(for: GoldenBox.project)
        XCTAssertNil(half?.golden)
        // No agent is on it, so it is stopped like any box without panes.
        _ = await after.heartbeat([:])
        clock.advance(minutes: 3)
        _ = await after.heartbeat([:])
        XCTAssertEqual(provider.boxes[half?.boxID ?? ""]?.state, .archived)
        await stuck.open()
        await task.value
    }

    func testABoxWithSomethingOnItIsNeverCopied() async throws {
        answerGolden("found ~/.netrc\nchecked\n")
        let boxes = manager()
        let golden = try await prepared(boxes)
        XCTAssertTrue(golden.golden?.unfit?.contains("~/.netrc") == true)
        XCTAssertEqual(provider.boxes[golden.boxID]?.state, .archived, "and it doesn't stay on")
        _ = try await boxes.ensureRunning(project("two"), .start)
        XCTAssertEqual(provider.count("fork"), 0)
        await boxes.prepareBase()
        XCTAssertEqual(provider.created, 3, "it isn't tried again for a week")
        // A look that didn't finish is no clean bill.
        XCTAssertNotNil(GoldenBox.problem(in: Self.result("")))
        XCTAssertNotNil(GoldenBox.problem(in: Self.result("checked\n", 1)))
        XCTAssertNil(GoldenBox.problem(in: Self.result("checked\n")))
    }

    func testACopyThatFailsBecomesANormalBoxAndSaysSo() async throws {
        answerGolden()
        let boxes = manager()
        _ = try await prepared(boxes)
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
        _ = try await prepared(boxes)
        let created = provider.created
        provider.failures["fork"] = [.limit(code: "limit_reached", message: "too many boxes", retryAfter: 60)]
        do {
            _ = try await boxes.ensureRunning(project("three"), .start)
            XCTFail("expected boat's limit")
        } catch { XCTAssertTrue("\(error)".contains("too many boxes"), "\(error)") }
        XCTAssertEqual(provider.created, created)
    }

    func testWhenThePreparedBoxIsDue() {
        let now = clock.now, day = 86_400.0
        func record(_ tools: String = GoldenBox.tools, unfit: String? = nil, age: Double = 1, expired: Bool? = nil) -> BoxRecord {
            BoxRecord(boxID: "bx_abcd2345", stoppedAt: now.addingTimeInterval(-age * day), expired: expired,
                      golden: GoldenBox.State(tools: tools, unfit: unfit, since: unfit == nil ? nil : now.addingTimeInterval(-age * day)))
        }
        func use(_ golden: BoxRecord?, others: Int = 1) -> GoldenBox.Use {
            var records = Dictionary(uniqueKeysWithValues: (0..<others).map { ("p\($0)", BoxRecord(boxID: "bx_other\($0)")) })
            records[GoldenBox.project.key] = golden
            return GoldenBox.use(records, now: now)
        }
        XCTAssertEqual(use(nil, others: 0), .skip)
        XCTAssertEqual(use(nil), .prepare)
        XCTAssertEqual(use(record()), .copy)
        XCTAssertEqual(use(record("older")), .prepare, "the tools changed")
        XCTAssertEqual(use(record(age: 13)), .prepare, "boat deletes its disk after 14 days")
        XCTAssertEqual(use(record(expired: true)), .prepare)
        XCTAssertEqual(use(record(unfit: "x")), .skip)
        XCTAssertEqual(use(record(unfit: "x", age: 8)), .prepare)
        UserDefaults.standard.set(false, forKey: "cloudPreparedBox")
        defer { UserDefaults.standard.removeObject(forKey: "cloudPreparedBox") }
        XCTAssertEqual([use(nil), use(record()), use(record("older"))], [.skip, .skip, .skip], "the one switch")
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

        // RAM outlives a stop, so a sign-in nobody took off is still there when the box is looked at.
        let signIns = shm.appendingPathComponent("tako-signin")
        try FileManager.default.createDirectory(at: signIns, withIntermediateDirectories: true)
        XCTAssertFalse(try look().stdout.contains("sign-ins"), "an empty folder holds none")
        try token.write(to: signIns.appendingPathComponent("codex-a.json"), atomically: true, encoding: .utf8)
        let left = try look()
        XCTAssertTrue(left.stdout.contains("found sign-ins in \(signIns.path)"), left.stdout)
        XCTAssertFalse(left.stdout.contains(token), "names only")
        XCTAssertNotNil(GoldenBox.problem(in: left))
        XCTAssertFalse(GoldenBox.install(files: []).contains("TOKEN"), "and nothing brings one")
    }

    /// Everything a project's box may hold is put in a fake home; after the clean-up only Tako's own
    /// files and what boat has there are left, and the check agrees.
    func testWhatIsLeftOnThePreparedBox() throws {
        let home = directory.appendingPathComponent("home"), shm = directory.appendingPathComponent("shm")
        try FileManager.default.createDirectory(at: shm, withIntermediateDirectories: true)
        func put(_ path: String, _ text: String = "x", in root: URL? = nil) throws {
            let url = (root ?? home).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        func files(_ root: URL) -> [String] {
            (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter {
                var isFolder: ObjCBool = false
                return FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path, isDirectory: &isFolder) && !isFolder.boolValue
            }.sorted()
        }
        func sh(_ script: String) throws -> BoxCommandResult {
            let process = Process(), out = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = ["HOME": home.path, "TAKO_SHM_DIR": shm.path, "PATH": "/usr/bin:/bin"]
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return BoxCommandResult(exitCode: Int(process.terminationStatus), stdout: String(decoding: data, as: UTF8.self), stderr: "", timedOut: false)
        }
        let own = RemoteAgentConfig(port: 47_830, home: home.path).files().map { String($0.path.dropFirst(home.path.count + 1)) } + [".tmux.conf", ".ascii/a.json"]
        for path in own { try put(path) }
        // Agent setup, as carried.
        try put(".tako/carry/setup/index", "h1 644 .claude/CLAUDE.md\nh2 644 .claude/skills/my skill/SKILL.md\nh3 644 ../outside\n")
        try put(".claude/CLAUDE.md")
        try put(".claude/skills/my skill/SKILL.md")
        try put("outside", in: directory)
        // Env files, launchers with hook tokens, sign-ins in memory, and conversations.
        for path in ["work/web/.env", "work/web/.git/config", ".tako/sessions/tako-1.sh", ".tako/carry/env-web/f/h4", ".tako/accounts/codex/a/config.toml",
                     ".claude/projects/web/1.jsonl", ".claude/history.jsonl", ".codex/sessions/1.jsonl", ".codex/history.jsonl", ".bash_history"] { try put(path) }
        for path in ["tako-tako-1.env", "tako-carry/tako-1/env/part.1", "tako-signin/codex-a.json"] { try put(path, in: shm) }

        XCTAssertEqual(try sh(GoldenBox.scrub).exitCode, 0)
        XCTAssertEqual(files(home), own.sorted())
        XCTAssertEqual(files(shm), [])
        XCTAssertEqual(files(directory).filter { $0 == "outside" }, ["outside"], "a list can't reach out of the home")
        XCTAssertNil(GoldenBox.problem(in: try sh(GoldenBox.check)))

        // A sign-in made on the box itself isn't tidied away: such a box is given up.
        try put(".codex/auth.json", "{}")
        XCTAssertNotEqual(try sh(GoldenBox.scrub).exitCode, 0)
    }

    func testTheBoxesListNamesIt() {
        let record = BoxRecord(boxID: "bx_abcd2345", golden: GoldenBox.State(tools: GoldenBox.tools)), key = GoldenBox.project.key
        let rows = BoxRow.rows(records: [key: record], running: [key], ledger: BoxLedger(), names: [:], agents: [:], now: clock.now)
        XCTAssertEqual(rows.map(\.project), [GoldenBox.title])
        XCTAssertEqual(rows.map(\.stateText), ["Being prepared"])
        XCTAssertEqual(rows.map(\.workText), ["Nothing of yours"])
    }

    // MARK: - boat's limit on starts

    /// A manager that keeps what it told the panes and how long it waited.
    private func pacedManager(_ said: Trail, isWanted: @escaping @Sendable (UUID) async -> Bool = { _ in true }) -> BoxManager {
        let clock = clock!
        return BoxManager(provider: provider, directory: directory, now: { clock.now }, pause: { if $0 >= 3 { said.add("waited \(Int($0))") } },
                          limits: { BoxLimits(idleMinutes: 20, silentMinutes: 60, dailyDollars: 1) },
                          publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1", isWanted: isWanted,
                          tell: { _, progress in if case .step(let text) = progress { said.add(text) } })
    }

    func testTooManyStartsWaitAsLongAsBoatSaysAndThePaneSaysSo() async throws {
        let said = Trail(), refused = BoxError.startRate(limit: 12, window: "minute", retryAfter: 20)
        provider.failures["create"] = [refused, refused]
        let boxes = pacedManager(said)
        _ = try await boxes.ensureRunning(project("web"), .start)
        let line = "boat allows 12 starts a minute; next try in 20 s"
        XCTAssertEqual(said.all, [line, "waited 20", "Starting the box", line, "waited 20", "Starting the box"])
        XCTAssertEqual(provider.created, 1)
        let runs = await boxes.ledger.runs
        XCTAssertEqual(runs.count, 1, "a refused start costs nothing")

        // The same for a stopped box.
        guard let id = await boxes.record(for: project("web"))?.boxID else { return XCTFail("no box") }
        provider.boxes[id]?.state = .archived
        provider.failures["resume"] = [refused]
        _ = try await boxes.ensureRunning(project("web"), .start, fresh: true)
        XCTAssertEqual(provider.count("resume"), 2)
        XCTAssertEqual(said.all.filter { $0 == "waited 20" }.count, 3)
    }

    func testAnHoursLimitIsSaidInsteadOfWaitedFor() async throws {
        let said = Trail(), boxes = pacedManager(said)
        provider.failures["create"] = [.startRate(limit: 60, window: "hour", retryAfter: 1500)]
        do {
            _ = try await boxes.ensureRunning(project("web"), .start)
            XCTFail("it started")
        } catch { XCTAssertEqual("\(error)", "boat allows 60 starts an hour. Try again in 25 min") }
        XCTAssertEqual(said.all, [])
        XCTAssertEqual(provider.count("create"), 1)
    }

    func testABoxNobodyWaitsForAnyLongerIsNotTriedAgain() async throws {
        let boxes = pacedManager(Trail(), isWanted: { _ in false })
        provider.failures["create"] = [.startRate(limit: 12, window: "minute", retryAfter: 20)]
        do {
            _ = try await boxes.ensureRunning(project("web"), .start, by: UUID())
            XCTFail("it started")
        } catch { XCTAssertTrue(error is StartAbandoned, "\(error)") }
        XCTAssertEqual(provider.created, 0)
    }

    /// The panes that are open.
    private final class Panes: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<UUID> = []
        func open(_ id: UUID) { lock.withLock { _ = ids.insert(id) } }
        func close(_ id: UUID) { lock.withLock { _ = ids.remove(id) } }
        func has(_ id: UUID) -> Bool { lock.withLock { ids.contains(id) } }
    }

    /// The pause at a full minute lasts until the door opens; the minute has room after it.
    private func waitingManager(_ panes: Panes, _ waiting: Flag, _ goAhead: Door) -> BoxManager {
        let clock = clock!
        provider.onLimits = { waiting.value ? Self.account(0) : Self.account(minute: 0, 0.03) }
        return BoxManager(provider: provider, directory: directory, now: { clock.now },
                          pause: { seconds in
                              guard seconds >= 3 else { return }
                              waiting.value = true
                              await goAhead.pass()
                          },
                          limits: { BoxLimits(idleMinutes: 20, silentMinutes: 60, dailyDollars: 1) },
                          publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1", isWanted: { panes.has($0) })
    }

    private func until(_ flag: Flag) async throws { while !flag.value { try await Task.sleep(nanoseconds: 2_000_000) } }

    /// The idle pane asked for nothing, so it doesn't keep the start of an agent that was closed.
    func testAnIdlePaneDoesNotKeepTheStartOfAnAgentThatWasClosed() async throws {
        let panes = Panes(), waiting = Flag(false), goAhead = Door(), idle = UUID(), asking = UUID()
        let boxes = waitingManager(panes, waiting, goAhead), web = project("web")
        [idle, asking].forEach(panes.open)
        let start = Task { try await boxes.ensureRunning(web, .start, by: asking) }
        try await until(waiting)
        let attach = Task { try await boxes.ensureRunning(web, .attach, by: idle) }
        try await Task.sleep(nanoseconds: 20_000_000)
        panes.close(asking)
        await goAhead.open()
        do {
            _ = try await start.value
            XCTFail("it started")
        } catch { XCTAssertTrue(error is StartAbandoned, "\(error)") }
        // Its pane is still there and has to hear something.
        do {
            _ = try await attach.value
            XCTFail("it attached")
        } catch { XCTAssertEqual(error as? BoxError, .stopped) }
        XCTAssertEqual(provider.count("create") + provider.count("resume"), 0)
        let ledger = await boxes.ledger
        XCTAssertEqual(ledger, BoxLedger(), "nothing on the ledger")
    }

    func testAStartGoesOnForAnotherThatAskedForIt() async throws {
        let panes = Panes(), waiting = Flag(false), goAhead = Door(), first = UUID(), second = UUID()
        let boxes = waitingManager(panes, waiting, goAhead), web = project("web")
        [first, second].forEach(panes.open)
        let one = Task { try await boxes.ensureRunning(web, .start, by: first) }
        try await until(waiting)
        let two = Task { try await boxes.ensureRunning(web, .start, by: second) }
        try await Task.sleep(nanoseconds: 20_000_000)
        panes.close(first)
        await goAhead.open()
        _ = try await two.value
        _ = try await one.value
        XCTAssertEqual(provider.created, 1, "one box for both")
    }

    /// The one who asked again once the first start was given up gets a start of its own.
    func testOneThatAsksAfterAStartWasGivenUpGetsABox() async throws {
        let panes = Panes(), waiting = Flag(false), goAhead = Door(), first = UUID(), second = UUID()
        let boxes = waitingManager(panes, waiting, goAhead), web = project("web")
        [first, second].forEach(panes.open)
        let one = Task { try await boxes.ensureRunning(web, .start, by: first) }
        try await until(waiting)
        panes.close(first)
        await goAhead.open()
        _ = try? await one.value
        XCTAssertEqual(provider.created, 0)
        _ = try await boxes.ensureRunning(web, .start, by: second)
        XCTAssertEqual(provider.created, 1)
    }

    func testBoatsAnswerToTooManyStartsIsRead() {
        let body = #"{"ok":false,"code":"rate_limited","message":"m","window":"minute","limit":12,"retryAfterSeconds":20}"#
        do {
            _ = try BoatProvider.decode(status: 429, data: Data(body.utf8), retryAfter: nil, path: "sandboxes")
            XCTFail("it passed")
        } catch { XCTAssertEqual(error as? BoxError, .startRate(limit: 12, window: "minute", retryAfter: 20)) }
    }

    // MARK: - Starts boat takes extra money for

    private static func account(minute: Int = 9, hour: Int = 50, day: Int = 150, _ dollars: Double?) -> BoxAccountLimits {
        BoxAccountLimits(minute: .init(limit: 12, remaining: minute), hour: .init(limit: 60, remaining: hour),
                         day: .init(limit: 200, remaining: day), nextStartDollars: dollars)
    }

    /// A question that stays up until it is taken down.
    private static func held(_ said: Trail) async -> Bool? {
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        said.add("taken down")
        return nil
    }

    /// `lookPause`: how the wait for boat's numbers ends. It never does by itself unless a test says so,
    /// and neither does a question. boat is asked for a price it owes every few milliseconds.
    private func payingManager(_ said: Trail, limit: Double = 1, answer: Bool?, reply: (@Sendable (CloudProject, ExtraStartOffer) async -> Bool?)? = nil,
                               lookPause: @escaping @Sendable (Double) async -> Void = { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) },
                               questionPause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: $0 > 60 ? 60_000_000_000 : 5_000_000) })
        -> BoxManager {
        let clock = clock!
        return BoxManager(provider: provider, directory: directory, now: { clock.now },
                          pause: { seconds in
                              if seconds >= 3 { said.add("waited \(Int(seconds))") }
                              clock.advance(minutes: seconds / 60)
                              try? await Task.sleep(nanoseconds: 2_000_000)
                          },
                          lookPause: lookPause, questionPause: questionPause,
                          limits: { BoxLimits(idleMinutes: 20, silentMinutes: 60, dailyDollars: limit) },
                          publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1",
                          mayPay: { project, offer in
                              let dollars = CloudSettings.dollars(offer.dollars)
                              said.add(offer.gap.map { "asked up to \(dollars), \($0)" } ?? "asked \(dollars) for \(project.name): \(offer.reason)")
                              if let reply { return await reply(project, offer) }
                              return answer
                          },
                          tell: { _, progress in if case .note(let text) = progress { said.add(text) } })
    }

    private func extra(_ boxes: BoxManager) async -> [Double] { await (boxes.ledger.extraStarts ?? []).map(\.dollars) }

    func testWhatTheNextStartCostsByWindow() {
        XCTAssertEqual(Self.account(0).nextStart(taken: 0), .go)
        XCTAssertEqual(Self.account(minute: 0, 0.03).nextStart(taken: 0), .waitAMinute)
        XCTAssertEqual(Self.account(hour: 0, 0.03).nextStart(taken: 0), .costs(0.03))
        XCTAssertEqual(Self.account(day: 0, 0.05).nextStart(taken: 0), .costs(0.05))
        XCTAssertEqual(Self.account(minute: 0, hour: 0, 0.07).nextStart(taken: 0), .costs(0.07), "a minute's wait wouldn't make it free")
        XCTAssertEqual(BoxAccountLimits(nextStartDollars: 0.03).nextStart(taken: 0), .costs(0.03), "a price without its reason is a price")
        XCTAssertEqual(Self.account(minute: 0, nil).nextStart(taken: 0), .go, "boat refuses it, which costs nothing")
        XCTAssertEqual(Self.account(minute: 2, 0).nextStart(taken: 1), .go)
        XCTAssertEqual(Self.account(minute: 2, 0).nextStart(taken: 2), .lookAgain)
        XCTAssertEqual(Self.account(hour: 0, day: 0, 0.03).usedUp, "your boat plan's 200 included starts a day are used up")
    }

    func testAFullMinuteIsWaitedOutAndCostsNothing() async throws {
        let said = Trail(), asked = Trail()
        provider.onLimits = {
            asked.add("limits")
            return asked.all.count < 3 ? Self.account(minute: 0, 0.03) : Self.account(0)
        }
        let boxes = payingManager(said, answer: true)
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all, ["waited 10", "waited 10"])
        XCTAssertEqual(provider.created, 1)
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [])
    }

    func testAMinuteThatStaysFullEndsTheStart() async throws {
        provider.onLimits = { Self.account(minute: 0, 0.03) }
        do {
            _ = try await payingManager(Trail(), answer: true).ensureRunning(project("web"), .start)
            XCTFail("it started")
        } catch { XCTAssertEqual("\(error)", "boat allows 12 starts a minute. Try again in 10 s") }
        XCTAssertEqual(provider.count("create"), 0)
    }

    func testAPaidStartIsAskedAboutAndOnTodaysSpend() async throws {
        let said = Trail(), boxes = payingManager(said, answer: true)
        provider.onLimits = { Self.account(hour: 0, 0.03) }
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all, ["asked $0.03 for web: your boat plan's 60 included starts an hour are used up"])
        let saved = try CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger())
        XCTAssertEqual(saved.spentToday(now: clock.now), 0.03, accuracy: 0.002)
        XCTAssertEqual(saved.spentToday(now: clock.now.addingTimeInterval(2 * 86_400)), 0, accuracy: 0.0001, "only that day's")

        // A stopped box is started for money too.
        guard let id = await boxes.record(for: project("web"))?.boxID else { return XCTFail("no box") }
        provider.boxes[id]?.state = .archived
        provider.onLimits = { Self.account(day: 0, 0.05) }
        _ = try await boxes.ensureRunning(project("web"), .start, fresh: true)
        XCTAssertEqual(provider.count("resume"), 1)
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03, 0.05])
    }

    func testNothingIsPaidWithoutTheUsersYes() async throws {
        provider.onLimits = { Self.account(hour: 0, 0.03) }
        for answer in [nil, false] as [Bool?] {
            let boxes = payingManager(Trail(), answer: answer)
            do {
                _ = try await boxes.ensureRunning(project("web"), .start)
                XCTFail("it started")
            } catch {
                XCTAssertEqual(error as? BoxError, .extraStart(dollars: 0.03, reason: "your boat plan's 60 included starts an hour are used up", declined: answer == false))
            }
            let ledger = await boxes.ledger
            XCTAssertEqual(ledger.spentToday(now: clock.now), 0)
        }
        XCTAssertEqual(provider.count("create"), 0)
    }

    func testAPriceTodaysLimitHasNoRoomForIsNotAskedAbout() async throws {
        let said = Trail(), boxes = payingManager(said, limit: 0.03, answer: true)
        provider.onLimits = { Self.account(hour: 0, 0.03) }
        do {
            _ = try await boxes.ensureRunning(project("web"), .start)
            XCTFail("it started")
        } catch { XCTAssertEqual(error as? BoxError, .dailyLimit(spent: 0, limit: 0.03)) }
        XCTAssertEqual(said.all, [])
        XCTAssertEqual(provider.count("create"), 0)
    }

    func testARefusedStartIsNotPaidForAndALostAnswerIsPaidForOnce() async throws {
        let said = Trail(), boxes = payingManager(said, answer: true)
        provider.onLimits = { Self.account(hour: 0, 0.03) }
        provider.failures["create"] = [.limit(code: "limit_reached", message: "too many boxes", retryAfter: nil)]
        _ = try? await boxes.ensureRunning(project("web"), .start)
        var paid = await extra(boxes)
        XCTAssertEqual(paid, [], "boat made nothing")

        provider.failures["create"] = Array(repeating: .transport("offline"), count: 20)
        _ = try? await boxes.ensureRunning(project("web"), .start)
        paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03], "it may have reached boat")
        provider.failures["create"] = nil
        _ = try await boxes.ensureRunning(project("web"), .start)
        paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03], "the same request again")
        XCTAssertEqual(said.all.count, 2, "asked once for each of the two starts")
    }

    func testTheLastIncludedStartIsNotTakenTwice() async throws {
        let said = Trail(), boxes = payingManager(said, answer: nil), provider = provider!
        provider.onLimits = { Self.account(hour: max(0, 1 - provider.created), provider.created < 1 ? 0 : 0.03) }
        let names = ["web", "api", "site"]
        let started = await withTaskGroup(of: Bool.self) { group in
            for name in names {
                let project = project(name)
                group.addTask { (try? await boxes.ensureRunning(project, .start)) != nil }
            }
            return await group.reduce(into: 0) { if $1 { $0 += 1 } }
        }
        XCTAssertEqual(started, 1)
        XCTAssertEqual(provider.created, 1)
        XCTAssertEqual(said.all.count, 2, "the others are asked about: \(said.all)")
    }

    func testAPriceThatRoseWhileTheQuestionWasOpenIsAskedAgain() async throws {
        let said = Trail(), boxes = payingManager(said, answer: true)
        provider.onLimits = { Self.account(hour: 0, said.all.isEmpty ? 0.03 : 0.05) }
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all.map { String($0.prefix(11)) }, ["asked $0.03", "asked $0.05"])
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.05])
    }

    // MARK: - boat is slow to say what a start costs

    func testClearRoomIsAZeroPriceAndMoreLeftEverywhereThanTakoHasStarted() {
        XCTAssertTrue(Self.account(0).hasClearRoom(taken: 8))
        XCTAssertFalse(Self.account(0).hasClearRoom(taken: 9))
        XCTAssertFalse(Self.account(day: 1, 0).hasClearRoom(taken: 1))
        XCTAssertFalse(Self.account(0.03).hasClearRoom(taken: 0))
        XCTAssertFalse(Self.account(nil).hasClearRoom(taken: 0))
        XCTAssertFalse(BoxAccountLimits(nextStartDollars: 0).hasClearRoom(taken: 0), "boat didn't say how many are left")
    }

    private static let unanswered = "asked up to $0.07, noAnswer"

    /// The wait for boat's numbers is over at once when boat is silent, and never before that.
    private static func timeUp(_ isSilent: Flag, _ looked: Trail) -> @Sendable (Double) async -> Void {
        { seconds in
            guard isSilent.value else {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                return
            }
            looked.add("\(Int(seconds.rounded()))")
        }
    }

    /// Starts a box after `first` (nil: no answer yet) was heard, with boat silent from then on.
    /// Returns how long the start waited for it, then whether the user was asked.
    private func waits(after first: BoxAccountLimits?, minutes: Double = 0) async throws -> [String] {
        let looked = Trail(), door = Door(), isSilent = Flag(first == nil)
        let boxes = payingManager(looked, answer: true, lookPause: Self.timeUp(isSilent, looked))
        if let first {
            provider.onLimits = { first }
            _ = try await boxes.ensureRunning(project("first"), .start)
        }
        clock.advance(minutes: minutes)
        isSilent.value = true
        provider.onLimits = {
            await door.pass()
            return nil
        }
        let made = provider.created
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(provider.created, made + 1, "it goes ahead")
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [])
        await door.open()
        return looked.all
    }

    func testASlowAnswerHoldsAStartUpForTwoSecondsOnlyWithClearRoom() async throws {
        let clear = try await waits(after: Self.account(0))
        XCTAssertEqual(clear, ["2"], "nobody is asked")
    }

    func testWithoutClearRoomAStartWaitsTenSeconds() async throws {
        let none = try await waits(after: nil)
        XCTAssertEqual(none, ["10", Self.unanswered], "boat has never answered")
    }

    func testAnOldAnswerShowsNoRoom() async throws {
        let old = try await waits(after: Self.account(0), minutes: 11)
        XCTAssertEqual(old, ["10", Self.unanswered])
    }

    func testRoomThatTakosOwnStartsUsedUpIsNoRoom() async throws {
        let used = try await waits(after: Self.account(minute: 1, 0))
        XCTAssertEqual(used, ["10", Self.unanswered])
    }

    /// Room for one more, and two starts: the second sees it gone when its two seconds are over.
    func testRoomUsedUpDuringTheShortWaitMakesItALongOne() async throws {
        let looked = Trail(), door = Door(), gate = Door(), isSilent = Flag(false)
        let timeUp = Self.timeUp(isSilent, looked)
        let boxes = payingManager(Trail(), answer: true, lookPause: { seconds in
            await timeUp(seconds)
            if seconds < 3 { await gate.pass() }
        })
        provider.onLimits = { Self.account(minute: 2, 0) }
        _ = try await boxes.ensureRunning(project("first"), .start)
        isSilent.value = true
        provider.onLimits = {
            await door.pass()
            return nil
        }
        let web = project("web"), api = project("api")
        async let one = boxes.ensureRunning(web, BoxManager.Ask.start)
        async let two = boxes.ensureRunning(api, BoxManager.Ask.start)
        while looked.all.count < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
        await gate.open()
        _ = try await (one, two)
        XCTAssertEqual(looked.all.sorted(), ["2", "2", "8"], "ten in all for the second")
        await door.open()
    }

    func testTheTimeCountsFromTheQuestionAndAnOldQuestionIsNotAskedAgain() async throws {
        for (busy, left) in [(4, ["6"]), (12, [])] {
            let looked = Trail(), asked = Trail(), door = Door()
            let boxes = payingManager(Trail(), answer: true, lookPause: { looked.add("\(Int($0.rounded()))") },
                                      questionPause: { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) })
            provider.onLimits = {
                asked.add("limits")
                await door.pass()
                return nil
            }
            // The look for the box takes this long.
            provider.failures["list"] = [.temporary(code: "busy", message: "", retryAfter: busy)]
            _ = try await boxes.ensureRunning(project("web\(busy)"), .start)
            XCTAssertEqual(looked.all, left)
            XCTAssertEqual(asked.all.count, 1)
            await door.open()
        }
    }

    /// One start made on the user's yes to an unknown price, then boat's answer. Returns today's
    /// extra spend and what was said after the question.
    private func late(_ answer: BoxAccountLimits, refused: BoxError? = nil) async throws -> (paid: [Double], said: [String]) {
        let said = Trail(), door = Door(), answered = Flag(false), boxes = payingManager(said, answer: true, lookPause: { _ in })
        provider.onLimits = {
            await door.pass()
            answered.value = true
            return answer
        }
        if let refused { provider.failures["create"] = [refused] }
        let started = try? await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(started == nil, refused != nil)
        let before = await extra(boxes)
        XCTAssertEqual(before, [])
        await door.open()
        try await until(answered)
        for _ in 0..<50 where said.all.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(said.all.first, Self.unanswered)
        let saved = try CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger())
        return ((saved.extraStarts ?? []).map(\.dollars), Array(said.all.dropFirst()))
    }

    func testThePriceOfAStartTheUserAgreedToBlindlyIsOnTodaysSpendAndSaidOnce() async throws {
        let late = try await late(Self.account(hour: 0, 0.03))
        XCTAssertEqual(late.paid, [0.03])
        XCTAssertEqual(late.said, ["boat takes $0.03 extra for this start, because your boat plan's 60 included starts an hour are used up. "
            + "You agreed to that before boat had said the price. It counts towards today's cloud limit."])
    }

    func testALateAnswerWithoutAPriceChangesNothing() async throws {
        let late = try await late(Self.account(0))
        XCTAssertEqual(late.paid, [])
        XCTAssertEqual(late.said, [])
    }

    func testALatePriceForAStartBoatRefusedIsNotPaid() async throws {
        let late = try await late(Self.account(hour: 0, 0.03), refused: .limit(code: "limit_reached", message: "too many boxes", retryAfter: nil))
        XCTAssertEqual(late.paid, [])
        XCTAssertEqual(late.said, [])
    }

    /// Clear room is no promise: a start made elsewhere may have taken it.
    func testAPriceThatComesAfterAStartWithClearRoomIsCountedToo() async throws {
        let said = Trail(), door = Door(), isSilent = Flag(false)
        let boxes = payingManager(said, answer: nil, lookPause: Self.timeUp(isSilent, Trail()))
        provider.onLimits = { Self.account(0) }
        _ = try await boxes.ensureRunning(project("first"), .start)
        isSilent.value = true
        provider.onLimits = {
            await door.pass()
            return Self.account(hour: 0, 0.03)
        }
        _ = try await boxes.ensureRunning(project("web"), .start)
        await door.open()
        for _ in 0..<200 where said.all.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03])
        XCTAssertEqual(said.all.count, 1)
        XCTAssertTrue(said.all.first?.contains("Its answer came too late to ask you first.") == true, "\(said.all)")
    }

    // MARK: - Nobody can say what a start costs

    /// boat says nothing until the door opens.
    private func silence(_ door: Door, then answer: BoxAccountLimits? = nil) {
        provider.onLimits = {
            await door.pass()
            return answer
        }
    }

    private func refusal(_ boxes: BoxManager, _ name: String = "web") async -> BoxError? {
        do {
            _ = try await boxes.ensureRunning(project(name), .start)
            return nil
        } catch { return error as? BoxError }
    }

    func testWithoutAYesToAnUnknownPriceNothingStarts() async throws {
        let door = Door()
        for (answer, why) in [(nil, StartRefusal.nobody), (false, .declined)] as [(Bool?, StartRefusal)] {
            silence(door)
            let boxes = payingManager(Trail(), answer: answer, lookPause: { _ in })
            let silent = await refusal(boxes)
            XCTAssertEqual(silent, .unpricedStart(dollars: 0.07, gap: .noAnswer, why))
            provider.onLimits = { nil }
            let unreadable = await refusal(boxes, "api")
            XCTAssertEqual(unreadable, .unpricedStart(dollars: 0.07, gap: .unreadable, why))
        }
        XCTAssertEqual(provider.count("create"), 0)
        XCTAssertEqual("\(BoxError.unpricedStart(dollars: 0.07, gap: .noAnswer, .declined))",
                       "boat hasn't said whether starting this box costs extra. It can be up to $0.07. Nothing was started. You can try again later")
        await door.open()
    }

    func testAnErrorFromBoatIsNoAnswer() async throws {
        let said = Trail(), boxes = payingManager(said, answer: false, lookPause: { _ in })
        provider.onLimits = { throw BoxError.transport("offline") }
        let refused = await refusal(boxes)
        XCTAssertEqual(refused, .unpricedStart(dollars: 0.07, gap: .noAnswer, .declined))
        XCTAssertEqual(said.all, [Self.unanswered])
    }

    func testAnErrorIsAskedAboutOnceMoreBeforeTheUserIs() async throws {
        let said = Trail(), asked = Trail(), boxes = payingManager(said, answer: nil)
        provider.onLimits = {
            asked.add("limits")
            guard asked.all.count > 1 else { throw BoxError.http(status: 502, code: "bad_gateway", message: "") }
            return Self.account(0)
        }
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(asked.all.count, 2)
        XCTAssertEqual(said.all, [])
        XCTAssertEqual(provider.created, 1)
    }

    func testWithClearRoomAnErrorIsNoReasonToAsk() async throws {
        let said = Trail(), boxes = payingManager(said, answer: nil), provider = provider!
        provider.onLimits = { Self.account(0) }
        _ = try await boxes.ensureRunning(project("first"), .start)
        provider.onLimits = {
            guard provider.created > 1 else { throw BoxError.transport("offline") }
            return Self.account(hour: 0, 0.03)
        }
        _ = try await boxes.ensureRunning(project("web"), .start)
        for _ in 0..<200 where said.all.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(said.all.count, 1, "only that it cost extra after all: \(said.all)")
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03])
    }

    /// Both were asked about before either started, and one included start was left.
    func testTheSecondOfTwoStartsIsNotTakenForIncluded() async throws {
        let said = Trail(), door = Door(), boxes = payingManager(said, answer: true, lookPause: { _ in }), provider = provider!
        provider.onLimits = {
            let made = provider.created
            await door.pass()
            var account = made < 2 ? Self.account(hour: 1, 0) : Self.account(hour: 0, 0.03)
            (account.minute.used, account.hour.used, account.day.used) = (3, 59 + made, 70)
            return account
        }
        let starts = ["web", "api"].map { name in
            let project = project(name)
            return Task { try await boxes.ensureRunning(project, .start) }
        }
        for start in starts { _ = try await start.value }
        await door.open()
        for _ in 0..<200 where said.all.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03])
        XCTAssertEqual(said.all.count, 2, "\(said.all)")
    }

    func testAQuestionNobodyAnswersIsTakenDownAndStartsNothing() async throws {
        let said = Trail(), door = Door()
        silence(door)
        let boxes = payingManager(said, answer: nil, reply: { _, _ in await Self.held(said) }, lookPause: { _ in }, questionPause: { seconds in
            try? await Task.sleep(nanoseconds: seconds > 60 ? 20_000_000 : 60_000_000_000)
        })
        let refused = await refusal(boxes)
        XCTAssertEqual(refused, .unpricedStart(dollars: 0.07, gap: .noAnswer, .unanswered))
        for _ in 0..<200 where said.all.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(said.all, [Self.unanswered, "taken down"])
        XCTAssertEqual(provider.count("create"), 0)
        await door.open()
    }

    func testAYesCoversLaterStartsForTenMinutes() async throws {
        let said = Trail(), door = Door()
        silence(door)
        let boxes = payingManager(said, answer: true, lookPause: { said.add("\(Int($0.rounded()))") })
        _ = try await boxes.ensureRunning(project("web"), .start)
        _ = try await boxes.ensureRunning(project("api"), .start)
        XCTAssertEqual(said.all, ["10", Self.unanswered, "2"], "one question, and no long wait after it")
        clock.advance(minutes: 11)
        _ = try await boxes.ensureRunning(project("site"), .start)
        XCTAssertEqual(said.all, ["10", Self.unanswered, "2", "10", Self.unanswered])
        XCTAssertEqual(provider.created, 3)
        await door.open()
    }

    func testAYesEndsWithBoatsAnswer() async throws {
        let said = Trail(), door = Door(), again = Door()
        // boat says how many starts are left, but no price: that is no clear room later.
        silence(door, then: Self.account(nil))
        let boxes = payingManager(said, answer: true, lookPause: { _ in })
        _ = try await boxes.ensureRunning(project("web"), .start)
        await door.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        silence(again)
        _ = try await boxes.ensureRunning(project("api"), .start)
        XCTAssertEqual(said.all, [Self.unanswered, Self.unanswered])
        await again.open()
    }

    func testBoatsAnswerClosesTheQuestionWhenTheStartIsIncluded() async throws {
        let said = Trail(), door = Door()
        silence(door, then: Self.account(0))
        let boxes = payingManager(said, answer: nil, reply: { _, _ in
            await door.open()
            return await Self.held(said)
        }, lookPause: { _ in })
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all, [Self.unanswered, "taken down"])
        XCTAssertEqual(provider.created, 1)
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [])
    }

    func testAPriceThatComesWhileTheQuestionIsOpenIsAskedAboutInstead() async throws {
        let said = Trail(), door = Door()
        silence(door, then: Self.account(hour: 0, 0.03))
        let boxes = payingManager(said, answer: nil, reply: { _, offer in
            guard offer.gap != nil else { return true }
            await door.open()
            return await Self.held(said)
        }, lookPause: { _ in })
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all, [Self.unanswered, "taken down", "asked $0.03 for web: your boat plan's 60 included starts an hour are used up"])
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03])
    }

    func testAgentsThatStartTogetherShareOneQuestion() async throws {
        let said = Trail(), door = Door(), click = Door()
        silence(door)
        let boxes = payingManager(said, answer: nil, reply: { _, _ in
            await click.pass()
            return true
        }, lookPause: { _ in })
        let starts = ["web", "api", "site"].map { name in
            let project = project(name)
            return Task { try await boxes.ensureRunning(project, .start) }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(provider.count("create"), 0)
        await click.open()
        for start in starts { _ = try await start.value }
        XCTAssertEqual(said.all, [Self.unanswered])
        XCTAssertEqual(provider.created, 3)
        await door.open()
    }

    /// An agent's start has nobody to ask, which says nothing about the user's own.
    func testAStartNobodyCanBeAskedAboutDoesNotAnswerForAnother() async throws {
        let said = Trail(), door = Door(), gate = Door()
        silence(door)
        let boxes = payingManager(said, answer: nil, reply: { project, _ in
            guard project.name == "api" else { return true }
            await gate.pass()
            return nil
        }, lookPause: { _ in })
        let web = project("web")
        async let agents = refusal(boxes, "api")
        while said.all.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        async let users = boxes.ensureRunning(web, BoxManager.Ask.start)
        try await Task.sleep(nanoseconds: 50_000_000)
        await gate.open()
        let refused = await agents
        XCTAssertEqual(refused, .unpricedStart(dollars: 0.07, gap: .noAnswer, .nobody))
        _ = try await users
        XCTAssertEqual(provider.created, 1)
        await door.open()
    }

    /// boat's request timed out, so its next answer comes after the start: its counts say whether that one was included.
    func testAPriceIsLearntFromBoatsCountsAfterTheStart() async throws {
        for (used, paid) in [(60, []), (61, [0.03])] as [(Int, [Double])] {
            let said = Trail(), boxes = payingManager(said, answer: true, lookPause: { _ in }), provider = provider!
            let made = provider.created
            provider.onLimits = {
                guard provider.created > made else { throw BoxError.transport("timed out") }
                var account = Self.account(minute: 9, hour: 0, 0.03)
                account.minute.used = 3
                account.hour.used = used
                account.day.used = 70
                return account
            }
            _ = try await boxes.ensureRunning(project("web\(used)"), .start)
            for _ in 0..<60 where said.all.count < 1 + paid.count { try await Task.sleep(nanoseconds: 5_000_000) }
            try await Task.sleep(nanoseconds: 60_000_000)
            let counted = await extra(boxes).suffix(paid.count)
            XCTAssertEqual(Array(counted), paid)
            XCTAssertEqual(said.all.count, 1 + paid.count, "\(said.all)")
        }
    }

    func testTheQuestionNamesThePlansOwnHighestPrice() async throws {
        let said = Trail(), door = Door(), isSilent = Flag(false)
        let boxes = payingManager(said, answer: true, lookPause: Self.timeUp(isSilent, Trail()))
        provider.onLimits = {
            var account = Self.account(minute: 1, 0)
            account.highestStartDollars = 0.05
            return account
        }
        _ = try await boxes.ensureRunning(project("first"), .start)
        isSilent.value = true
        silence(door)
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all, ["asked up to $0.05, noAnswer"])
        await door.open()
    }

    func testTheHighestPriceMustFitTodaysLimit() async throws {
        let said = Trail(), door = Door()
        silence(door)
        let boxes = payingManager(said, limit: 0.13, answer: true, lookPause: { _ in })
        _ = try await boxes.ensureRunning(project("web"), .start)
        // Only one more unknown price would fit beside the first, and the box has taken its share.
        let refused = await refusal(boxes, "api")
        guard case .dailyLimit(_, 0.13) = refused else { return XCTFail("\(String(describing: refused))") }
        XCTAssertEqual(said.all, [Self.unanswered])
        XCTAssertEqual(provider.created, 1)
        await door.open()
    }

    func testAKeyThatCannotReadPricesIsAskedAboutOncePerDay() async throws {
        let said = Trail(), question = "asked up to $0.07, unreadable"
        provider.onLimits = { nil }
        let refused = await refusal(payingManager(said, answer: false))
        XCTAssertEqual(refused, .unpricedStart(dollars: 0.07, gap: .unreadable, .declined))
        var boxes = payingManager(said, answer: true)
        _ = try await boxes.ensureRunning(project("web"), .start)
        _ = try await boxes.ensureRunning(project("api"), .start)
        XCTAssertEqual(said.all, [question, question], "a no holds for one start, a yes for the day")
        boxes = payingManager(said, answer: nil)
        _ = try await boxes.ensureRunning(project("site"), .start)
        XCTAssertEqual(said.all.count, 2, "also after a restart")
        clock.advance(minutes: 24 * 60)
        let next = await refusal(boxes, "docs")
        XCTAssertEqual(next, .unpricedStart(dollars: 0.07, gap: .unreadable, .nobody))
        XCTAssertEqual(said.all.count, 3)
        XCTAssertEqual(provider.created, 3)
    }

    func testTheSameRequestAgainIsNeitherAskedAboutNorCountedTwice() async throws {
        let said = Trail(), door = Door()
        silence(door, then: Self.account(hour: 0, 0.03))
        let boxes = payingManager(said, answer: true, lookPause: { _ in })
        provider.failures["create"] = Array(repeating: .transport("offline"), count: 20)
        _ = try? await boxes.ensureRunning(project("web"), .start)
        provider.failures["create"] = nil
        _ = try await boxes.ensureRunning(project("web"), .start)
        XCTAssertEqual(said.all, [Self.unanswered])
        await door.open()
        for _ in 0..<200 where said.all.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03])
    }

    func testWhatAStartCostByBoatsCounts() {
        func account(used: Int, _ next: Double?) -> BoxAccountLimits {
            BoxAccountLimits(minute: .init(limit: 12, remaining: 9, used: 3), hour: .init(limit: 60, remaining: 0, used: used),
                             day: .init(limit: 200, remaining: 100, used: 100), nextStartDollars: next)
        }
        XCTAssertEqual(account(used: 60, 0.03).price(later: 0), 0, "it took the last included one")
        XCTAssertEqual(account(used: 61, 0.03).price(later: 0), 0.03)
        XCTAssertEqual(account(used: 61, 0.03).price(later: 1), 0)
        XCTAssertEqual(account(used: 61, 0).price(later: 0), 0)
        XCTAssertEqual(account(used: 360, nil).price(later: 0), 0.07, "boat takes no more")
        XCTAssertEqual(Self.account(hour: 0, 0.03).price(later: 0), 0.03, "without boat's counts it is the next one's")
    }

    func testAnUnknownPriceIsSaidInTheQuestion() {
        let silent = ExtraStartOffer(dollars: 0.07, reason: "", spent: 0.2, limit: 1, gap: .noAnswer)
        XCTAssertTrue(silent.question.hasPrefix("boat hasn't said whether this start costs extra. It can be up to $0.07. Start anyway?"), silent.question)
        XCTAssertTrue(silent.question.contains("$0.20 of $1.00"), silent.question)
        let unreadable = ExtraStartOffer(dollars: 0.07, reason: "", spent: 0.2, limit: 1, gap: .unreadable)
        XCTAssertTrue(unreadable.question.contains("today's starts"), unreadable.question)
    }

    func testAPriceTheUserAgreedToStandsWhenBoatFallsSilent() async throws {
        let said = Trail(), door = Door(), asked = Trail()
        let boxes = payingManager(said, answer: true, lookPause: { _ in if !said.all.isEmpty { return }; try? await Task.sleep(nanoseconds: 60_000_000_000) })
        provider.onLimits = {
            asked.add("limits")
            if asked.all.count > 1 { await door.pass() }
            return Self.account(hour: 0, 0.03)
        }
        _ = try await boxes.ensureRunning(project("web"), .start)
        await door.open()
        try await Task.sleep(nanoseconds: 50_000_000)
        let paid = await extra(boxes)
        XCTAssertEqual(paid, [0.03], "once")
        XCTAssertEqual(said.all.count, 1, "asked, and nothing more: \(said.all)")
    }

    func testTheBaseBoxIsNotStartedWithoutAnAnswer() async throws {
        let looked = Trail(), door = Door(), isSilent = Flag(false)
        let boxes = payingManager(Trail(), answer: nil, lookPause: Self.timeUp(isSilent, looked))
        provider.onLimits = { Self.account(0) }
        _ = try await boxes.ensureRunning(project("web"), .start)
        isSilent.value = true
        provider.onLimits = {
            await door.pass()
            return nil
        }
        await boxes.prepareBase()
        XCTAssertEqual(looked.all, ["10"], "nobody waits for it, so it takes its time")
        XCTAssertEqual(provider.created, 1)
        await door.open()
    }

    func testTheBaseBoxIsNotStartedWithAKeyThatCannotReadPrices() async throws {
        let said = Trail(), boxes = payingManager(said, answer: false)
        _ = try await boxes.ensureRunning(project("web"), .start)
        provider.onLimits = { nil }
        await boxes.prepareBase()
        XCTAssertEqual(provider.created, 1)
        XCTAssertEqual(said.all, [], "nobody is asked about it")
    }

    func testALedgerFromBeforeExtraStartsIsRead() throws {
        let old = try JSONDecoder().decode(BoxLedger.self, from: Data(#"{"runs":[],"creating":{}}"#.utf8))
        XCTAssertEqual(old, BoxLedger())
    }

    // MARK: - Panes closed while their agents start

    /// Closed at each point: from there on nothing is started or sent.
    func testNothingIsStartedOrSentForAClosedPane() async throws {
        let isOpen = Flag(false), sent = Trail()
        provider.onRun = { script, _, _ in
            if !Self.isBoxOnly(script) { sent.add("setup") }
            return Self.result("box-ready\ncreated\n")
        }
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        func attempt(_ one: BoxStart.Request) async {
            do {
                _ = try await start.run(one)
                XCTFail("it started")
            } catch { XCTAssertTrue(error is StartAbandoned, "\(error)") }
        }
        var one = request(1)
        one.isWanted = { isOpen.value }
        await attempt(one)
        XCTAssertEqual(provider.calls, [], "closed before the box")

        isOpen.value = true
        one.carry = { _ in
            isOpen.value = false
            return [:]
        }
        one.lastCheck = { signIn, _ in
            sent.add("sign-in")
            return signIn
        }
        await attempt(one)
        XCTAssertEqual(sent.all, [], "closed before the setup: the box may have its clone by then, and no more")
    }

    func testAClosedPaneTakesNothingFromThoseThatShareItsBox() async throws {
        let isOpen = Flag(true), isWaiting = Door()
        provider.onRun = { _, _, _ in Self.result("box-ready\ncreated\n") }
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        var one = request(1), two = request(2)
        // It leads the setup when it finds its pane closed, and the other waits for it.
        one.isWanted = { isOpen.value }
        one.busy = { isBusy in if isBusy { isOpen.value = false } }
        two.busy = { isBusy in if isBusy { await isWaiting.open() } }
        let closed = one, other = two
        let first = Task { try await start.run(closed) }
        let second = Task { try await start.run(other) }
        first.cancel()
        let ready = try await second.value
        XCTAssertTrue(BoxBootstrap.said("created", in: ready.output))
        XCTAssertEqual(provider.created, 1)
        do {
            _ = try await first.value
            XCTFail("it started")
        } catch {}
        await isWaiting.pass()
    }

    /// The setup may make the session after the first attempt to end it.
    func testAnAgentThatAppearsAfterItsPaneWasClosedIsEnded() async throws {
        let boxes = manager(), web = project("web")
        provider.onRun = { _, _, _ in Self.result("") }
        await boxes.end("tako-1", project: web, mayStillStart: true)
        XCTAssertEqual(provider.calls, [], "there is no box")
        _ = try await boxes.ensureRunning(web, .start)
        await boxes.end("tako-1", id: "00000000-0000-0000-0000-000000000001", project: web, mayStillStart: true)
        var marks = await boxes.record(for: web)?.ended
        XCTAssertEqual(marks, ["tako-1"], "it stays noted")

        let before = provider.count("run")
        await boxes.endStragglers(alive: ["tako-2"], open: ["tako-2"], project: web)
        await boxes.endStragglers(alive: ["tako-1"], open: ["tako-1"], project: web)
        XCTAssertEqual(provider.count("run"), before, "not there, or opened again")
        await boxes.endStragglers(alive: ["tako-1", "tako-2"], open: ["tako-2"], project: web)
        XCTAssertEqual(provider.count("run"), before + 1)
        marks = await boxes.record(for: web)?.ended
        XCTAssertNil(marks)
    }

    /// While a question is open an idle box stays an idle one.
    func testABoxIsAtWorkOnlyOnceTheQuestionsAreAnswered() async throws {
        let trail = Trail()
        let cloned = Door()
        provider.onRun = { script, _, _ in
            trail.add(Self.isBoxOnly(script) ? "clone" : "setup")
            return Self.result("box-ready\ncreated\n")
        }
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        var one = request(1)
        one.boxWaits = { Task { await cloned.open() } }
        one.carry = { _ in
            await cloned.pass()
            trail.add("answered")
            return [:]
        }
        one.busy = { trail.add($0 ? "at work" : "done") }
        _ = try await start.run(one)
        XCTAssertEqual(trail.all, ["at work", "clone", "done", "answered", "at work", "setup", "done"])
    }

    // MARK: - The clone beside this Mac's part

    /// The clone took minutes once this Mac had looked for minutes; now neither waits.
    func testTheBoxClonesWhileThisMacStillLooks() async throws {
        let trail = Trail(), cloned = Door()
        provider.onRun = { script, env, _ in
            trail.add(Self.isBoxOnly(script) ? "clone" : Self.isFull(script) ? "full" : "light")
            if Self.isBoxOnly(script) {
                XCTAssertNil(env["TAKO_CARRY"])
                await cloned.open()
                return Self.result("took: queue 5\ntook: clone 900\nclone-tries: 2\nnote: about the box\nbox-ready\n")
            }
            return Self.result("took: queue 7\nbox-ready\nnote: about the agent\ncreated\n")
        }
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        var one = request(1)
        let said = Told()
        one.tell = { said.add($0) }
        one.carry = { _ in
            // Were the clone started after this Mac's part, this would wait forever.
            await cloned.pass()
            trail.add("looked")
            return ["TAKO_CARRY": "work:abc:1"]
        }
        let ready = try await start.run(one)
        XCTAssertEqual(trail.all, ["clone", "looked", "light"])
        XCTAssertTrue(BoxBootstrap.said("created", in: ready.output))
        XCTAssertEqual(said.notes, ["about the box", "about the agent"], "both scripts are heard")
        XCTAssertEqual(BoxBootstrap.times(in: ready.output), [.queue: 12, .clone: 900])
        XCTAssertEqual(BoxBootstrap.cloneTries(in: ready.output), 2)

        // The clone is there: one command, as before.
        _ = try await start.run(request(2))
        XCTAssertEqual(trail.all.dropFirst(3), ["light"])
    }

    func testAFailedCloneEndsTheStartWithoutWaitingForThisMac() async throws {
        let never = Door(), trail = Trail()
        provider.onRun = { script, _, _ in
            trail.add(Self.isBoxOnly(script) ? "clone" : "setup")
            return BoxCommandResult(exitCode: 1, stdout: "", stderr: "git clone failed: not found\n", timedOut: false)
        }
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        var one = request(1)
        one.carry = { _ in
            await never.pass()
            return [:]
        }
        do {
            _ = try await start.run(one)
            XCTFail("it started")
        } catch { XCTAssertTrue("\(error)".contains("git clone failed: not found"), "\(error)") }
        XCTAssertEqual(trail.all, ["clone"], "nobody repeats what has just failed")
        await never.open()
    }

    /// One line for two things at once.
    @MainActor
    func testThePaneShowsTheBoxThenThisMacAndAQuestionAboveBoth() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feed = PaneFeed(sessionID: "s", project: "p", directory: directory, nonce: "9-1")
        func line() -> String? { try? String(contentsOf: directory.appendingPathComponent("s.step.9-1"), encoding: .utf8) }
        feed.show("Connecting to the box")
        feed.showBeside("Checking this Mac's unpushed work")
        feed.boxWaits()
        XCTAssertEqual(line(), "Checking this Mac's unpushed work")
        feed.show("Copying the project to the box")
        XCTAssertEqual(line(), "Copying the project to the box")
        feed.showBeside("Waiting for your answer", asks: true)
        feed.show("Copying the project to the box")
        XCTAssertEqual(line(), "Waiting for your answer", "or nobody would know they are asked")
        feed.showBeside("Checking this Mac's unpushed work")
        XCTAssertEqual(line(), "Copying the project to the box")
        feed.boxWaits()
        XCTAssertEqual(line(), "Checking this Mac's unpushed work")
        feed.showBeside(nil)
        feed.boxWaits()
        feed.show("Setting up the agent on the box")
        XCTAssertEqual(line(), "Setting up the agent on the box")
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

    func testTheLimitReachedIsSaidOnceForAllBoxes() {
        var said = LimitReached.Said()
        let now = Date(), stop = BoxStop.dailyLimit(dollars: 1)
        XCTAssertNil(said.news(["a": .idle(minutes: 20)], now: now))
        let news = said.news(["a": stop, "b": stop, "c": .noPanes], now: now)
        XCTAssertEqual(news, LimitReached(boxes: 2, limit: 1))
        XCTAssertTrue(news?.body.hasPrefix("2 boxes stopped at $1.00; files on them are kept.") == true, news?.body ?? "")
        XCTAssertNil(said.news(["d": stop], now: now.addingTimeInterval(60)), "one that took a minute longer")
        XCTAssertEqual(said.news(["d": .dailyLimit(dollars: 2)], now: now)?.limit, 2, "the user raised it, and that is used too")
        XCTAssertEqual(said.news(["d": .dailyLimit(dollars: 2)], now: now.addingTimeInterval(86_400))?.boxes, 1, "another day")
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
        // Keeps what the pane waits for.
        let bin = directory.appendingPathComponent("bin"), waits = directory.appendingPathComponent("waits")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\necho \"$1\" >> '\(waits.path)'\nexec /bin/sleep \"$1\"\n".write(to: bin.appendingPathComponent("sleep"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("sleep").path)
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin"]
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
        // What was sent is said at the very end of most starts.
        feed.note("Sent to the box: two env files.")
        try ready.write(to: sessions.appendingPathComponent("\(id).ready.\(nonce)"), atomically: true, encoding: .utf8)
        let answered = Date()
        while !FileManager.default.fileExists(atPath: mark), Date().timeIntervalSince(answered) < 10 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(Date().timeIntervalSince(answered) < 3, "it took \(Date().timeIntervalSince(answered)) s")
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(output.contains("Two files stay on this Mac.") && output.contains("Sent to the box: two env files."), output)
        XCTAssertEqual(Set(try String(contentsOf: waits, encoding: .utf8).split(separator: "\n")), ["0.1"], "a note holds nobody up")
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

    /// Where a slow setup spent its time, and what is left for boat.
    func testTheSetupsOwnTimesAreKept() async throws {
        let clock = clock!
        let watch = StartClock(now: { clock.now })
        await watch.time(.setup) { clock.advance(minutes: 0.4) }
        watch.setUp("took: queue 20\ncloned\nclone-tries: 3\ntook: clone 19000\ntook: worktree 1200\ncreated\n")
        let ready = clock.now
        let entry = watch.finished(.created, ready: ready, attached: ready, prompt: nil)
        XCTAssertEqual(entry.setup, ["queue": 20, "clone": 19_000, "worktree": 1200])
        let line = try XCTUnwrap(StartTimes(starts: [entry]).line)
        XCTAssertTrue(line.hasSuffix("In its setup: clone 19.0 s in 3 tries, boat and waiting 3.8 s, worktree 1.2 s"), line)
        // An entry from before they were kept.
        let old = #"{"starts":[{"at":0,"kind":"running","total":900,"steps":{"setup":500},"sawPrompt":true}]}"#
        let read = try JSONDecoder().decode(StartTimes.self, from: Data(old.utf8))
        XCTAssertEqual(read.line, "last start took 0.9 s to the prompt on a running box; slowest step: setup, 0.5 s")
    }

    // MARK: - What a slow start is waiting for

    func testAWaitForBoatIsSaidInThePane() async throws {
        provider.onRun = { _, _, _ in Self.result("box-ready\ncreated\n") }
        provider.failures = ["create": [.temporary(code: "no_ready_machine", message: "", retryAfter: nil)],
                             "start": [.temporary(code: "sandbox_starting", message: "", retryAfter: nil)],
                             "run": [.transport("offline")]]
        let told = told
        let start = BoxStart(boxes: manager(), provider: provider, gate: SetupGate(), pause: { _ in })
        var one = request(1)
        one.tellAll = { told.add($0) }
        _ = try await start.run(one)
        XCTAssertTrue(told.steps.contains("boat is busy, trying again"), "\(told.steps)")
        XCTAssertTrue(told.steps.contains("The box is still starting, trying again"), "\(told.steps)")
        // A box that is set up already gets its script in one request.
        var two = request(2)
        two.tellAll = one.tellAll
        _ = try await start.run(two)
        XCTAssertTrue(told.steps.contains("Couldn't reach boat, trying again"), "\(told.steps)")
    }

    /// One request has no output until it is over, so a slow one is looked at from beside.
    func testASlowSetupOfABoxThatIsSetUpShowsItsStep() async throws {
        let heard = Door(), told = told, look = BoxBootstrap.look(session: "tako-agent1")
        provider.onRun = { script, env, _ in
            if script == look {
                XCTAssertEqual(env, [:])
                return Self.result("step: The clone failed, trying again (2 of 4)\n")
            }
            await heard.pass()
            return Self.result("created\n")
        }
        let setup = BoxSetup(provider: provider, boxID: "bx_abcd2345", pause: { _ in }, onStep: { text in
            told.add(.step(text))
            Task { await heard.open() }
        }, look: look, lookPause: { _ in await Task.yield() })
        let result = try await setup.run("x", env: [:], stdin: "", isSetUp: true)
        XCTAssertEqual(result.stdout, "created\n")
        XCTAssertEqual(told.steps.first, "The clone failed, trying again (2 of 4)")
        let after = told.steps.count
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(told.steps.count, after, "nothing is said once it is over")
    }

    func testAFailedSetupGivesItsReasonAndNotWhatWentWell() {
        let result = BoxCommandResult(exitCode: 1, stdout: String(repeating: "took: clone 1\n", count: 40), stderr: "git clone failed\n", timedOut: false)
        XCTAssertThrowsError(try BoxSetup.checked(result)) { XCTAssertEqual("\($0)", "preparing the box failed: git clone failed") }
    }
}
