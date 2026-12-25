import AppKit
import Darwin
import Foundation

/// Runs cloud panes: answers each pane's attach request (box up, bootstrap with the bridge's
/// files, tmux session ready), holds one bridge link per box (ControlLink), keeps boxes alive
/// while their agents work, stops idle ones and tells their panes. Files under `cloud/` are the
/// whole protocol with the pane's attach loop, so a pane keeps working across Tako restarts.
///
/// A cloud agent's state comes from its hooks only (through the bridge); whether it still runs
/// and does anything comes from a light poll over the link (`BoxSnapshot`). Working is what keeps
/// a box up, and it takes more than saying so: see `AgentPulse`. The box's TTL stays at the idle
/// minutes and is extended while agents work, and when the Mac goes to sleep with an agent
/// working it is raised to the ceiling (2 h) so the agent can finish. `BoxManager` holds the limits.
@MainActor
final class CloudSessions {
    /// Made when the first cloud agent is launched.
    static let shared: CloudSessions = {
        let sessions = CloudSessions(provider: makeProvider())
        active = sessions
        return sessions
    }()
    /// `shared` once a cloud agent has been launched, else nil: what the rest of the app asks, so
    /// with cloud off none of this exists (no files, timers, Keychain or network).
    private(set) static var active: CloudSessions?
    /// Tako is bringing back the sessions of the last run: nobody asked for a box to start.
    static var restoring = false
    /// Agents about to be launched for someone other than the user, who hasn't agreed to a paid
    /// box: they join a running one, or wait in their pane for Return.
    private static var joining: Set<UUID> = []
    static func startsNoBox(_ id: UUID) { joining.insert(id) }
    static func isJoining(_ id: UUID) -> Bool { joining.contains(id) }
    /// Agents the user is starting from Tako's own window, so there is somebody to ask, and their
    /// uncommitted work is meant to go along.
    private static var byUser: Set<UUID> = []
    static func startedByUser(_ id: UUID) { byUser.insert(id) }
    static func isStartedByUser(_ id: UUID) -> Bool { byUser.contains(id) }
    /// Agents whose question named the base box and its cost (`GoldenBox.offer`), and got a yes.
    private static var mayPrepareBase: Set<UUID> = []
    static func allowBase(_ id: UUID) { mayPrepareBase.insert(id) }
    /// Agents whose next launch ends the one on the box first: another account or sign-in counts
    /// only from a fresh start. Each value names one such request.
    private static var replacing: [UUID: String] = [:]
    static func replaceAgent(_ id: UUID, byUser: Bool = true) {
        replacing[id] = UUID().uuidString
        if byUser { startedByUser(id) } else { startsNoBox(id) }
    }
    /// Replaced before first use by drivers that run the coordinator outside the app.
    nonisolated(unsafe) static var makeProvider: () -> BoxProvider = { BoatProvider() }

    nonisolated static var directory: URL { ControlPaths.supportDirectory.appendingPathComponent("cloud") }
    private var sessionsDir: URL { Self.directory.appendingPathComponent("sessions") }
    private var requestsDir: URL { Self.directory.appendingPathComponent("requests") }
    private var sshDir: URL { Self.directory.appendingPathComponent("ssh") }
    var scriptPath: String { Self.directory.appendingPathComponent("tako-cloud-attach").path }

    let provider: BoxProvider
    let boxes: BoxManager
    let signIns = CloudSignIns.shared
    let carry: CloudCarry
    private let github = GitHubConsent()
    /// By clone address, for one that has been asked for: nil until GitHub answers, or when it doesn't.
    private var projectSizes: [String: Int?] = [:]
    /// Session ids launched on Cloud this run, so local sessions never touch the file checks.
    private(set) var cloudIDs: Set<UUID> = []
    private var watcher: DispatchSourceFileSystemObject?
    private var sweepTimer: Timer?
    private var handling: Set<String> = []
    private var lastTick = Date.distantPast
    private var tickInFlight = false
    private var plans: [UUID: CloudSessionPlan] = [:]
    /// Box id per box key (`CloudProject.key`), from the last attach.
    private var boxIDs: [String: String] = [:]
    private var links: [String: ControlLink] = [:]
    private let routes = BoxRoutes()
    /// The agents' dev servers: what listens, and what was opened on this Mac.
    private(set) lazy var ports = CloudPorts(isReserved: CloudSessions.isPortReserved) { [weak self] box, action, forward in
        await self?.links[box]?.forward(action, forward) ?? false
    }
    /// Live tmux sessions per box, from the last poll.
    private var panes: [String: (sessions: Set<String>, at: Date)] = [:]
    private var pulses: [UUID: AgentPulse] = [:]
    /// Polls per box: every 20th (5 min) also counts the work only the box has.
    private var polls: [String: Int] = [:]
    /// Panes being set up, by project: a long clone is not an idle box.
    private var preparing: [String: Int] = [:]
    /// A local SSH sign-in pane can be the only user of a box after a move was declined.
    private var moveLogins: [UUID: (key: String, until: Date)] = [:]
    /// Starts under way, by agent: until they are over, one may still appear on its box.
    private var starting: [UUID: Int] = [:]
    /// Those among them whose user is there to be asked.
    private var attended: Set<UUID> = []
    private var limitReached = LimitReached.Said()
    private static var lookedForLeftovers = false
    private let gate = SetupGate()
    /// Starts under way, by session id: what their panes are told.
    private var feeds: [String: PaneFeed] = [:]
    /// Starts that began at the click and that no pane has asked for yet.
    private var early: [UUID: EarlyStart] = [:]
    /// Starts that are over but for the agent's first word, to be timed.
    private var finishing: [UUID: (clock: StartClock, kind: StartKind, ready: Date)] = [:]
    /// Boxes last seen short of memory.
    private(set) var short: Set<String> = []
    /// Tests that only look at the launch line start nothing.
    private let startsEarly = !TestHost.isActive
    /// The sessions behind the panes, as of the last tick.
    private var known: [UUID: Weak] = [:]
    /// Notes for a card that the first tick hasn't seen yet.
    private var unrecorded: [UUID: [String]] = [:]
    private struct Weak { weak var session: TerminalSession? }
    /// Sessions whose tmux session a poll has seen: only these can be found gone.
    private var seenOnBox: Set<UUID> = []
    private var pollTimer: Timer?
    private var observingSleep = false
    /// Links an earlier Tako left running (it crashed) are ended before the first new one.
    private lazy var leftoversEnded = Task.detached { ControlLink.leftoverSockets().forEach(ControlLink.endMaster) }
    /// Projects with an agent at work, as of the last process poll.
    private(set) var workingProjects: Set<String> = []

