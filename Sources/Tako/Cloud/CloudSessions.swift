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
    /// The agents' dev servers, opened on this Mac.
    private lazy var ports = CloudPorts(isReserved: CloudSessions.isPortReserved) { [weak self] box, action, forward in
        await self?.links[box]?.forward(action, forward) ?? false
    }
    /// Live tmux sessions per box, from the last poll.
    private var panes: [String: (sessions: Set<String>, at: Date)] = [:]
    private var pulses: [UUID: AgentPulse] = [:]
    /// Polls per box: every 20th (5 min) also counts the work only the box has.
    private var polls: [String: Int] = [:]
    /// Panes being set up, by project: a long clone is not an idle box.
    private var preparing: [String: Int] = [:]
    private static var lookedForLeftovers = false
    private var notesWritten = 0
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
        self.boxes = BoxManager(provider: provider, directory: Self.directory)
        signIns.send = { box, script, env in
            (try? await provider.run(box, command: script, env: env, stdin: nil, timeoutSeconds: 60))?.succeeded == true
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
        return CloudTransport.launchLine(scriptPath: scriptPath, sessionID: plan.sessionID, mayStart: mayStart)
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
                let ready = try await self.prepare(sessionID: sessionID, nonce: nonce, ask)
                answer = ("\(sessionID).ready.\(nonce)", ready)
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

    /// Box up, bootstrap and the agent's tmux session in one command, then the ready file. What
    /// doesn't need the box (tokens, this Mac's git state) is read while it starts.
    private func prepare(sessionID: String, nonce: String, _ ask: BoxManager.Ask) async throws -> String {
        let planURL = sessionsDir.appendingPathComponent("\(sessionID).json")
        guard let data = try? Data(contentsOf: planURL), var plan = try? JSONDecoder().decode(CloudSessionPlan.self, from: data) else {
            throw BoxError.command("no session plan for \(sessionID)")
        }
        plan = plan.again(for: UUID(uuidString: sessionID).flatMap { known[$0]?.session?.spec })
        let project = plan.project
        preparing[project.key, default: 0] += 1
        defer { preparing[project.key] = preparing[project.key].flatMap { $0 > 1 ? $0 - 1 : nil } }

        // Off the main thread: the first token reads the Keychain, and `gh` is a process.
        let credentials = Task.detached { [id = plan.sessionID] in (token: HookServer.remoteToken(for: id), secrets: Self.secrets()) }
        let signingIn = await startSignIn(plan, nonce: nonce, ask)
        let starts = plan.firstStart != false
        let attended = isAttended(plan, nonce: nonce, ask)
        let localState = starts && !attended ? noteLocalState(plan, nonce: nonce) : nil
        let say: CloudCarry.Note = { [weak self] in self?.note($0, sessionID: sessionID, nonce: nonce) }
        let gathering = Task { [carry, plan] in await carry.gather(plan, attended: attended, note: say) }
        var isCarried = false
        defer { if !isCarried { Task { [carry, plan] in _ = await gathering.value; carry.finish(plan, sent: nil, output: nil, note: say) } } }
        let endpoint = try await boxes.ensureRunning(project, ask)
        // The link first, so it is up by the time the agent's first hooks fire.
        let configURL = sshDir.appendingPathComponent("\(endpoint.boxID).config")
        try CloudTransport.sshConfig(for: endpoint).write(to: configURL, atomically: true, encoding: .utf8)
        boxIDs[project.key] = endpoint.boxID
        let (token, secrets) = await credentials.value
        await leftoversEnded.value
        startLink(endpoint, configPath: configURL.path, project: project)

        let record = await boxes.record(for: project)
        let home = "/home/\(endpoint.user)"
        let config = RemoteAgentConfig(port: ControlLink.boxPort, home: home)
        let bridge = BoxBootstrap.bridgeEnvironment(for: plan, token: token, port: ControlLink.boxPort)
        let setup = BoxSetup(provider: provider, boxID: endpoint.boxID)
        let signIn = await signingIn.value
        let load = await carry.send(await gathering.value, plan: plan, to: endpoint.boxID, note: say)
        let variables = BoxBootstrap.environment(for: plan, secrets: secrets, signIn: signIn, bridge: bridge, home: home, ended: record?.ended ?? [])
        let result = try await setup.run(BoxBootstrap.script(files: config.files()),
                                         env: variables.merging(BoxCarry.environment(load.parcels)) { $1 },
                                         stdin: BoxBootstrap.launcher(for: plan), isSetUp: record?.bootstrapVersion == BoxBootstrap.version)
        await boxes.markBootstrapped(project, version: BoxBootstrap.version)
        if let ended = record?.ended { await boxes.ended(ended, project: project) }
        for text in BoxBootstrap.notes(in: result.stdout) { note(text, sessionID: sessionID, nonce: nonce) }
        if let id = UUID(uuidString: sessionID), let signIn, let account = account(plan) { signIns.started(id, signIn, account: account, box: endpoint.boxID) }
        isCarried = true
        carry.finish(plan, sent: load, output: result.stdout, note: say)
        // The task was for the first start only, and the agent now runs with it, whether this
        // command started it or one whose answer was lost; a later recreate resumes instead.
        if starts || plan.firstCommand != nil || plan.replace != nil {
            plan.replace = nil
            plan.firstCommand = nil
            plan.firstStart = false
            if let data = try? JSONEncoder().encode(plan) { try? data.write(to: planURL, options: .atomic) }
        }
        await localState?.value
        return CloudTransport.readyFile(endpoint: endpoint, session: plan.tmuxSession, configPath: configURL.path,
                                        forceSSH: CloudSettings.sshOnly || BoxBootstrap.said("no-mosh", in: result.stdout))
    }

    private func account(_ plan: CloudSessionPlan) -> AgentAccount? {
        plan.kind.map { AccountStore.shared.given(plan.account, kind: $0) }
    }

    /// The agent's sign-in, read beside the box's start; a question comes before it.
    private func startSignIn(_ plan: CloudSessionPlan, nonce: String, _ ask: BoxManager.Ask) async -> Task<BoxSignIn?, Never> {
        guard let account = account(plan) else { return Task { nil } }
        let store = TerminalSessionFactory.store
        let attended = isAttended(plan, nonce: nonce, ask) && store?.confirmHandler != nil
        let question: CloudSignIns.Ask = { title, text in await store?.confirmed(title, text) ?? false }
        // Only a pane's first start says how it signs in; the card and Settings do after that.
        let say: CloudSignIns.Note = { [weak self] in
            if plan.firstStart != false || plan.replace != nil { self?.note($0, sessionID: plan.sessionID, nonce: nonce) }
        }
        let signIn = Task<BoxSignIn?, Never> { [signIns] in
            await signIns.signIn(account, session: UUID(uuidString: plan.sessionID), ask: attended ? question : nil, note: say)
        }
        if signIns.decidesFirst(account, attended: attended) { _ = await signIn.value }
        return signIn
    }

    /// Whether the user is there to be asked: they started this agent, or pressed Return in its
    /// pane, which every start after a pane's first request is.
    private func isAttended(_ plan: CloudSessionPlan, nonce: String, _ ask: BoxManager.Ask) -> Bool {
        guard ask != .attach, !known.values.contains(where: { $0.session?.store?.isPhoneModeOn == true }) else { return false }
        return plan.byUser == true || !nonce.hasSuffix("-1")
    }

    /// Tells the pane of a new agent the user didn't start what of this Mac's checkout the box
    /// doesn't have. For one they did, that work goes along (CloudCarry).
    private func noteLocalState(_ plan: CloudSessionPlan, nonce: String) -> Task<Void, Never> {
        Task { [weak self] in
            let state = await Task.detached { LocalState.read(plan.projectRoot) }.value
            let text = state.map { $0.note(base: plan.worktreeBase) }
                ?? "Tako couldn't read this Mac's git state. The box has only what is on GitHub."
            if let text { self?.note(text, sessionID: plan.sessionID, nonce: nonce) }
        }
    }

    /// Shown in the pane while the box starts, and kept on the agent's timeline.
    private func note(_ text: String, sessionID: String, nonce: String) {
        let text = BoxText.printable(text)
        notesWritten += 1
        try? text.write(to: sessionsDir.appendingPathComponent("\(sessionID).note.\(nonce).\(notesWritten)"), atomically: true, encoding: .utf8)
        guard let id = UUID(uuidString: sessionID) else { return }
        if let session = known[id]?.session { session.record(.note, text) } else { unrecorded[id, default: []].append(text) }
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
            link.start()
            return
        }
        links[endpoint.boxID]?.stop()
        let socket = ControlLink.socketPath(boxID: endpoint.boxID)
        let provider = provider
        let boxID = endpoint.boxID
        let link = ControlLink(endpoint: endpoint, configPath: configPath, socketPath: socket, freePort: {
            _ = try? await provider.run(boxID, command: ControlLink.freePortCommand, env: [:], stdin: nil, timeoutSeconds: 20)
        }, boxIsUp: { [boxes] in await boxes.isUp(project) }) { [weak self] in
            // Back in touch (a restart, a wake, a new network): the box's clock restarts.
            guard let self else { return }
            Task { await self.boxes.extend([project.key], ttlSeconds: nil) }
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
        panes[id] = nil
        polls[id] = nil
    }

    private func pollPanes() {
        for (id, link) in links where link.connected {
            let count = polls[id, default: 0]
            polls[id] = count + 1
            Task { [weak self] in
                guard let snapshot = await link.poll(work: count % 20 == 0) else { return }
                self?.note(snapshot, box: id)
            }
        }
    }

    private func note(_ snapshot: BoxSnapshot, box: String) {
        let now = Date()
        panes[box] = (Set(snapshot.panes.filter(\.value.alive).keys), now)
        for id in cloudIDs {
            guard let plan = plan(id), boxIDs[plan.project.key] == box, let pane = snapshot.panes[plan.tmuxSession] else { continue }
            pulses[id, default: AgentPulse()].note(pane, boxNow: snapshot.now, at: now)
        }
        openPorts(snapshot, box: box)
        guard let unpushed = snapshot.unpushed, let changed = snapshot.changed, let key = boxIDs.first(where: { $0.value == box })?.key else { return }
        Task { await boxes.note(BoxWork(unpushed: unpushed, changed: changed, checkedAt: now), project: key) }
    }

    /// Opens on this Mac what the box's running agents listen on. Only a link that is up can.
    private func openPorts(_ snapshot: BoxSnapshot, box: String) {
        guard links[box]?.connected == true, let project = plans.values.first(where: { boxIDs[$0.project.key] == box })?.project else { return }
        let agents = cloudIDs.compactMap { id -> CloudPorts.Agent? in
            guard let plan = plan(id), boxIDs[plan.project.key] == box, snapshot.panes[plan.tmuxSession]?.alive == true,
                  let session = known[id]?.session else { return nil }
            return .init(id: id, names: [plan.tmuxSession, plan.sessionID],
                         show: { [weak session] ports in if let session, session.ports != ports { session.ports = ports } },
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
            signIns.look(at: session)
            let one = BoxActivity(state: session.state, lastHook: session.lastHookAt, stateChanged: session.stateChangedAt,
                                  pulse: pulses[session.id], now: now)
            activity[key] = activity[key]?.merged(with: one) ?? one
        }
        for id in coming {
            guard let key = plan(id)?.project.key else { continue }
            let held = BoxActivity(hasPanes: true, working: false, lastSign: now)
            activity[key] = activity[key]?.merged(with: held) ?? held
        }
        for key in preparing.keys { activity[key] = BoxActivity(hasPanes: true, working: true, lastSign: now) }
        workingProjects = Set(activity.filter(\.value.working).keys)
        guard !tickInFlight, now.timeIntervalSince(lastTick) >= 60 else { return }
        lastTick = now
        tickInFlight = true
        renewSignIns(sessions)
        Task { [weak self] in
            guard let self else { return }
            let report = await self.boxes.heartbeat(activity, settled: settled)
            self.tickInFlight = false
            for (key, warning) in report.warnings { self.warn(byProject[key] ?? [], warning) }
            for (key, reason) in report.stopped { self.boxStopped(key, reason, panes: byProject[key] ?? []) }
            await self.settleCaps(report.stopped)
        }
    }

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
        notify(waiting ?? sessions.first, text)
    }

    private func boxStopped(_ key: String, _ reason: BoxStop, panes sessions: [TerminalSession]) {
        stopLink(project: key)
        for session in sessions {
            pulses[session.id] = nil
            session.record(.note, reason.note)
            detachStopped(session.id, reason)
            endTurn(session, reason.note)
        }
        switch reason {
        case .dailyLimit, .swarmLimit, .silent: notify(sessions.first, reason.note)
        case .idle, .noPanes, .byUser, .itself: break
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
        // Quitting ends the tunnels; otherwise they outlive Tako and hold the boxes' ports.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.links.values.forEach { $0.stop() } }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.links.values.forEach { $0.reconnect() } }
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
        ports.closed(spec.id)
        signIns.ended(spec.id)
        unrecorded[spec.id] = nil
        if let key = plan?.project.key, !cloudIDs.contains(where: { self.plan($0)?.project.key == key }) { stopLink(project: key) }
        for suffix in [".json", ".stopped"] {
            try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(spec.id.uuidString + suffix))
        }
        guard let plan else { return }
        Task { [provider, boxes] in
            guard let id = await boxes.record(for: plan.project)?.boxID else { return }
            // Written down first: a box that is stopped or out of reach ends it on its next setup.
            await boxes.endLater(plan.tmuxSession, project: plan.project)
            guard await boxes.running.contains(plan.project.key) else { return }
            let command = "tmux kill-session -t =\(plan.tmuxSession) 2>/dev/null; rm -rf \"$HOME/.tako/sessions/\(plan.tmuxSession).sh\" \"/dev/shm/tako-hooks/\(plan.sessionID)\"\n"
                + BoxSignIn.release(plan.tmuxSession)
            let ran = try? await provider.run(id, command: command, env: [:], stdin: nil, timeoutSeconds: 20)
            if ran?.succeeded == true { await boxes.ended([plan.tmuxSession], project: plan.project) }
        }
    }

    private func plan(_ id: UUID) -> CloudSessionPlan? {
        if let plan = plans[id] { return plan }
        let url = sessionsDir.appendingPathComponent("\(id.uuidString).json")
        let plan = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CloudSessionPlan.self, from: $0) }
        plans[id] = plan
        return plan
    }

    // MARK: - Moving an agent (CloudMove)

    func movePlaces() -> MovePlaces {
        MovePlaces(
            reach: { [self] in try await reachForMove($0) },
            leave: { [self] in leaveAfterMove($0) },
            run: { [self] project, script, env in
                guard let box = boxIDs[project.key] else { throw BoxError.command("the box isn't up") }
                return try await provider.run(box, command: script, env: env, stdin: nil, timeoutSeconds: 600)
            },
            fill: { [self] in try await fillForMove($0, with: $1) },
            start: { [self] plan in
                guard let id = UUID(uuidString: plan.sessionID) else { throw BoxError.command("no session to start") }
                CloudRegistry.add(id, project: plan.project.key)
                _ = try await setUpForMove(plan)
            },
            end: { [self] plan in
                guard let id = UUID(uuidString: plan.sessionID) else { return }
                await endCopy(of: id, project: plan.project)
            },
            letGo: { [self] in letGo($0) },
            plan: { spec in try await Task.detached { try CloudTransport.plan(for: spec, resume: true, task: nil).get() }.value },
            history: { spec in
                let root = AccountStore.shared.given(spec.account, kind: spec.kind).homeDirectory
                return await Task.detached {
                    let cwd = expandTilde(spec.cwd), cwds = [spec.workPath, cwd] + (GitInspector.query(cwd).map { [$0.mainRoot] } ?? [])
                    return MoveHistory(root: root, items: spec.agentSessionId.flatMap { spec.kind.adapter?.conversationItems(id: $0, cwds: cwds, root: root) } ?? [])
                }.value
            })
    }

    /// The box up and linked; it counts as being set up, so nothing stops it, until `leaveAfterMove`.
    private func reachForMove(_ project: CloudProject) async throws -> BoxShell {
        preparing[project.key, default: 0] += 1
        try install()
        startWatching()
        let endpoint = try await boxes.ensureRunning(project, .start)
        let config = sshDir.appendingPathComponent("\(endpoint.boxID).config")
        try CloudTransport.sshConfig(for: endpoint).write(to: config, atomically: true, encoding: .utf8)
        boxIDs[project.key] = endpoint.boxID
        await leftoversEnded.value
        startLink(endpoint, configPath: config.path, project: project)
        return BoxShell(endpoint: endpoint, configPath: config.path)
    }

    private func leaveAfterMove(_ project: CloudProject) {
        preparing[project.key] = preparing[project.key].flatMap { $0 > 1 ? $0 - 1 : nil }
        if preparing[project.key] == nil, !cloudIDs.contains(where: { plan($0)?.project.key == project.key }) { stopLink(project: project.key) }
    }

    /// The clone, the agent's folder with `work` in it, the user's setup and env files as for a new
    /// agent, and nothing started.
    private func fillForMove(_ plan: CloudSessionPlan, with work: LocalWork) async throws -> BoxCommandResult {
        guard let box = boxIDs[plan.project.key] else { throw BoxError.command("the box isn't up") }
        let session = UUID(uuidString: plan.sessionID).flatMap { id in TerminalSessionFactory.store?.sessions.first { $0.id == id } }
        let say: CloudCarry.Note = { session?.record(.note, BoxText.printable($0)) }
        // The user has just clicked, so there is somebody to ask about env files.
        let load = await carry.gather(plan, attended: true, note: say)
        var sent: CloudCarry.Sent?, output: String?
        defer { carry.finish(plan, sent: sent, output: output, note: say) }
        let rest = await carry.send(load, plan: plan, to: box, note: say)
        sent = rest
        let parcel = try await CarryUpload(provider: provider, boxID: box).send(work.parcel, session: plan.tmuxSession)
        // An earlier copy of this agent, from before it last moved back, ends first.
        let result = try await setUpForMove(plan, extra: BoxCarry.environment([parcel] + rest.parcels).merging(["TAKO_HOLD": "1"]) { $1 }, ending: [plan.tmuxSession])
        output = result.stdout
        return result
    }

    private func setUpForMove(_ plan: CloudSessionPlan, extra: [String: String] = [:], ending: [String] = []) async throws -> BoxCommandResult {
        let endpoint = try await boxes.ensureRunning(plan.project, .attach)
        let credentials = await Task.detached { [id = plan.sessionID] in (token: HookServer.remoteToken(for: id), secrets: Self.secrets()) }.value
        let record = await boxes.record(for: plan.project), home = "/home/\(endpoint.user)"
        var env = BoxBootstrap.environment(for: plan, secrets: credentials.secrets,
                                           bridge: BoxBootstrap.bridgeEnvironment(for: plan, token: credentials.token, port: ControlLink.boxPort),
                                           home: home, ended: record?.ended ?? [])
        if !ending.isEmpty { env["TAKO_END"] = ([env["TAKO_END"]].compactMap { $0 } + ending).joined(separator: " ") }
        let files = RemoteAgentConfig(port: ControlLink.boxPort, home: home).files()
        let result = try await BoxSetup(provider: provider, boxID: endpoint.boxID)
            .run(BoxBootstrap.script(files: files), env: env.merging(extra) { $1 }, stdin: BoxBootstrap.launcher(for: plan),
                 isSetUp: record?.bootstrapVersion == BoxBootstrap.version)
        await boxes.markBootstrapped(plan.project, version: BoxBootstrap.version)
        // A plain start leaves this agent's own name on the list: only `ending` has ended it.
        await boxes.ended((record?.ended ?? []).filter { $0 != plan.tmuxSession } + ending, project: plan.project)
        return result
    }

    /// Forgets a cloud session without ending its agent on the box.
    private func letGo(_ id: UUID) {
        cloudIDs.remove(id)
        CloudRegistry.remove(id)
        (plans[id], pulses[id], known[id], unrecorded[id]) = (nil, nil, nil, nil)
        seenOnBox.remove(id)
        for suffix in [".json", ".stopped"] { try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(id.uuidString + suffix)) }
    }

    /// Ends the copy of an agent that lives on this Mac. Written down first: a box that is stopped
    /// or out of reach ends it on its next setup.
    func endCopy(of id: UUID, project: CloudProject) async {
        let session = CloudTransport.tmuxSession(for: id)
        guard let box = await boxes.record(for: project)?.boxID else { return }
        await boxes.endLater(session, project: project)
        guard await boxes.running.contains(project.key) else { return }
        let command = "tmux kill-session -t =\(session) 2>/dev/null; tmux has-session -t =\(session) 2>/dev/null && exit 1; "
            + "rm -rf \"$HOME/.tako/sessions/\(session).sh\" \"/dev/shm/tako-hooks/\(id.uuidString)\""
        let ran = try? await provider.run(box, command: command, env: [:], stdin: nil, timeoutSeconds: 20)
        if ran?.succeeded == true { await boxes.ended([session], project: project) }
    }
}
