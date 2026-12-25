import Foundation

/// The box's end of a move: what is started, filled, checked and ended there, and in which order.
/// CloudSessions lends the connections (`Host`) and decides nothing, so tests drive all of this with
/// a box played by a folder.
@MainActor
final class MoveBoxes {
    /// What only the running app has.
    struct Host {
        /// From `hold` to `release` the box counts as at work, so nothing stops it.
        var hold: (CloudProject) -> Void
        var release: (CloudProject) -> Void
        /// Tako's link to a box that is up, for the agent's hooks and the conversation.
        var link: (BoxEndpoint, CloudProject) async throws -> BoxShell
        /// The session's agent on that box may reach Tako from now on; `forget` ends that.
        var admit: (UUID, CloudProject) -> Void
        var forget: (UUID) -> Void
        var note: (CloudSessionPlan, String) -> Void
        /// Whether a box could copy this project from GitHub; may ask for the agent with that id, and
        /// throws why not. Before a box starts, as for a new agent.
        var mayRead: (UUID, CloudProject) async throws -> Void
        /// How the agent's account signs in on a box; may ask, so it comes before a box starts.
        var signIn: (LaunchSpec) async -> BoxSignIn?
        /// The last look before a sign-in goes to a box: the user may have stopped sharing it.
        var lastCheck: (CloudSessionPlan, BoxSignIn?, String) -> BoxSignIn? = { _, signIn, _ in signIn }
        /// The agent runs on that box with that sign-in.
        var signedIn: (CloudSessionPlan, BoxSignIn, String) -> Void
        /// Somebody is at the Mac to be asked about env files.
        var isAttended: () -> Bool
        var token: @Sendable (String) -> String
        var secrets: @Sendable () -> [String: String]
        var plan: (LaunchSpec) async throws -> CloudSessionPlan
        var history: (LaunchSpec) async -> MoveHistory
        var agent: (UUID) -> Agent
        /// For the agent's card.
        var tell: (UUID, String) -> Void
        var journal: MoveJournal
        var home: (BoxEndpoint) -> String = { "/home/\($0.user)" }
    }

    private let provider: BoxProvider
    private let boxes: BoxManager
    private let carry: CloudCarry
    private let host: Host
    /// The box one move has reached. Another move may lose or replace the project's box, and this one
    /// still knows where its own things are. The connection to a box is one for all (`Host.link`).
    private final class Stay {
        var at: BoxEndpoint?
        func box() throws -> String {
            guard let at else { throw MoveFailure("the box isn't up") }
            return at.boxID
        }
    }

    /// Clean-ups by the box's key, one after the other.
    private var tidying: [String: Task<Void, Never>] = [:]
    /// Moves that need a box, by its key, from before it is up.
    private var atWork: [String: Int] = [:]
    /// Moves the user just clicked that wait for a box, by its key: they can be asked what more it costs.
    private var clicked: [String: Int] = [:]
    /// Moves that want a box, each by an id of its own (`BoxManager.up`): that some agent has a pane
    /// on the box, or on the way home the moving one, is no reason to start it.
    private var asking: Set<UUID> = []
    /// Agents whose start on a box was sent and never answered: they may still appear there.
    private var unanswered: Set<String> = []

    init(provider: BoxProvider, boxes: BoxManager, carry: CloudCarry, host: Host) {
        (self.provider, self.boxes, self.carry, self.host) = (provider, boxes, carry, host)
    }

