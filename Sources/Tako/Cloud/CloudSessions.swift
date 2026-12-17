import AppKit
import Darwin
import Foundation

/// Runs cloud panes: answers each pane's attach request (box up, bootstrap with the bridge's
/// files, tmux session ready), holds one bridge link per box (ControlLink), keeps boxes alive
/// while their agents work, stops idle ones and tells their panes. Files under `cloud/` are the
/// whole protocol with the pane's attach loop, so a pane keeps working across Tako restarts.
///
/// A cloud agent's state comes from its hooks only (through the bridge); whether it still runs
/// comes from a light `tmux list-panes` poll over the link. Working is what keeps a box up: the
/// box's TTL stays at the idle minutes and is extended while agents work, and when the Mac goes
/// to sleep with an agent working it is raised to the ceiling (2 h) so the agent can finish.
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
    /// Replaced before first use by drivers that run the coordinator outside the app.
    nonisolated(unsafe) static var makeProvider: () -> BoxProvider = { BoatProvider() }

    nonisolated static var directory: URL { ControlPaths.supportDirectory.appendingPathComponent("cloud") }
    private var sessionsDir: URL { Self.directory.appendingPathComponent("sessions") }
    private var requestsDir: URL { Self.directory.appendingPathComponent("requests") }
    private var sshDir: URL { Self.directory.appendingPathComponent("ssh") }
    var scriptPath: String { Self.directory.appendingPathComponent("tako-cloud-attach").path }

    let provider: BoxProvider
    let boxes: BoxManager
    /// Session ids launched on Cloud this run, so local sessions never touch the file checks.
    private(set) var cloudIDs: Set<UUID> = []
    private var watcher: DispatchSourceFileSystemObject?
    private var sweepTimer: Timer?
    private var handling: Set<String> = []
    private var lastTick = Date.distantPast
    private var tickInFlight = false
    private var plans: [UUID: CloudSessionPlan] = [:]
    /// Box id per project key, from the last attach.
    private var boxIDs: [String: String] = [:]
    private var links: [String: ControlLink] = [:]
    /// Live tmux sessions per box, from the last poll.
    private var panes: [String: (sessions: Set<String>, at: Date)] = [:]
    /// Sessions whose tmux session a poll has seen: only these can be found gone.
    private var seenOnBox: Set<UUID> = []
    private var pollTimer: Timer?
    private var observingSleep = false
    /// Links an earlier Tako left running (it crashed) are ended before the first new one.
    private lazy var leftoversEnded = Task.detached { ControlLink.leftoverSockets().forEach(ControlLink.endMaster) }
    /// Projects with an agent working, as of the last process poll.
    private(set) var workingProjects: Set<String> = []

    init(provider: BoxProvider) {
        self.provider = provider
        self.boxes = BoxManager(provider: provider, directory: Self.directory)
    }

    // MARK: - Launch

    /// The line typed into a cloud agent's pane. Always one that runs nothing on this Mac: when
    /// the launch can't be planned, the line shows why and waits.
    func launchLine(for spec: LaunchSpec, resume: Bool, task: String?) -> String {
        forgetAttach(spec.id)
        let plan: CloudSessionPlan
        switch CloudTransport.plan(for: spec, resume: resume, task: task) {
        case .success(let made): plan = made
        case .failure(let error): return refuse(spec, "\(error)")
        }
        do {
            try install()
            let data = try JSONEncoder().encode(plan)
            try data.write(to: sessionsDir.appendingPathComponent("\(plan.sessionID).json"), options: .atomic)
        } catch {
            return refuse(spec, "couldn't write the session plan: \(error.localizedDescription)")
        }
        cloudIDs.insert(spec.id)
        CloudRegistry.add(spec.id, project: plan.project.key)
        plans[spec.id] = plan
        startWatching()
        return CloudTransport.launchLine(scriptPath: scriptPath, sessionID: plan.sessionID, mayStart: !Self.restoring)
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
            handle(sessionID: name, nonce: nonce, mayStart: request.mayStart)
        }
    }

    /// "<nonce> <use ssh> <start|attach>": only an explicit "start" may start a stopped box.
    nonisolated static func attachRequest(_ line: String) -> (nonce: String, mayStart: Bool) {
        let fields = line.split(whereSeparator: \.isWhitespace)
        return (fields.first.map(String.init) ?? "", fields.count == 3 && fields[2] == "start")
    }

    private func handle(sessionID: String, nonce: String, mayStart: Bool) {
        guard !handling.contains(sessionID + nonce) else { return }
        handling.insert(sessionID + nonce)
        let sessionsDir = sessionsDir
        Task { [weak self] in
            guard let self else { return }
            let answer: (name: String, text: String)
            do {
                let ready = try await self.prepare(sessionID: sessionID, mayStart: mayStart)
                answer = ("\(sessionID).ready.\(nonce)", ready)
            } catch {
                answer = ("\(sessionID).error.\(nonce)", "Cloud: \(error)")
                NSLog("Tako cloud: attach for \(sessionID) failed: \(error)")
            }
            try? answer.text.write(to: sessionsDir.appendingPathComponent(answer.name), atomically: true, encoding: .utf8)
            self.handling.remove(sessionID + nonce)
        }
    }

    /// Box up, bootstrap and the agent's tmux session in one command, then the ready file.
    private func prepare(sessionID: String, mayStart: Bool) async throws -> String {
        let planURL = sessionsDir.appendingPathComponent("\(sessionID).json")
        guard let data = try? Data(contentsOf: planURL), var plan = try? JSONDecoder().decode(CloudSessionPlan.self, from: data) else {
            throw BoxError.command("no session plan for \(sessionID)")
        }
        let endpoint = try await boxes.ensureRunning(plan.project, mayStart: mayStart)
        // The link first, so it is up by the time the agent's first hooks fire.
        let configURL = sshDir.appendingPathComponent("\(endpoint.boxID).config")
        try CloudTransport.sshConfig(for: endpoint).write(to: configURL, atomically: true, encoding: .utf8)
        boxIDs[plan.project.key] = endpoint.boxID
        // Off the main thread: the first token reads the Keychain, and `gh` is a process.
        let sessionID = plan.sessionID
        let (token, secrets) = await Task.detached { (HookServer.remoteToken(for: sessionID), Self.secrets()) }.value
        await leftoversEnded.value
        startLink(endpoint, configPath: configURL.path, project: plan.project)
        let home = "/home/\(endpoint.user)"
        let config = RemoteAgentConfig(port: ControlLink.boxPort, home: home)
        let bridge = BoxBootstrap.bridgeEnvironment(for: plan, token: token, port: ControlLink.boxPort)
        let result = try await provider.run(endpoint.boxID, command: BoxBootstrap.script(files: config.files()),
                                            env: BoxBootstrap.environment(for: plan, secrets: secrets, bridge: bridge, home: home),
                                            stdin: BoxBootstrap.launcher(for: plan), timeoutSeconds: 600)
        guard result.succeeded else {
            let reason = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BoxError.command("preparing the box failed" + (result.timedOut ? " (timed out)" : "") + ": " + String(reason.suffix(300)))
        }
        await boxes.markBootstrapped(plan.project, version: BoxBootstrap.version)
        // The task was for the first start only; a later recreate resumes instead.
        if result.stdout.contains("created"), plan.firstCommand != nil {
            plan.firstCommand = nil
            if let data = try? JSONEncoder().encode(plan) { try? data.write(to: planURL, options: .atomic) }
        }
        return CloudTransport.readyFile(endpoint: endpoint, session: plan.tmuxSession, configPath: configURL.path,
                                        forceSSH: CloudSettings.sshOnly)
    }

    nonisolated static func secrets(claude: () -> String? = Vault.claudeOAuthToken, github: () -> String? = Vault.githubToken) -> [String: String] {
        var secrets: [String: String] = [:]
        if let token = claude() { secrets["CLAUDE_CODE_OAUTH_TOKEN"] = token }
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
        links[endpoint.boxID] = link
        link.start()
    }

    private func stopLink(project key: String) {
        guard let id = boxIDs[key] else { return }
        links.removeValue(forKey: id)?.stop()
        panes[id] = nil
    }

    private func pollPanes() {
        for (id, link) in links where link.connected {
            Task { [weak self] in
                guard let live = await link.poll() else { return }
                self?.panes[id] = (live, Date())
            }
        }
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

    /// Projects with a cloud agent working, by hook-driven state (UserPromptSubmit and tool
    /// hooks set working; Stop sets idle). Waiting on the user is not work.
    nonisolated static func workingProjects(_ states: [(project: String, state: AgentState)]) -> Set<String> {
        Set(states.filter { $0.state == .working }.map(\.project))
    }

    /// From every process poll: notes which projects are working, shows agy's approval card as
    /// needs-input (agy says so only with OSC 9, which tmux doesn't pass on; the pane is the
    /// box's screen), and about once a minute keeps working boxes up and stops idle ones.
    func tick(_ sessions: [TerminalSession]) {
        guard !cloudIDs.isEmpty else { return }
        var byProject: [String: [UUID]] = [:]
        var states: [(project: String, state: AgentState)] = []
        for session in sessions where cloudIDs.contains(session.id) {
            guard let plan = plan(session.id) else { continue }
            byProject[plan.project.key, default: []].append(session.id)
            states.append((plan.project.key, session.state))
            if session.kind == .agy, session.state == .working,
               PromptScreen.hasDialog(session.surface.readViewport(), kind: .agy) {
                session.apply(.terminalNotification(title: "Antigravity CLI", body: "Antigravity CLI needs tool confirmation"),
                              source: "cloud screen")
            }
        }
        workingProjects = Self.workingProjects(states)
        guard !tickInFlight, Date().timeIntervalSince(lastTick) >= 60 else { return }
        lastTick = Date()
        tickInFlight = true
        let active = workingProjects
        Task { [weak self] in
            guard let self else { return }
            let stopped = await self.boxes.heartbeat(active: active)
            self.tickInFlight = false
            for key in stopped {
                self.stopLink(project: key)
                (byProject[key] ?? []).forEach(self.detachStopped)
            }
        }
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
    func detachStopped(_ id: UUID) {
        let note = "This project's box stopped after \(CloudSettings.idleMinutes) idle minutes."
        try? note.write(to: sessionsDir.appendingPathComponent("\(id.uuidString).stopped"), atomically: true, encoding: .utf8)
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
        if let key = plan?.project.key, !cloudIDs.contains(where: { self.plan($0)?.project.key == key }) { stopLink(project: key) }
        for suffix in [".json", ".stopped"] {
            try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent(spec.id.uuidString + suffix))
        }
        guard let plan else { return }
        Task { [provider, boxes] in
            guard let id = await boxes.record(for: plan.project)?.boxID, await boxes.running.contains(plan.project.key) else { return }
            _ = try? await provider.run(id, command: "tmux kill-session -t =\(plan.tmuxSession) 2>/dev/null; rm -f \"$HOME/.tako/sessions/\(plan.tmuxSession).sh\"",
                                        env: [:], stdin: nil, timeoutSeconds: 20)
        }
    }

    private func plan(_ id: UUID) -> CloudSessionPlan? {
        if let plan = plans[id] { return plan }
        let url = sessionsDir.appendingPathComponent("\(id.uuidString).json")
        let plan = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CloudSessionPlan.self, from: $0) }
        plans[id] = plan
        return plan
    }
}
