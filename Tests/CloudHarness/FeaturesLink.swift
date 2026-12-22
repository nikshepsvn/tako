// LIVE_LINK=1: what holds an agent on a box and Tako together. Approvals and MCP calls through the
// tunnel, the time a box gets when the Mac sleeps, mosh, a link that dies, a port that is taken,
// and Tako itself crashing and starting again while the agent works on. One box.
import AppKit
import Foundation
@testable import Tako

/// What the crashed Tako's successor has to know to check it. Only this harness writes it; Tako
/// finds everything else in its own files, as after a real crash.
struct Again: Codable {
    var started: Date
    var failures: Int
    var root: String
    var name: String
    var clone: String
    var envValue: String
    var oldToken: String
    /// In place of the Keychain, where Tako keeps the secret behind the agents' tokens.
    var hookKey: Data
    var envQuestions: [[String]]
    var questions: [String]
    var spec: LaunchSpec
    var box: String
    /// The agent's process on the box.
    var ran: String
    /// The ssh that the crash leaves behind.
    var orphan: pid_t

    static let variable = "LIVE_AGAIN"
    static var file: URL { ControlPaths.supportDirectory.appendingPathComponent("live/again.json") }

    static func read(_ environment: [String: String]) -> Again? {
        guard environment[variable] == "1", let data = try? Data(contentsOf: file) else { return nil }
        try? FileManager.default.removeItem(at: file)
        unsetenv(variable)
        return try? JSONDecoder().decode(Again.self, from: data)
    }
}

/// Signals that must not get lost while one program takes the other's place.
let stopSignals = [SIGINT, SIGTERM, SIGHUP]

func stopSignalSet() -> sigset_t {
    var set = sigset_t()
    sigemptyset(&set)
    for number in stopSignals { sigaddset(&set, number) }
    return set
}

extension Scenario {
    // MARK: - Looking at this Mac

    /// Every process under the pane, by name.
    private func processes(_ agent: Agent) -> [(pid: pid_t, name: String)] {
        func under(_ parent: pid_t) -> [pid_t] { CloudSessions.childPIDs(of: parent).flatMap { [$0] + under($0) } }
        return under(agent.pane.pid).map { pid in
            var name = [CChar](repeating: 0, count: 256)
            proc_name(pid, &name, UInt32(name.count))
            return (pid, String(cString: name))
        }
    }

    private func moshes(_ agent: Agent) -> [pid_t] { processes(agent).filter { $0.name == "mosh-client" }.map(\.pid) }

    private func configPath(_ box: String) -> String { cloud.appendingPathComponent("ssh/\(box).config").path }

    /// The box by its IPv4 address where there is one: that one answers from every network.
    private func alias(_ box: String) -> String {
        let config = (try? String(contentsOfFile: configPath(box), encoding: .utf8)) ?? ""
        return config.contains("Host tako-\(box)-4\n") ? "tako-\(box)-4" : "tako-\(box)"
    }

    /// Whether this Mac reaches the box over IPv6, which mosh needs.
    private func answersOverIPv6(_ box: String) async -> Bool {
        let lines = ((try? String(contentsOfFile: configPath(box), encoding: .utf8)) ?? "").components(separatedBy: "\n")
        guard let host = lines.firstIndex(of: "Host tako-\(box)"), let name = lines[host...].first(where: { $0.hasPrefix("  HostName ") }) else { return false }
        return await BoxRoutes.connects(host: String(name.dropFirst("  HostName ".count)), port: 22, seconds: 5)
    }

