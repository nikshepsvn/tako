// Features live check: agents started the way a click starts them (SessionStore.launch, the pane's
// own attach loop, CloudSessions and boat), on boxes this run makes and deletes. Nobody signs in:
// StandIn takes Claude Code's place on the box, its sign-in too, and every secret is made up.
// usage: FeaturesLive <a public GitHub repo's https URL, or a checkout of one>
//        (env: HT_HOME, a new folder; XCTestConfigurationFilePath; TAKO_CLOUD_TRANSPORT=ssh)
//        LIVE_COLD=1  only a box that comes back on a new machine, in another size: 1 box, 4 minutes
//        LIVE_TEN=1   only ten agents at once, on the boxes Tako picks for them: 3 boxes, 8 minutes
//        LIVE_LINK=1  only the link between agent and Tako (FeaturesLink.swift): 1 box over mosh, 9 minutes
//        LIVE_MOVE=1  only an agent that moves from this Mac to the box and back (FeaturesMove.swift): 1 box, 9 minutes
//        LIVE_BIG=1   only two agents, one after the other, in a big project (give a repo of a gigabyte or more) with
//                     1.2 GB of files in it that git doesn't know: 1 box, 6 minutes
//        LIVE_SEARCH=1  also times Tako's two looks for unpushed work, the poll's and the one before a stop, beside a
//                     real node_modules, alone or with LIVE_COLD: no box more, 4 minutes longer
// It works in a clone of its own and never in the checkout given. At most 2 boxes, $0.25 and 8
// minutes unless said otherwise. HT_HOME/live/boxes-made lists the boxes it made, for whoever has to clean up after a kill.
// Prints PASS or FAIL for each check, then RESULT OK or RESULT FAIL.
import AppKit
import CryptoKit
import Foundation
@testable import Tako

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.dropFirst().first == MacStandIn.hold {
    while getppid() != 1 { sleep(1) }
    exit(0)
}

/// Set when this program started itself again, for the check of a crash.
let again = Again.read(ProcessInfo.processInfo.environment)
let started = again?.started ?? Date()
enum Mode: Sendable {
    case all, cold, ten, link, move, big

    /// At most so many boxes, each a request to boat that is let through.
    var boxes: Int { self == .all ? 2 : self == .ten ? 3 : 1 }
    /// Seconds after which the scenario is cut off; ending it and deleting the boxes takes up to a minute more.
    var longest: Double { self == .cold ? 600 : self == .link || self == .move ? 480 : 400 }

    /// Nil when more than one is asked for.
    static func chosen(_ environment: [String: String]) -> Mode? {
        let asked = [("LIVE_COLD", Mode.cold), ("LIVE_TEN", .ten), ("LIVE_LINK", .link), ("LIVE_MOVE", .move), ("LIVE_BIG", .big)].filter { environment[$0.0] == "1" }
        return asked.count > 1 ? nil : asked.first?.1 ?? .all
    }
}

/// An extra to a run that has the time for it.
let timesSearch = ProcessInfo.processInfo.environment["LIVE_SEARCH"] == "1"

func say(_ text: String) { print(String(format: "[%5.1fs] ", Date().timeIntervalSince(started)) + text) }
func seconds(_ from: Date, _ to: Date?) -> String { to.map { String(format: "%.1fs", $0.timeIntervalSince(from)) } ?? "never" }
func dollars(_ value: Double) -> String { String(format: "$%.5f", value) }
func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func random() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

struct Stop: Error, CustomStringConvertible {
    var description: String
    init(_ why: String) { description = why }
}

extension Pty {
    /// Without regard to spaces: mosh and tmux may move the cursor instead of writing one, and wrap a line.
    func shows(_ text: String, since mark: Int = 0) -> Bool {
        func bare(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        return bare(self.text(since: mark)).contains(bare(text))
    }
}

/// A pane with a real shell in it, without libghostty.
@MainActor
final class PaneSurface: NSView, SessionSurface {
    weak var events: TerminalSurfaceEvents?
    let pty: Pty

    /// An agent on this Mac starts in its folder and knows its session; a cloud agent's pane only reaches for the box.
    init(_ spec: LaunchSpec) {
        pty = spec.isCloud ? Pty() : Pty(folder: expandTilde(spec.cwd), extra: MacStandIn.environment(spec))
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }

    func destroy() { pty.end() }
    func sendText(_ text: String) { pty.write(text) }
    func sendReturn() { pty.write("\r") }
    func pressKey(named raw: String) -> Bool { false }
    func readViewport() -> String { readText(lastLines: 40) }
    /// Without empty lines: what tmux draws ends with all the rows below the prompt.
    func readText(lastLines lines: Int) -> String {
        pty.text().split(separator: "\n").filter { $0.contains { !$0.isWhitespace } }.suffix(lines).joined(separator: "\n")
    }
    func performBinding(_ action: String) {}
    func setOccluded(_ occluded: Bool) {}
}

/// An agent of this run, and when it was clicked.
@MainActor
struct Agent {
    var session: TerminalSession
    var pane: Pty
    var clicked: Date
    var name: String { session.label }
    var id: String { session.id.uuidString }
    var talk: String { session.spec.agentSessionId ?? "" }
    var worktree: String { session.spec.worktreeName ?? "" }
    var tmux: String { CloudTransport.tmuxSession(for: session.id) }
}

@MainActor
final class Scenario {
    let mode: Mode
    let store = SessionStore(previewSessions: [])
    let live = ControlPaths.supportDirectory.appendingPathComponent("live")
    let cloud = ControlPaths.supportDirectory.appendingPathComponent("cloud")
    /// Made up here, and told from anything real by how they begin.
    var envValue = "takolive" + random()
    var oldValues: [String] = []
    /// A `claude setup-token` token saved by an older Tako, which must stay on this Mac.
    var oldToken = "takolivetoken" + random()
    var hookKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    /// Everything that may be in no log, argument or file but its own.
    var secrets: [String] { oldValues + [envValue, oldToken] + agents.map { HookServer.remoteToken(for: $0.id) } }

    var project = CloudProject(root: "", name: "")
    var clone = URL(fileURLWithPath: "/")
    var agents: [Agent] = []
    var hooks: [String: [(event: String, prompt: String?, talk: String?, at: Date)]] = [:]
    /// How many of Tako's own times were printed.
    var timed = 0
    var envQuestions: [[String]] = []
    var questions: [String] = []
    var failures = 0
    var server: HookServer?
    var ticking: Timer?
    var sessions: CloudSessions { CloudSessions.shared }

    init(_ mode: Mode) { self.mode = mode }

    // MARK: - Saying and waiting

    func check(_ what: String, _ good: Bool, _ why: @autoclosure () -> String = "") {
        if good { return say("PASS \(what)") }
        failures += 1
        let why = why()
        say("FAIL \(what)" + (why.isEmpty ? "" : ": " + clean(why)))
    }