    init(provider: BoxProvider) {
        self.provider = provider
        // Dollars allowed before a restart still hold, from the first box on.
        _ = SwarmBook.shared
        self.boxes = BoxManager(provider: provider, directory: Self.directory, isWanted: { id in
            await MainActor.run { CloudSessions.active.map { $0.cloudIDs.contains(id) || $0.moves.isAsking(id) } ?? true }
        }, mayPay: { project, offer in
            await CloudSessions.active?.mayPay(project, offer)
        }, tell: { key, progress in
            Task { @MainActor in CloudSessions.active?.tellAll(key, progress) }
        }, beforeStop: { await CloudSignIns.shared.beforeStop($0) }, search: { await BoxSnapshot.searched($0, by: provider) })
        signIns.send = { box, script, env in
            let clearing = script == BoxSignIn.clearScript
            do {
                let result = try await provider.run(box, command: script, env: env, stdin: nil, timeoutSeconds: clearing ? 10 : 60)
                return result.succeeded && (!clearing || BoxBootstrap.said("tako-credentials-cleared", in: result.stdout))
            } catch {
                if clearing { return false }
                // A box that is gone has no sign-in to take off, and no agent to renew one for.
                return (error as? BoxError)?.isNotFound == true
            }
        }
        self.carry = CloudCarry(provider: provider, directory: Self.directory)
        carry.boxIsUp = { [boxes] in await boxes.isUp($0) != false }
    }

    // MARK: - Launch

    /// The line typed into a cloud agent's pane. Always one that runs nothing on this Mac: when
    /// the launch can't be planned, the line shows why and waits.
    func launchLine(for spec: LaunchSpec, resume: Bool, task: String?) -> String {
        forgetAttach(spec.id)
        // For this launch only: the next one may be the user's.
        let mayStart = Self.joining.remove(spec.id) == nil && !Self.restoring
        let byUser = Self.byUser.remove(spec.id) != nil && mayStart
        var plan: CloudSessionPlan
        switch CloudTransport.plan(for: spec, resume: resume, task: task) {
        case .success(let made): plan = made
        case .failure(let error): return refuse(spec, "\(error)")
        }
        plan.byUser = byUser
        // One that never got to its box is still owed.
        plan.replace = Self.replacing.removeValue(forKey: spec.id) ?? self.plan(spec.id)?.replace
        do {
            try install()
            let data = try JSONEncoder().encode(plan)
            try data.write(to: sessionsDir.appendingPathComponent("\(plan.sessionID).json"), options: .atomic)
        } catch {
            return refuse(spec, "couldn't write the session plan: \(error.localizedDescription)")
        }
        cloudIDs.insert(spec.id)
        CloudRegistry.add(spec.id, project: plan.project.projectKey)
        BoxNames.note(plan.project)
        plans[spec.id] = plan
        pulses[spec.id] = nil
        startWatching()
        startEarly(plan, spec.id, mayStart ? .start : .attach)
        return CloudTransport.launchLine(scriptPath: scriptPath, sessionID: plan.sessionID, mayStart: mayStart)
    }

    /// Begins what the line about to be typed will ask for: the shell it is typed into takes
    /// seconds to come up, and the user has asked already.
    private func startEarly(_ plan: CloudSessionPlan, _ id: UUID, _ ask: BoxManager.Ask) {
        early.removeValue(forKey: id)?.task.cancel()
        guard startsEarly else { return }
        let feed = PaneFeed(sessionID: plan.sessionID, project: plan.project.key, directory: sessionsDir)
        feeds[plan.sessionID] = feed
        let task = Task { try await prepare(sessionID: plan.sessionID, ask, fresh: false, feed: feed) }
        early[id] = EarlyStart(ask: ask, begun: Date(), feed: feed, task: task)
    }

    private func refuse(_ spec: LaunchSpec, _ reason: String) -> String {
        cloudIDs.remove(spec.id)
        CloudRegistry.remove(spec.id)
        return CloudTransport.failureLine(reason)
    }