    /// `mayStart`: the user saw the price and clicked. Without it a box that is stopped stays so.
    func places(mayStart: Bool, for session: UUID) -> MovePlaces {
        let move = UUID(), stay = Stay()
        return MovePlaces(
            signIn: host.signIn,
            mayRead: { project in
                // It has its clone.
                guard await self.boxes.record(for: project)?.bootstrapVersion == nil else { return }
                try await self.host.mayRead(session, project)
            },
            reach: { project in
                let (endpoint, shell) = try await self.reach(project, mayStart: mayStart, by: move)
                stay.at = endpoint
                // Before the move asks which names are taken.
                await self.tidy(project, for: session)
                return shell
            },
            leave: { project in
                self.asking.remove(move)
                self.leave(project)
            },
            run: { _, script, env in
                let check = script == MoveScripts.startupStatus || script == MoveScripts.folderQuestion
                return try await self.provider.run(try stay.box(), command: script, env: env, stdin: nil, timeoutSeconds: check ? 6 : 600)
            },
            preflight: { kind, signIn, plan in
                if signIn?.way == .sent {
                    guard let plan else { throw MoveFailure("no destination for the shared sign-in") }
                    let approved = self.host.lastCheck(plan, signIn, try stay.box())
                    try await self.probe(kind, signIn: approved, at: stay)
                } else {
                    try await self.probe(kind, signIn: signIn, at: stay)
                }
            },
            fill: { try await self.fill($0, with: $1, signIn: $2, at: stay) },
            start: { try await self.start($0, signIn: $1, at: stay) },
            end: { plan, retry in
                guard let id = UUID(uuidString: plan.sessionID) else { return }
                if retry { self.carry.rememberSessionEnvForRetry(plan) }
                else { self.carry.forgetSessionEnv(plan) }
                await self.end(id, on: plan.project)
            },
            cancelSessionEnv: { self.carry.cancelSessionEnv($0) },
            undo: { await self.undo($0, $1, at: stay) },
            letGo: host.forget, plan: host.plan, history: host.history)
    }

    func isAtWork(on key: String) -> Bool { atWork[key] != nil }

    /// Whether the move that asks for a box under that id still wants it.
    func isAsking(_ id: UUID) -> Bool { asking.contains(id) }

    /// Whether a move that may start the box with that key still waits for it.
    func mayAsk(on key: String) -> Bool { clicked[key] != nil && isAtWork(on: key) }

    private func leave(_ project: CloudProject) {
        atWork[project.key] = atWork[project.key].flatMap { $0 > 1 ? $0 - 1 : nil }
        host.release(project)
    }

    /// The box up and linked. Pair with `leave`, also after a failure.
    private func reach(_ project: CloudProject, mayStart: Bool, by move: UUID) async throws -> (BoxEndpoint, BoxShell) {
        host.hold(project)
        atWork[project.key, default: 0] += 1
        asking.insert(move)
        if mayStart { clicked[project.key, default: 0] += 1 }
        defer { if mayStart { clicked[project.key] = clicked[project.key].flatMap { $0 > 1 ? $0 - 1 : nil } } }
        let endpoint: BoxEndpoint
        do { endpoint = try await boxes.ensureRunning(project, mayStart ? .start : .attach, by: move) } catch BoxError.stopped {
            throw MoveFailure("its cloud box is stopped, and you haven't agreed to what starting it costs")
        } catch BoxError.extraStart(let dollars, let reason, false) {
            // Its own words send the user to a pane, which a move doesn't have.
            throw MoveFailure("starting its box costs \(CloudSettings.dollars(dollars)) extra, because \(reason). Nothing was started. "
                + "Move it again when you are at this Mac and not in Phone Mode, to be asked")
        }
        return (endpoint, try await host.link(endpoint, project))
    }

    /// New boxes have the provider CLI but no Tako wrapper or per-account folder yet.
    /// Prepare just those so the same login command works even when the first move stops here.
    private func probe(_ kind: SessionKind, signIn: BoxSignIn?, at stay: Stay) async throws {
        guard let endpoint = stay.at else { throw MoveFailure("the box isn't up") }
        if let signIn, signIn.kind != kind || !CloudTransport.isSafePathPart(signIn.account) {
            throw MoveFailure("the cloud account isn't valid for this agent")
        }
        let config = RemoteAgentConfig(port: ControlLink.boxPort, home: host.home(endpoint))
        guard let wrapper = config.files().first(where: { $0.path == config.binDirectory + "/" + kind.rawValue }) else {
            throw MoveFailure("there's no cloud launcher for \(kind.displayName)")
        }
        let sharedCodex = signIn?.way == .sent && kind == .codex
        if sharedCodex, signIn?.environment["TAKO_CODEX_TOKEN"] == nil, signIn?.environment["TAKO_CODEX_KEY"] == nil {
            throw MoveFailure("Codex needs a fresh sign-in on this Mac. Check Settings › Accounts, then retry")
        }
        let prepare = """
        #!/bin/sh
        fail() { echo "$*" >&2; exit 1; }
        [ "$HOME" = \(shellQuote(config.home)) ] || fail "unexpected cloud home folder"
        unset TAKO_REPLACE TAKO_SIGNIN
        \(BoxBootstrap.install([wrapper]))
        \(sharedCodex ? BoxSignIn.probeCodex : BoxSignIn.setup)
        """
        try await checkSignIn(signIn, kind: kind, on: endpoint.boxID, prepare: prepare)
    }

