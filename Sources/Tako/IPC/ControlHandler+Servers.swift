import Foundation

/// The servers agents start, restart and stop. Each reply says what became of the command, since
/// an agent told only "started" goes on to test a page nothing serves.
extension ControlHandler {
    /// A command an agent wants run as a server runs outside its own permission checks, so the
    /// user confirms it in the app first.
    func startServerForAgent(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let agent = callerAgent, let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return reply(.failure("a server needs a command"))
        }
        // An agent CLI run as a server gets none of Tako's hooks: no state, no messages, no sleep.
        let program = (command.split(separator: " ").first.map(String.init) ?? "") as NSString
        if SessionKind.agentAdapters.contains(where: { $0.command == program.lastPathComponent }) {
            return reply(.failure("that's an agent, not a server: resume a conversation with reopen_session (conversation, folder), or start one with start_agent"))
        }
        let folder = Self.serverFolder(request.cwd, of: agent)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            return reply(.failure("no folder at \(abbreviateHome(folder)). Pass cwd as an absolute path, or relative to \(abbreviateHome(agent.spec.workPath))"))
        }
        if let running = store.runningServer(command, in: folder) {
            return store.reportServer(running, did: "already runs that command", limit: 0, reply: reply)
        }
        let label = normalizeLabel(request.label ?? "")
        store.askUser(
            "@\(agent.label) wants to start a server",
            "\(label.isEmpty ? "" : "@\(label) · ")\(abbreviateHome(folder))\n\n\(command)",
            key: "server|\(agent.id)|\(folder)|\(command)", call: request.call,
            declined: "the user declined to start that server", reply: reply
        ) { [store] respond in
            var spec = LaunchSpec(label: label, kind: .server, cwd: folder, command: command)
            if spec.labelSource == .user { spec.labelSource = .agent }
            spec.startedBy = agent.id
            store.reportServer(store.create(spec, select: false), did: "started", reply: respond)
        }
    }

    /// The folder a server runs in: the agent's own by default, which for one in a worktree is the
    /// worktree. From the main checkout it would serve code the agent isn't changing.
    static func serverFolder(_ given: String?, of agent: TerminalSession) -> String {
        let own = agent.spec.workPath
        guard let given = given?.trimmingCharacters(in: .whitespaces), !given.isEmpty else { return own }
        let path = expandTilde(given)
        return ((path.hasPrefix("/") ? path : (own as NSString).appendingPathComponent(path)) as NSString).standardizingPath
    }

    func restartServerForAgent(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let target = resolve(request.target) else { return reply(notFound(request.target)) }
        guard target.kind == .server else { return reply(.failure("agents can only restart servers")) }
        target.restart()
        store.reportServer(target, did: "restarted", reply: reply)
    }

    /// An agent may end what it started, and only that: the user's servers and other agents' stay.
    func stopServerForAgent(_ request: ControlRequest) -> ControlResponse {
        guard let agent = callerAgent else { return .failure("stop_server works from inside an agent terminal") }
        guard let target = resolve(request.target) else { return notFound(request.target) }
        guard target.kind == .server else {
            return .failure("@\(target.label) is a \(target.kind.displayName.lowercased()), not a server")
        }
        guard target.spec.startedBy == agent.id || target.spec.owner == agent.id else {
            return .failure("you didn't start @\(target.label), so it stays. Ask the user, or whoever started it, to stop it")
        }
        store.close(target)
        return .success(text: "stopped @\(target.label) and closed its terminal")
    }

    /// One line for an agent deciding whether to start something heavy.
    static func machineLine(_ steward: Steward) -> String {
        let jobs = steward.heavyJobs
        var load = [0.0]
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let measured = getloadavg(&load, 1) == 1 ? String(format: ", load %.0f on %d cores", load[0], cores) : ""
        let waiting = jobs.waiting > 0 ? ", \(jobs.waiting) waiting" : ""
        return "This Mac: memory pressure \(MemoryPressure.current().rawValue)\(measured), heavy jobs \(jobs.running) of \(jobs.slots)\(waiting)."
    }
}

extension SessionStore {
    /// How long a start waits for a port or an exit before saying "no port yet".
    static let serverWait: TimeInterval = 15

    /// A live server already running `command` in `folder`.
    func runningServer(_ command: String, in folder: String) -> TerminalSession? {
        sessions.first { session in
            guard session.kind == .server, session.spec.command == command, session.spec.workPath == folder else { return false }
            if case .exited = session.state { return false }
            return true
        }
    }

    /// Replies once `server` listens on a port, exits, or `limit` passes.
    func reportServer(_ server: TerminalSession, did: String, limit: TimeInterval = SessionStore.serverWait,
                      since start: Date = Date(), reply: @escaping (ControlResponse) -> Void) {
        let waited = Date().timeIntervalSince(start)
        if let outcome = serverOutcome(server, did: did, portsCount: server.portsSeen.areCurrent, waited: waited >= limit ? limit : nil) { return reply(outcome) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return reply(.failure("Tako is closing")) }
                self.reportServer(server, did: did, limit: limit, since: start, reply: reply)
            }
        }
    }

    /// What to say about `server` now, or nil to keep waiting. `waited` is set once the wait is
    /// over. `portsCount`: the ports seen are the new process's (`PortsSeen`).
    func serverOutcome(_ server: TerminalSession, did: String, portsCount: Bool, waited: TimeInterval?) -> ControlResponse? {
        let name = "@\(server.label)", folder = abbreviateHome(server.spec.workPath)
        guard sessions.contains(where: { $0 === server }) else { return .failure("\(name) was closed before it came up") }
        var response: ControlResponse
        if case .exited(let code) = server.state {
            let last = LogTail.lines(recentOutput(of: server, lines: 40)).suffix(10).joined(separator: "\n")
            response = .failure("\(name) exited (\(code)) in \(folder)." + (last.isEmpty ? " It printed nothing." : " Its last lines:\n\(last)")
                + "\nFix the cause, then use restart_server.")
        } else if portsCount, !server.ports.isEmpty {
            let addresses = server.ports.map { "http://localhost:\($0)" }.joined(separator: ", ")
            response = .success(text: "\(name) \(did) and listens on \(addresses), in \(folder)")
        } else if let waited, !portsCount {
            response = .success(text: "\(name) \(did) and is running in \(folder), but Tako can't tell its port yet: "
                + "the process it replaced may still be on its way out. Check server_logs, or wait_for its ready line with pattern")
        } else if let waited {
            response = .success(text: "\(name) \(did) and is running in \(folder), but has opened no port\(waited > 0 ? " after \(Int(waited)) s" : ""). "
                + "If it should serve one, check server_logs, or wait_for its ready line with pattern")
        } else {
            return nil
        }
        response.session = server.info()
        return response
    }
}