    /// Files of this pane's last attach loop, which must not speak for the one about to start.
    private func forgetAttach(_ id: UUID) {
        for suffix in [".pid", ".attached"] {
            try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(id.uuidString + suffix))
        }
    }

    private func install() throws {
        let fm = FileManager.default
        try CloudSettings.makePrivateFolder(Self.directory)
        for dir in [sessionsDir, requestsDir, sshDir] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try CloudTransport.attachScript.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
    }

    /// The box an agent runs on, once Tako has connected to it.
    /// Nil also once that box stopped, until it runs again.
    func boxID(of id: UUID) -> String? { plan(id).flatMap { boxIDs[$0.project.key] }.flatMap { links[$0] == nil ? nil : $0 } }

    // MARK: - Attach requests

    private func startWatching() {
        guard watcher == nil else { return }
        let fd = open(requestsDir.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.sweepRequests() } }
            source.setCancelHandler { close(fd) }
            source.resume()
            watcher = source
        }
        // Also on a timer: a rename into the folder can coalesce with the one before it.
        sweepTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweepRequests() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollPanes() }
        }
        observeSleep()
        sweepRequests()
    }

    private func sweepRequests() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: requestsDir.path)) ?? []
        for name in names where !name.hasSuffix(".tmp") && UUID(uuidString: name) != nil {
            let url = requestsDir.appendingPathComponent(name)
            guard let line = try? String(contentsOf: url, encoding: .utf8) else { continue }
            try? FileManager.default.removeItem(at: url)
            let request = Self.attachRequest(line)
            let nonce = request.nonce
            guard nonce.range(of: "^[0-9]+-[0-9]+$", options: .regularExpression) != nil else { continue }
            handle(sessionID: name, nonce: nonce, request.ask)
        }
    }

    /// "<nonce> <use ssh> <attach|start|replace>": only an explicit "start" may start a stopped
    /// box, and only "replace" a new one in place of one that is gone.
    nonisolated static func attachRequest(_ line: String) -> (nonce: String, ask: BoxManager.Ask) {
        let fields = line.split(whereSeparator: \.isWhitespace)
        let asks: [Substring: BoxManager.Ask] = ["start": .start, "replace": .replace]
        return (fields.first.map(String.init) ?? "", fields.count == 3 ? asks[fields[2]] ?? .attach : .attach)
    }

    private func handle(sessionID: String, nonce: String, _ ask: BoxManager.Ask) {
        guard !handling.contains(sessionID + nonce) else { return }
        handling.insert(sessionID + nonce)
        let sessionsDir = sessionsDir
        Task { [weak self] in
            guard let self else { return }
            let answer: (name: String, text: String)
            do {
                let ready = try await self.ready(sessionID: sessionID, nonce: nonce, ask)
                answer = ("\(sessionID).ready.\(nonce)", ready)
            } catch is StartAbandoned {
                self.handling.remove(sessionID + nonce)
                return
            } catch BoxError.lost(let message) {
                answer = ("\(sessionID).lost.\(nonce)", BoxText.printable(message))
                self.couldNotStart(sessionID, answer.text)
            } catch {
                answer = ("\(sessionID).error.\(nonce)", BoxText.printable("Cloud: \(error)"))
                self.couldNotStart(sessionID, answer.text)
                NSLog("Tako cloud: attach for \(sessionID) failed: \(error)")
            }
            try? answer.text.write(to: sessionsDir.appendingPathComponent(answer.name), atomically: true, encoding: .utf8)
            self.handling.remove(sessionID + nonce)
        }
    }

    /// An agent that never came up owes its task to whoever gave it one: they hear it now instead
    /// of waiting. Its pane shows the same and offers another try.
    private func couldNotStart(_ sessionID: String, _ reason: String) {
        guard let session = TerminalSessionFactory.store?.session(forEnvironmentID: sessionID),
              !session.turnLog.owed.isEmpty else { return }
        endTurn(session, reason)
    }

    /// The answer to a pane's request: the start that began at the click, if this is what it was
    /// for, or one of its own.
    private func ready(sessionID: String, nonce: String, _ ask: BoxManager.Ask) async throws -> String {
        if let begun = UUID(uuidString: sessionID).flatMap({ early.removeValue(forKey: $0) }), begun.answers(ask, nonce: nonce) {
            begun.feed.open(nonce)
            return try await begun.task.value
        }
        guard let project = UUID(uuidString: sessionID).flatMap(plan)?.project.key else { throw BoxError.command("no session plan for \(sessionID)") }
        let feed = PaneFeed(sessionID: sessionID, project: project, directory: sessionsDir, nonce: nonce)
        feeds[sessionID] = feed
        // A second request of the same pane means the first one's answer was no good.
        return try await prepare(sessionID: sessionID, ask, fresh: !nonce.hasSuffix("-1"), feed: feed)
    }

    /// One agent's start (`BoxStart`), then the ready file.
    private func prepare(sessionID: String, _ ask: BoxManager.Ask, fresh: Bool, feed: PaneFeed) async throws -> String {
        let planURL = sessionsDir.appendingPathComponent("\(sessionID).json")
        guard let data = try? Data(contentsOf: planURL), var plan = try? JSONDecoder().decode(CloudSessionPlan.self, from: data),
              let id = UUID(uuidString: sessionID) else {
            throw BoxError.command("no session plan for \(sessionID)")
        }
        plan = plan.again(for: known[id]?.session?.spec)
        let project = plan.project
        let parcels = Parcels()
        var isOver = false
        starting[id, default: 0] += 1
        defer {
            starting[id] = starting[id].flatMap { $0 > 1 ? $0 - 1 : nil }
            if starting[id] == nil { self.attended.remove(id) }
            // Closed meanwhile: an agent that has started, or may yet, is nobody's.
            if !cloudIDs.contains(id) { endOnBox(plan, mayStillStart: parcels.isSetUpSent && !isOver) }
            if feeds[sessionID] === feed { feeds[sessionID] = nil }
        }
        try await settleGitHub(plan, again: fresh, ask, feed)
        let signingIn = await startSignIn(plan, again: fresh, ask, feed)
        // The question may have been open for a while.
        guard cloudIDs.contains(id) else { throw StartAbandoned() }
        let starts = plan.firstStart != false
        let attended = isAttended(plan, again: fresh, ask)
        if attended { self.attended.insert(id) }
        let localState = starts && !attended ? noteLocalState(plan, feed) : nil
        let say: CloudCarry.Note = { [weak self] in self?.note($0, feed) }
        // Said once the box is up, when the start waits for it; before that the box is the news.
        let doing: CloudCarry.Note = {
            parcels.doing = $0
            if parcels.isBoxUp { feed.showBeside(BoxText.printable($0), asks: $0 == CloudCarry.waitsForAnswer) }
        }
        let gathering = Task { [carry, plan] in
            let load = await carry.gather(plan, attended: attended, note: say, doing: doing)
            parcels.doing = nil
            return load
        }
        var isCarried = false
        defer { if !isCarried { Task { [carry, plan] in _ = await gathering.value; carry.finish(plan, sent: nil, output: nil, note: say) } } }
        let clock = StartClock()
        var request = self.request(plan, ask, fresh: fresh, feed: feed, clock: clock, signingIn: signingIn)
        request.isWanted = { [weak self] in await self?.cloudIDs.contains(id) ?? false }
        request.busy = { [weak self] in await self?.setPreparing(project.key, $0) }
        request.carry = { [weak self, carry, plan] box in
            await self?.boxIsUp(parcels, feed)
            let load = await gathering.value
            guard await self?.cloudIDs.contains(id) == true else { return [:] }
            let sent = await carry.send(load, plan: plan, to: box.id, note: say, doing: doing)
            await MainActor.run {
                parcels.sent = sent
                feed.showBeside(nil)
            }
            if sent.sessionEnvFailed { return ["TAKO_ENV_FAILED": "1"] }
            return BoxCarry.environment(sent.parcels)
        }
        request.boxWaits = { Task { @MainActor in feed.boxWaits() } }
        request.lastCheck = { [signIns, account = account(plan)] signIn, box in
            await MainActor.run {
                let checked = signIns.lastCheck(signIn, account: account, box: box, note: say)
                parcels.signIn = checked
                parcels.isSetUpSent = true
                return checked
            }
        }
        request.mayPrepareBase = Self.mayPrepareBase.remove(id) != nil && !isPhoneModeOn
        let started = try await BoxStart(boxes: boxes, provider: provider, gate: gate).run(request)
        isOver = true
        if let signIn = parcels.signIn, let account = account(plan) { signIns.started(id, signIn, account: account, box: started.endpoint.boxID) }
        isCarried = true
        carry.finish(plan, sent: parcels.sent, output: started.output, note: say)
        // The task was for the first start only, and the agent now runs with it, whether this
        // command started it or one whose answer was lost; a later recreate resumes instead.
        if starts || plan.firstCommand != nil || plan.replace != nil {
            plan.replace = nil
            plan.firstCommand = nil
            plan.firstStart = false
            if cloudIDs.contains(id), let data = try? JSONEncoder().encode(plan) { try? data.write(to: planURL, options: .atomic) }
        }
        await localState?.value
        // Reattaching to an agent that runs is no start.
        if BoxBootstrap.said("created", in: started.output) { finishing[id] = (clock, started.kind, Date()) }
        var forceSSH = CloudSettings.sshOnly || BoxBootstrap.said("no-mosh", in: started.output)
        // mosh needs IPv6. Looked up since the box was reached (`connect`), so this is known by now.
        if !forceSSH, await routes.find(started.endpoint) == .ipv4 {
            forceSSH = true
            note("this Mac can't reach the box over IPv6 right now, which mosh needs, so this pane uses ssh: typing will feel slower.", feed)
        }
        return CloudTransport.readyFile(endpoint: started.endpoint, session: plan.tmuxSession, configPath: configURL(started.endpoint).path,
                                        forceSSH: forceSSH)
    }

    /// What a start sent to the box, until its setup has said what arrived.
    @MainActor private final class Parcels {
        var sent: CloudCarry.Sent?
        var signIn: BoxSignIn?
        /// What this Mac is busy with for the start, until everything is read.
        var doing: String?
        var isBoxUp = false
        /// A setup script is on its way: from here on the agent may start on the box.
        var isSetUpSent = false
    }

    /// What the start waits for from here on is said: this Mac's part, if that isn't over.
    private func boxIsUp(_ parcels: Parcels, _ feed: PaneFeed) {
        parcels.isBoxUp = true
        tell(feed, .step("Connecting to the box"))
        guard let doing = parcels.doing else { return }
        feed.showBeside(BoxText.printable(doing), asks: doing == CloudCarry.waitsForAnswer)
        feed.boxWaits()
    }

    /// A box is at work from when its last question is answered until its setup is over.
    private func setPreparing(_ key: String, _ isBusy: Bool) {
        if isBusy { preparing[key, default: 0] += 1 } else { preparing[key] = preparing[key].flatMap { $0 > 1 ? $0 - 1 : nil } }
    }

    /// From the click on, also while a question is open.
    private func isStartUnderWay(on key: String) -> Bool { starting.keys.contains { plan($0)?.project.key == key } || moves.isAtWork(on: key) }

    private func request(_ plan: CloudSessionPlan, _ ask: BoxManager.Ask, fresh: Bool, feed: PaneFeed, clock: StartClock,
                         signingIn: Task<BoxSignIn?, Never>) -> BoxStart.Request {
        let id = plan.sessionID, project = plan.project
        return BoxStart.Request(
            plan: plan, ask: ask, fresh: fresh,
            // Off the main thread: the first token reads the Keychain, and `gh` is a process.
            signIns: {
                let read = Task.detached { (token: HookServer.remoteToken(for: id), secrets: Self.secrets()) }
                let account = await signingIn.value, (token, secrets) = await read.value
                return BoxStart.SignIns(token: token, secrets: secrets, account: account)
            },
            link: { [weak self] endpoint in try await self?.connect(endpoint, project: project) },
            tell: { [weak self] progress in Task { @MainActor in self?.tell(feed, progress) } },
            tellAll: { [weak self, url = plan.repoURL] progress in
                Task { @MainActor in self?.tellAll(project.key, self?.withSize(progress, of: url) ?? progress) }
            },
            clock: clock)
    }

    private func configURL(_ endpoint: BoxEndpoint) -> URL { sshDir.appendingPathComponent("\(endpoint.boxID).config") }

    private func connect(_ endpoint: BoxEndpoint, project: CloudProject) async throws {
        let config = configURL(endpoint)
        try CloudTransport.sshConfig(for: endpoint).write(to: config, atomically: true, encoding: .utf8)
        boxIDs[project.key] = endpoint.boxID
        Task { [routes] in _ = await routes.find(endpoint) }
        await leftoversEnded.value
        startLink(endpoint, configPath: config.path, project: project)
        Task { await moves.tidy(project) }
    }

    // MARK: - Telling the pane

    private func tell(_ feed: PaneFeed, _ progress: BoxProgress) {
        switch progress {
        case .step(let text): feed.show(BoxText.printable(text))
        case .note(let text): note(text, feed)
        }
    }

    /// A clone says how much there is to copy, once GitHub has told. Asked at the first word of a
    /// clone, which is said again every few seconds.
    private func withSize(_ progress: BoxProgress, of url: String) -> BoxProgress {
        guard case .step(let text) = progress, text == ProjectSize.cloneStep else { return progress }
        if projectSizes[url] == nil {
            projectSizes[url] = .some(nil)
            Task { [weak self] in
                let size = await Task.detached { ProjectSize.onGitHub(url) }.value
                self?.projectSizes[url] = .some(size)
            }
        }
        return .step(ProjectSize.cloning(projectSizes[url] ?? nil))
    }

    /// What concerns a box is said in the pane of every agent waiting for it.
    private func tellAll(_ project: String, _ progress: BoxProgress) {
        let open = feeds.values.filter { $0.project == project }
        open.forEach { tell($0, progress) }
        // An agent on its way there has no pane on the box yet, only its card.
        if case .step(let text) = progress { TerminalSessionFactory.store?.movesHear(text, on: project) }
        // A note that comes once the starts are over goes to the agents' timelines.
        guard open.isEmpty, case .note(let text) = progress else { return }
        for id in cloudIDs where plan(id)?.project.key == project {
            note(text, PaneFeed(sessionID: id.uuidString, project: project, directory: sessionsDir))
        }
    }

    private func account(_ plan: CloudSessionPlan) -> AgentAccount? {
        plan.kind.map { AccountStore.shared.given(plan.account, kind: $0) }
    }

    /// A project the box can't read is found out about before there is a box, and the user asked then.
    /// One whose box has its clone needs no look.
    private func settleGitHub(_ plan: CloudSessionPlan, again: Bool, _ ask: BoxManager.Ask, _ feed: PaneFeed) async throws {
        guard ask.mayStart, !CloudSettings.sharesGitHub, await boxes.record(for: plan.project)?.bootstrapVersion == nil else { return }
        tell(feed, .step("Checking whether a box can read this project"))
        do {
            try await settleGitHub(plan.projectName, url: plan.repoURL, agent: plan.sessionID, attended: isAttended(plan, again: again, ask)) { note($0, feed) }
        } catch {
            guard UUID(uuidString: plan.sessionID).map(cloudIDs.contains) == true else { throw StartAbandoned() }
            throw error
        }
    }

    /// For a new agent and for one that moves to a box.
    private func settleGitHub(_ name: String, url: String, agent: String, attended: Bool, note: (String) -> Void) async throws {
        let store = TerminalSessionFactory.store
        let question: GitHubConsent.Ask = { [weak self] title, text in
            let isYes = await store?.confirmedUnlessCancelled(title, text, buttons: (GitHubConsent.allow, GitHubConsent.deny)) ?? false
            return isYes && self?.isPhoneModeOn == false
        }
        try await github.settle(name, url: url, agent: agent, ask: attended && store?.confirmHandler != nil ? question : nil, note: note)
    }

    private func settleGitHub(_ project: CloudProject, mover: UUID) async throws {
        // Without an address there is no plan either, and so no move.
        guard !CloudSettings.sharesGitHub,
              let url = await Task.detached(operation: { CloudTransport.origin(of: project.root).flatMap(CloudTransport.httpsCloneURL) }).value else { return }
        try await withTaskCancellationHandler {
            try await settleGitHub(project.name, url: url, agent: mover.uuidString, attended: !isPhoneModeOn) { Self.session(mover.uuidString)?.record(.note, $0) }
        } onCancel: { Task { @MainActor [github] in github.closed(mover.uuidString) } }
    }

    /// The agent's sign-in, read beside the box's start; a question comes before it.
    private func startSignIn(_ plan: CloudSessionPlan, again: Bool, _ ask: BoxManager.Ask, _ feed: PaneFeed) async -> Task<BoxSignIn?, Never> {
        guard let account = account(plan) else { return Task { nil } }
        let store = TerminalSessionFactory.store
        let attended = isAttended(plan, again: again, ask) && store?.confirmHandler != nil
        let question: CloudSignIns.Ask = { title, text in await store?.confirmed(title, text) ?? false }
        // Only a pane's first start says how it signs in; the card and Settings do after that.
        let say: CloudSignIns.Note = { [weak self] in
            if plan.firstStart != false || plan.replace != nil { self?.note($0, feed) }
        }
        let signIn = Task<BoxSignIn?, Never> { [signIns] in
            await signIns.signIn(account, session: UUID(uuidString: plan.sessionID), ask: attended ? question : nil, note: say)
        }
        if signIns.decidesFirst(account, attended: attended) { _ = await signIn.value }
        return signIn
    }

    /// Whether the user is there to be asked: they started this agent, or pressed Return in its
    /// pane, which every start after a pane's first request is (`again`).
    private func isAttended(_ plan: CloudSessionPlan, again: Bool, _ ask: BoxManager.Ask) -> Bool {
        ask != .attach && !isPhoneModeOn && (plan.byUser == true || again)
    }

    /// The user's own click on the price of a start above boat's included ones. Nil when the box is
    /// only wanted by agents nobody started by hand, or in Phone Mode.
    private func mayPay(_ project: CloudProject, _ offer: ExtraStartOffer) async -> Bool? {
        guard !isPhoneModeOn, let store = TerminalSessionFactory.store, store.confirmHandler != nil,
              attended.contains(where: { plan($0)?.project.key == project.key }) || moves.mayAsk(on: project.key) else { return nil }
        guard await store.confirmedUnlessCancelled(offer.title(project.name), offer.question) else { return false }
        return isPhoneModeOn ? nil : true
    }

    /// Also before the first tick: a start begins with the click.
    private var isPhoneModeOn: Bool {
        TerminalSessionFactory.store?.isPhoneModeOn == true || known.values.contains { $0.session?.store?.isPhoneModeOn == true }
    }

    /// Tells the pane of a new agent the user didn't start what of this Mac's checkout the box
    /// doesn't have. For one they did, that work goes along (CloudCarry).
    private func noteLocalState(_ plan: CloudSessionPlan, _ feed: PaneFeed) -> Task<Void, Never> {
        Task { [weak self] in
            let state = await Task.detached {
                LocalState.read(LocalWork.source(root: plan.localRoot ?? plan.projectRoot, base: plan.worktreePath == nil ? nil : plan.worktreeBase))
            }.value
            let text = state.map { $0.note(base: plan.worktreeBase) }
                ?? "Tako couldn't read this Mac's git state. The box has only what is on GitHub."
            if let text { self?.note(text, feed) }
        }
    }

    /// Shown in the pane while the box starts, and kept on the agent's timeline.
    private func note(_ text: String, _ feed: PaneFeed) {
        let text = BoxText.printable(text)
        feed.note(text)
        guard let id = UUID(uuidString: feed.sessionID) else { return }
        // A start this young has not been through a tick yet, and may not be in the store.
        if let session = known[id]?.session ?? TerminalSessionFactory.store?.sessions.first(where: { $0.id == id }) {
            session.record(.note, text)
        } else {
            unrecorded[id, default: []].append(text)
        }
    }

    /// What every agent on a box gets; its own sign-in comes from CloudSignIns.
    nonisolated static func secrets(github: () -> String? = Vault.githubToken) -> [String: String] {
        var secrets: [String: String] = [:]
        if CloudSettings.sharesGitHub, let token = github() { secrets["GH_TOKEN"] = token }
        return secrets
    }

    // MARK: - Bridge link

    private func startLink(_ endpoint: BoxEndpoint, configPath: String, project: CloudProject) {
        if let link = links[endpoint.boxID], link.configPath == configPath {
            link.endpoint = endpoint
            link.start()
            return
        }
        links[endpoint.boxID]?.stop()
        let socket = ControlLink.socketPath(boxID: endpoint.boxID)
        let provider = provider
        let boxID = endpoint.boxID
        let link = ControlLink(endpoint: endpoint, configPath: configPath, socketPath: socket, freePort: {
            _ = try? await provider.run(boxID, command: ControlLink.freePortCommand, env: [:], stdin: nil, timeoutSeconds: 20)
        }, boxIsUp: { [boxes] in await boxes.isUp(project) }, routes: routes) { [weak self] in
            // Back in touch (a restart, a wake, a new network): the box's clock restarts.
            guard let self else { return }
            Task { await self.boxes.extend([project.key], ttlSeconds: nil) }
            Task { await self.moves.tidy(project) }
            self.pollPanes()
        }
        link.onDrop = { [weak self] in
            guard let self else { return }
            self.ports.dropped(box: boxID)
            TerminalSessionFactory.store?.chromeHelpers.linkDropped(self.agents(onBox: boxID))
        }
        links[endpoint.boxID] = link
        link.start()
    }

    /// The open link to the box a session runs on.
    func openLink(of id: UUID) -> (ControlLink, CloudSessionPlan)? {
        guard let plan = plan(id), let link = boxIDs[plan.project.key].flatMap({ links[$0] }), link.connected else { return nil }
        return (link, plan)
    }

    private func agents(onBox box: String) -> [UUID] {
        cloudIDs.filter { id in plan(id).flatMap { boxIDs[$0.project.key] } == box }.map { $0 }
    }

    /// Whether the agent's box can reach Tako right now.
    func isLinked(_ id: UUID) -> Bool {
        plan(id).flatMap { boxIDs[$0.project.key] }.flatMap { links[$0]?.connected } == true
    }

    private func stopLink(project key: String) {
        guard let id = boxIDs[key] else { return }
        links.removeValue(forKey: id)?.stop()
        ports.ended(box: id)
        panes[id] = nil
        polls[id] = nil
        short.remove(id)
    }

    private func pollPanes() {
        for (id, link) in links where link.connected {
            let count = polls[id, default: 0]
            polls[id] = count + 1
            let work = count % 20 == 0
            Task { [weak self] in
                guard let snapshot = await link.poll(work: work) else { return }
                // Joined a look that didn't count the work: ask again next time.
                if work, snapshot.unpushed == nil { self?.polls[id] = 0 }
                self?.note(snapshot, box: id)
            }
        }
    }

    private func note(_ snapshot: BoxSnapshot, box: String) {
        let now = Date()
        panes[box] = (Set(snapshot.panes.filter(\.value.alive).keys), now)
        Task { await boxes.noteUp(box) }
        if let memory = snapshot.memory { noteRoom(memory, box: box, agents: snapshot.panes.values.filter(\.alive).count) }
        for id in cloudIDs {
            guard let plan = plan(id), boxIDs[plan.project.key] == box, let pane = snapshot.panes[plan.tmuxSession] else { continue }
            pulses[id, default: AgentPulse()].note(pane, boxNow: snapshot.now, at: now)
        }
        notePorts(snapshot, box: box)
        guard let key = boxIDs.first(where: { $0.value == box })?.key else { return }
        if let alive = panes[box]?.sessions, let project = cloudIDs.lazy.compactMap({ self.plan($0)?.project }).first(where: { $0.key == key }) {
            let open = Set(cloudIDs.compactMap { plan($0)?.tmuxSession })
            Task { await boxes.endStragglers(alive: alive, open: open, project: project) }
        }
        guard let work = snapshot.work(at: now) else { return }
        Task { await boxes.note(work, project: key) }
    }

    /// A box too small for its agents: on their cards with the numbers while it lasts, and once in
    /// words with what the user can do about it.
    private func noteRoom(_ memory: BoxMemory, box: String, agents: Int) {
        let was = short.contains(box), isShort = memory.isShort(was: was)
        guard was || isShort else { return }
        if isShort { short.insert(box) } else { short.remove(box) }
        guard let key = boxIDs.first(where: { $0.value == box })?.key else { return }
        let sessions = cloudIDs.filter { plan($0)?.project.key == key }.compactMap { known[$0]?.session }
        let card = isShort ? BoxRoom.card(memory, agents: agents) : nil
        for session in sessions where session.boxNote != card { session.boxNote = card }
        guard isShort, !was else { return }
        let advice = BoxRoom.advice(memory, agents: agents, size: CloudSettings.boxSizes[CloudProject.projectKey(of: key)])
        sessions.forEach { $0.record(.note, advice) }
        notify(sessions.first, advice)
    }

    /// Puts what the box's running agents listen on onto their cards. Only a link that is up can open them.
    private func notePorts(_ snapshot: BoxSnapshot, box: String) {
        guard links[box]?.connected == true, let project = plans.values.first(where: { boxIDs[$0.project.key] == box })?.project else { return }
        let agents = cloudIDs.compactMap { id -> CloudPorts.Agent? in
            guard let plan = plan(id), boxIDs[plan.project.key] == box, snapshot.panes[plan.tmuxSession]?.alive == true,
                  let session = known[id]?.session else { return nil }
            return .init(id: id, names: [plan.tmuxSession, plan.sessionID],
                         show: { [weak session] open, onBox in
                             guard let session else { return }
                             if session.ports != open { session.ports = open }
                             if session.boxPorts != onBox { session.boxPorts = onBox }
                         },
                         note: { [weak session] in session?.record(.note, $0) })
        }
        ports.look(snapshot.listeners, box: box, project: project.projectKey, name: project.name, agents: agents)
    }

    /// Ports of this Mac that belong to someone who may not listen yet: Tako's own browser, whose
    /// DevTools port agents connect to by number, and the ranges given to agents on this Mac.
    private static func isPortReserved(_ port: UInt16) -> Bool {
        let port = Int(port)
        if (AgentBrowser.preferredPort..<AgentBrowser.preferredPort + AgentBrowser.portTries).contains(port) { return true }
        return TerminalSessionFactory.store?.knownSpecs.contains {
            $0.cloud != true && ($0.port == port || $0.portSlot.map { PortSlots.range($0).contains(port) } == true)
        } ?? false
    }

    // MARK: - Process tracking

    /// Whether a cloud agent still runs: its tmux session on the box, from the poll over the
    /// bridge link; without a recent poll, whether the pane's attach loop runs. A session is
    /// only found gone after a poll has seen it, since it doesn't exist until the first attach.
    func remoteAlive(_ id: UUID) -> Bool {
        // With no attach loop there is nothing here to reach it through, whatever the box says.
        guard Self.attachAlive(id) else { return false }
        if let plan = plan(id), let box = boxIDs[plan.project.key], let poll = panes[box], Date().timeIntervalSince(poll.at) < 60 {
            if poll.sessions.contains(plan.tmuxSession) {
                seenOnBox.insert(id)
                return true
            }
            if seenOnBox.contains(id) { return false }
        }
        return true
    }

    /// Whether a cloud pane's attach loop runs.
    nonisolated static func attachAlive(_ id: UUID) -> Bool { attachPID(id) != nil }

    /// Whether mosh or ssh holds the pane right now, so what Tako types reaches the box: the loop
    /// runs, and says so in `<id>.attached` (CloudTransport.attachScript).
    nonisolated static func attached(_ id: UUID) -> Bool {
        guard let pid = attachPID(id) else { return false }
        return filePID(id, "attached") == pid
    }

    /// When mosh or ssh took the pane, while it holds it.
    nonisolated private static func attachedAt(_ id: UUID) -> Date? {
        let file = directory.appendingPathComponent("sessions/\(id.uuidString).attached").path
        return (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
    }

    nonisolated private static func attachPID(_ id: UUID) -> pid_t? {
        filePID(id, "pid").flatMap { kill($0, 0) == 0 ? $0 : nil }
    }

    nonisolated private static func filePID(_ id: UUID, _ suffix: String) -> pid_t? {
        let file = directory.appendingPathComponent("sessions/\(id.uuidString).\(suffix)")
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    func isCloud(_ id: UUID) -> Bool { cloudIDs.contains(id) }

    // MARK: - Activity

    /// Every process poll. Also when no cloud agent was launched yet: a box the last Tako left
    /// running is still paid for, so somebody has to be there to stop it.
    ///
    /// `coming`: saved sessions still to be brought back, which hold their box like an open pane.
    /// `settled`: the last run's leftovers are swept and its sessions restored; see `heartbeat`.
    static func tickIfNeeded(_ sessions: [TerminalSession], coming: [UUID], settled: Bool) {
        if !lookedForLeftovers {
            lookedForLeftovers = true
            if active == nil, BoxManager.hasOpenRuns(in: directory) { _ = shared }
        }
        active?.tick(sessions, coming: coming, settled: settled)
    }

    /// Notes which projects are working, shows agy's approval card as needs-input (agy says so
    /// only with OSC 9, which tmux doesn't pass on; the pane is the box's screen), and about once
    /// a minute keeps working boxes up and stops the others.
    func tick(_ sessions: [TerminalSession], coming: [UUID] = [], settled: Bool = true) {
        let now = Date()
        var byProject: [String: [TerminalSession]] = [:]
        var activity: [String: BoxActivity] = [:]
        for session in sessions where cloudIDs.contains(session.id) {
            guard let plan = plan(session.id) else { continue }
            known[session.id] = Weak(session: session)
            unrecorded.removeValue(forKey: session.id)?.forEach { session.record(.note, $0) }
            let key = plan.project.key
            byProject[key, default: []].append(session)
            settle(session, now: now)
            signIns.look(at: session, on: plan.project.boxName)
            let one = BoxActivity(state: session.state, lastHook: session.lastHookAt, stateChanged: session.stateChangedAt,
                                  pulse: pulses[session.id], now: now)
            activity[key] = activity[key]?.merged(with: one) ?? one
        }
        for id in coming {
            guard let key = plan(id)?.project.key else { continue }
            let held = BoxActivity(hasPanes: true, working: false, lastSign: now)
            activity[key] = activity[key]?.merged(with: held) ?? held
        }
        if !moveLogins.isEmpty {
            moveLogins = moveLogins.filter { id, login in
                guard now < login.until, let pane = sessions.first(where: { $0.id == id }) else { return false }
                if case .exited = pane.state { return false }
                let held = BoxActivity(hasPanes: true, working: false, lastSign: now)
                activity[login.key] = activity[login.key]?.merged(with: held) ?? held
                return true
            }
        }
        for key in preparing.keys { activity[key] = BoxActivity(hasPanes: true, working: true, lastSign: now) }
        workingProjects = Set(activity.filter(\.value.working).keys)
        finishStarts(now: now)
        guard !tickInFlight, now.timeIntervalSince(lastTick) >= 60 else { return }
        lastTick = now
        tickInFlight = true
        renewSignIns(sessions)
        Task { [weak self] in
            guard let self else { return }
            let report = await self.boxes.heartbeat(activity, settled: settled)
            self.tickInFlight = false
            for (key, warning) in report.warnings { self.warn(byProject[key] ?? [], warning) }
            if let ahead = report.limit {
                sessions.first?.store?.notifier.postCloudLimit(title: ahead.title, body: ahead.body, limit: ahead.limit)
            }
            // A pane whose start is under way is one as well, before its box is asked for.
            for (key, reason) in await self.boxes.stillStopped(report.stopped) where !self.isStartUnderWay(on: key) {
                self.boxStopped(key, reason, panes: byProject[key] ?? [])
            }
            if let store = sessions.first?.store, let reached = self.limitReached.news(report.stopped) {
                store.notifier.postCloudLimit(title: reached.title, body: reached.body, limit: reached.limit)
            }
            await self.settleCaps(report.stopped)
        }
    }

    /// Writes down how long each start took, once its agent has spoken: the first hook dates the
    /// prompt. One that says nothing in a minute (Codex before its first turn) counts to the attach.
    private func finishStarts(now: Date) {
        for (id, start) in finishing {
            let attached = Self.attachedAt(id).flatMap { $0 >= start.ready.addingTimeInterval(-1) ? $0 : nil }
            let hook = known[id]?.session?.lastHookAt ?? .distantPast
            let isOver = now.timeIntervalSince(start.ready) > 60
            guard let attached, hook > start.clock.begun || isOver else {
                if isOver { finishing[id] = nil }
                continue
            }
            finishing[id] = nil
            let entry = start.clock.finished(start.kind, ready: start.ready, attached: attached, prompt: hook > start.clock.begun ? hook : nil)
            let directory = Self.directory
            Task.detached { StartTimes.add(entry, in: directory) }
        }
    }

    /// The user raised today's limit: count with the new one now, not at the next minute.
    func limitChanged() { lastTick = .distantPast }

    /// Boxes whose link is up run; one that doesn't gets its sign-in with the next start.
    private func renewSignIns(_ sessions: [TerminalSession]) {
        let reachable = Set(links.filter(\.value.connected).keys)
        guard !reachable.isEmpty else { return }
        Task { [signIns] in await signIns.renew(reachable: reachable) }
        guard let store = sessions.first(where: { cloudIDs.contains($0.id) })?.store else { return }
        let working = sessions.filter { cloudIDs.contains($0.id) && $0.state == .working }.map(\.id)
        for account in signIns.accountsToMeter(working: working, readAt: { store.reading(of: $0)?.readAt }) { store.accountUsages.refresh(account) }
    }

    /// Corrects a state its hooks can't: an approval card, and a turn that ended without a word.
    private func settle(_ session: TerminalSession, now: Date) {
        guard session.state == .working else { return }
        if session.kind == .agy, PromptScreen.hasDialog(session.surface.readViewport(), kind: .agy) {
            session.apply(.terminalNotification(title: "Antigravity CLI", body: "Antigravity CLI needs tool confirmation"),
                          source: "cloud screen")
            return
        }
        // Esc sends no hook, nor does a Return that starts no turn. An agent in a turn redraws its
        // screen all the time, so one that hasn't for two minutes is at its prompt.
        guard session.pendingQuestion == nil,
              pulses[session.id]?.isStill(since: max(session.lastHookAt, session.stateChangedAt), at: now) == true else { return }
        session.apply(.processStarted, source: "cloud screen", force: .idle)
    }

    /// Before a stop: on every agent's timeline, and as a notification when something can still be
    /// done about it. An idle box whose agents have all finished stops quietly.
    private func warn(_ sessions: [TerminalSession], _ warning: BoxWarning) {
        let text = warning.reason.warning(minutesLeft: warning.minutesLeft)
        sessions.forEach { $0.record(.note, text) }
        let waiting = sessions.first { $0.state.needsAttention }
        if case .idle = warning.reason, waiting == nil { return }
        // Said once for all boxes, with a button (`postCloudLimit`).
        if case .dailyLimit = warning.reason { return }
        notify(waiting ?? sessions.first, text)
    }

    private func boxStopped(_ key: String, _ reason: BoxStop, panes sessions: [TerminalSession]) {
        stopLink(project: key)
        for session in sessions {
            pulses[session.id] = nil
            session.boxNote = nil
            session.record(.note, reason.note)
            detachStopped(session.id, reason)
            endTurn(session, reason.note)
        }
        switch reason {
        case .swarmLimit, .silent: notify(sessions.first, reason.note)
        // The daily limit stops every box, and is said once for all (`LimitReached`).
        case .dailyLimit, .idle, .noPanes, .byUser, .itself: break
        }
    }

    /// A yes whose dollars are spent ends with the project's last box: until then its limit has to
    /// hold for those that still run.
    private func settleCaps(_ stopped: [String: BoxStop]) async {
        let spent = stopped.compactMap { key, reason -> String? in
            if case .swarmLimit = reason { return CloudProject.projectKey(of: key) } else { return nil }
        }
        guard !spent.isEmpty else { return }
        let running = Set(await boxes.running.map(CloudProject.projectKey(of:)))
        Set(spent).subtracting(running).forEach { SwarmBook.shared.spent($0) }
    }

    /// The agent can't go on without the user: whoever waits for it or gave it its task is told
    /// so now, once. If it goes on later, that result comes as well.
    private func endTurn(_ session: TerminalSession, _ reason: String) {
        guard session.state == .working || session.state == .starting else { return }
        session.apply(.processStarted, source: "cloud box", force: .failed(reason))
    }

    /// The user stopped the box from the Boxes list. Its panes say so and offer to start it again.
    func stopBox(_ key: String) async throws {
        try await boxes.stop(key: key)
        boxStopped(key, .byUser, panes: agents(in: key))
    }

    /// The open agents on the box with that key.
    func agents(in key: String) -> [TerminalSession] {
        cloudIDs.filter { plan($0)?.project.key == key }
            .compactMap { known[$0]?.session ?? TerminalSessionFactory.store?.session(forEnvironmentID: $0.uuidString) }
            .sorted { $0.label < $1.label }
    }

    private func notify(_ session: TerminalSession?, _ text: String) {
        guard let session else { return }
        session.store?.notifier.post(session: session, title: "@\(session.label)", body: text, foreground: true, kind: .note)
    }

    // MARK: - Sleep

    private func observeSleep() {
        guard !observingSleep else { return }
        observingSleep = true
        routes.watchNetwork()
        // Quitting ends the tunnels; otherwise they outlive Tako and hold the boxes' ports.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.links.values.forEach { $0.stop() } }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.boxes.didWake(at: Date())
                self?.routes.forgetAll()
                self?.links.values.forEach { $0.reconnect() }
            }
        }
    }

    /// The Mac is going to sleep: a box with an agent working gets the TTL ceiling, so the agent
    /// can finish with the lid closed. Best effort: the request has the moments before sleep.
    func willSleep() {
        let working = workingProjects
        guard !working.isEmpty else { return }
        Task { await boxes.extend(working, ttlSeconds: BoxManager.maxTTL) }
    }

    /// The box under a pane stopped: mosh would sit on "last contact" forever, so the attach
    /// loop's link is ended and it asks before starting the box again.
    func detachStopped(_ id: UUID, _ reason: BoxStop) {
        try? reason.note.write(to: sessionsDir.appendingPathComponent("\(id.uuidString).stopped"), atomically: true, encoding: .utf8)
        let pidFile = sessionsDir.appendingPathComponent("\(id.uuidString).pid")
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        Self.childPIDs(of: pid).forEach { kill($0, SIGTERM) }
    }

    nonisolated static func childPIDs(of parent: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 64)
        let returned = Int(proc_listchildpids(parent, &pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        // libproc answers in pids on some releases and bytes on others.
        let count = min(returned > pids.count ? returned / MemoryLayout<pid_t>.size : returned, pids.count)
        return pids.prefix(max(count, 0)).filter { $0 > 0 }
    }

    // MARK: - Close

    /// Closing a cloud pane ends its agent on the box too, as closing a local one does.
    func sessionClosed(_ spec: LaunchSpec) {
        guard cloudIDs.remove(spec.id) != nil else { return }
        CloudRegistry.remove(spec.id)
        let plan = self.plan(spec.id)
        plans[spec.id] = nil
        seenOnBox.remove(spec.id)
        pulses[spec.id] = nil
        known[spec.id] = nil
        finishing[spec.id] = nil
        // Not cancelled: a start looks whether its pane is open before each step, and one cut off
        // halfway couldn't tell what it left on the box.
        early[spec.id] = nil
        ports.closed(spec.id)
        signIns.ended(spec.id)
        github.closed(spec.id.uuidString)
        unrecorded[spec.id] = nil
        if let key = plan?.project.key, !cloudIDs.contains(where: { self.plan($0)?.project.key == key }) { stopLink(project: key) }
        for suffix in [".json", ".stopped"] {
            try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(spec.id.uuidString + suffix))
        }
        if let plan {
            carry.forgetSessionEnv(plan)
            endOnBox(plan, mayStillStart: starting[spec.id] != nil)
        }
    }

    private func endOnBox(_ plan: CloudSessionPlan, mayStillStart: Bool) {
        Task { [boxes] in await boxes.end(plan.tmuxSession, id: plan.sessionID, project: plan.project, mayStillStart: mayStillStart) }
    }

    private func plan(_ id: UUID) -> CloudSessionPlan? {
        if let plan = plans[id] { return plan }
        let url = sessionsDir.appendingPathComponent("\(id.uuidString).json")
        let plan = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CloudSessionPlan.self, from: $0) }
        plans[id] = plan
        return plan
    }

    // MARK: - Moving an agent (MoveBoxes decides; this is what it is lent)

    private lazy var moves = MoveBoxes(provider: provider, boxes: boxes, carry: carry, host: MoveBoxes.Host(
        hold: { [self] in preparing[$0.key, default: 0] += 1 },
        release: { [self] project in
            preparing[project.key] = preparing[project.key].flatMap { $0 > 1 ? $0 - 1 : nil }
            if preparing[project.key] == nil, !cloudIDs.contains(where: { plan($0)?.project.key == project.key }) { stopLink(project: project.key) }
        },
        link: { [self] in try await linkForMove($0, project: $1) },
        admit: { CloudRegistry.add($0, project: $1.projectKey) },
        forget: { [self] in letGo($0) },
        note: { plan, text in Self.session(plan.sessionID)?.record(.note, text) },
        mayRead: { [self] in try await settleGitHub($1, mover: $0) },
        signIn: { [signIns] spec in
            let store = TerminalSessionFactory.store, session = store?.sessions.first { $0.id == spec.id }
            let question: CloudSignIns.Ask = { await store?.confirmed($0, $1) ?? false }
            // On the way back it only says where the agent's files are.
            let asks = !spec.isCloud && store?.isPhoneModeOn == false && store?.confirmHandler != nil
            return await signIns.signIn(AccountStore.shared.given(spec.account, kind: spec.kind), session: spec.id, ask: asks ? question : nil,
                                        note: { if !spec.isCloud { session?.record(.note, $0) } })
        },
        lastCheck: { [self] plan, signIn, box in
            signIns.lastCheck(signIn, account: account(plan), box: box, note: { Self.session(plan.sessionID)?.record(.note, $0) })
        },
        signedIn: { [self] plan, signIn, box in
            if let id = UUID(uuidString: plan.sessionID), let account = account(plan) { signIns.started(id, signIn, account: account, box: box) }
        },
        isAttended: { TerminalSessionFactory.store?.isPhoneModeOn == false },
        token: { HookServer.remoteToken(for: $0) },
        secrets: { CloudSessions.secrets() },
        plan: { spec in try await Task.detached { try CloudTransport.plan(for: spec, resume: true, task: nil).get() }.value },
        history: { spec in
            let root = AccountStore.shared.given(spec.account, kind: spec.kind).homeDirectory
            return await Task.detached {
                let cwd = expandTilde(spec.cwd), cwds = [spec.workPath, cwd] + (GitInspector.query(cwd).map { [$0.mainRoot] } ?? [])
                return MoveConversation.history(spec, root: root, cwds: cwds)
            }.value
        },
        agent: { id in
            guard let store = TerminalSessionFactory.store else { return .unknown }
            if let move = store.cloudMoves[id] { return .moving(from: move.record.old) }
            if let spec = store.knownSpecs.first(where: { $0.id == id }) { return .at(spec) }
            return store.restoration.isLoaded && !store.restoration.hidesSessions ? .closed : .unknown
        },
        tell: { Self.session($0.uuidString)?.record(.note, $1) }, journal: MoveJournal()))

    func movePlaces(mayStart: Bool, for session: UUID) -> MovePlaces { moves.places(mayStart: mayStart, for: session) }

    /// Ends what a move that was cut off left on a box.
    func endCopy(of id: UUID, project: CloudProject) async { await moves.end(id, on: project) }
    /// And takes away its folder there.
    func takeBack(_ record: MoveRecord) async -> MoveBoxes.Left { await moves.takeBack(record) }
    /// The same for what it had packed on a box where the agent goes on.
    func clearMove(of id: UUID, project: CloudProject) async { await moves.clear(id, on: project) }

    private static func session(_ id: String) -> TerminalSession? { TerminalSessionFactory.store?.session(forEnvironmentID: id) }

    /// Give a browser login five minutes, without extending a box's TTL or overriding cost limits.
    func endMoveLogin(_ id: UUID) { moveLogins[id] = nil }

    func trackMoveLogin(_ id: UUID, project: CloudProject) {
        moveLogins[id] = (project.key, Date().addingTimeInterval(5 * 60))
    }

    /// Use a standalone SSH connection so a concurrent move releasing its link cannot end login.
    func shellForLogin(_ endpoint: BoxEndpoint) throws -> BoxShell {
        try install()
        let config = configURL(endpoint)
        try CloudTransport.sshConfig(for: endpoint).write(to: config, atomically: true, encoding: .utf8)
        return BoxShell(endpoint: endpoint, configPath: config.path)
    }

    private func linkForMove(_ endpoint: BoxEndpoint, project: CloudProject) async throws -> BoxShell {
        try install()
        startWatching()
        try await connect(endpoint, project: project)
        return BoxShell(endpoint: endpoint, configPath: configURL(endpoint).path)
    }

    /// Forgets a cloud session without ending its agent on the box.
    private func letGo(_ id: UUID) {
        cloudIDs.remove(id)
        CloudRegistry.remove(id)
        ports.closed(id)
        signIns.ended(id)
        (plans[id], pulses[id], known[id], unrecorded[id], finishing[id]) = (nil, nil, nil, nil, nil)
        early[id] = nil
        seenOnBox.remove(id)
        for suffix in [".json", ".stopped"] { try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(id.uuidString + suffix)) }
    }
}