    /// The clone, the agent's folder with `work` in it, the user's setup and env files as for a new
    /// agent, and nothing started. Throws when the agent couldn't sign in there.
    private func fill(_ plan: CloudSessionPlan, with work: LocalWork, signIn: BoxSignIn?, at stay: Stay) async throws -> BoxCommandResult {
        let box = try stay.box(), host = host
        let agreed = signIn
        let signIn = host.lastCheck(plan, agreed, box)
        if signIn?.way != agreed?.way {
            try await probe(plan.kind ?? .claude, signIn: signIn, at: stay)
        }
        let say: CloudCarry.Note = { host.note(plan, BoxText.printable($0)) }
        let load = await carry.gather(plan, attended: host.isAttended(), note: say)
        var sent: CloudCarry.Sent?, output: String?
        defer { carry.finish(plan, sent: sent, output: output, note: say) }
        // Work and setup use separate upload folders. Avoid serializing their round trips.
        async let upload = CarryUpload(provider: provider, boxID: box).send(work.parcel, session: plan.tmuxSession)
        let rest = await carry.send(load, plan: plan, to: box, note: say)
        sent = rest
        let parcel = try await upload
        if rest.sessionEnvFailed { throw MoveFailure("the approved env files couldn't be sent") }
        // An earlier copy of this agent, from before it last moved back, ends first.
        let extra = BoxCarry.environment([parcel] + rest.parcels).merging(["TAKO_HOLD": "1"]) { $1 }
        let confirmed = host.lastCheck(plan, signIn, box)
        guard confirmed?.way == signIn?.way else { throw MoveFailure("sign-in sharing changed during the move. Retry with the current account") }
        let result = try await setUp(plan, signIn: confirmed, at: stay, extra: extra, ending: plan.tmuxSession)
        output = result.stdout
        return result
    }

    /// A box asks for a sign-in on the agent's own screen, which nobody would see during a move.
    private func checkSignIn(_ signIn: BoxSignIn?, kind: SessionKind, on box: String, prepare: String? = nil) async throws {
        var env = signIn?.environment ?? [:]
        env["TAKO_MOVE_KIND"] = kind.rawValue
        let command = (prepare.map { $0 + "\n" } ?? "") + MoveScripts.signedIn
        let said = try await provider.run(box, command: command, env: env, stdin: nil, timeoutSeconds: 60)
        switch MoveScripts.answer("signed", in: said.stdout)?.first {
        case "0": return
        case "1":
            let account = signIn.map { $0.account == AgentAccount.defaultID ? "" : " to the account “\($0.account)”" } ?? ""
            if signIn?.way != .sent {
                var failure = MoveFailure("\(kind.displayName) isn't signed in\(account) on its cloud box yet. Choose Sign In on the session, then Retry Move")
                failure.login = MoveLogin(box: box, kind: kind, account: signIn?.account ?? AgentAccount.defaultID)
                throw failure
            }
            throw MoveFailure("the cloud box couldn't use this Mac's \(kind.displayName) sign-in. Sign in\(account) again on this Mac, then choose Retry Move")
        case "127": throw MoveFailure("\(kind.displayName) isn't installed on the cloud box")
        default: throw MoveFailure("the box couldn't say whether \(kind.displayName) is signed in there")
        }
    }

    private func start(_ plan: CloudSessionPlan, signIn: BoxSignIn?, at stay: Stay) async throws {
        guard let id = UUID(uuidString: plan.sessionID) else { throw MoveFailure("there is no session to start") }
        let box = try stay.box(), agreed = signIn
        let signIn = host.lastCheck(plan, agreed, box)
        if signIn?.way != agreed?.way { try await checkSignIn(signIn, kind: plan.kind ?? .claude, on: box) }
        host.admit(id, plan.project)
        _ = try await setUp(plan, signIn: signIn, at: stay)
        if let signIn { host.signedIn(plan, signIn, box) }
    }