    /// Nothing made up to be secret is printed either: the wrapper takes it for a leak.
    func clean(_ text: String) -> String {
        secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: "<made-up secret>") }
    }

    func wait(_ limit: Double, _ done: () async -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(limit)
        while true {
            try Task.checkCancellation()
            if await done() { return true }
            guard Date() < end else { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A part that fails is one FAIL; the parts after it still run.
    func part(_ title: String, _ body: () async throws -> Void) async throws {
        say("-- " + title)
        do { try await body() } catch {
            try Task.checkCancellation()
            check(title, false, "\(error)")
        }
    }

    // MARK: - This Mac's side

    /// Everything the app would ask the user, read from their settings or their Keychain is set here
    /// for this process alone.
    func setUp() throws {
        let owner = CodexSignIn.owner(AgentAccount(id: AgentAccount.defaultID, kind: .claude, name: "").key)
        let settings: [String: Any] = [
            CloudSettings.dailyKey: 0.25, CloudSettings.idleKey: 10, CloudSettings.githubKey: false, CloudSettings.setupKey: true,
            CloudSettings.projectsKey: [String](), SignInGrants.key: ["claude/\(AgentAccount.defaultID)": owner],
        ]
        UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        guard CloudSettings.dailyDollars == 0.25, !CloudSettings.sharesGitHub, !CloudSettings.forced else { throw Stop("the run's own settings don't hold") }
        HookServer.loadRemoteSecret = { [hookKey] in SymmetricKey(data: hookKey) }
        try Vault.save(oldToken, service: Vault.claudeTokenService)
        Wire.shared.watch(secret: oldToken)
        Wire.shared.watch(secret: envValue)
        // A project's own dev server isn't started on this Mac.
        SessionLaunchPreparation.loadConfig = { _ in nil }

        let home = live.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try "Written for Tako's live check.\n".write(to: home.appendingPathComponent(".claude/CLAUDE.md"), atomically: true, encoding: .utf8)

        let key = try boatKey()
        let wire = Wire.session()
        CloudSessions.makeProvider = { BoatProvider(session: wire, apiKey: { key }) }
        sessions.carry.home = home.path
        sessions.carry.ask = { [unowned self] question in
            envQuestions.append(question.files.map(\.path))
            return Set(question.files.map(\.path))
        }
        store.confirmHandler = { [unowned self] title, _, answer in
            questions.append(title)
            // As the user would: at once, but not before the question is up.
            DispatchQueue.main.async { answer(title.hasPrefix("Start another cloud box") && self.questions.count < self.mode.boxes) }
        }
        TerminalSessionFactory.store = store
        TerminalSessionFactory.surfaceOverride = { PaneSurface($0) }

        let bridge = BridgeRouter(store: store)
        let server = HookServer(advisor: { _, _ in nil }, router: { bridge.route($0, session: $1, connection: $2) }) { [store] source, sessionID, body, sentAt in
            let hook = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            let event = hook?["hook_event_name"] as? String ?? "?", prompt = hook?["prompt"] as? String, talk = hook?["session_id"] as? String
            DispatchQueue.main.async { MainActor.assumeIsolated { self.hooks[sessionID.uppercased(), default: []].append((event, prompt, talk, Date())) } }
            store.receiveHook(source: source, sessionID: sessionID, payload: body, sentAt: sentAt)
        }
        try server.start()
        self.server = server
        Bridge.port = server.port
        ticking = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [unowned self] _ in
            MainActor.assumeIsolated {
                self.sessions.tick(self.store.sessions)
                if self.mode == .move { self.lookAround() }
            }
        }
    }

    private func boatKey() throws -> String {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", Vault.boatService, "-a", NSUserName(), "-w"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let key = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        task.waitUntilExit()
        guard !key.isEmpty else { throw Stop("no boat key in the Keychain") }
        return key
    }

    @discardableResult
    func git(_ arguments: [String], at folder: URL? = nil, _ environment: [String: String] = [:]) throws -> String {
        guard let output = Git.run(arguments, at: (folder ?? clone).path, environment: environment, trim: false, timeout: arguments.first == "clone" ? 180 : 30) else {
            throw Stop("git \(arguments.first ?? "") failed on this Mac")
        }
        return output
    }

    private func write(_ name: String, _ text: String) throws {
        let file = clone.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func writeEnv() throws { try write(".env", "LIVE_CHECK_VALUE=\(envValue)\nLIVE_CHECK_MODE=test\n") }
    var envSum: String { (try? Data(contentsOf: clone.appendingPathComponent(".env"))).map(sha256) ?? "none" }

    static let files = ["commit", "staged", "unstaged", "new"]

    /// A clone of its own, with work in it of every kind that GitHub doesn't have.
    func makeClone(of source: String) throws {
        let remote = source.hasPrefix("https://") ? source : Git.run(["remote", "get-url", "origin"], at: source) ?? ""
        guard let url = CloudTransport.httpsCloneURL(remote) else { throw Stop("\(source) has no https address to clone from") }
        let name = String((url as NSString).lastPathComponent.dropLast(".git".count))
        guard CloudTransport.isSafePathPart(name) else { throw Stop("can't name a folder after \(url)") }
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        if mode == .big {
            try makeBigClone(of: url, name)
            return try takeAsProject()
        }
        try git(["clone", "--quiet", url, name], at: live)
        clone = live.appendingPathComponent(name)
        guard try git(["ls-files", "--", ".env", "tako-live"]).isEmpty else { throw Stop("the repo tracks a .env or a tako-live folder itself") }

        for file in ["commit", "staged", "unstaged"] { try write("tako-live/\(file).txt", "\(file) \(random())\n") }
        try git(["add", "--", "tako-live"])
        try git(["commit", "--quiet", "-m", "live check: a commit nobody pushed"])
        try write("tako-live/staged.txt", "staged \(random())\n")
        try git(["add", "--", "tako-live/staged.txt"])
        try write("tako-live/unstaged.txt", "unstaged \(random())\n")
        try write("tako-live/new.txt", "new \(random())\n")
        try writeEnv()
        let status = try git(["status", "--porcelain", "--untracked-files=all", "--", "tako-live"])
        guard status == "M  tako-live/staged.txt\n M tako-live/unstaged.txt\n?? tako-live/new.txt\n" else { throw Stop("the clone isn't as this check needs it:\n\(status)") }

        try takeAsProject()
    }

    /// The box copies all of the repo. Here only the files at its top are needed, beside a lot of new ones, which take
    /// no room on the disk as nothing is written in them.
    private func makeBigClone(of url: String, _ name: String) throws {
        try git(["clone", "--quiet", "--filter=blob:none", "--depth", "1", "--sparse", url, name], at: live)
        clone = live.appendingPathComponent(name)
        guard try git(["ls-files", "--", ".env", "tako-live"]).isEmpty else { throw Stop("the repo tracks a .env or a tako-live folder itself") }
        for folder in 0..<12 {
            let place = clone.appendingPathComponent("tako-live/\(folder)")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            for file in 0..<1000 {
                let path = place.appendingPathComponent("\(file).txt").path
                guard FileManager.default.createFile(atPath: path, contents: nil), truncate(path, 100_000) == 0 else { throw Stop("can't write \(path)") }
            }
        }
        try writeEnv()
        try "/.env\n".write(to: clone.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
    }

    private func takeAsProject() throws {
        guard let root = GitInspector.query(clone.path)?.mainRoot else { throw Stop("Tako doesn't take the clone for a project") }
        project = CloudProject(root: root, name: (root as NSString).lastPathComponent)
        Wire.shared.allow(Set((1...mode.boxes).map { CloudProject.key(project.key, box: $0) }), record: live.appendingPathComponent("boxes-made"))
    }

    /// The id git gives everything in a checkout but its .env.
    private static let treeCommands = [["read-tree", "HEAD"], ["add", "-A"], ["rm", "--cached", "-q", "--ignore-unmatch", "--", ".env"], ["write-tree"]]
    func treeHere(_ folder: URL? = nil) throws -> String {
        let index = ["GIT_INDEX_FILE": live.appendingPathComponent("index-\(random())").path]
        defer { index.values.forEach { try? FileManager.default.removeItem(atPath: $0) } }
        return try Self.treeCommands.map { try git($0, at: folder, index) }.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: - The box's side

    /// `script` ends well unless something is wrong with the box itself.
    func onBox(_ box: String, _ script: String, env: [String: String] = [:], stdin: String? = nil) async throws -> String {
        var last: Error = Stop("no answer")
        for _ in 0..<3 {
            try Task.checkCancellation()
            do {
                let result = try await sessions.provider.run(box, command: script + "\ntrue\n", env: env, stdin: stdin, timeoutSeconds: mode == .move ? 20 : 60)
                guard result.succeeded else { throw Stop("exit \(result.exitCode ?? -1) \(result.stderr.suffix(200))") }
                return result.stdout
            } catch { last = error }
            try await Task.sleep(for: .seconds(1))
        }
        throw last
    }

    /// Lines of "name=value".
    func facts(_ box: String, _ script: String, stdin: String? = nil) async throws -> [String: String] {
        try await onBox(box, script, stdin: stdin).split(separator: "\n").reduce(into: [:]) { facts, line in
            if let sign = line.firstIndex(of: "=") { facts[String(line[..<sign])] = String(line[line.index(after: sign)...]) }
        }
    }

    func boxID(_ number: Int) async throws -> String {
        guard let id = await sessions.boxes.record(for: CloudProject(root: project.root, name: project.name, box: number))?.boxID else {
            throw Stop("Tako has no box \(number) for the project")
        }
        return id
    }

    func folder(_ agent: Agent) -> String { "$HOME/work/\(project.name)/.claude/worktrees/\(agent.worktree)" }

    func worktreeFacts(_ agent: Agent, _ box: String) async throws -> [String: String] {
        try await facts(box, """
        cd "\(folder(agent))" || { echo "missing=yes"; exit 0; }
        export GIT_OPTIONAL_LOCKS=0
        echo "head=$(git rev-parse HEAD)"
        echo "ahead=$(git rev-list --count HEAD --not --remotes=origin)"
        GIT_INDEX_FILE=$(mktemp -u /tmp/tako-live-index.XXXXXX); export GIT_INDEX_FILE
        git read-tree HEAD && git add -A && git rm --cached -q --ignore-unmatch -- .env && echo "tree=$(git write-tree)"
        rm -f "$GIT_INDEX_FILE"; unset GIT_INDEX_FILE
        for file in \(Self.files.joined(separator: " ")); do echo "$file=$(sha256sum < tako-live/$file.txt | cut -c1-64)"; done
        echo "status=$(git status --porcelain --untracked-files=all | tr '\\n' '|')"
        git check-ignore -q .env && echo "ignored=yes"
        [ -z "$(git ls-files -- .env)" ] && echo "untracked=yes"
        echo "mode=$(stat -c %a .env)"
        echo "env=$(sha256sum < .env | cut -c1-64)"
        cat "$HOME/\(StandIn.folder)/\(agent.talk).report"
        echo "logins=$(wc -l < "$HOME/\(StandIn.folder)/logins" | tr -d ' ')"
        """)
    }

    // MARK: - Starting agents

    /// What the New Agent button does, but for the program that answers on the box.
    func start(_ name: String) async throws -> Agent {
        var spec = LaunchSpec(label: name, kind: .claude, cwd: clone.path)
        spec.cloud = true
        CloudSessions.startedByUser(spec.id)
        Wire.shared.watch(token: HookServer.remoteToken(for: spec.id.uuidString))
        let clicked = Date()
        let session = await store.launch(spec, select: true, worktree: true)
        // Tako types the pane's line in a moment, and reads the plan after that.
        let file = cloud.appendingPathComponent("sessions/\(session.id.uuidString).json")
        guard let data = try? Data(contentsOf: file), var plan = try? JSONDecoder().decode(CloudSessionPlan.self, from: data),
              let pane = (session.surface as? PaneSurface)?.pty, pane.pid > 0 else { throw Stop("\(name) has no plan or no pane") }
        plan.command = StandIn.install(before: plan.command)
        try JSONEncoder().encode(plan).write(to: file, options: .atomic)
        // Tako's own shells say when they are at their prompt, and this plain one doesn't: without
        // this, Tako types only after 2.5 s. The app begins the start before the shell is up.
        _ = try await wait(5) { !pane.text().isEmpty }
        session.surfacePwdChanged(clone.path)
        say("     \(name): Tako took \(seconds(clicked, Date())) from the click to the pane's first line")
        let agent = Agent(session: session, pane: pane, clicked: clicked)
        agents.append(agent)
        return agent
    }

    struct Arrival {
        var attached: Date?
        var hook: Date?
        var screen: Date?
        var gaveUp = false
    }

    /// Attached with nothing after it for this long, an agent isn't coming up.
    static let silence = 30.0

    /// Until the agent's pane is attached, its first hook is in and its screen shows. `from`: a later start of the
    /// same agent. `sendsHook`: false for one that ran all along, which has nothing to say by itself.
    func arrival(_ agent: Agent, _ limit: Double, how: String = "new", from: Date? = nil, mark: Int = 0, sendsHook: Bool = true) async throws -> Arrival {
        var arrival = Arrival(), isAttached = false, news = Date()
        let from = from ?? agent.clicked, id = agent.session.id
        _ = try await wait(limit) {
            let attachedNow = CloudSessions.attached(id), known = (arrival.hook, arrival.screen)
            if attachedNow != isAttached { (isAttached, news) = (attachedNow, Date()) }
            if arrival.attached == nil, attachedNow { arrival.attached = Date() }
            if arrival.screen == nil, agent.pane.shows("\(StandIn.ready) \(how) \(agent.talk)", since: mark) { arrival.screen = Date() }
            if arrival.hook == nil { arrival.hook = hooks[agent.id]?.first { $0.at > from }?.at }
            if known != (arrival.hook, arrival.screen) { news = Date() }
            if arrival.attached != nil && (arrival.hook != nil || !sendsHook) && arrival.screen != nil { return true }
            arrival.gaveUp = isAttached && Date().timeIntervalSince(news) > Self.silence
            return arrival.gaveUp
        }
        return arrival
    }

    func cameUp(_ agent: Agent, _ arrival: Arrival, from: Date? = nil, sendsHook: Bool = true) -> Bool {
        let from = from ?? agent.clicked, good = arrival.attached != nil && (arrival.hook != nil || !sendsHook) && arrival.screen != nil
        check("\(agent.name) comes up: attached, \(sendsHook ? "first hook, " : "")its screen", good,
              (arrival.gaveUp ? "attached, then nothing for \(Int(Self.silence)) s" : "") + "\n" + paneLines(agent))
        say("     \(agent.name): attached after \(seconds(from, arrival.attached)), "
            + (sendsHook ? "first hook after \(seconds(from, arrival.hook)), " : "") + "screen after \(seconds(from, arrival.screen))")
        return good
    }

    /// A line typed into the pane, as the user types it: the agent hears it, and its hook brings the status back to this Mac.
    func typeInto(_ agent: Agent) async throws {
        let line = "live check typed " + random(), typed = Date(), mark = agent.pane.mark
        agent.pane.write(line + "\r")
        let isHeard = try await wait(30) {
            agent.pane.shows("\(StandIn.heard) \(line)", since: mark) && hooks[agent.id]?.contains { $0.prompt == line } == true && agent.session.state == .working
        }
        let hook = hooks[agent.id]?.first { $0.prompt == line }?.at
        check("a line typed into \(agent.name)'s pane reaches the agent", agent.pane.shows("\(StandIn.heard) \(line)", since: mark), "\n" + paneLines(agent))
        check("its hook reaches this Mac, and the agent shows as working", isHeard, "hook after \(seconds(typed, hook)), state \(agent.session.state)")
        say("     hook after \(seconds(typed, hook))")
    }

    func paneLines(_ agent: Agent) -> String {
        let lines = agent.pane.text().split(separator: "\n").map(String.init)
        let told = lines.filter { $0.contains("[tako]") || $0.contains("LIVE_") }
        return (told.isEmpty ? lines : told).suffix(12).map { "         " + $0.prefix(300) }.joined(separator: "\n")
    }

    /// The steps Tako itself timed, where it does: written a moment after the agent's first hook.
    func printSteps(_ count: Int) async throws {
        func starts() -> [[String: Any]] {
            let data = try? Data(contentsOf: cloud.appendingPathComponent("timings.json"))
            let times = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            return times?["starts"] as? [[String: Any]] ?? []
        }
        _ = try await wait(3) { starts().count >= timed + count }
        let new = starts().dropFirst(timed)
        timed += new.count
        for start in new {
            let steps = (start["steps"] as? [String: Int] ?? [:]).sorted { $0.value > $1.value }.map { "\($0.key) \($0.value) ms" }.joined(separator: ", ")
            say("     Tako's own times: \(start["kind"] as? String ?? "?"), \(start["total"] as? Int ?? 0) ms in all; \(steps)")
            let parts = (start["setup"] as? [String: Int] ?? [:]).sorted { $0.value > $1.value }.map { "\($0.key) \($0.value) ms" }.joined(separator: ", ")
            say("     in its setup: " + (parts.isEmpty ? "no times" : parts) + ((start["cloneTries"] as? Int).map { "; clone tries: \($0)" } ?? ""))
        }
    }

    // MARK: - The scenario

    func run(_ source: String) async throws {
        if let again {
            try setUp()
            try await part("after the crash") { try await self.afterCrash(again) }
            return lastChecks()
        }
        say("-- a clone with work of every kind")
        try makeClone(of: source)
        try setUp()
        switch mode {
        case .all:
            try await firstAgent()
            let a = agents[0]
            if timesSearch { try await part("the looks for unpushed work, timed") { try await self.timeSearch() } }
            try await part("three more at the same moment") { try await self.threeAtOnce() }
            try await part("a second box") { try await self.secondBox() }
            try await part("a web server on box 1") { try await self.webServer(a) }
            try await part("box 1 stopped and started again") { try await self.stopAndStart(a) }
        case .cold:
            say("-- an agent on a new box")
            let a = try await start("live-a")
            guard cameUp(a, try await arrival(a, 240)) else { throw Stop("without the agent there is nothing to stop") }
            try await printSteps(1)
            say("     box 1 is \(try await boxID(1))")
            rootSteps(a)
            if timesSearch { try await part("the looks for unpushed work, timed") { try await self.timeSearch() } }
            try await part("box 1 stopped, and started again when its memory is gone") { try await self.stopAndStart(a) }
        case .ten:
            try await part("ten agents at once") { try await self.tenAtOnce() }
        case .link:
            try await link()
        case .move:
            try await thereAndBack()
        case .big:
            try await part("two agents in a big project") { try await self.bigProject() }
        }
        lastChecks()
    }

    private func lastChecks() {
        let more = mode.boxes - 1, boxes = questions.filter { $0.hasPrefix("Start another cloud box") }.count
        // The first pane grants project access. A moved tab approves its own files
        // once, independently of the project, even with two failed move attempts.
        let grants = mode == .move ? 2 : 1
        check("env files once per scope (\(grants) total), another box \(more == 0 ? "never" : more == 1 ? "once" : "at most \(more) times")",
              envQuestions.count == grants && (mode == .ten ? boxes <= more : boxes == more) && (mode == .move || boxes == questions.count),
              "env files \(envQuestions.count) times; \(questions)")
        check("no secret went to boat but in standard input or a command's variables", Wire.shared.leaks.isEmpty, Wire.shared.leaks.joined(separator: ", "))
        if !Wire.shared.refused.isEmpty { say("     kept from boat: \(Wire.shared.refused.joined(separator: "; "))") }
    }

    /// Nothing else can be looked at without it, so its failure ends the run.
    /// What takes long here is the copy of the project, once for each box, and never the look at this Mac's own work.
    private func bigProject() async throws {
        let refusal = "This Mac's unpushed work can't go to the box"
        for (name, longest) in [("live-a", 150.0), ("live-b", 60)] {
            let agent = try await start(name), mark = agent.clicked
            let look = Task { @MainActor () -> Date? in try await self.wait(longest) { agent.pane.shows(refusal) } ? Date() : nil }
            guard cameUp(agent, try await arrival(agent, 300)) else { throw Stop("\(name) didn't come up") }
            let up = Date()
            let refused = try await look.value
            check("\(name)'s pane says that this Mac's work is too much, within 20 s", refused.map { $0.timeIntervalSince(mark) < 20 } == true,
                  "after \(seconds(mark, refused))\n" + paneLines(agent))
            check("\(name) is up within \(Int(longest)) s", up.timeIntervalSince(mark) < longest, "after \(seconds(mark, up))")
            say("     \(name): this Mac's work refused after \(seconds(mark, refused)), up after \(seconds(mark, up))")
            try await printSteps(1)
            try await typeInto(agent)
        }
        say("     box 1 is \(try await boxID(1))")
    }

    private func firstAgent() async throws {
        say("-- the first agent, on a new box")
        let head = try git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines), tree = try treeHere()
        let sums = try Self.files.map { sha256(try Data(contentsOf: clone.appendingPathComponent("tako-live/\($0).txt"))) }
        let a = try await start("live-a")
        guard cameUp(a, try await arrival(a, 240)) else { throw Stop("without the first agent there is nothing to look at") }
        try await printSteps(1)
        let box = try await boxID(1)
        say("     box 1 is \(box)")
        rootSteps(a)

        let there = try await worktreeFacts(a, box)
        check("the unpushed commit is in A's worktree", there["head"] == head && there["ahead"] == "1", "\(there["head"] ?? "none"), not \(head)")
        for (file, sum) in zip(Self.files, sums).dropFirst() {
            check("the \(file == "new" ? "new file" : file + " change") is there", there[file] == sum, "another content")
        }
        check("the tree has the same id as on this Mac", there["tree"] == tree, "\(there["tree"] ?? "none"), not \(tree)")
        check("the changes are uncommitted there too", there["status"] == " M tako-live/staged.txt| M tako-live/unstaged.txt|?? tako-live/new.txt|",
              there["status"] ?? "no status")
        check(".env is there, with this Mac's content", there["env"] == envSum, "another content or no file")
        check(".env is ignored by git and only its user can read it", there["ignored"] == "yes" && there["untracked"] == "yes" && there["mode"] == "600",
              "ignored \(there["ignored"] ?? "no"), untracked \(there["untracked"] ?? "no"), mode \(there["mode"] ?? "none")")
        check("the agent runs in its worktree", there["cwd"]?.hasSuffix("/.claude/worktrees/\(a.worktree)") == true, "in \(there["cwd"] ?? "none")")
        check("it was sent no sign-in, though this Mac has an old token", there["token"] == sha256(Data()), "it has one")
        check("Claude signed in once on the box", there["logins"] == "1", "\(there["logins"] ?? "no") times")
        try await lookForSecrets(a, box)
        lookForSecretsHere()
    }

    /// Only measured, so a slow one is no FAIL. Timed on the box: ssh's or boat's part comes on top. "cold" is after
    /// the kernel forgot the disk, as when a stopped box comes back.
    private func timeSearch() async throws {
        let box = try await boxID(1), file = "/tmp/tako-live-look", folder = "tako-live-modules"
        let looks = [("poll", BoxSnapshot.script(work: true)), ("search", BoxSnapshot.search)]
        for (name, script) in looks { _ = try await onBox(box, "cat >\(file)-\(name)", stdin: script) }
        let time = """
        ms() { read -r up idle </proc/uptime; echo "${up%.*}${up#*.}0"; }
        timed() { from=$(ms); sh "\(file)-$1" </dev/null >\(file).out 2>/dev/null; echo "$1-$2=$(($(ms) - from))"; grep -qx unread \(file).out && echo "$1-$2-unread=yes"; true; }
        forget() { sync; sudo -n sh -c 'echo 3 >/proc/sys/vm/drop_caches' 2>/dev/null; }
        for look in poll search; do forget && timed $look cold; timed $look warm; done

        """
        func shown(_ facts: [String: String], _ look: String) -> String {
            ["warm", "cold"].map { how in
                let key = look + "-" + how
                return (facts[key].map { "\($0) ms" } ?? "not measured") + (facts[key + "-unread"] == nil ? "" : " (it gave up)") + " " + how
            }.joined(separator: ", ")
        }
        let without = try await facts(box, time)
        say("     without node_modules: a poll with the work \(shown(without, "poll")); the full search \(shown(without, "search"))")
        let tidy = "rm -rf \"$HOME/work/\(project.name)/\(folder)\" \(file)*"
        do {
            // Real packages, in a folder of its own that git ignores. The install runs by itself, as one command on the
            // box may take a minute only.
            _ = try await onBox(box, """
            cd "$HOME/work/\(project.name)" && mkdir -p \(folder) || exit 1
            grep -qx \(folder)/ .git/info/exclude || echo \(folder)/ >> .git/info/exclude
            cd \(folder) && command -v npm >/dev/null || { echo "the box has no npm" >&2; exit 1; }
            [ -f package.json ] || echo '{"private":true}' > package.json
            [ -f started ] || { touch started; nohup sh -c 'npm install --ignore-scripts --no-audit --no-fund next react react-dom typescript webpack eslint jest @babel/preset-env >install.log 2>&1; echo $? >installed' </dev/null >/dev/null 2>&1 & }
            """)
            var ended = ""
            _ = try await wait(150) {
                try? await Task.sleep(for: .seconds(3))
                ended = (try? await onBox(box, "cat \"$HOME/work/\(project.name)/\(folder)/installed\" 2>/dev/null"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return !ended.isEmpty
            }
            guard ended == "0" else { throw Stop("npm install " + (ended.isEmpty ? "took too long" : "failed with \(ended)")) }
            let with = try await facts(box, time + "echo \"files=$(find \"$HOME/work/\(project.name)/\(folder)/node_modules\" | wc -l)\"")
            say("     beside a node_modules of \(with["files"] ?? "?") files: a poll \(shown(with, "poll")); the full search \(shown(with, "search"))")
        } catch {
            _ = try? await onBox(box, tidy)
            throw error
        }
        _ = try await onBox(box, tidy)
    }

    /// The setup's own part of a start, and whether sshd and the firewall took their settings in time.
    private func rootSteps(_ agent: Agent) {
        let missing = ["didn't load Tako's settings", "firewall didn't open for mosh"].filter { note in agent.session.timeline.contains { $0.text.contains(note) } }
        check("the box's ssh and firewall took Tako's settings", missing.isEmpty, missing.joined(separator: "; "))
    }

    private func threeAtOnce() async throws {
        // Another content, so there is something to send.
        oldValues.append(envValue)
        envValue = "takolive" + random()
        Wire.shared.watch(secret: envValue)
        try writeEnv()
        let before = Wire.shared.uploads.count, box = try await boxID(1), clicked = Date()
        async let b = start("live-b")
        async let c = start("live-c")
        async let d = start("live-d")
        let three = try await [b, c, d]
        // One after the other is fine here: each is waited for from its own click.
        var arrivals: [Arrival] = Array(repeating: Arrival(), count: 3)
        try await withThrowingTaskGroup(of: (Int, Arrival).self) { group in
            for (index, agent) in three.enumerated() { group.addTask { @MainActor in (index, try await self.arrival(agent, 120)) } }
            for try await (index, arrival) in group { arrivals[index] = arrival }
        }
        let up = zip(three, arrivals).map { cameUp($0, $1) }
        if up.allSatisfy({ $0 }), let last = arrivals.compactMap(\.screen).max() { say("     all three were up \(seconds(clicked, last)) after the first click") }
        try await printSteps(3)
        check("they share box 1", three.allSatisfy { $0.session.spec.cloudBox.map(CloudProject.number(of:)) ?? 1 == 1 },
              three.map { $0.session.spec.cloudBox ?? "none" }.joined(separator: ", "))
        let sent = Wire.shared.uploads.dropFirst(before).filter { $0.box == box }
        check("the env files went up once for the three", sent.filter { $0.kind == "env" }.count == 1, "\(sent.filter { $0.kind == "env" }.count) times")
        say("     uploads for the three: " + Dictionary(grouping: sent, by: \.kind).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", "))
        var folders: Set<String> = [], logins: Set<String> = []
        for agent in agents {
            let there = try await worktreeFacts(agent, box)
            folders.insert(there["cwd"] ?? "")
            logins.insert(there["logins"] ?? "none")
            check("\(agent.name) has a worktree of its own with the new .env", there["cwd"]?.hasSuffix("/" + agent.worktree) == true && there["env"] == envSum && there["mode"] == "600",
                  "in \(there["cwd"] ?? "none"), mode \(there["mode"] ?? "none"), .env \(there["env"] == envSum ? "the same" : "another")")
        }
        check("no two share a folder", folders.count == agents.count, "\(folders.count) folders for \(agents.count) agents")
        check("none of them had to sign in again", logins == ["1"], "\(logins.sorted()) times")
    }

    /// Every agent goes where Tako puts it, four to a standard box, and nobody waits for a box before clicking on.
    private func tenAtOnce() async throws {
        let clicked = Date(), count = 10
        var ten: [(agent: Agent, arrival: Arrival)] = []
        try await withThrowingTaskGroup(of: (Agent, Arrival).self) { group in
            for number in 1...count {
                group.addTask { @MainActor in
                    let agent = try await self.start("live-\(number)")
                    return (agent, try await self.arrival(agent, 240))
                }
            }
            for try await (agent, arrival) in group { ten.append((agent, arrival)) }
        }
        ten.sort { $0.agent.clicked < $1.agent.clicked }
        let up = ten.map { cameUp($0.agent, $0.arrival) }
        let ready = ten.compactMap { one in [one.arrival.attached, one.arrival.hook, one.arrival.screen].compactMap { $0 }.max() }.max()
        check("all \(count) are ready", up.count == count && up.allSatisfy { $0 }, "\(up.filter { $0 }.count) are")
        if up.allSatisfy({ $0 }) { say("     all \(count) were ready \(seconds(clicked, ready)) after the first click") }
        say("     questions: \(envQuestions.count) about env files, \(questions.count) about another box")
        try await printSteps(count)

        let byBox = Dictionary(grouping: ten.map(\.agent)) { $0.session.spec.cloudBox.map(CloudProject.number(of:)) ?? 1 }
        let spread = byBox.sorted { $0.key < $1.key }.map { "box \($0.key): \($0.value.map(\.name).joined(separator: " "))" }.joined(separator: "; ")
        say("     " + spread)
        let room = BoxMachine().room
        // boat's trial runs two boxes at once; the agents that find no place then share, and say why.
        let most = min(mode.boxes, try await sessions.provider.limits()?.mostBoxes ?? mode.boxes)
        if most < mode.boxes { say("     boat runs \(most) boxes at once for this account, so some agents have to share") }
        check("they are on \(most) boxes, at most \(room) on each unless boat allows no more",
              byBox.count == most && (most < mode.boxes || byBox.values.allSatisfy { $0.count <= room }), spread)
        check("each question about another box led to one", questions.count == most - 1, "\(questions.count) questions, \(most) boxes")
        var folders: Set<String> = []
        for (number, agents) in byBox.sorted(by: { $0.key < $1.key }) {
            let box = try await boxID(number)
            say("     box \(number) is \(box)")
            let sent = Wire.shared.uploads.filter { $0.box == box && $0.kind == "env" }.count
            check("the env files went up once for box \(number)", sent == 1, "\(sent) times")
            var logins: Set<String> = []
            for agent in agents {
                let there = try await worktreeFacts(agent, box)
                logins.insert(there["logins"] ?? "none")
                if let folder = there["cwd"] { folders.insert(folder) }
                check("\(agent.name) has a worktree of its own with the .env", there["cwd"]?.hasSuffix("/" + agent.worktree) == true && there["env"] == envSum
                      && there["mode"] == "600", "in \(there["cwd"] ?? "none"), mode \(there["mode"] ?? "none"), .env \(there["env"] == envSum ? "the same" : "another")")
            }
            check("Claude signed in once on box \(number)", logins == ["1"], "\(logins.sorted()) times")
            let memory = BoxMemory(try await onBox(box, BoxMemory.script).split(whereSeparator: \.isWhitespace).map(String.init))
            check("box \(number) isn't short of memory", memory?.isShort(was: false) == false, "\(memory.map { "\($0.availableMB) MB left" } ?? "it doesn't say")")
            if let memory { say("     box \(number): \(memory.availableMB) of \(memory.totalMB) MB free with \(agents.count) agents, which are small programs here and not Claude") }
        }
        check("no two share a folder", folders.count == count, "\(folders.count) folders for \(count) agents")
    }

    private func secondBox() async throws {
        let before = Wire.shared.uploads.count
        let e = try await start("live-e")
        _ = cameUp(e, try await arrival(e, 150))
        try await printSteps(1)
        let place = e.session.spec.cloudBox ?? "none"
        guard CloudProject.number(of: place) == 2 else { throw Stop("E went to \(place), not to a second box (questions: \(questions))") }
        let first = try await boxID(1), second = try await boxID(2)
        say("     box 2 is \(second)")
        check("E is on a box of its own", first != second, "both are \(first)")
        let there = try await worktreeFacts(e, second)
        check("box 2 has the env files", there["env"] == envSum && there["mode"] == "600" && there["ignored"] == "yes", "mode \(there["mode"] ?? "none")")
        check("Claude signed in once there too", there["logins"] == "1", "\(there["logins"] ?? "no") times")
        check("without a new question about them", envQuestions.count == 1, "asked \(envQuestions.count) times")
        check("and they were sent to it", Wire.shared.uploads.dropFirst(before).contains { $0.box == second && $0.kind == "env" })
        try await lookForSecrets(e, second)

        // As the Boxes list makes its rows.
        let now = Date(), key = project.projectKey
        let (records, running, ledger) = (await sessions.boxes.allRecords, await sessions.boxes.running, await sessions.boxes.ledger)
        let names = Dictionary(grouping: agents) { $0.session.spec.cloudBox ?? key }.mapValues { $0.map(\.name) }
        let rows = BoxRow.rows(records: records, running: running, ledger: ledger, names: BoxNames.all(), agents: names, now: now)
        for row in rows { say("     \(row.project): \(row.stateText), \(row.agents.joined(separator: " ")), \(dollars(row.dollarsToday)) today") }
        check("the list shows both boxes running, each with its cost", rows.count == 2 && rows.allSatisfy { $0.state == .running && $0.dollarsToday > 0 },
              "\(rows.count) rows")
        let total = ledger.spent(project: key, since: Calendar.current.startOfDay(for: now), now: now), sum = rows.reduce(0) { $0 + $1.dollarsToday }
        check("they add up for the project", abs(total - sum) < 1e-9 && total > 0, "\(dollars(sum)) in rows, \(dollars(total)) for the project")
        check("today's limit counts the same", abs(ledger.spentToday(now: now) - total) < 1e-9, dollars(ledger.spentToday(now: now)))
    }

    private func webServer(_ a: Agent) async throws {
        let box = try await boxID(1), port = 5179, page = random(), next = random()
        let www = "\"$HOME/\(StandIn.folder)/www\""
        _ = try await onBox(box, "mkdir -p \(www) && echo \(page) > \(www)/page.txt && echo \(port) > \"$HOME/\(StandIn.folder)/\(a.talk).serve\"")
        let asked = Date()
        let isSeen = try await wait(50) { a.session.boxPorts.contains(BoxPort(box: box, remote: port)) }
        check("a server on the box opens nothing on this Mac by itself", isSeen && ForwardedPorts.local(for: port, box: box) == nil)
        guard let local = await BoxPort(box: box, remote: port).open()?.port else {
            let listening = try? await onBox(box, "ss -ltnH 2>/dev/null | awk '{print $4}' | sort -u | tr '\\n' ' '")
            throw Stop("no forward for port \(port) after 50 s; the box listens on \(listening ?? "?")\n" + paneLines(a))
        }
        check("Tako opened box port \(port) as \(local) on this Mac", true)
        say("     found \(seconds(asked, Date())) after the server was asked for")
        check("the agent's card has the port", a.session.ports.contains(local), "\(a.session.ports)")
        let first = await get(local)
        check("a request from this Mac gets the page", first == page, first.isEmpty ? "no answer" : "another answer")
        _ = try await onBox(box, "echo \(next) > \(www)/page.txt")
        let second = await get(local)
        check("a file changed on the box shows in the next request", second == next, second == page ? "still the old one" : "another answer")
    }

    private func get(_ port: Int) async -> String {
        await Task.detached {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            task.arguments = ["-s", "-f", "-m", "10", "http://127.0.0.1:\(port)/page.txt"]
            task.standardOutput = pipe
            guard (try? task.run()) != nil else { return "" }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    /// What of the agents' hook tokens is in the box's RAM, and of sign-ins sent to it; names only.
    private static let tokens = "ls -d /dev/shm/tako-*.env /dev/shm/tako-hooks/*/auth 2>/dev/null"
    private static let signIns = "ls -d /dev/shm/tako-signin/*.json /dev/shm/tako-signin/.[!.]* 2>/dev/null"

    /// Tells a box that was started again from one whose memory was kept: the kernel's run, the agent's process with
    /// the moment it began, and what /dev/shm is.
    func life(_ a: Agent, _ box: String) async throws -> [String: String] {
        try await facts(box, """
        echo "boot=$(cat /proc/sys/kernel/random/boot_id)"
        pid=$(sed -n 's/^pid=//p' "$HOME/\(StandIn.folder)/\(a.talk).report")
        echo "agent=$pid since $(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)"
        echo "memory=$(findmnt -no SOURCE,FSTYPE,OPTIONS /dev/shm | tr '\\n' ' ')"
        """)
    }

    /// A sign-in as Tako sends one, for an account that doesn't exist, put there by Tako's own script.
    private func sendSignIn(_ a: Agent, _ box: String) async throws {
        let value = "takolivetoken" + random()
        Wire.shared.watch(token: value)
        oldValues.append(value)
        let signIn = BoxSignIn(kind: .codex, account: "live-check", way: .sent, secret: Secret(value))
        let said = try await onBox(box, "umask 077; mkdir -p \"/dev/shm/tako-signin/\(signIn.name).used\" && : > \"/dev/shm/tako-signin/\(signIn.name).used/\(a.tmux)\"\n("
            + BoxSignIn.renewScript + "\n)", env: signIn.environment)
        let held = try await onBox(box, Self.signIns)
        check("before the stop, a sign-in sent to the box is in RAM", said.contains("sent") && held.contains("/\(signIn.name).json"), said)
    }

    /// boat may keep a stopped box's memory or not. Either is fine, and is said; a sent sign-in must be gone in both.
    private func stopAndStart(_ a: Agent) async throws {
        let box = try await boxID(1), before = try await worktreeFacts(a, box)
        let talk = "cat \"$HOME\"/.claude/projects/*/\(a.talk).jsonl"
        let said = try await onBox(box, talk)
        let held = try await onBox(box, Self.tokens)
        check("before the stop, the agents' hook tokens are in RAM", held.contains("/tako-hooks/\(a.id)/auth"))
        try await sendSignIn(a, box)
        // Where Claude and Codex keep a sign-in made on the box; made up here.
        let logins = "for f in .claude/.credentials.json .codex/auth.json; do echo \"$f $(sha256sum < \"$HOME/$f\" | cut -c1-64) $(stat -c %a \"$HOME/$f\")\"; done"
        let kept = try await onBox(box, "umask 077; for f in .claude .codex; do mkdir -p \"$HOME/$f\"; done\n"
            + "for f in .claude/.credentials.json .codex/auth.json; do [ -e \"$HOME/$f\" ] || echo '{\"live\":\"\(random())\"}' > \"$HOME/$f\"; done\n" + logins)
        let lines = { (text: String) in text.split(separator: "\n").map(String.init) }
        let programs = lines(try await onBox(box, StandIn.which))
        say("     claude before: " + programs.joined(separator: "; "))
        let standIns = programs.filter { $0.contains(": stand-in,") }.compactMap { $0.components(separatedBy: " -> ").first }
        let old = try await life(a, box), mark = a.pane.mark
        guard old["agent"]?.range(of: #"^\d+ since \d+$"#, options: .regularExpression) != nil else { throw Stop("A's process isn't found: \(old["agent"] ?? "none")") }
        let asked = Date()
        try await sessions.stopBox(project.key)
        say("     the stop took \(seconds(asked, Date())), with the full search before it")
        let offers = try await wait(30) { a.pane.shows("Press Return to start it again", since: mark) }
        check("A's pane says that the box stopped and offers to start it", offers, "\n" + paneLines(a))

        if mode == .cold {
            // boat keeps a stopped box's machine for ten minutes or more. Another size always gets a new one.
            let isStopped = try await wait(240) { (try? await sessions.provider.info(box))?.state.isStopped == true }
            check("boat says the box has stopped", isStopped)
            CloudSettings.setBoxSize(.small, project: project.key)
        }
        defer { UserDefaults.standard.removeObject(forKey: CloudSettings.sizesKey) }

        // The box first, by itself: what Tako sends along comes only with the agent.
        let endpoint = try await sessions.boxes.ensureRunning(project, .start)
        check("the same box comes back", endpoint.boxID == box, endpoint.boxID)
        let new = try await life(a, box)
        for name in ["boot", "agent", "memory"] { say("     \(name): \(old[name] ?? "none") before, \(new[name] ?? "none") after") }
        let runsOn = old["agent"] == new["agent"] && old["boot"] == new["boot"]
        say("     " + (runsOn ? "boat kept the box's memory: A runs on" : "A ended with the stop, so it has to resume"))
        if mode == .cold {
            check("a box in another size is a new machine: a new boot, and A ended", old["boot"] != new["boot"] && !runsOn, "boat kept the old one even so")
            let size = try await sessions.provider.info(box).size
            check("it has the size that was chosen", size == .small, size?.rawValue ?? "boat doesn't say")
        }

        let signIns = try await onBox(box, Self.signIns), tokens = try await onBox(box, Self.tokens)
        check("the sent sign-in is gone from RAM", signIns.isEmpty, signIns.split(separator: "\n").joined(separator: " "))
        // Hook tokens are each agent's own and last as long as it does.
        if runsOn { say("     hook tokens in RAM: \(tokens.split(separator: "\n").count), as the agents run on") } else {
            check("so are the hook tokens", tokens.isEmpty, tokens.split(separator: "\n").joined(separator: " "))
        }
        let gone = runsOn ? oldValues.suffix(1) : secrets[...]
        let hits = try await onBox(box, "grep -rlF -f - /dev/shm 2>/dev/null", stdin: gone.joined(separator: "\n"))
        check("and every value of them", hits.isEmpty, hits.split(separator: "\n").joined(separator: " "))

        let there = try await onBox(box, logins)
        check("a sign-in made on the box is still on its disk, for its user only", there == kept && there.components(separatedBy: " 600").count == 3, there)
        let programsNow = lines(try await onBox(box, StandIn.which))
        say("     claude after: " + programsNow.joined(separator: "; "))
        if programsNow != programs, !standIns.isEmpty {
            // The box has its own Claude again, which would wait for a real person to sign in.
            _ = try await onBox(box, StandIn.restore(standIns))
            say("     the stand-in was put back: " + lines(try await onBox(box, StandIn.which)).joined(separator: "; "))
        }

        let pressed = Date(), again = a.pane.mark, how = runsOn ? "new" : "resume"
        a.pane.write("\r")
        let came = try await arrival(a, 150, how: how, from: pressed, mark: again, sendsHook: !runsOn)
        guard cameUp(a, came, from: pressed, sendsHook: !runsOn) else { return }
        if !runsOn { try await printSteps(1) }
        try await typeInto(a)
        let after = try await worktreeFacts(a, box), now = try await onBox(box, talk), last = try await life(a, box)
        if runsOn { check("A is the same process as before the stop", last["agent"] == old["agent"], "\(last["agent"] ?? "none"), not \(old["agent"] ?? "none")") }
        check("the conversation is still there, and goes on", now.hasPrefix(said) && now.count > said.count && after["how"] == how, "how: \(after["how"] ?? "none")")
        check("so is the worktree, with its commit and changes", after["head"] == before["head"] && after["tree"] == before["tree"] && after["status"] == before["status"]
              && after["tree"] != nil, after["status"] ?? "no worktree")
        check("and .env", after["env"] == envSum && after["mode"] == "600", "mode \(after["mode"] ?? "none")")
        if !runsOn {
            let sent = try await onBox(box, Self.tokens)
            check("its hook token was sent again", sent.contains("/tako-hooks/\(a.id)/auth"), "none for A")
        }
        check("the box is still signed in", after["logins"] == "1", "\(after["logins"] ?? "no") times")
        try await lookForSecrets(a, box)
    }

    // MARK: - Looking for secrets

    /// The values travel as standard input, so that the search leaves no trace of its own.
    private func lookForSecrets(_ agent: Agent, _ box: String) async throws {
        let found = try await onBox(box, """
        umask 077
        p=$(mktemp /dev/shm/tako-live.XXXXXX) || exit 4
        trap 'rm -f "$p"' EXIT
        cat > "$p"
        found() { while IFS= read -r name; do echo "found $1 $name"; done; }
        grep -qF -f "$p" "\(folder(agent))/.env" && echo control
        sudo -n true 2>/dev/null && echo sudo
        sudo -n grep -rlF -f "$p" /var/log 2>/dev/null | found "log"
        [ "$(sudo -n journalctl --no-pager -q 2>/dev/null | grep -cF -f "$p")" = 0 ] || echo "found log journal"
        sudo -n grep -lF -f "$p" /proc/[0-9]*/cmdline 2>/dev/null | found "process argument"
        { tmux show-environment -g; tmux list-sessions -F '#{session_name}' | while IFS= read -r s; do tmux show-environment -t "=$s"; done; } 2>/dev/null \\
          | grep -qF -f "$p" && echo "found tmux environment"
        grep -rlF -f "$p" "$HOME/.tako" --exclude-dir=carry 2>/dev/null | found "Tako file"
        # An agent's own token is in the file its hooks send it from.
        grep -rlF -f "$p" /dev/shm --exclude="${p##*/}" --exclude=auth 2>/dev/null | found "file in RAM"
        grep -rlF -f "$p" /tmp /var/tmp "$HOME/.claude" "$HOME/.claude.json" "$HOME"/.*history 2>/dev/null | found "file"
        [ -d "$HOME/.tako/carry" ] && echo carry
        find "$HOME"/.tako/carry -perm /077 2>/dev/null | head -n 5 | sed "s|^$HOME/|open ~/|"
        """, stdin: secrets.joined(separator: "\n"))
        let lines = found.split(separator: "\n").map(String.init), hits = lines.filter { $0.hasPrefix("found ") }
        check("the search on the box finds a value where it belongs", lines.contains("control") && lines.contains("sudo"), "it proves nothing: \(lines)")
        check("no secret in a log, a process argument, tmux's environment or a Tako file there", hits.isEmpty, hits.joined(separator: "; "))
        let open = lines.filter { $0.hasPrefix("open ") }
        check("Tako's own copy for later worktrees is only its user's to read", lines.contains("carry") && open.isEmpty,
              open.isEmpty ? "there is no ~/.tako/carry" : open.joined(separator: "; "))
    }

    private func lookForSecretsHere() {
        let values = secrets.map { Data($0.utf8) }
        let temporary = FileManager.default.temporaryDirectory
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []).filter { $0.hasPrefix("tako-carry-") }
        // The clone itself is where the value belongs.
        let mine = ((try? FileManager.default.contentsOfDirectory(atPath: ControlPaths.supportDirectory.path)) ?? []).filter { $0 != live.lastPathComponent }
        let places = left.map { temporary.appendingPathComponent($0) } + mine.map { ControlPaths.supportDirectory.appendingPathComponent($0) }
        let hits = places.flatMap { place -> [String] in
            let inside = (FileManager.default.enumerator(at: place, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []) + [place]
            return inside.filter { file in (try? Data(contentsOf: file)).map { data in values.contains { data.range(of: $0) != nil } } ?? false }.map(\.lastPathComponent)
        }
        check("nor in a Tako file on this Mac", !mine.isEmpty && hits.isEmpty, hits.joined(separator: ", "))
    }

    // MARK: - The end

    /// Deletes the boxes this run wrote down, and no other, then asks boat about each.
    func finish(_ problem: String?) async {
        if let problem { check("the run got to its end", false, problem) }
        say("-- deleting this run's boxes")
        Wire.shared.close()
        ticking?.invalidate()
        // One being made has no id yet, and mustn't be missed.
        let late = Date().addingTimeInterval(45)
        while Wire.shared.isCreating, Date() < late { try? await Task.sleep(for: .milliseconds(200)) }
        check("no box was still being made", !Wire.shared.isCreating, "its answer never came: look at boat's list")
        let made = Wire.shared.boxes
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        for session in store.sessions { session.surface.destroy() }
        if !made.isEmpty {
            let provider = sessions.provider, ledger = await sessions.boxes.ledger
            for box in made {
                for _ in 0..<3 {
                    do { try await provider.delete(box); break } catch BoxError.notFound { break } catch { say("     \(box): \(clean("\(error)"))") }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            let cost = ledger.spentToday(now: Date())
            for box in made {
                var answer = "no answer"
                let end = Date().addingTimeInterval(40)
                while answer != "gone", Date() < end {
                    do { answer = "still \(try await provider.info(box).state.rawValue)" } catch BoxError.notFound { answer = "gone" } catch { answer = "\(error)" }
                    if answer != "gone" { try? await Task.sleep(for: .seconds(2)) }
                }
                check("boat says \(box) is gone", answer == "gone", answer)
            }
            say("     cost as Tako counted it: \(dollars(cost)) for \(made.count) box\(made.count == 1 ? "" : "es")")
        }
        check("at most \(mode.boxes) box\(mode.boxes == 1 ? "" : "es")", made.count <= mode.boxes, "\(made.count)")
        say(String(format: "     %.0f seconds in all", Date().timeIntervalSince(started)))
        UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
        print(failures == 0 ? "RESULT OK" : "RESULT FAIL (\(failures))")
        fflush(stdout)
        // Nothing of the app's is waited for: its own quitting would look for sessions to save.
        _exit(failures == 0 ? 0 : 1)
    }
}

let arguments = CommandLine.arguments
let environment = ProcessInfo.processInfo.environment
let chosen = Mode.chosen(environment)
let home = ControlPaths.supportDirectory.path
let longest = (chosen?.longest ?? 0) + (timesSearch ? 240 : 0)
guard arguments.count == 2, let mode = chosen, !timesSearch || mode == .all || mode == .cold, environment["XCTestConfigurationFilePath"] != nil, environment["HT_HOME"]?.isEmpty == false,
      home != FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tako").path,
      again != nil || !["/cloud", "/live"].contains(where: { FileManager.default.fileExists(atPath: home + $0) }) else {
    print("usage: FeaturesLive <repo>, at most one of LIVE_COLD=1, LIVE_TEN=1, LIVE_LINK=1, LIVE_MOVE=1 and LIVE_BIG=1, LIVE_SEARCH=1 only alone or with LIVE_COLD=1, with HT_HOME a new folder and XCTestConfigurationFilePath set (Tests/CloudHarness/run.sh features does that)")
    exit(2)
}
// Only what is in the clone counts, not how this Mac's user has set git up.
for (name, value) in ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
                      "GIT_AUTHOR_NAME": "Live Check", "GIT_AUTHOR_EMAIL": "live@example.invalid",
                      "GIT_COMMITTER_NAME": "Live Check", "GIT_COMMITTER_EMAIL": "live@example.invalid"] { setenv(name, value, 1) }

// `NSApp` is nil until someone asks for the application, and the store reads it.
let scenario = MainActor.assumeIsolated { () -> Scenario in
    _ = NSApplication.shared
    return Scenario(mode)
}
if mode == .link { unsetenv("TAKO_CLOUD_TRANSPORT") }
if let again { MainActor.assumeIsolated { scenario.takeUp(again) } }
/// Why the run was cut short.
var cut: String?
let work = Task { @MainActor in try await scenario.run(arguments[1]) }
var ending = false
@MainActor func end(_ problem: String?) {
    guard !ending else { return }
    ending = true
    Task { @MainActor in await scenario.finish(problem) }
}
@MainActor func cutShort(_ why: String) {
    guard cut == nil, !ending else { return say("     still deleting this run's boxes") }
    cut = why
    Wire.shared.close()
    work.cancel()
    // What can't be cancelled isn't waited for much longer.
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { end(why) } }
}
Task { @MainActor in
    switch await work.result {
    case .success: end(cut)
    case .failure(let error): end(cut ?? "\(error)")
    }
}
let signals = stopSignals.map { number in
    // Caught, not ignored: what is ignored stays so in every ssh started from here.
    signal(number) { _ in }
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { cutShort("stopped by signal \(number)") } }
    source.resume()
    return source
}
// One that came while this program started itself again.
var waiting = sigset_t(), blocked = stopSignalSet()
sigpending(&waiting)
if stopSignals.contains(where: { sigismember(&waiting, $0) == 1 }) { MainActor.assumeIsolated { cutShort("stopped by a signal during the crash") } }
sigprocmask(SIG_UNBLOCK, &blocked, nil)
DispatchQueue.main.asyncAfter(deadline: .now() + longest - Date().timeIntervalSince(started)) { MainActor.assumeIsolated { cutShort("it took longer than \(Int(longest)) seconds") } }
withExtendedLifetime(signals) { RunLoop.main.run(until: Date().addingTimeInterval(longest + 180)) }
print("RESULT FAIL: the end took too long; look at \(home)/live/boxes-made")
_exit(1)
