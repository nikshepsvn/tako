import XCTest
@testable import Tako

/// One yes for many cloud helpers: what it covers, when it ends, and that nothing gets past it.
@MainActor
final class SwarmTests: XCTestCase {
    nonisolated(unsafe) private var home: URL!
    nonisolated(unsafe) private var oldHome: String?
    nonisolated(unsafe) private var savedRoots: Any?
    nonisolated(unsafe) private var registered: [UUID] = []

    override func setUp() {
        super.setUp()
        TestSecret.install()
        // Its own folder, so its own project: the book is shared by the whole run.
        home = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        oldHome = ProcessInfo.processInfo.environment["HT_HOME"]
        setenv("HT_HOME", home.path, 1)
        // Which box is ProjectBoxesTests' part.
        SessionStore.boxPlacing = OneBoxPlacing()
        savedRoots = UserDefaults.standard.object(forKey: CloudSettings.projectsKey)
        UserDefaults.standard.set([home.path], forKey: CloudSettings.projectsKey)
    }

    override func tearDown() {
        registered.forEach(CloudRegistry.remove)
        registered = []
        SessionStore.boxPlacing = ProjectBoxPlacing()
        if let oldHome { setenv("HT_HOME", oldHome, 1) } else { unsetenv("HT_HOME") }
        try? FileManager.default.removeItem(at: home)
        UserDefaults.standard.set(savedRoots, forKey: CloudSettings.projectsKey)
        super.tearDown()
    }

    private var project: String { CloudProject(root: home.path, name: home.lastPathComponent).key }