    /// Never starts a box: the move has reached it, and one that stopped since is a failure.
    private func setUp(_ plan: CloudSessionPlan, signIn: BoxSignIn?, at stay: Stay, extra: [String: String] = [:], ending: String? = nil) async throws -> BoxCommandResult {
        guard let endpoint = stay.at else { throw MoveFailure("the box isn't up") }
        // Asks boat: what Tako remembers may be older than the box's end.
        guard try await boxes.up(plan.project, .attach, fresh: true).id == endpoint.boxID else { throw MoveFailure("the project has another box now") }
        let mine = await Task.detached { [id = plan.sessionID, token = host.token, secrets = host.secrets] in (token: token(id), secrets: secrets()) }.value
        let record = await boxes.record(for: plan.project), home = host.home(endpoint)
        // What this run is asked to end, and so all it may be taken to have ended.
        let others = (record?.ended ?? []).filter { $0 != plan.tmuxSession && CloudTransport.isSafePathPart($0) }
        var env = BoxBootstrap.environment(for: plan, secrets: mine.secrets, signIn: signIn,
                                           bridge: BoxBootstrap.bridgeEnvironment(for: plan, token: mine.token, port: ControlLink.boxPort),
                                           home: home, ended: others)
        if let ending { env["TAKO_END"] = (others + [ending]).joined(separator: " ") }
        let starts = extra["TAKO_HOLD"] == nil
        if starts { unanswered.insert(plan.tmuxSession) }
        let answer = try await BoxSetup(provider: provider, boxID: endpoint.boxID)
            .answer(BoxBootstrap.script(files: RemoteAgentConfig(port: ControlLink.boxPort, home: home).files()), env: env.merging(extra) { $1 },
                 stdin: BoxBootstrap.launcher(for: plan), isSetUp: record?.bootstrapVersion == BoxBootstrap.version)
        if starts { unanswered.remove(plan.tmuxSession) }
        // Throws when the script failed; then all of it stays to be ended by the next one.
        let result = try BoxSetup.checked(answer)
        await boxes.markBootstrapped(plan.project, version: BoxBootstrap.version)
        await boxes.ended(others, project: plan.project)
        // "attached" instead of "held" is an earlier copy that wouldn't end.
        if let ending, BoxBootstrap.said("held", in: result.stdout) { await boxes.ended([ending], project: plan.project) }
        return result
    }

    /// Takes what a move packed off a box where the agent goes on. A box that is stopped loses it when
    /// the agent starts there again (BoxBootstrap). Starts no box.
    @discardableResult
    func clear(_ id: UUID, on project: CloudProject) async -> Bool {
        guard let box = await boxes.record(for: project)?.boxID, await boxes.running.contains(project.key) else { return false }
        let ran = try? await provider.run(box, command: MoveScripts.clear, env: ["TAKO_SESSION": CloudTransport.tmuxSession(for: id), "TAKO_REPO_NAME": project.name], stdin: nil, timeoutSeconds: 20)
        return ran?.succeeded == true
    }

    // MARK: - What a move left

    /// An agent as it is now.
    enum Agent {
        case at(LaunchSpec), moving(from: LaunchSpec), closed
        /// This build couldn't read the saved agents, so it may live anywhere.
        case unknown
    }

    enum Left: Equatable {
        case nothing
        /// Something in it is nowhere else, so it isn't Tako's to delete.
        case work
        /// The box couldn't be asked.
        case unknown
    }

    private func undo(_ record: MoveRecord, _ env: [String: String], at stay: Stay) async -> Left {
        // Nothing was sent.
        guard let box = stay.at?.boxID else { return .nothing }
        if record.direction == .toBox { return await takeBack(record, from: box) }
        let ran = try? await provider.run(box, command: MoveScripts.clear, env: env, stdin: nil, timeoutSeconds: 120)
        guard ran?.succeeded != true else { return .nothing }
        leave(record)
        return .unknown
    }

    private func leave(_ record: MoveRecord) {
        do { try host.journal.leave(record) } catch { EventLog.record("error", "couldn't write down what a move left on a box: \(error)") }
    }

    /// That box is reached: what earlier moves couldn't take away there goes now. `mover`: the agent
    /// whose move is about to begin there, which waits for this. No other one that is on its way is
    /// touched, since its new copy can look just like the old.
    func tidy(_ project: CloudProject, for mover: UUID? = nil) async {
        let key = project.key, before = tidying[key]
        guard before != nil || host.journal.leftBehind().contains(where: { $0.project.key == key }) else { return }
        let task = Task { @MainActor in
            await before?.value
            for record in host.journal.leftBehind() where record.project.key == key { await tidy(record, for: mover) }
        }
        tidying[key] = task
        await task.value
        if tidying[key] == task { tidying[key] = nil }
    }