    /// The pid of the link's ssh, as its control socket reports it.
    private func linkPID(_ box: String) -> pid_t? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        task.arguments = ["-F", configPath(box), "-o", "ControlPath=\(ControlLink.socketPath(boxID: box))", "-O", "check", alias(box)]
        (task.standardOutput, task.standardError, task.standardInput) = (pipe, pipe, FileHandle.nullDevice)
        guard (try? task.run()) != nil else { return nil }
        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        return said.range(of: "pid=[0-9]+", options: .regularExpression).flatMap { pid_t(said[$0].dropFirst(4)) }
    }

    private func beats(_ agent: Agent) -> Int { hooks[agent.id]?.filter { $0.prompt?.hasPrefix("beat ") == true }.count ?? 0 }

    /// Has the program in Claude's place do one of the things it knows (StandIn).
    private func tell(_ agent: Agent, _ what: String) { agent.pane.write("live do \(what)\r") }

    private func said(_ agent: Agent, _ box: String, _ what: String) async throws -> String {
        try await onBox(box, "cat \"$HOME/\(StandIn.folder)/\(agent.talk).\(what)\" 2>/dev/null")
    }

    // MARK: - Before the crash

    func link() async throws {
        say("-- an agent on a new box")
        let a = try await start("live-a")
        let came = try await arrival(a, 240)
        guard cameUp(a, came) else { throw Stop("without the agent there is nothing to look at") }
        try await printSteps(1)
        let box = try await boxID(1)
        say("     box 1 is \(box)")
        try await part("approvals and MCP calls through the tunnel") { try await self.throughTheTunnel(a, box) }
        try await part("the Mac goes to sleep") { try await self.sleep(box) }
        try await part("mosh") { try await self.mosh(a, box) }
        try await part("the link dies") { try await self.linkDies(a, box) }
        try await part("Tako crashes and starts again") { try await self.crash(a, box) }
    }

    private func throughTheTunnel(_ a: Agent, _ box: String) async throws {
        tell(a, "mcp")
        let hasStatus = try await wait(30) { a.session.agentStatus == "hello from the box" }
        check("MCP: set_status from the box shows on the agent's card", hasStatus, a.session.agentStatus ?? "no status")
        var answers = ""
        _ = try await wait(20) {
            answers = (try? await said(a, box, "mcp")) ?? ""
            return answers.contains("\"id\":4")
        }
        check("MCP: list_terminals answers with the agent", answers.contains("@live-a"), String(answers.suffix(300)))
        check("MCP: a tool that works on the Mac is refused", answers.contains("works on the user's Mac"), String(answers.suffix(300)))

        tell(a, "permission")
        let asks = try await wait(30) { a.session.state.needsAttention }
        check("approval: the question from the box shows as needing the user", asks && a.session.state.detail?.contains("make deploy") == true, "\(a.session.state)")
        _ = store.answer(a.session, .approve)
        var decision = ""
        _ = try await wait(20) {
            decision = (try? await said(a, box, "permission")) ?? ""
            return !decision.isEmpty
        }
        check("approval: the yes reaches the box", decision.contains("\"allow\""), decision.isEmpty ? "no answer there" : decision)
        let isIdle = try await wait(20) { a.session.state == .idle }
        check("approval: the agent goes on, and is idle when its turn ends", isIdle, "\(a.session.state)")

        tell(a, "agy")
        let speaks = try await wait(30) {
            let events = hooks[a.id]?.filter { $0.talk == "agy-1" }.map(\.event) ?? []
            return events.contains("UserPromptSubmit") && events.last == "Stop" && a.session.state == .idle
        }
        check("agy's hooks arrive and set the state too", speaks, "\(hooks[a.id]?.filter { $0.talk == "agy-1" }.map(\.event) ?? []), \(a.session.state)")
    }

    private func sleep(_ box: String) async throws {
        try await typeInto(agents[0])
        // Tako notes who is working with its next look at the processes.
        let isNoted = try await wait(10) { !sessions.workingProjects.isEmpty }
        check("sleep: Tako knows that an agent is at work", isNoted)
        let before = try await sessions.provider.info(box).ttlSeconds
        sessions.willSleep()
        var ttl: Int?
        for _ in 0..<8 where ttl != BoxManager.maxTTL {
            try await Task.sleep(for: .seconds(1))
            ttl = try? await sessions.provider.info(box).ttlSeconds
        }
        check("sleep: the box gets its longest time, \(BoxManager.maxTTL) s", ttl == BoxManager.maxTTL, ttl.map { "\($0) s" } ?? "boat doesn't say")
        say("     time limit \(before.map { "\($0) s" } ?? "unknown") before, \(ttl.map { "\($0) s" } ?? "unknown") after")
    }

    /// A new box gets mosh while its first agent already runs, so that pane starts over ssh and
    /// changes to mosh when it attaches again.
    private func mosh(_ a: Agent, _ box: String) async throws {
        let loop = try? String(contentsOf: cloud.appendingPathComponent("sessions/\(a.id).pid"), encoding: .utf8)
        check("no shell of this Mac is left behind the pane", loop?.trimmingCharacters(in: .whitespacesAndNewlines) == "\(a.pane.pid)", loop ?? "no loop")
        guard await answersOverIPv6(box) else {
            return say("     NOT CHECKED: mosh. This Mac can't reach the box over IPv6; the pane runs \(processes(a).map(\.name))")
        }
        if moshes(a).isEmpty {
            guard try await changeToMosh(a, box) else { return }
        } else {
            say("     the box had mosh from the start, so there was no change from ssh to see")
        }
        let first = moshes(a)
        // One that ends sooner than 30 s counts as never connected, and ssh takes over.
        try await Task.sleep(for: .seconds(32))
        check("mosh: it still holds the pane after 32 s", !first.isEmpty && moshes(a) == first, "the pane runs \(processes(a).map(\.name))\n" + paneLines(a))
        guard !first.isEmpty, moshes(a) == first else { return }
        let old = try await life(a, box), mark = a.pane.mark, killed = Date()
        first.forEach { kill($0, SIGKILL) }
        let isTold = try await wait(20) { a.pane.shows("Connection lost (exit", since: mark) }
        check("mosh: the pane says that the connection was lost", isTold, "\n" + paneLines(a))
        let isBack = try await wait(60) { CloudSessions.attached(a.session.id) && a.pane.shows("\(StandIn.ready) new \(a.talk)", since: mark) }
        check("mosh: the pane attaches again by itself", isBack, "\n" + paneLines(a))
        say("     back \(seconds(killed, Date())) after mosh was killed")
        check("mosh: over a new mosh", !moshes(a).isEmpty && Set(moshes(a)).isDisjoint(with: first), "the pane runs \(processes(a).map(\.name))")
        try await typeInto(a)
        let new = try await life(a, box)
        check("mosh: the agent is the same process", new["agent"] == old["agent"], "\(new["agent"] ?? "none"), not \(old["agent"] ?? "none")")
    }

    /// False when the pane isn't on mosh at the end.
    private func changeToMosh(_ a: Agent, _ box: String) async throws -> Bool {
        let shells = processes(a).filter { $0.name == "ssh" }.map(\.pid)
        check("mosh: on a new box the pane starts over ssh", !shells.isEmpty, "the pane runs \(processes(a).map(\.name))\n" + paneLines(a))
        check("mosh: the pane says that mosh comes with the next connection", a.pane.shows("It uses mosh the next time it connects"), "\n" + paneLines(a))
        guard !shells.isEmpty else { return false }
        let asked = Date()
        var answer = ""
        // The second file is there once the install is over, however it went.
        _ = try await wait(60) {
            answer = (try? await onBox(box, "command -v mosh-server; ls /dev/shm/tako-mosh-tried 2>/dev/null")) ?? ""
            return answer.contains("tako-mosh-tried")
        }
        let isInstalled = answer.contains("mosh-server") && answer.contains("tako-mosh-tried")
        check("mosh: it gets installed on the box", isInstalled, answer.contains("tako-mosh-tried") ? "the install ended without a mosh-server" : "not done after 60 s more")
        guard isInstalled else { return false }
        say("     installed \(seconds(asked, Date())) after the first look")

        let old = try await life(a, box), mark = a.pane.mark, killed = Date()
        shells.forEach { kill($0, SIGKILL) }
        let isTold = try await wait(20) { a.pane.shows("Connection lost (exit", since: mark) }
        check("ssh dies: the pane says that the connection was lost", isTold, "\n" + paneLines(a))
        let isBack = try await wait(60) {
            CloudSessions.attached(a.session.id) && !moshes(a).isEmpty && a.pane.shows("\(StandIn.ready) new \(a.talk)", since: mark)
        }
        check("ssh dies: the pane attaches again by itself, now over mosh", isBack, "the pane runs \(processes(a).map(\.name))\n" + paneLines(a))
        guard isBack else { return false }
        say("     over mosh \(seconds(killed, Date())) after ssh was killed")
        let new = try await life(a, box)
        check("ssh dies: the agent is the same process", new["agent"] == old["agent"], "\(new["agent"] ?? "none"), not \(old["agent"] ?? "none")")
        return true
    }

    private func linkDies(_ a: Agent, _ box: String) async throws {
        tell(a, "beats")
        let isBeating = try await wait(20) { beats(a) >= 2 }
        guard isBeating, let first = linkPID(box) else { throw Stop("no hooks every two seconds, or no ssh behind the link") }
        var before = beats(a), at = Date()
        kill(first, SIGKILL)
        let isBack = try await wait(60) { beats(a) >= before + 2 }
        let second = linkPID(box)
        check("killed link: it comes back, and hooks arrive again", isBack)
        check("killed link: over a new ssh", second != nil && second != first, "\(second.map(String.init) ?? "none"), was \(first)")
        say("     back after \(seconds(at, Date()))")
        guard let second else { return }

        // Another ssh takes the box's port in the second before the link dials again.
        let squatter = Process(), log = live.appendingPathComponent("squatter.log")
        _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        squatter.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        squatter.arguments = ["-v", "-F", configPath(box), "-N", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ControlPath=none",
                              "-R", "127.0.0.1:\(ControlLink.boxPort):127.0.0.1:9", alias(box)]
        squatter.standardInput = FileHandle.nullDevice
        squatter.standardError = try FileHandle(forWritingTo: log)
        defer { if squatter.isRunning { squatter.terminate() } }
        kill(second, SIGKILL)
        try squatter.run()
        try await Task.sleep(for: .milliseconds(900))
        before = beats(a)
        at = Date()
        let isFreed = try await wait(90) { beats(a) >= before + 2 && !squatter.isRunning }
        let tookIt = (try? String(contentsOf: log, encoding: .utf8))?.contains("remote forward success") == true
        check("taken port: something else had the box's port", tookIt, "the link was faster, so this proves nothing")
        check("taken port: the link frees it and comes back", isFreed && linkPID(box) != nil, "\(beats(a) - before) hooks since")
        check("taken port: what had it was ended", !squatter.isRunning)
        say("     back after \(seconds(at, Date()))")
    }

    /// This program starts itself again in its own place. Nothing of Tako's gets to end, stop or
    /// save anything, and the ssh of the link runs on, as after a crash. The process id stays, so
    /// whoever runs this check still has hold of it.
    private func crash(_ a: Agent, _ box: String) async throws {
        guard let orphan = linkPID(box), let ran = try await life(a, box)["agent"] else { throw Stop("no link that could be left behind") }
        let again = Again(started: started, failures: failures, root: project.root, name: project.name, clone: clone.path, envValue: envValue, oldToken: oldToken,
                          hookKey: hookKey, envQuestions: envQuestions, questions: questions, spec: a.session.spec, box: box, ran: ran, orphan: orphan)
        guard FileManager.default.createFile(atPath: Again.file.path, contents: try JSONEncoder().encode(again), attributes: [.posixPermissions: 0o600]) else {
            throw Stop("couldn't write down what the next Tako has to know")
        }
        try Task.checkCancellation()
        setenv(Again.variable, "1", 1)
        fflush(stdout)
        // The pane's terminal, the hook listener and the pipes close, as they do when a program dies.
        for fd in 3..<min(getdtablesize(), 10_240) { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        var blocked = stopSignalSet()
        sigprocmask(SIG_BLOCK, &blocked, nil)
        var words: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) } + [nil]
        execv(Bundle.main.executablePath ?? CommandLine.arguments[0], &words)
        let why = String(cString: strerror(errno))
        sigprocmask(SIG_UNBLOCK, &blocked, nil)
        unsetenv(Again.variable)
        throw Stop("this program couldn't start itself again: \(why)")
    }

    // MARK: - After it

    func takeUp(_ again: Again) {
        (failures, envValue, oldToken, hookKey) = (again.failures, again.envValue, again.oldToken, again.hookKey)
        (envQuestions, questions) = (again.envQuestions, again.questions)
        project = CloudProject(root: again.root, name: again.name)
        clone = URL(fileURLWithPath: again.clone)
        Wire.shared.takeUp([(project.key, again.box)], record: live.appendingPathComponent("boxes-made"))
    }

    func afterCrash(_ again: Again) async throws {
        let box = again.box
        check("crash: the dead Tako's ssh still holds the box's port", linkPID(box) == again.orphan, "\(linkPID(box).map(String.init) ?? "none"), not \(again.orphan)")
        Wire.shared.watch(token: HookServer.remoteToken(for: again.spec.id.uuidString))
        let clicked = Date()
        // As Tako brings back each session of its last run.
        let session = store.createRestored(await SessionLaunchPreparation.prepare(again.spec, resume: true))
        guard let pane = (session.surface as? PaneSurface)?.pty, pane.pid > 0 else { throw Stop("the agent came back without a pane") }
        let a = Agent(session: session, pane: pane, clicked: clicked)
        agents.append(a)
        let hears = try await wait(90) { beats(a) >= 2 }
        check("crash: hooks arrive again, with the token from before it", hears)
        guard cameUp(a, try await arrival(a, 120)) else { return }
        let works = try await wait(20) { session.state == .working }, rests = try await wait(20) { session.state == .idle }
        check("crash: they set the state", works && rests, "\(session.state)")
        // Still this process's child, so it stays in the list until it is waited for.
        var status: Int32 = 0, isGone = false
        _ = try await wait(20) {
            isGone = isGone || waitpid(again.orphan, &status, WNOHANG) == again.orphan || kill(again.orphan, 0) != 0
            return isGone
        }
        let new = linkPID(box)
        check("crash: the ssh left behind was ended and replaced", isGone && new != nil && new != again.orphan, "\(isGone ? "ended" : "still there"), now \(new.map(String.init) ?? "none")")
        let now = try await life(a, box)["agent"]
        check("crash: the same agent ran on", now == again.ran, "\(now ?? "none"), not \(again.ran)")
        try await typeInto(a)

        let isSeen = try await wait(20) { sessions.remoteAlive(session.id) }
        let mark = pane.mark, loop = pane.pid
        tell(a, "leave")
        let isOver = try await wait(30) { pane.shows("Press Return to open it again", since: mark) }
        check("the agent ends: its pane says so and offers to open it again", isOver && !CloudSessions.attached(session.id), "\n" + paneLines(a))
        let isMissed = try await wait(40) { !sessions.remoteAlive(session.id) }
        check("the agent ends: Tako's look at the box sees it gone", isSeen && isMissed && kill(loop, 0) == 0)
        session.surface.destroy()
        let pidFile = cloud.appendingPathComponent("sessions/\(a.id).pid").path
        let isClosed = try await wait(5) { !FileManager.default.fileExists(atPath: pidFile) }
        check("closing the pane ends its loop", isClosed)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        let isEnded = try await wait(5) { linkPID(box) == nil }
        check("quitting Tako ends the link", isEnded)
    }
}