    private func agent(_ label: String, onBox: Bool = false, depth: Int? = nil, parent: TerminalSession? = nil, sumi: Bool = false) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: home.path)
        spec.cloud = onBox ? true : nil
        if sumi { spec.sumi = true }
        if let depth { spec.delegatedBy = Delegator(session: parent?.id ?? UUID(), label: parent?.label ?? "lead", depth: depth) }
        let session = TerminalSession(spec: spec, resume: false)
        if onBox { CloudRegistry.add(session.id, project: project); registered.append(session.id) }
        session.apply(.processStarted, source: "test", force: .idle)
        return session
    }

    private func store(_ sessions: [TerminalSession]) -> SessionStore {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        sessions.forEach { $0.store = store }
        return store
    }

    private func ask(_ store: SessionStore, _ parent: TerminalSession, _ number: Int = 1, helpers: Int? = nil,
                     whereTo: HelperPlace? = nil) async -> Result<StartPermit, DelegationError> {
        await withCheckedContinuation { done in
            let start = HelperStart(parent: parent, title: "@\(parent.label) wants to start a Claude Code agent", place: "~/atlas", task: "part \(number)",
                                    folder: home.path, key: "agent|\(number)", call: nil, whereTo: whereTo, helpers: helpers)
            store.askToStartHelper(start, reply: { response in
                if let error = response.error { done.resume(returning: .failure(DelegationError(error))) }
            }, start: { permit, respond in
                done.resume(returning: .success(permit))
                respond(.success())
            })
        }
    }

    private func refusal(_ answer: Result<StartPermit, DelegationError>) -> String? {
        if case .failure(let error) = answer { return error.description }
        return nil
    }

    // MARK: - One yes

    func testTwelveHelpersStartFromOneYesAndTheThirteenthAsks() async throws {
        let lead = agent("lead"), store = store([lead])
        var questions: [String] = [], answer = true
        store.confirmHandler = { _, message, done in
            questions.append(message)
            done(answer)
        }
        var swarm: UUID?
        for number in 1...12 {
            let permit = try await ask(store, lead, number, helpers: 12).get()
            XCTAssertTrue(permit.cloud && permit.mayStartBox)
            XCTAssertNotNil(permit.swarm)
            swarm = swarm ?? permit.swarm
            XCTAssertEqual(permit.swarm, swarm)
        }
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(questions[0].contains("paid cloud box") && questions[0].contains("One yes covers this task"), questions[0])
        answer = false
        let next = await ask(store, lead, 13)
        XCTAssertEqual(refusal(next), "the user declined to start that agent")
        XCTAssertEqual(questions.count, 2)
        XCTAssertTrue(questions[1].contains("up to 12 helpers"), questions[1])
        SwarmBook.shared.spent(project)
    }

    func testTheReplySaysThatUnpushedWorkStaysHere() async throws {
        let lead = agent("lead"), store = store([lead])
        store.confirmHandler = { _, _, done in done(true) }
        func reply(_ place: HelperPlace) async -> String? {
            await withCheckedContinuation { done in
                let start = HelperStart(parent: lead, title: "@lead wants to start a Claude Code agent", place: "~/atlas", task: "part", folder: home.path,
                                        key: "agent|\(place.rawValue)", call: nil, whereTo: place, helpers: nil)
                store.askToStartHelper(start, reply: { done.resume(returning: $0.text ?? $0.error) }, start: { _, respond in respond(.success(text: "started @x")) })
            }
        }
        // The folder is no git repository, which is said too.
        let cloud = await reply(.cloud)
        XCTAssertEqual(cloud, "started @x\nIt starts from what is on GitHub: Tako couldn't read what this Mac has besides.")
        let mac = await reply(.mac)
        XCTAssertEqual(mac, "started @x")
        SwarmBook.shared.spent(project)
    }

    /// Calls made side by side share the question; those the yes has no room for ask once more.
    func testStartsMadeAtOnceShareTheQuestion() async throws {
        let lead = agent("lead"), store = store([lead])
        var open: [(Bool) -> Void] = [], offers: [SwarmOffer] = []
        store.confirmHandler = { _, _, done in
            open.append(done)
            if let offer = store.agentTools.swarmBeingAsked { offers.append(offer) }
        }
        let started = Started()
        for number in 1...5 {
            Task { @MainActor in
                if let permit = try? await self.ask(store, lead, number).get() { started.permits.append(permit) }
            }
        }
        try await until { offers.first?.waiting == 5 }
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual(offers[0].terms.helpers, 1, "as asked, until the user changes it")
        offers[0].terms.helpers = 3
        open[0](true)
        try await until { started.permits.count == 3 && open.count == 2 && offers.last?.waiting == 2 }
        XCTAssertEqual(offers[1].terms.helpers, 2, "the two left over")
        open[1](true)
        try await until { started.permits.count == 5 }
        XCTAssertEqual(open.count, 2)
        SwarmBook.shared.spent(project)
    }

    @MainActor private final class Started { var permits: [StartPermit] = [] }

    private func until(_ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }

    func testOnThisMacIsAskedOneByOneAndStaysHere() async throws {
        let lead = agent("lead"), store = store([lead])
        var messages: [String] = []
        store.confirmHandler = { _, message, done in messages.append(message); done(true) }
        for number in 1...2 {
            let permit = try await ask(store, lead, number, whereTo: .mac).get()
            XCTAssertEqual(permit, .local)
        }
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages[0].contains("on this Mac") && !messages[0].contains("paid"), messages[0])
    }

    /// Asked for by name, in a project that isn't set to Cloud: the user hears what is sent.
    func testTheCloudCanBeNamedForOneStart() async throws {
        UserDefaults.standard.removeObject(forKey: CloudSettings.projectsKey)
        let hadKey = CloudStart.hasKey
        defer { CloudStart.hasKey = hadKey }
        let lead = agent("lead"), store = store([lead])
        var messages: [String] = []
        store.confirmHandler = { _, message, done in messages.append(message); done(true) }
        CloudStart.hasKey = { false }
        let without = await ask(store, lead, whereTo: .cloud)
        XCTAssertTrue(refusal(without)?.contains("isn't set up") == true, "\(without)")
        XCTAssertTrue(messages.isEmpty)
        CloudStart.hasKey = { true }
        let permit = try await ask(store, lead, whereTo: .cloud).get()
        XCTAssertTrue(permit.cloud)
        XCTAssertTrue(messages[0].contains("clones the project from GitHub"), messages[0])
        SwarmBook.shared.spent(project)
    }

    /// Boxes with room for one helper each.
    private final class SmallBoxes: BoxPlacing, @unchecked Sendable {
        let mostBoxes = 3
        private let lock = NSLock()
        private var used = 0

        func place(_ project: CloudProject, wanting: Int, atMost boxes: Int) async -> BoxPlacement {
            lock.withLock {
                guard used < boxes else { return used < mostBoxes ? .full(used, "full") : .refused("no more") }
                used += 1
                return .box(BoxSlot(key: "box\(used)", isRunning: false))
            }
        }
    }

    func testAFullBoxAsksForAnother() async throws {
        SessionStore.boxPlacing = SmallBoxes()
        let lead = agent("lead"), store = store([lead])
        var titles: [String] = [], answer = true
        store.confirmHandler = { title, _, done in titles.append(title); done(answer) }
        // Asked for as a small batch, so the yes has one box and helpers to spare.
        let first = try await ask(store, lead, 1, helpers: 4).get()
        XCTAssertEqual(first.box, "box1")
        let second = try await ask(store, lead, 2).get()
        XCTAssertEqual(second.box, "box2")
        XCTAssertEqual(second.swarm, first.swarm, "the same yes")
        XCTAssertEqual(titles.count, 2)
        XCTAssertTrue(titles[1].contains("Another cloud box"), titles[1])
        let swarm = try XCTUnwrap(SwarmBook.shared.swarm(for: lead.id, project: project))
        XCTAssertEqual([swarm.terms.boxes, swarm.terms.helpers, swarm.started], [2, 4, 2])

        answer = false
        let third = await ask(store, lead, 3)
        XCTAssertTrue(refusal(third)?.contains("didn't want another") == true, refusal(third) ?? "started")
        XCTAssertEqual(SwarmBook.shared.swarm(for: lead.id, project: project)?.started, 2, "its place is free again")
        SwarmBook.shared.spent(project)
    }

    func testAFullBoxAsksNobodyInPhoneMode() async throws {
        SessionStore.boxPlacing = SmallBoxes()
        let lead = agent("lead"), store = store([lead])
        var questions = 0
        store.confirmHandler = { _, _, done in questions += 1; done(true) }
        _ = try await ask(store, lead, 1, helpers: 4).get()
        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        let next = await ask(store, lead, 2)
        XCTAssertEqual(refusal(next), "full")
        XCTAssertEqual(questions, 1)
        SwarmBook.shared.spent(project)
    }

    func testPhoneModeStartsNoneWithoutAYesGivenBefore() async throws {
        let lead = agent("lead"), boxed = agent("api", onBox: true), store = store([lead, boxed, agent("sumi", sumi: true)])
        store.confirmHandler = { _, _, done in done(true) }
        _ = try await ask(store, lead, helpers: 2).get()
        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        let covered = await ask(store, lead, 2)
        XCTAssertNil(refusal(covered), "the yes was given at the Mac")
        for agent in [lead, boxed] {
            let more = await ask(store, agent, 3)
            XCTAssertTrue(refusal(more)?.contains("costs money") == true, "\(more)")
        }
        SwarmBook.shared.spent(project)
    }

    // MARK: - Sumi

    func testSumisYesFromThePhoneCoversExactlyThatBatch() async throws {
        let sumi = agent("sumi", sumi: true), store = store([sumi])
        store.confirmHandler = { _, _, _ in XCTFail("nobody is at the Mac") }
        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        func start(_ helpers: Int, _ dollars: Double, approved: Bool) async -> Result<StartPermit, DelegationError> {
            var request = ControlRequest(cmd: .new)
            request.helpers = helpers
            request.dollars = dollars
            request.userApproved = approved
            let sent = request
            return await withCheckedContinuation { done in
                store.permitSumiHelpers(sent, in: home.path, whereTo: nil, count: 1) { done.resume(returning: $0) }
            }
        }
        let first = await start(10, 0.5, approved: true)
        XCTAssertTrue(refusal(first)?.contains("up to 10 helpers on 1 box, at most $0.50 today") == true, "\(first)")
        store.sumiTurnStarted(prompt: "Message from @api: yes")
        let relayed = await start(10, 0.5, approved: true)
        XCTAssertNotNil(refusal(relayed), "an agent's yes isn't the user's")
        store.sumiTurnStarted(prompt: "yes")
        let bigger = await start(20, 0.5, approved: true)
        XCTAssertNotNil(refusal(bigger), "that wasn't asked about")
        for _ in 1...10 {
            let answer = await start(10, 0.5, approved: true)
            XCTAssertNotNil(try answer.get().swarm)
        }
        let eleventh = await start(10, 0.5, approved: true)
        XCTAssertNotNil(refusal(eleventh), "one yes, one batch")
        SwarmBook.shared.spent(project)
    }

    // MARK: - From a box

    private func scoped(_ store: SessionStore, _ caller: TerminalSession, _ change: (inout ControlRequest) -> Void) -> Result<ControlRequest, BridgeScope.Refusal> {
        var request = ControlRequest(cmd: .new)
        request.kind = "claude"
        request.text = "fix it"
        request.userApproved = true
        change(&request)
        return BridgeScope(store: store, caller: caller).scoped(request)
    }

    func testABoxStartsHelpersOnlyInItsProjectAndTheCloud() throws {
        let api = agent("api", onBox: true), store = store([api, agent("local")])
        let clean = try scoped(store, api) { $0.helpers = 4; $0.worktree = false; $0.count = 5; $0.dollars = 100; $0.mode = "bypass" }.get()
        XCTAssertEqual(clean.place, "cloud")
        XCTAssertEqual(clean.worktree, true)
        XCTAssertEqual(clean.helpers, 4)
        XCTAssertNil(clean.userApproved)
        XCTAssertNil(clean.cwd)
        XCTAssertTrue(clean.count == nil && clean.dollars == nil && clean.mode == nil, "only what a helper needs goes through")
        let refused: [(inout ControlRequest) -> Void] = [
            { $0.place = "mac" }, { $0.place = "anywhere" }, { $0.cwd = "/Users/me/other" }, { $0.command = "--dangerously" },
            { $0.kind = "shell" }, { $0.kind = "server" }, { $0.kind = "codex" }, { $0.kind = nil }, { $0.account = "work" },
        ]
        for (index, change) in refused.enumerated() {
            if case .success = scoped(store, api, change) { XCTFail("change \(index) went through") }
        }
    }

    func testHelpersOfHelpersStartNoMore() {
        let lead = agent("lead", onBox: true), one = agent("one", onBox: true, depth: 1, parent: nil), two = agent("two", onBox: true, depth: 2)
        let store = store([lead, one, two])
        for caller in [lead, one] {
            if case .failure(let refusal) = scoped(store, caller, { _ in }) { XCTFail(refusal.message) }
        }
        if case .success = scoped(store, two, { _ in }) { XCTFail("too deep") }
    }

    /// Whatever a box sends, the user decides, and a no holds for a while for all its agents.
    func testABoxCannotAskOverAndOver() async throws {
        let api = agent("api", onBox: true), web = agent("web", onBox: true), store = store([api, web])
        var offers: [Int] = []
        store.confirmHandler = { _, _, done in
            offers.append(store.agentTools.swarmBeingAsked?.terms.helpers ?? 0)
            done(false)
        }
        let first = await ask(store, api, helpers: 500)
        XCTAssertNotNil(refusal(first))
        XCTAssertEqual(offers, [SwarmTerms.mostSuggestedByBox])
        for caller in [api, web] {
            let again = await ask(store, caller, 2)
            XCTAssertTrue(refusal(again)?.contains("a moment ago") == true, "\(again)")
        }
        let local = await ask(store, api, whereTo: .mac)
        XCTAssertNotNil(refusal(local))
        XCTAssertEqual(offers.count, 1)
    }

    func testABoxClosesOnlyHelpersItStarted() {
        let api = agent("api", onBox: true), helper = agent("helper", onBox: true, depth: 1, parent: api), web = agent("web", onBox: true)
        let store = store([api, helper, web])
        func close(_ target: TerminalSession) -> ControlResponse? {
            var request = ControlRequest(cmd: .close)
            request.target = target.id.uuidString
            guard case .success(let scoped) = BridgeScope(store: store, caller: api).scoped(request) else { return nil }
            var answer: ControlResponse?
            ControlHandler(store: store, caller: .session(api.id.uuidString)).handle(scoped) { answer = $0 }
            return answer
        }
        XCTAssertEqual(close(web)?.error, "only the user can close terminals")
        XCTAssertEqual(close(helper)?.ok, true)
        XCTAssertEqual(store.sessions.map(\.label), ["api", "web"])
    }

    // MARK: - When it ends

    private func book() -> SwarmBook {
        let file = home.appendingPathComponent("cloud/test-swarms.json")
        return SwarmBook(file: { file })
    }

    func testAYesEndsWithItsTaskAndWithTheDay() throws {
        let book = book(), lead = UUID(), helper = UUID(), now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(43_200)
        book.open(lead, project: "p", terms: SwarmTerms(helpers: 3, boxes: 1, dollars: 0.5), now: now)
        let id = try XCTUnwrap(book.take(for: lead, project: "p", now: now))
        XCTAssertNil(book.take(for: UUID(), project: "p", now: now), "someone else's")
        XCTAssertNil(book.take(for: lead, project: "q", now: now), "another project")
        book.settle(now: now.addingTimeInterval(600)) { _ in false }
        XCTAssertEqual(book.swarms.count, 1, "one is still on its way")
        book.joined(helper, id)
        XCTAssertNotNil(book.take(for: helper, project: "p", now: now), "a helper's helper counts under the same yes")
        book.giveBack(id)
        book.settle(now: now.addingTimeInterval(700)) { $0 == helper }
        book.settle(now: now.addingTimeInterval(800)) { _ in false }
        XCTAssertEqual(book.swarms.count, 1, "a result may still be on its way")
        book.settle(now: now.addingTimeInterval(800 + SwarmBook.restBeforeEnd)) { _ in false }
        XCTAssertTrue(book.swarms.isEmpty)

        book.open(lead, project: "p", terms: SwarmTerms(helpers: 3, boxes: 1, dollars: 0.5), now: now)
        XCTAssertNil(book.take(for: lead, project: "p", now: now.addingTimeInterval(86_400)), "tomorrow asks again")
    }

    func testAfterARestartTheDollarsHoldAndTheNextHelperAsks() {
        let lead = UUID(), first = book()
        first.open(lead, project: project, terms: SwarmTerms(helpers: 9, boxes: 1, dollars: 0.5))
        XCTAssertNotNil(first.take(for: lead, project: project))
        let second = book()
        XCTAssertNil(second.take(for: lead, project: project))
        XCTAssertEqual(SwarmCaps.current[project]?.dollars, 0.5)
        second.spent(project)
        XCTAssertNil(SwarmCaps.current[project])
    }

    // MARK: - Dollars

    func testTheDollarsStopTheBoxBelowTodaysLimit() async throws {
        let provider = FakeBoxProvider(), clock = TestClock()
        let web = CloudProject(root: "/Users/me/Code/web", name: "web")
        let limits = LockedLimits()
        let manager = BoxManager(provider: provider, directory: home.appendingPathComponent("boxes"), now: { clock.now }, pause: { _ in },
                                 limits: { limits.value }, publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1")
        _ = try await manager.ensureRunning(web, .start)
        // Ten minutes of the standard box.
        limits.value.caps = [web.key: SpendCap(dollars: 0.006, since: clock.now)]
        var stopped: BoxStop?
        for _ in 0..<12 where stopped == nil {
            clock.advance(minutes: 1)
            stopped = await manager.heartbeat([web.key: BoxActivity(working: true, lastSign: clock.now)]).stopped[web.key]
        }
        XCTAssertEqual(stopped, .swarmLimit(dollars: 0.006))
        let ledger = await manager.ledger
        XCTAssertTrue(ledger.spentToday(now: clock.now) <= 0.006, "\(ledger.spentToday(now: clock.now))")
        do {
            _ = try await manager.ensureRunning(web, .start)
            XCTFail("the dollars are spent")
        } catch { XCTAssertTrue("\(error)".contains("used up"), "\(error)") }
        // The user's own start, once the yes is over.
        limits.value.caps = [:]
        _ = try await manager.ensureRunning(web, .start)
    }

    private final class LockedLimits: @unchecked Sendable {
        private let lock = NSLock()
        private var limits = BoxLimits()
        var value: BoxLimits {
            get { lock.withLock { limits } }
            set { lock.withLock { limits = newValue } }
        }
    }

    // MARK: - Results

    /// The parent hears once that the box took its helper down, and gets the result after all when
    /// the helper goes on.
    func testAStoppedBoxIsReportedAndTheResultStillComes() async throws {
        let lead = agent("lead"), helper = agent("helper", onBox: true, depth: 1, parent: lead), store = store([lead, helper])
        lead.apply(.processStarted, source: "test", force: .working)
        store.oweTurn(helper, for: TurnTracker.launchTask)
        helper.apply(.processStarted, source: "test", force: .working)
        let reason = BoxStop.itself.note
        helper.apply(.processStarted, source: "cloud box", force: .failed(reason))
        XCTAssertEqual(helper.turnLog.last?.status, .failed)
        try await until { helper.delegatedReport.lastSetback == .failed }
        XCTAssertNil(helper.spec.delegatedBy?.reported, "the task is still open")
        helper.apply(.processStarted, source: "test", force: .working)
        helper.lastReply = "Done after all"
        helper.apply(.processStarted, source: "test", force: .idle)
        try await until { helper.spec.delegatedBy?.reported == true }
    }

    func testAQuietScreenIsNoFinishedTask() {
        let helper = agent("helper", onBox: true), store = store([helper])
        helper.apply(.processStarted, source: "test", force: .working)
        helper.apply(.processStarted, source: "cloud screen", force: .idle)
        XCTAssertEqual(helper.turnLog.settling?.status, .interrupted)
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testAResultNamesTheBranchAndWhereItIs() {
        let facts = WorkFacts(branch: "ht/api-1a2b", isOnBox: true)
        XCTAssertTrue(facts.line.contains("ht/api-1a2b") && facts.line.contains("cloud box"), facts.line)
    }

    func testFactsFromTheBoxSayWhatIsPushed() throws {
        let facts = try XCTUnwrap(BoxWorkFacts.parse("branch ht/api\nunpushed 0\nuncommitted 2\nfile a b.swift\nfile \u{1B}[2Jx\nfiles 260\n"))
        XCTAssertEqual(facts.files, ["a b.swift", "[2Jx"])
        XCTAssertTrue(facts.line.contains("2 files not committed") && facts.line.contains("(260)"), facts.line)
        let pushed = try XCTUnwrap(BoxWorkFacts.parse("branch ht/api\nunpushed 0\nuncommitted 0\nfiles 0"))
        XCTAssertTrue(pushed.line.contains("all of it is on GitHub"), pushed.line)
        XCTAssertNil(BoxWorkFacts.parse("branch x\nunpushed many"))
        XCTAssertNil(BoxWorkFacts.script(project: "web", folder: ".tako/worktrees/$(id)", base: nil))
    }

    /// The real script in a real clone, in a fake home.
    func testTheScriptReadsAClone() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("facts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let script = try XCTUnwrap(BoxWorkFacts.script(project: "web", folder: ".tako/worktrees/one", base: "main"))
        let setUp = #"""
        set -e; export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com GIT_CONFIG_GLOBAL=/dev/null
        mkdir -p "$HOME/work"; git init -q -b main "$HOME/origin"; cd "$HOME/origin"; echo a > a; git add a; git commit -qm one
        git clone -q "$HOME/origin" "$HOME/work/web"; cd "$HOME/work/web"; git worktree add -q -b ht/one .tako/worktrees/one
        cd .tako/worktrees/one; echo b > b; git add b; git commit -qm two; echo c > "c d"; echo x >> a
        """#
        func sh(_ text: String) throws -> String {
            let task = Process(), out = Pipe()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = ["-c", text]
            task.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            task.standardOutput = out
            try task.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        _ = try sh(setUp)
        let facts = try XCTUnwrap(BoxWorkFacts.parse(try sh(script)))
        XCTAssertEqual(facts.branch, "ht/one")
        XCTAssertEqual(facts.unpushed, 1)
        XCTAssertEqual(facts.uncommitted, 2)
        XCTAssertEqual(facts.files, ["a", "b", "c d"])
    }
}