    private func tidy(_ record: MoveRecord, for mover: UUID?) async {
        var spec: LaunchSpec?
        switch host.agent(record.session) {
        case .unknown: return
        case .moving where record.session != mover: return
        // On its way home it still runs on the box.
        case .moving(let now), .at(let now): spec = now
        case .closed: break
        }
        guard record.direction == .toBox else {
            if await clear(record.session, on: record.project) { host.journal.forget(record) }
            return
        }
        // On another of the project's boxes it is no reason to keep this one's copy, whatever its folder is called.
        let lives = spec?.isCloud == true && (spec?.cloudBox.map(CloudProject.number(of:)) ?? 1) == record.project.box
        if let spec, lives, CloudTransport.worktreeFolder(for: spec) == record.copied?.path { return host.journal.forget(record) }
        switch await takeBack(record, isAgentThere: lives) {
        case .unknown: return
        case .nothing: host.tell(record.session, "The copy of its work that a move had left on the box is gone")
        case .work: host.tell(record.session, record.changedOnBox)
        }
        host.journal.forget(record)
    }

    /// Takes away what a move that was cut off or failed had copied to a box, as long as all of it is on this Mac
    /// or GitHub too. What can't be asked now is tried again later. Starts no box. `isAgentThere`: the
    /// agent itself runs on that box by now, in another folder, and isn't ended.
    func takeBack(_ record: MoveRecord, isAgentThere: Bool = false) async -> Left {
        guard let box = await boxes.record(for: record.project)?.boxID else { return .nothing }
        guard await boxes.running.contains(record.project.key) else {
            leave(record)
            return .unknown
        }
        return await takeBack(record, from: box, isAgentThere: isAgentThere)
    }

    private func takeBack(_ record: MoveRecord, from box: String, isAgentThere: Bool = false) async -> Left {
        guard let copied = record.copied, let talk = record.old.agentSessionId else { return record.new == nil ? .nothing : .work }
        let project = record.project
        var env = ["TAKO_REPO_NAME": project.name, "TAKO_SESSION": CloudTransport.tmuxSession(for: record.session), "TAKO_TALK": talk,
                   "TAKO_WT_PATH": copied.path, "TAKO_WT_BRANCH": copied.branch, "TAKO_AT": "\(copied.commit) \(copied.tree)", "TAKO_TALK_SUM": copied.talk]
        env["TAKO_MOVE_KIND"] = record.old.kind.rawValue
        env["TAKO_ROLLOUT"] = copied.rollout
        env["TAKO_CLAUDE_HOME"] = copied.claudeHome
        if isAgentThere { env["TAKO_LIVES"] = "1" }
        let ran = try? await provider.run(box, command: MoveScripts.takeBack, env: env, stdin: nil, timeoutSeconds: 180)
        if let ran, ran.succeeded {
            if BoxBootstrap.said("gone", in: ran.stdout) { return .nothing }
            if BoxBootstrap.said("differs", in: ran.stdout) { return .work }
        }
        leave(record)
        return .unknown
    }

    /// Ends the box's copy of an agent that lives on this Mac. Written down first: a box that is
    /// stopped or out of reach ends it on its next setup. Starts no box.
    func end(_ id: UUID, on project: CloudProject) async {
        let session = CloudTransport.tmuxSession(for: id)
        guard let box = await boxes.record(for: project)?.boxID else { return }
        await boxes.endLater(session, project: project)
        guard await boxes.running.contains(project.key) else { return }
        let command = "tmux kill-session -t =\(session) 2>/dev/null\n\(BoxSignIn.release(session))\ntmux has-session -t =\(session) 2>/dev/null && exit 1\n"
            + "rm -rf \"$HOME/.tako/sessions/\(session).sh\" \"$HOME/.tako/moves/\(session)\" \"/dev/shm/tako-hooks/\(id.uuidString)\""
        let ran = try? await provider.run(box, command: command, env: [:], stdin: nil, timeoutSeconds: 20)
        // One that may still appear stays written down, and is ended when it does (`endStragglers`).
        if ran?.succeeded == true, !unanswered.contains(session) { await boxes.ended([session], project: project) }
    }
}
