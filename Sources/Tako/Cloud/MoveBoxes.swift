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
        var home: (BoxEndpoint) -> String = { "/home/\($0.user)" }
    }

    private let provider: BoxProvider
    private let boxes: BoxManager
    private let carry: CloudCarry
    private let host: Host
    /// Each box a move has reached, by the box's key.
    private var reached: [String: BoxEndpoint] = [:]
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
    func places(mayStart: Bool) -> MovePlaces {
        let move = UUID()
        return MovePlaces(
            signIn: host.signIn,
            reach: { try await self.reach($0, mayStart: mayStart, by: move) },
            leave: { project in
                self.asking.remove(move)
                self.leave(project)
            },
            run: { try await self.provider.run(try self.box($0), command: $1, env: $2, stdin: nil, timeoutSeconds: 600) },
            fill: { try await self.fill($0, with: $1, signIn: $2) },
            start: { try await self.start($0, signIn: $1) },
            end: { plan in
                guard let id = UUID(uuidString: plan.sessionID) else { return }
                await self.end(id, on: plan.project)
            },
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

    private func box(_ project: CloudProject) throws -> String {
        guard let box = reached[project.key] else { throw MoveFailure("the box isn't up") }
        return box.boxID
    }

    /// The box up and linked. Pair with `leave`, also after a failure.
    private func reach(_ project: CloudProject, mayStart: Bool, by move: UUID) async throws -> BoxShell {
        host.hold(project)
        atWork[project.key, default: 0] += 1
        reached[project.key] = nil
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
        let shell = try await host.link(endpoint, project)
        reached[project.key] = endpoint
        return shell
    }

    /// The clone, the agent's folder with `work` in it, the user's setup and env files as for a new
    /// agent, and nothing started. Throws when the agent couldn't sign in there.
    private func fill(_ plan: CloudSessionPlan, with work: LocalWork, signIn: BoxSignIn?) async throws -> BoxCommandResult {
        let box = try box(plan.project), host = host
        let signIn = host.lastCheck(plan, signIn, box)
        let say: CloudCarry.Note = { host.note(plan, BoxText.printable($0)) }
        let load = await carry.gather(plan, attended: host.isAttended(), note: say)
        var sent: CloudCarry.Sent?, output: String?
        defer { carry.finish(plan, sent: sent, output: output, note: say) }
        let rest = await carry.send(load, plan: plan, to: box, note: say)
        sent = rest
        let parcel = try await CarryUpload(provider: provider, boxID: box).send(work.parcel, session: plan.tmuxSession)
        // An earlier copy of this agent, from before it last moved back, ends first.
        let extra = BoxCarry.environment([parcel] + rest.parcels).merging(["TAKO_HOLD": "1"]) { $1 }
        let result = try await setUp(plan, signIn: signIn, extra: extra, ending: plan.tmuxSession)
        output = result.stdout
        try await checkSignIn(signIn, on: box)
        return result
    }

    /// A box asks for a sign-in on the agent's own screen, which nobody would see during a move.
    private func checkSignIn(_ signIn: BoxSignIn?, on box: String) async throws {
        let said = try await provider.run(box, command: MoveScripts.signedIn, env: signIn?.environment ?? [:], stdin: nil, timeoutSeconds: 60)
        switch MoveScripts.answer("signed", in: said.stdout)?.first {
        case "0": return
        case "1":
            let account = signIn.map { $0.account == AgentAccount.defaultID ? "" : " to the account “\($0.account)”" } ?? ""
            throw MoveFailure("Claude isn't signed in\(account) on its cloud box yet. Start a new cloud agent of this project\(account.isEmpty ? "" : " on that account"), "
                + "sign in there once, then move this one")
        default: throw MoveFailure("the box couldn't say whether Claude is signed in there")
        }
    }

    private func start(_ plan: CloudSessionPlan, signIn: BoxSignIn?) async throws {
        guard let id = UUID(uuidString: plan.sessionID) else { throw MoveFailure("there is no session to start") }
        let box = try box(plan.project), agreed = signIn
        let signIn = host.lastCheck(plan, agreed, box)
        if signIn?.way != agreed?.way { try await checkSignIn(signIn, on: box) }
        host.admit(id, plan.project)
        _ = try await setUp(plan, signIn: signIn)
        if let signIn { host.signedIn(plan, signIn, box) }
    }

    /// Never starts a box: the move has reached it, and one that stopped since is a failure.
    private func setUp(_ plan: CloudSessionPlan, signIn: BoxSignIn?, extra: [String: String] = [:], ending: String? = nil) async throws -> BoxCommandResult {
        guard let endpoint = reached[plan.project.key] else { throw MoveFailure("the box isn't up") }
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
    func clear(_ id: UUID, on project: CloudProject) async {
        guard let box = await boxes.record(for: project)?.boxID, await boxes.running.contains(project.key) else { return }
        _ = try? await provider.run(box, command: MoveScripts.clear, env: ["TAKO_SESSION": CloudTransport.tmuxSession(for: id), "TAKO_REPO_NAME": project.name], stdin: nil, timeoutSeconds: 20)
    }

    /// Takes away what a move that was cut off had copied to a box, as long as all of it is on this Mac
    /// or GitHub too. False when some of it may still be there. Starts no box.
    func takeBack(_ record: MoveRecord) async -> Bool {
        guard let copied = record.copied, let talk = record.old.agentSessionId else { return record.new == nil }
        let project = record.project
        guard let box = await boxes.record(for: project)?.boxID, await boxes.running.contains(project.key) else { return false }
        var env = ["TAKO_REPO_NAME": project.name, "TAKO_SESSION": CloudTransport.tmuxSession(for: record.session), "TAKO_TALK": talk,
                   "TAKO_WT_PATH": copied.path, "TAKO_WT_BRANCH": copied.branch, "TAKO_AT": "\(copied.commit) \(copied.tree)", "TAKO_TALK_SUM": copied.talk]
        env["TAKO_CLAUDE_HOME"] = copied.claudeHome
        let ran = try? await provider.run(box, command: MoveScripts.takeBack, env: env, stdin: nil, timeoutSeconds: 180)
        return ran.map { $0.succeeded && BoxBootstrap.said("gone", in: $0.stdout) } ?? false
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
