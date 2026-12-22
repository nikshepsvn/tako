import Foundation

/// One agent's start, from the click to a tmux session a pane can attach to, with everything that
/// doesn't wait for something else running at the same time:
///
///     sign-ins (Keychain, gh) ───────────────┐
///     files to carry (this Mac's part) ──────┤
///     box up ──┬── files to carry (sending) ─┴── setup ──┐
///              └── ssh key ── config ── link ────────────┴── attach
///
/// Knows nothing of panes or windows: `CloudSessions` hands it what to do beside the box's own
/// steps, and tests hand it stand-ins.
struct BoxStart: Sendable {
    /// Every boat box's home. The setup starts before boat has said which user it is, and is run
    /// again in the odd case that this is wrong: the script checks.
    static let home = "/home/user"

    struct SignIns: Sendable {
        var token: String
        var secrets: [String: String]
        /// The agent's own account.
        var account: BoxSignIn?
    }

    struct Request: Sendable {
        var plan: CloudSessionPlan
        var ask: BoxManager.Ask
        /// The attempt before this one failed, so what Tako remembers of the box may be old.
        var fresh = false
        var signIns: @Sendable () async -> SignIns
        /// Sends what travels to the box, once it is up; the setup then puts it in place, told by
        /// the variables this returns. It never fails a start.
        var carry: @Sendable (BoxInfo) async -> [String: String] = { _ in [:] }
        /// Asked right before the account's sign-in leaves this Mac, with the box's id: the user may
        /// have stopped sharing it since the click.
        var lastCheck: @Sendable (BoxSignIn?, String) async -> BoxSignIn? = { signIn, _ in signIn }
        /// Writes the ssh config and dials the bridge, so it is up when the agent's first hooks fire.
        var link: @Sendable (BoxEndpoint) async throws -> Void
        /// For this agent's pane.
        var tell: @Sendable (BoxProgress) -> Void = { _ in }
        /// For the panes of all agents waiting for the same box.
        var tellAll: @Sendable (BoxProgress) -> Void = { _ in }
        var clock = StartClock()
        /// The question before this start named the base box and its cost.
        var mayPrepareBase = false
    }

    struct Ready: Sendable {
        var endpoint: BoxEndpoint
        /// What the setup printed.
        var output: String
        var kind: StartKind
    }

    let boxes: BoxManager
    let provider: BoxProvider
    let gate: SetupGate
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    func run(_ request: Request) async throws -> Ready {
        let clock = request.clock, project = request.plan.project
        let signIns = Task { await clock.time(.signIns) { await request.signIns() } }
        request.tell(.step(request.ask.mayStart ? "Starting the box" : "Finding the box"))
        let box = try await clock.time(.box) { try await boxes.up(project, request.ask, fresh: request.fresh) }
        let kind = await boxes.startKind(project)
        request.tell(.step("Setting up the agent on the box"))
        async let reached = clock.time(.connection) { () -> BoxEndpoint in
            let endpoint = try await boxes.reach(box, fresh: request.fresh)
            try await request.link(endpoint)
            return endpoint
        }
        let carried = Task { await clock.time(.files) { await request.carry(box) } }
        async let first = attempt(request, box: box, signIns: signIns, carried: carried, home: Self.home)
        let endpoint = try await reached
        let home = "/home/\(endpoint.user)"
        var setup = await first
        if home != Self.home { setup = await attempt(request, box: box, signIns: signIns, carried: carried, home: home) }
        let output = try setup.get()
        for note in BoxBootstrap.notes(in: output) { request.tell(.note(note)) }
        request.tell(.step("Opening the agent"))
        // After this start, and beside everything that follows.
        if request.mayPrepareBase { Task { [boxes] in await boxes.prepareBase() } }
        return Ready(endpoint: endpoint, output: output, kind: kind)
    }

    private func attempt(_ request: Request, box: BoxInfo, signIns: Task<SignIns, Never>, carried: Task<[String: String], Never>,
                         home: String) async -> Result<String, Error> {
        do {
            let signIns = await signIns.value, carried = await carried.value
            return .success(try await request.clock.time(.setup) { try await setUp(request, box: box.id, signIns: signIns, carried: carried, home: home) })
        } catch { return .failure(error) }
    }

    /// Everything on the box in one command: its own part once for all agents that start together,
    /// and this agent's worktree and tmux session.
    private func setUp(_ request: Request, box: String, signIns: SignIns, carried: [String: String], home: String) async throws -> String {
        let plan = request.plan, project = plan.project
        let record = await boxes.record(for: project)
        let known = record?.bootstrapVersion == BoxBootstrap.version
        let files = RemoteAgentConfig(port: ControlLink.boxPort, home: home).files()
        // Made anew for each script: the wait for another agent's setup may have been long.
        let env = { @Sendable () async -> [String: String] in
            BoxBootstrap.environment(for: plan, secrets: signIns.secrets, signIn: await request.lastCheck(signIns.account, box),
                                     bridge: BoxBootstrap.bridgeEnvironment(for: plan, token: signIns.token, port: ControlLink.boxPort),
                                     home: home, ended: record?.ended ?? []).merging(carried) { $1 }
        }
        let launcher = BoxBootstrap.launcher(for: plan)
        let setup = BoxSetup(provider: provider, boxID: box, pause: pause, onStep: { request.tellAll(.step($0)) })
        let result = try await gate.run(
            box: box, stamp: BoxBootstrap.stamp(files), known: known,
            light: { try await setup.answer(BoxBootstrap.script(files: files, light: true), env: await env(), stdin: launcher, isSetUp: true) },
            full: { try await setup.answer(BoxBootstrap.script(files: files), env: await env(), stdin: launcher, isSetUp: known) })
        let output = try BoxSetup.checked(result).stdout
        if !known { await boxes.markBootstrapped(project, version: BoxBootstrap.version) }
        if let ended = record?.ended { await boxes.ended(ended, project: project) }
        return output
    }
}
