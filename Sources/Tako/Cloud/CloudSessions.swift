import Darwin
import Foundation

/// Runs cloud panes: answers each pane's attach request (box up, bootstrap, tmux session
/// ready), keeps boxes alive while their agents are active, stops idle ones and tells their
/// panes. Files under `cloud/` are the whole protocol with the pane's attach loop, so a pane
/// keeps working across Tako restarts.
@MainActor
final class CloudSessions {
    static let shared = CloudSessions(provider: makeProvider())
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
    private var lastScreens: [UUID: Int] = [:]
    private var tickInFlight = false

    init(provider: BoxProvider) {
        self.provider = provider
        self.boxes = BoxManager(provider: provider, directory: Self.directory)
    }

    // MARK: - Launch

    /// The line typed into a cloud agent's pane, or nil when the session's project is Local.
    func launchLine(for spec: LaunchSpec, resume: Bool, task: String?) -> String? {
        guard spec.kind.isAgent, CloudSettings.anyCloud else { return nil }
        let plan: CloudSessionPlan
        switch CloudTransport.plan(for: spec, resume: resume, task: task) {
        case .success(let made):
            guard CloudSettings.isCloud(projectRoot: made.projectRoot) else { return nil }
            plan = made
        case .failure(let error):
            // Only a project set to Cloud gets here with a failure worth showing.
            guard CloudSettings.forced else { return nil }
            return "printf '%s\\n' \(shellQuote("[tako] Cloud: \(error)"))\n"
        }
        do {
            try install()
            let data = try JSONEncoder().encode(plan)
            try data.write(to: sessionsDir.appendingPathComponent("\(plan.sessionID).json"), options: .atomic)
        } catch {
            return "printf '%s\\n' \(shellQuote("[tako] Cloud: couldn't write the session plan: \(error.localizedDescription)"))\n"
        }
        cloudIDs.insert(spec.id)
        startWatching()
        return CloudTransport.launchLine(scriptPath: scriptPath, sessionID: plan.sessionID)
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
        sweepRequests()
    }

    private func sweepRequests() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: requestsDir.path)) ?? []
        for name in names where !name.hasSuffix(".tmp") && UUID(uuidString: name) != nil {
            let url = requestsDir.appendingPathComponent(name)
            guard let line = try? String(contentsOf: url, encoding: .utf8) else { continue }
            try? FileManager.default.removeItem(at: url)
            let nonce = line.split(separator: " ").first.map(String.init) ?? ""
            guard nonce.range(of: "^[0-9]+-[0-9]+$", options: .regularExpression) != nil else { continue }
            handle(sessionID: name, nonce: nonce)
        }
    }

    private func handle(sessionID: String, nonce: String) {
        guard !handling.contains(sessionID + nonce) else { return }
        handling.insert(sessionID + nonce)
        let sessionsDir = sessionsDir
        Task { [weak self] in
            guard let self else { return }
            let answer: (name: String, text: String)
            do {
                let ready = try await self.prepare(sessionID: sessionID)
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
    private func prepare(sessionID: String) async throws -> String {
        let planURL = sessionsDir.appendingPathComponent("\(sessionID).json")
        guard let data = try? Data(contentsOf: planURL), var plan = try? JSONDecoder().decode(CloudSessionPlan.self, from: data) else {
            throw BoxError.command("no session plan for \(sessionID)")
        }
        let endpoint = try await boxes.ensureRunning(plan.project)
        let secrets = await Task.detached { Self.secrets() }.value
        let result = try await provider.run(endpoint.boxID, command: BoxBootstrap.script,
                                            env: BoxBootstrap.environment(for: plan, secrets: secrets),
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
        let configURL = sshDir.appendingPathComponent("\(endpoint.boxID).config")
        try CloudTransport.sshConfig(for: endpoint).write(to: configURL, atomically: true, encoding: .utf8)
        return CloudTransport.readyFile(endpoint: endpoint, session: plan.tmuxSession, configPath: configURL.path,
                                        forceSSH: CloudSettings.sshOnly)
    }

    nonisolated private static func secrets() -> [String: String] {
        var secrets: [String: String] = [:]
        if let token = Vault.claudeOAuthToken() { secrets["CLAUDE_CODE_OAUTH_TOKEN"] = token }
        if let token = Vault.githubToken() { secrets["GH_TOKEN"] = token }
        return secrets
    }

    // MARK: - Process tracking

    /// Whether a cloud pane's attach loop runs: it stands in for the agent CLI the local process
    /// poll can't see (remote state from the box comes with the bridge).
    nonisolated static func attachAlive(_ id: UUID) -> Bool {
        let pidFile = directory.appendingPathComponent("sessions/\(id.uuidString).pid")
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
        return kill(pid, 0) == 0
    }

    func isCloud(_ id: UUID) -> Bool { cloudIDs.contains(id) }

    // MARK: - Idle

    /// From the process poll; acts about once a minute. A project is active while one of its
    /// cloud agents is working or its screen changed since the last look (phase 1 has no hooks
    /// from the box; the screen is the mirror of what runs there).
    func tick(_ sessions: [TerminalSession]) {
        guard !cloudIDs.isEmpty, !tickInFlight, Date().timeIntervalSince(lastTick) >= 60 else { return }
        lastTick = Date()
        var active = Set<String>()
        var byProject: [String: [UUID]] = [:]
        for session in sessions where cloudIDs.contains(session.id) {
            guard let plan = loadPlan(session.id) else { continue }
            let key = plan.project.key
            byProject[key, default: []].append(session.id)
            let screen = session.surface.readViewport().hashValue
            let changed = lastScreens[session.id].map { $0 != screen } ?? true
            lastScreens[session.id] = screen
            if session.state == .working || changed { active.insert(key) }
        }
        tickInFlight = true
        Task { [weak self] in
            guard let self else { return }
            let stopped = await self.boxes.heartbeat(active: active)
            self.tickInFlight = false
            for key in stopped { (byProject[key] ?? []).forEach(self.detachStopped) }
        }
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
        lastScreens[spec.id] = nil
        let plan = loadPlan(spec.id)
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

    private func loadPlan(_ id: UUID) -> CloudSessionPlan? {
        let url = sessionsDir.appendingPathComponent("\(id.uuidString).json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CloudSessionPlan.self, from: $0) }
    }
}
