import XCTest
@testable import Tako

/// Several boxes for one project: who goes where, what a yes covers, and that each box lives by
/// its own clock while the money is counted for all of them.
@MainActor
final class ProjectBoxesTests: XCTestCase {
    nonisolated(unsafe) private var directory: URL!
    nonisolated(unsafe) private var provider: FakeBoxProvider!
    nonisolated(unsafe) private var clock: TestClock!
    /// The project's agents by box, as the app counts its sessions.
    nonisolated(unsafe) private var agents: [String: Int] = [:]
    nonisolated(unsafe) private var account: BoxAccountLimits?
    nonisolated private let project = CloudProject(root: "/Users/me/Code/web", name: "web")

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("project-boxes-\(UUID().uuidString)")
        provider = FakeBoxProvider()
        clock = TestClock()
        agents = [:]
        account = nil
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func manager(dollars: Double = 1) -> BoxManager {
        let clock = clock!
        return BoxManager(provider: provider, directory: directory, now: { clock.now }, pause: { _ in },
                          limits: { BoxLimits(idleMinutes: 20, silentMinutes: 60, dailyDollars: dollars) },
                          publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1")
    }

    private func places(_ manager: BoxManager, isShort: @escaping @MainActor (String) -> Bool = { _ in false }) -> BoxPlaces {
        let clock = clock!
        return BoxPlaces(machines: { await manager.machines }, agents: { [unowned self] _ in self.agents }, limits: { [unowned self] in self.account },
                         isShort: isShort, now: { clock.now })
    }

    private func box(_ number: Int) -> CloudProject { CloudProject(root: project.root, name: project.name, box: number) }

    /// Places one agent and lets it arrive.
    private func start(_ places: BoxPlaces, atMost: Int) async -> BoxPlaces.Answer {
        let answer = await places.place(project, atMost: atMost)
        if case .box(let slot) = answer {
            places.arrived(on: slot.key)
            agents[slot.key, default: 0] += 1
        }
        return answer
    }

    func testTheFirstBoxKeepsTheProjectsKey() {
        XCTAssertEqual(box(1).key, project.projectKey)
        XCTAssertEqual(box(3).key, project.projectKey + "-3")
        XCTAssertEqual(CloudProject.projectKey(of: box(3).key), project.key)
        XCTAssertEqual([box(1), box(3)].map { CloudProject.number(of: $0.key) }, [1, 3])
        XCTAssertEqual(CloudProject.number(of: "abc-x"), 1)
        XCTAssertEqual([1, 4, 5, 12, 500, .max, 0, .min].map(ProjectBoxPlacing.boxes), [1, 1, 2, 3, CloudProject.mostBoxes, CloudProject.mostBoxes, 1, 1])
    }

    func testAPlaceThatIsGivenUpIsFreeAgain() async {
        let manager = manager(), places = places(manager)
        let agent = UUID()
        for id in [nil, agent, nil, nil] { _ = await places.place(project, atMost: 1, for: id) }
        let full = await places.place(project, atMost: 1)
        XCTAssertEqual(full, .full(1))
        places.givenUp(by: agent)
        guard case .box(let slot) = await places.place(project, atMost: 1) else { return XCTFail("still full") }
        XCTAssertEqual(slot.key, box(1).key)
        // One that has arrived is an agent of that box, not a place.
        for _ in 0..<4 { places.arrived(on: box(1).key) }
        agents[box(1).key] = 4
        places.givenUp(by: agent)
        let after = await places.place(project, atMost: 1)
        XCTAssertEqual(after, .full(1))
    }

    /// A move whose yes had run out gave up its place, was told no, and gave it up once more: the
    /// second time it was somebody else's, and a fifth agent came onto a full box.
    func testAPlaceGivenUpTwiceIsNobodyElses() async {
        let manager = manager(), places = places(manager), moving = UUID(), others = [UUID(), UUID(), UUID()]
        for id in others + [moving] { _ = await places.place(project, atMost: 1, for: id) }
        places.givenUp(by: moving)
        places.givenUp(by: moving)
        guard case .box = await places.place(project, atMost: 1) else { return XCTFail("its own place is free") }
        let full = await places.place(project, atMost: 1)
        XCTAssertEqual(full, .full(1), "and only that one")
        // Its place ran out long ago, and others came since.
        clock.advance(minutes: BoxPlaces.claimLasts / 60)
        for id in [UUID(), UUID(), UUID(), UUID()] { _ = await places.place(project, atMost: 1, for: id) }
        places.givenUp(by: others[0])
        let still = await places.place(project, atMost: 1)
        XCTAssertEqual(still, .full(1))
    }

    func testAnAgentHasOnePlaceAndArrivesOnItsOwn() async {
        let manager = manager(), places = places(manager), first = UUID(), second = UUID()
        for _ in 0..<3 { _ = await places.place(project, atMost: 1, for: first) }
        _ = await places.place(project, atMost: 1, for: second)
        places.arrived(on: box(1).key, agent: second)
        agents[box(1).key] = 1
        places.givenUp(by: second)
        places.givenUp(by: first)
        for _ in 0..<3 {
            guard case .box = await places.place(project, atMost: 1) else { return XCTFail("only the second is there") }
        }
        let full = await places.place(project, atMost: 1)
        XCTAssertEqual(full, .full(1))
    }

    func testTwelveAgentsSpreadOverThreeBoxesFromOneYesAndTheNextBoxAsks() async throws {
        let manager = manager(), places = places(manager)
        // All at once, as a swarm does it: none has arrived when the next is placed.
        let answers = await withTaskGroup(of: BoxPlaces.Answer.self) { group in
            for _ in 0..<12 { group.addTask { [project] in await places.place(project, atMost: 3) } }
            return await group.reduce(into: [BoxPlaces.Answer]()) { $0.append($1) }
        }
        var counts: [String: Int] = [:]
        for case .box(let slot) in answers { counts[slot.key, default: 0] += 1 }
        XCTAssertEqual(counts, [box(1).key: 4, box(2).key: 4, box(3).key: 4])
        XCTAssertEqual(provider.calls, [], "placing asks nothing of boat and starts nothing")

        for (key, count) in counts {
            for _ in 0..<count { places.arrived(on: key) }
            agents[key] = count
        }
        for number in 1...3 { _ = try await manager.ensureRunning(box(number), .start) }
        XCTAssertEqual(provider.created, 3)
        XCTAssertEqual(provider.requests.map(\.name), ["tako-web", "tako-web-2", "tako-web-3"])
        XCTAssertEqual(provider.requests.map { $0.labels[BoxManager.labelKey] }, [1, 2, 3].map { box($0).key })

        let next = await places.place(project, atMost: 3)
        XCTAssertEqual(next, .full(3), "a fourth box takes another yes")
        let agreed = await places.place(project, atMost: 4)
        XCTAssertEqual(agreed, .box(BoxSlot(key: box(4).key, isRunning: false)))
        XCTAssertTrue(ProjectBoxPlacing.refusal(full: 3, atMost: 3).contains("3 boxes are full"))
    }

    func testRetryPrefersTheSignedInBoxWhenItStillHasRoom() async throws {
        let manager = manager(), places = places(manager)
        _ = try await manager.ensureRunning(box(1), .start)
        _ = try await manager.ensureRunning(box(2), .start)
        let id = UUID()
        let chosen = await places.place(project, atMost: 2, for: id, preferred: box(2).key)
        XCTAssertEqual(chosen, .box(BoxSlot(key: box(2).key, isRunning: true)))
        agents[box(2).key] = 4
        let other = await places.place(project, atMost: 2, for: id, preferred: box(2).key)
        XCTAssertEqual(other, .box(BoxSlot(key: box(1).key, isRunning: true)))
    }

    func testARunningBoxWithRoomComesBeforeAnotherOne() async throws {
        let manager = manager(), places = places(manager)
        _ = try await manager.ensureRunning(box(2), .start)
        let first = await start(places, atMost: 1)
        XCTAssertEqual(first, .box(BoxSlot(key: box(2).key, isRunning: true)), "the first box is stopped, and would cost more")
        agents[box(2).key] = 4
        let full = await places.place(project, atMost: 1)
        XCTAssertEqual(full, .full(1))
        agents[box(2).key] = 3
        let again = await places.place(project, atMost: 1)
        XCTAssertEqual(again, .box(BoxSlot(key: box(2).key, isRunning: true)), "an agent was closed")
    }

    func testWithoutTheUserOnlyRunningBoxesAreUsed() async throws {
        let manager = manager(), places = places(manager)
        let none = await places.place(project, atMost: 0)
        XCTAssertEqual(none, .full(0))
        _ = try await manager.ensureRunning(project, .start)
        for _ in 0..<4 {
            let answer = await start(places, atMost: 0)
            XCTAssertEqual(answer, .box(BoxSlot(key: project.key, isRunning: true)))
        }
        let full = await places.place(project, atMost: 0)
        XCTAssertEqual(full, .full(1))
        let shared = await places.crowd(project)
        XCTAssertEqual(shared, BoxSlot(key: project.key, isRunning: true))
        XCTAssertEqual(provider.created, 1)
    }

    func testABiggerBoxTakesMoreAndOneShortOfMemoryNone() async throws {
        XCTAssertEqual([0.5, 1, 2, 5.556].map { BoxMachine(multiplier: $0).room }, [2, 4, 8, 16])
        let manager = manager()
        _ = try await manager.ensureRunning(project, .start)
        let short = places(manager) { $0 == "bx_newa2345" }
        let answer = await short.place(project, atMost: 1)
        XCTAssertEqual(answer, .full(1), "its agents already use what it has")
    }

    func testBoatHasNotCountedABoxThatWasOnlyJustAskedFor() async throws {
        let manager = manager(), places = places(manager)
        // Two boxes run by Tako's own count; boat still says there is none.
        for number in 1...2 { _ = try await manager.ensureRunning(box(number), .start) }
        account = BoxAccountLimits(mostBoxes: 2, activeBoxes: 0)
        let refusal = await places.refusal()
        XCTAssertTrue(refusal?.contains("runs 2 boxes at once, and 2 are in use") == true, refusal ?? "a third box was offered")
        // Counted by both, they aren't counted twice.
        account = BoxAccountLimits(mostBoxes: 3, activeBoxes: 2)
        let none = await places.refusal()
        XCTAssertNil(none)
        // Boxes started elsewhere take room too.
        account = BoxAccountLimits(mostBoxes: 5, activeBoxes: 5)
        let elsewhere = await places.refusal()
        XCTAssertNotNil(elsewhere)
    }

    func testBoatsOwnLimitIsSaidInWords() async throws {
        let manager = manager(), places = places(manager)
        account = BoxAccountLimits(mostBoxes: 2, activeBoxes: 1)
        for _ in 0..<4 { _ = await start(places, atMost: 5) }
        _ = try await manager.ensureRunning(project, .start)
        let second = await start(places, atMost: 5)
        XCTAssertEqual(second, .box(BoxSlot(key: box(2).key, isRunning: false)))
        agents[box(2).key] = 4
        let third = await places.place(project, atMost: 5)
        XCTAssertEqual(third, .unavailable("your boat plan runs 2 boxes at once, and 2 are in use. Stop one, or change the plan at boat"),
                       "the second one counts though it hasn't started yet")
        let refusal = await places.refusal()
        XCTAssertEqual(refusal, "your boat plan runs 2 boxes at once, and 2 are in use. Stop one, or change the plan at boat", "known before the user is asked")
        account = BoxAccountLimits(mostBoxes: 100, activeBoxes: 1)
        let none = await places.refusal()
        XCTAssertNil(none)
    }

    func testAPlaceNobodyTookIsFreeAgain() async {
        let places = places(manager())
        for _ in 0..<4 { _ = await places.place(project, atMost: 1) }
        let full = await places.place(project, atMost: 1)
        XCTAssertEqual(full, .full(1))
        clock.advance(minutes: 11)
        let free = await places.place(project, atMost: 1)
        XCTAssertEqual(free, .box(BoxSlot(key: project.key, isRunning: false)))
    }

    func testAYesHoldsForTheProjectAndTheDay() {
        let places = places(manager()), other = CloudProject(root: "/Users/me/Code/api", name: "api")
        XCTAssertEqual(places.allowance(project), 1)
        places.allow(3, project)
        places.allow(2, project)
        XCTAssertEqual([places.allowance(project), places.allowance(other)], [3, 1])
        // An agent that found two boxes full before that yes doesn't ask again; one that finds three does.
        XCTAssertEqual([places.isAllowed(more: 2, project), places.isAllowed(more: 3, project), places.isAllowed(more: 1, other)], [true, false, false])
        clock.advance(minutes: 24 * 60)
        XCTAssertEqual(places.allowance(project), 1)
    }

    func testFilesFromWhenAProjectHadOneBoxStillHold() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = project.projectKey, at = clock.now.timeIntervalSinceReferenceDate
        try Data(#"{"\#(key)":{"boxID":"bx_abcd2345","bootstrapVersion":1}}"#.utf8).write(to: directory.appendingPathComponent(CloudFile.boxes))
        try Data(#"{"runs":[{"box":"bx_abcd2345","project":"\#(key)","start":\#(at - 60),"deadline":\#(at + 1140),"multiplier":1}],"creating":{}}"#.utf8)
            .write(to: directory.appendingPathComponent(CloudFile.usage))
        provider.boxes["bx_abcd2345"] = BoxInfo(id: "bx_abcd2345", name: "tako-web", state: .ready, ip: "2001:db8::7", sshEndpoint: nil,
                                                labels: [BoxManager.labelKey: key, BoxManager.macKey: "mac1"])
        let manager = manager()
        let running = await manager.running
        XCTAssertEqual(running, [project.key])
        let endpoint = try await manager.ensureRunning(project, .attach)
        XCTAssertEqual(endpoint.boxID, "bx_abcd2345")
        XCTAssertEqual(provider.created, 0)
        // Its second box is another one, not the one there was.
        _ = try await manager.ensureRunning(box(2), .start)
        XCTAssertEqual(provider.created, 1)
        let ledger = await manager.ledger
        XCTAssertEqual(Set(ledger.runs.map(\.project)), [key], "what they cost is counted for the project")
    }

    func testTodaysLimitHoldsForAllBoxesTogether() async throws {
        // 45 minutes of one box: two get their 20 minutes, the third what is left, which is too little to start.
        let manager = manager(dollars: 0.027 * 42 / 45)
        _ = try await manager.ensureRunning(box(1), .start)
        _ = try await manager.ensureRunning(box(2), .start)
        do {
            _ = try await manager.ensureRunning(box(3), .start)
            XCTFail("started past today's limit")
        } catch BoxError.dailyLimit { }
        XCTAssertEqual(provider.created, 2)
    }

    func testWhatAYesAllowsIsSpentByAllBoxesTogether() async throws {
        let clock = clock!, cap = SpendCap(dollars: 0.018, since: clock.now), key = project.projectKey
        let manager = BoxManager(provider: provider, directory: directory, now: { clock.now }, pause: { _ in },
                                 limits: { BoxLimits(dailyDollars: 1, caps: [key: cap]) }, publicKey: { "ssh-ed25519 AAAApub me@mac" }, macID: "mac1")
        for number in 1...2 { _ = try await manager.ensureRunning(box(number), .start) }
        var stopped: [String: BoxStop] = [:]
        for _ in 0..<40 {
            clock.advance(minutes: 1)
            let busy = BoxActivity(working: true, lastSign: clock.now)
            stopped.merge(await manager.heartbeat([box(1).key: busy, box(2).key: busy]).stopped) { first, _ in first }
        }
        XCTAssertEqual(stopped, [box(1).key: .swarmLimit(dollars: 0.018), box(2).key: .swarmLimit(dollars: 0.018)])
        let spent = await manager.ledger.spent(project: key, since: cap.since, now: clock.now)
        XCTAssertTrue(spent <= 0.018 && spent > 0.015, "\(spent)")
    }

    func testEachBoxStopsByItsOwnClock() async throws {
        let manager = manager()
        for number in 1...2 { _ = try await manager.ensureRunning(box(number), .start) }
        var stopped: [String: BoxStop] = [:]
        for _ in 0..<21 {
            clock.advance(minutes: 1)
            let report = await manager.heartbeat([box(1).key: BoxActivity(working: true, lastSign: clock.now), box(2).key: BoxActivity()])
            stopped.merge(report.stopped) { first, _ in first }
        }
        XCTAssertEqual(stopped, [box(2).key: .idle(minutes: 20)])
        let running = await manager.running
        XCTAssertEqual(running, [box(1).key])
    }

    /// The Boxes list: a line for each box, with its own costs, and Stop and Delete for that one.
    func testTheListStopsAndDeletesOneBoxOfSeveral() async throws {
        let manager = manager(), start = clock.now
        for number in 1...2 { _ = try await manager.ensureRunning(box(number), .start) }
        clock.advance(minutes: 10)
        try await manager.stop(key: box(2).key)
        let running = await manager.running
        XCTAssertEqual(running, [box(1).key])
        clock.advance(minutes: 5)
        let records = await manager.allRecords, ledger = await manager.ledger
        let rows = BoxRow.rows(records: records, running: running, ledger: ledger, names: [box(1).key: "web"], agents: [box(1).key: ["one"]],
                               now: clock.now)
        XCTAssertEqual(rows.map(\.project), ["web", "web, box 2"])
        XCTAssertEqual(rows.map(\.agents), [["one"], []])
        XCTAssertEqual(rows.map(\.mayDelete), [false, true])
        let sum = rows.reduce(0) { $0 + $1.dollarsToday }, all = ledger.spent(project: project.projectKey, since: start, now: clock.now)
        XCTAssertTrue(rows[0].dollarsToday > rows[1].dollarsToday && abs(sum - all) < 0.0001, "\(rows.map(\.dollarsToday)) of \(all)")

        try await manager.delete(key: box(2).key, accepting: rows[1].loss)
        XCTAssertEqual(provider.calls.filter { $0.hasPrefix("delete") }, ["delete bx_newb2345"])
        let left = await manager.allRecords
        XCTAssertEqual(Array(left.keys), [box(1).key])
    }

    /// One heartbeat stops both; the first is wanted again while the second's stop is still going.
    func testALateStopReportLeavesABoxStartedAgainAlone() async throws {
        let manager = manager()
        for number in 1...2 { _ = try await manager.ensureRunning(box(number), .start) }
        clock.advance(minutes: 25)
        final class Restart: @unchecked Sendable { var task: Task<String, Error>? }
        let restart = Restart(), first = box(1), provider = provider!
        provider.whileStopping = {
            guard provider.count("stop") == 2, restart.task == nil else { return }
            restart.task = Task { try await manager.ensureRunning(first, .start).boxID }
            while provider.count("resume") == 0 { await Task.yield() }
        }
        let report = await manager.heartbeat([:])
        XCTAssertEqual(Set(report.stopped.keys), [box(1).key, box(2).key])
        let starting = await manager.stillStopped(report.stopped)
        XCTAssertEqual(Array(starting.keys), [box(2).key], "it is starting again")
        let id = try await restart.task?.value
        XCTAssertEqual(id, "bx_newa2345")
        let runs = await manager.stillStopped(report.stopped)
        XCTAssertEqual(Array(runs.keys), [box(2).key], "it runs again")
    }

    func testOneBoxLostLeavesTheOthersAlone() async throws {
        let manager = manager()
        for number in 1...3 {
            _ = try await manager.ensureRunning(box(number), .start)
            await manager.markBootstrapped(box(number), version: 1)
        }
        await manager.note(BoxWork(unpushed: 2, changed: 0, checkedAt: clock.now), project: box(2).key)
        provider.boxes["bx_newb2345"] = nil
        do {
            _ = try await manager.ensureRunning(box(2), .attach)
            XCTFail("the box is gone")
        } catch BoxError.lost(let message) {
            XCTAssertTrue(message.contains("bx_newb2345") && message.contains("2 unpushed commits"), message)
        }
        let working = Dictionary(uniqueKeysWithValues: (1...3).map { (box($0).key, BoxActivity(working: true, lastSign: clock.now)) })
        let report = await manager.heartbeat(working)
        XCTAssertEqual(report.stopped, [box(2).key: .itself])
        let running = await manager.running
        XCTAssertEqual(running, [box(1).key, box(3).key])
        let others = [try await manager.ensureRunning(box(1), .attach).boxID, try await manager.ensureRunning(box(3), .attach).boxID]
        XCTAssertEqual(others, ["bx_newa2345", "bx_newc2345"])
        _ = try await manager.ensureRunning(box(2), .replace)
        XCTAssertEqual(provider.requests.last?.name, "tako-web-2", "a new one takes its place")
    }

    /// The base box is made only where the question named it with its cost, and only a start of the
    /// user's own asks that.
    func testTheQuestionNamesTheBaseBoxOnlyWhenTheUserStartsAndItIsDue() async throws {
        let boxes = manager()
        _ = try await boxes.ensureRunning(project, .start)
        let directory = directory!, project = project, now = clock.now
        func offer(_ isTheirs: Bool) -> BoxOffer {
            BoxOffer.read(project, running: 1, isTheirs: isTheirs, directory: directory, limits: BoxLimits(dailyDollars: 1), now: now)
        }
        XCTAssertTrue(offer(true).preparesBase)
        XCTAssertTrue(offer(true).message.contains("about $0.001"), offer(true).message)
        XCTAssertFalse(offer(false).preparesBase)
        XCTAssertFalse(offer(false).message.contains("base box"))
        provider.onRun = { script, _, _ in BoxCommandResult(exitCode: 0, stdout: script == GoldenBox.check ? "checked\n" : "", stderr: "", timedOut: false) }
        await boxes.prepareBase()
        XCTAssertFalse(offer(true).preparesBase, "there is one now")
    }
}

/// The same in the app's own parts: sessions, plans and what an agent on a box may see.
@MainActor
final class ProjectBoxSessionTests: XCTestCase {
    nonisolated private let web = CloudProject(root: "/workspace/web", name: "web")
    nonisolated(unsafe) private var registered: [UUID] = []

    override func tearDown() {
        registered.forEach(CloudRegistry.remove)
        registered = []
        super.tearDown()
    }

    private func agent(_ label: String, box: Int?, of project: CloudProject? = nil) -> TerminalSession {
        let project = project ?? web
        var spec = LaunchSpec(label: label, kind: .claude, cwd: project.root)
        spec.cloud = true
        spec.cloudBox = box.map { CloudProject.key(project.projectKey, box: $0) }
        let session = TerminalSession(spec: spec, resume: false)
        CloudRegistry.add(session.id, project: CloudProject.projectKey(of: spec.cloudBox ?? project.key))
        registered.append(session.id)
        session.apply(.processStarted, source: "test", force: .idle)
        return session
    }

    func testAgentsOnDifferentBoxesSeeEachOtherAndNoOtherProject() {
        let old = agent("old", box: nil), two = agent("two", box: 2), three = agent("three", box: 3)
        let api = agent("api", box: 2, of: CloudProject(root: "/workspace/api", name: "api"))
        let store = SessionStore(previewSessions: [old, two, three, api], previewLayout: .grid)
        XCTAssertEqual(BridgeScope(store: store, caller: two).visible.map(\.label), ["old", "two", "three"])
        XCTAssertEqual(BridgeScope(store: store, caller: api).visible.map(\.label), ["api"])
        var request = ControlRequest(cmd: .send)
        request.text = "hi"
        request.target = "three"
        guard case .success(let sent) = BridgeScope(store: store, caller: old).scoped(request) else { return XCTFail("can't write across boxes") }
        XCTAssertEqual(sent.target, three.id.uuidString)
        XCTAssertEqual(store.agentsByBox(of: web.projectKey), [web.key: 1, web.key + "-2": 1, web.key + "-3": 1])
    }

    func testAnAgentComesBackToItsBoxAndOldPlansToTheFirst() throws {
        var spec = LaunchSpec(label: "two", kind: .codex, cwd: web.root)
        spec.cloudBox = web.projectKey + "-2"
        let saved = try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(spec))
        XCTAssertEqual(saved.cloudBox, spec.cloudBox)
        var plan = CloudSessionPlan(sessionID: spec.id.uuidString, tmuxSession: "tako-1", projectRoot: web.root, projectName: web.name,
                                    repoURL: "https://github.com/o/web.git", remoteDir: "", command: "codex")
        XCTAssertEqual(plan.project.key, web.projectKey)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plan), as: UTF8.self).contains("box"), "as plans were before")
        plan.box = 2
        let again = try JSONDecoder().decode(CloudSessionPlan.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(again.project.key, spec.cloudBox)
        XCTAssertEqual(again.project.projectKey, web.projectKey)
    }
}
