import Foundation

/// The agent's card, as a move uses it. SessionStore+CloudMove is the real one.
@MainActor
protocol MovingAgent: AnyObject {
    /// At its prompt between turns, with nothing of Tako's or the user's on its way in. Throws when
    /// it can't get there any more (it exited, or a draft is in its prompt).
    func isResting() throws -> Bool
    /// A turn runs, or something of the agent's waits for an answer: ending it now would lose that.
    var isAtWork: Bool { get }
    /// At rest and about to move: the box it goes to or comes from, once what the user said yes to
    /// still holds for it. Asks again when it doesn't, and throws at a no.
    func settle(_ project: CloudProject) async throws -> MoveSettled
    /// Esc, as the user would press it.
    func interrupt()
    /// The step on the card. `holdsKeys`: what the user types now is kept for later.
    func show(_ text: String, holdsKeys: Bool)
    /// The agent as it is now, with the model and mode it is on.
    func currentSpec() -> LaunchSpec
    /// How much it may do without asking, as its screen shows it; nil when Tako has no name for it.
    var mode: PermissionMode? { get }
    /// Asks the user whether an agent may start here with what `MoveTrust` found. The question goes away
    /// when the task is cancelled.
    func mayRunHere(_ found: MoveTrust.Found) async -> Bool
    func trustCloudFolder(_ folder: String, repository: Bool) async -> Bool
    /// Ends the process in the pane, and returns once it is gone. For a cloud agent that is only
    /// the pane's connection: the agent stays on its box.
    func endPane() async
    /// Starts the pane again as `spec`.
    func relaunch(as spec: LaunchSpec)
    /// A screen at its new place that only the user can get it past, such as trusting the folder.
    var needsUser: Bool { get }
    /// The move is over: `notice` goes ahead of everything queued. True once that and where the
    /// agent lives are on disk, so the record of the move can go.
    func save(_ notice: String?) async -> Bool
}

/// Where a move reaches the box. The app's is CloudSessions; tests give a stand-in.
@MainActor
struct MovePlaces {
    /// How the agent signs in on its box, asked before one starts.
    var signIn: (LaunchSpec) async -> BoxSignIn?
    /// Throws when a box couldn't copy the project from GitHub, before there is one; may ask the user.
    var mayRead: (CloudProject) async throws -> Void
    /// The box, up and linked. It stays up until `leave`.
    var reach: (CloudProject) async throws -> BoxShell
    var leave: (CloudProject) -> Void
    /// One command through the provider's API.
    var run: (CloudProject, String, [String: String]) async throws -> BoxCommandResult
    /// A shared sign-in also requires the destination plan for the final consent check.
    var preflight: (SessionKind, BoxSignIn?, CloudSessionPlan?) async throws -> Void
    /// The clone, the agent's folder, env files and `work` on the box, and no agent started. Throws
    /// when it isn't signed in there.
    var fill: (CloudSessionPlan, LocalWork, BoxSignIn?) async throws -> BoxCommandResult
    /// Starts the agent on the box, which may reach Tako from then on.
    var start: (CloudSessionPlan, BoxSignIn?) async throws -> Void
    /// Ends the box's copy, now or as soon as the box can be reached.
    var end: (CloudSessionPlan, _ failedOutbound: Bool) async -> Void
    var cancelSessionEnv: (UUID) -> Void
    /// Takes away what a move that failed had put or packed on the box, unless there is work in it. When
    /// the box can't be asked it is tried again once it is reached.
    var undo: (MoveRecord, [String: String]) async -> MoveBoxes.Left
    /// The box's copy of this session may not reach Tako any more.
    var letGo: (UUID) -> Void
    var plan: (LaunchSpec) async throws -> CloudSessionPlan
    /// The account's config folder here, and the conversation in it.
    var history: (LaunchSpec) async -> MoveHistory
}

struct MoveHistory: Sendable {
    var root: URL
    /// Paths under `root`, the transcript last; empty when there is none.
    var items: [String]
    var database = false

    /// The transcript's hash right now. Blocking.
    var talk: String? {
        guard let item = items.last else { return nil }
        let url = root.appendingPathComponent(item)
        return try? CarryParcel.hex(database ? MoveConversation.snapshot(url) : Data(contentsOf: url))
    }
}

/// Takes one agent from this Mac to its project's box or back, with its conversation, its commits
/// and what it hasn't committed. The order is what makes it safe: everything is copied and proven
/// at the new place first, then the copy there is started with nothing to do, and only when it has
/// reported in does the move count (`MoveRecord`) and the old one end. Until then a failure of any
/// kind leaves the agent where it was, as it was.
@MainActor
final class CloudMove {
    private(set) var record: MoveRecord
    private let agent: MovingAgent
    private let places: MovePlaces
    private let journal: MoveJournal
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    var now: () -> Date = Date.init
    /// How long the copy may take to report in.
    var patience = 150.0
    /// The mode the user's own new agents start in; nil for the CLI's own.
    var usualMode: PermissionMode?
    var limits = MoveLimits()
    /// Tests stop here, as a crash would: nothing after a step's write happens.
    var crash: ((MoveRecord.Step) throws -> Void)?
    private var isCancelled = false
    /// The box is held up for this move, and it isn't there yet: boat can make a start wait.
    private var isAtBox = false, isReaching = false
    private var heard = false
    private var unmatchedTrustPrompt = false
    // Keep diagnostics bounded even when a command returns unexpected text.
    private enum Startup: String {
        case pending, missing, dead, trust, resume, onboarding, auth, channel, error, interaction
        case paneUnavailable, captureUnavailable, noHook, queued, hookSeen, checkFailed, wrongConversation
    }
    private var startup: Startup?
    private var startupChecks = 0
    private var mismatchedStart = false

    func unmatchedStart() {
        guard record.step == .starting, !heard else { return }
        mismatchedStart = true
        recordStartup(.wrongConversation)
    }

    private func recordStartup(_ value: Startup) {
        guard startup != value else { return }
        startup = value
        EventLog.record("cloud-move", session: record.session.uuidString, value.rawValue,
                        fields: ["agent": record.old.kind.rawValue, "check": startupChecks])
    }

    private var startupDetail: String {
        switch startup {
        case .paneUnavailable: return "Tako couldn't locate the cloud terminal"
        case .captureUnavailable: return "Tako couldn't inspect the cloud terminal"
        case .checkFailed: return "The cloud startup check failed"
        case .noHook: return "The terminal is open but no agent event was recorded on the box"
        case .queued: return "Agent events are waiting on the box for delivery to this Mac"
        case .hookSeen: return "The box recorded an event but this Mac hasn't confirmed the conversation"
        case .wrongConversation: return "The cloud agent reported a different or missing conversation ID"
        default: return "Waiting for \(record.old.kind.displayName) to confirm the conversation"
        }
    }
    /// The user's answer about the box's files, once there is one.
    private var mayRun: Bool?
    /// Whether a box can copy the project, once that is known.
    private var access: Result<Void, Error>?
    private var signIn: BoxSignIn?
    private(set) var wasInterrupted = false
    /// The branches that came home besides its own, for the user.
    private(set) var branches: String?
    /// What a move that failed couldn't take off the box again, for the user.
    private(set) var left: String?
    /// What a move home that failed couldn't take away here.
    private var stays: String?

    struct Crash: Error {}

    init(_ agent: MovingAgent, direction: MoveRecord.Direction, spec: LaunchSpec, project: CloudProject, places: MovePlaces, journal: MoveJournal) {
        self.agent = agent
        self.places = places
        self.journal = journal
        record = MoveRecord(session: spec.id, direction: direction, step: .waiting, old: spec, projectRoot: project.root, projectName: project.name, box: project.box)
    }

    /// Until the copy is started the user can still say no.
    var canCancel: Bool { record.step < .starting && !isCancelled }
    func cancel() {
        guard canCancel else { return }
        isCancelled = true
        places.cancelSessionEnv(record.session)
        // Nobody wants the box for this any more, so a start that waits its turn isn't made.
        if isReaching {
            agent.show("Stopping the move", holdsKeys: true)
            leave()
        }
    }

    /// What the box's start is waiting for, while this move waits for it.
    func boxSays(_ text: String) {
        if isReaching, !isCancelled { agent.show(BoxText.printable(text), holdsKeys: true) }
    }

    private func leave() {
        guard isAtBox else { return }
        isAtBox = false
        places.leave(record.project)
    }

    /// The box, up and linked, with `step` on the card but for what `boxSays`. Pair with `leave`.
    private func reach(_ step: String) async throws -> BoxShell {
        (isAtBox, isReaching) = (true, true)
        defer { isReaching = false }
        do {
            let shell = try await places.reach(record.project)
            if !isCancelled { agent.show(step, holdsKeys: true) }
            return shell
        } catch where isCancelled { throw MoveFailure("you stopped the move", isCancel: true) }
    }

    /// The copy at the new place reported in, through its own hooks.
    func reportedIn() { if record.step == .starting { heard = true } }

    /// Returns the agent's new spec; throws why it stayed. Either way exactly one agent is left.
    func run(interrupting: Bool) async throws -> LaunchSpec {
        do {
            signIn = await places.signIn(record.old)
            try await rest(interrupting: interrupting)
            while true {
                let asked = record.project
                try await mayRead(asked)
                let settled = try await agent.settle(asked)
                record.box = settled.project.box
                // Choosing a box can be a question too, open for as long as the user likes.
                if !settled.asked, settled.project == asked, try agent.isResting() { break }
                try await rest(interrupting: settled.interrupting)
            }
            record.old = agent.currentSpec()
            let new = record.direction == .toBox ? try await toBox() : try await toMac()
            // Not saved, the record stays: the next launch puts the agent where it is from that.
            if await agent.save(record.notice) { journal.remove(record.session) }
            return new
        } catch let error as Crash {
            throw error
        } catch {
            // Nothing after the write of `switched` throws, so the agent is where it was.
            if await agent.save(nil) { journal.remove(record.session) }
            throw error
        }
    }

    private func enter(_ step: MoveRecord.Step, _ text: String, holdsKeys: Bool = true) throws {
        if step < .switched, isCancelled { throw MoveFailure("you stopped the move", isCancel: true) }
        var next = record
        next.step = step
        do { try journal.write(next) } catch { throw MoveFailure("Tako couldn't write down the move: \(error.localizedDescription)") }
        record = next
        agent.show(text, holdsKeys: holdsKeys)
        try crash?(step)
    }

    // MARK: - Before anything is copied

    private func rest(interrupting: Bool) async throws {
        try enter(.waiting, "Moving once this turn ends", holdsKeys: false)
        if interrupting, try !agent.isResting() {
            wasInterrupted = true
            agent.interrupt()
        }
        // Twice in a row: between two tool calls an agent can look done for a moment.
        var seen = 0
        while seen < 2 {
            if isCancelled { throw MoveFailure("you stopped the move", isCancel: true) }
            seen = try agent.isResting() ? seen + 1 : 0
            if seen < 2 { await pause(0.5) }
        }
    }

    /// The question can be open for as long as the user likes: no box runs for it. The price is looked
    /// at after it.
    private func mayRead(_ project: CloudProject) async throws {
        guard record.direction == .toBox else { return }
        agent.show("Checking whether a box can read this project", holdsKeys: false)
        access = nil
        let look = Task {
            do { access = .success(try await places.mayRead(project)) } catch { access = .failure(error) }
        }
        while access == nil, !isCancelled { await pause(0.5) }
        guard !isCancelled, let access else {
            look.cancel()
            throw MoveFailure("you stopped the move", isCancel: true)
        }
        try access.get()
    }

    private func command(_ script: String, _ env: [String: String]) async throws -> String {
        let result = try await places.run(record.project, script, env)
        guard result.succeeded else {
            let said = result.stderr.split(separator: "\n").last.map(String.init) ?? (result.timedOut ? "it took too long" : "the box didn't say why")
            throw MoveFailure(BoxText.printable(said))
        }
        return result.stdout
    }

    private func checkCloudTrust(_ plan: CloudSessionPlan) async throws {
        guard let path = plan.worktreePath else { throw MoveFailure("the cloud agent asked to trust an unknown folder") }
        var env = ["TAKO_SESSION": plan.tmuxSession, "TAKO_MOVE_KIND": record.old.kind.rawValue,
                   "TAKO_REPO_NAME": plan.projectName, "TAKO_WT_PATH": path]
        guard let response = try? await command(MoveScripts.folderQuestion, env), !heard,
              let parts = MoveScripts.answer("trust", in: response), let digest = parts.first,
              parts.count == 2, let scope = parts.last,
              scope == "folder" || (scope == "repository" && record.old.kind == .claude),
              digest.count == 64, digest.allSatisfy(\.isHexDigit) else {
            guard !heard else { return }
            if unmatchedTrustPrompt {
                throw MoveFailure("the cloud folder prompt didn't match this worktree. No approval was sent")
            }
            unmatchedTrustPrompt = true
            agent.show("Checking the cloud folder approval prompt", holdsKeys: true)
            return
        }
        unmatchedTrustPrompt = false
        let repository = scope == "repository"
        let root = "~/work/\(plan.projectName)"
        let target = repository ? root : root + "/" + path
        agent.show(repository ? "Waiting for repository approval" : "Waiting for folder approval", holdsKeys: true)
        mayRun = nil
        let question = Task { mayRun = await agent.trustCloudFolder(target, repository: repository) }
        let began = now()
        while mayRun == nil, !heard, now().timeIntervalSince(began) < MoveYes.lasts { await pause(0.5) }
        defer { question.cancel() }
        guard !heard else { return }
        guard mayRun == true else {
            throw MoveFailure(repository ? "the cloud repository wasn't approved" : "the cloud folder wasn't approved")
        }
        env["TAKO_CONFIRM"] = digest
        let result = try await command(MoveScripts.folderQuestion, env)
        if !heard && MoveScripts.answer("confirmed", in: result) != [scope] {
            throw MoveFailure("the \(scope) prompt changed before Tako could confirm it. No approval was sent")
        }
        agent.show("Waiting for the cloud agent", holdsKeys: true)
    }

    private func inspectStartup(_ plan: CloudSessionPlan) async throws {
        let env = ["TAKO_SESSION": plan.tmuxSession, "TAKO_PROBE_ID": plan.sessionID]
        startupChecks += 1
        guard let answer = try? await command(MoveScripts.startupStatus, env), !heard,
              let raw = MoveScripts.answer("startup", in: answer)?.first, let status = Startup(rawValue: raw) else {
            if !heard && !mismatchedStart { recordStartup(.checkFailed) }
            return
        }
        if !mismatchedStart { recordStartup(status) }
        let name = record.old.kind.displayName
        switch status {
        case .trust: try await checkCloudTrust(plan)
        case .interaction: throw MoveFailure("\(name) is waiting for an unrecognized startup choice on the cloud box. Tako sent no input")
        case .missing, .dead: throw MoveFailure("\(name) exited on the cloud box before resuming the conversation")
        case .resume: throw MoveFailure("\(name) couldn't find the transferred conversation on the cloud box")
        case .onboarding: throw MoveFailure("\(name) is waiting for initial setup. Complete setup in a cloud agent on this box, then retry")
        case .channel: throw MoveFailure("Claude Code is waiting for channel approval on the cloud box. Turn off development channels or complete setup there before retrying")
        case .error: throw MoveFailure("\(name) displayed a startup error on the cloud box before it could resume")
        case .auth: throw MoveFailure("\(name) requested sign-in again during startup. Check the cloud account and retry")
        default: break
        }
    }

    private func waitForCopy(on plan: CloudSessionPlan? = nil) async throws {
        var nextCheck = 3.0
        var waited = 0.0, asked: Date?
        var lastUpdate = 0.0
        while !heard {
            if waited >= patience {
                let why = "the agent didn't report in at its new place within \(Int(patience)) seconds"
                guard plan != nil else { throw MoveFailure(why) }
                EventLog.record("cloud-move", session: record.session.uuidString, "timeout",
                                fields: ["lastCheck": startup?.rawValue ?? "none", "checks": startupChecks])
                throw MoveFailure(why + ". " + startupDetail)
            }
            let before = now()
            await pause(0.5)
            if let plan, !heard, waited >= nextCheck {
                try await inspectStartup(plan)
                nextCheck = min(nextCheck * 2, nextCheck + 20)
            }
            guard agent.needsUser else {
                if !heard, waited - lastUpdate >= 5 {
                    lastUpdate = waited
                    agent.show("\(startupDetail) · \(Int(waited))s", holdsKeys: true)
                }
                // Include slow provider calls, while excluding time spent answering folder trust.
                let elapsed = now().timeIntervalSince(before)
                (waited, asked) = (waited + max(0.5, min(elapsed, 7)), nil)
                continue
            }
            let since = asked ?? now()
            asked = since
            // The box is paid for meanwhile. By the clock, so that a Mac that slept counts too.
            guard now().timeIntervalSince(since) < MoveYes.lasts else {
                throw MoveFailure("at its new place it waited 10 minutes for an answer in its pane. Move it again when you are back")
            }
        }
    }

    /// Asks the user about the box's files. No answer is a no after a while: the box is paid for as long
    /// as the question is open.
    private func ask(_ found: MoveTrust.Found) async throws {
        agent.show("Waiting for your answer: may it start here?", holdsKeys: true)
        mayRun = nil
        let question = Task { mayRun = await agent.mayRunHere(found) }, asked = now()
        while mayRun == nil, !isCancelled, now().timeIntervalSince(asked) < MoveYes.lasts { await pause(0.5) }
        guard let mayRun else {
            question.cancel()
            await question.value
            if isCancelled { throw MoveFailure("you stopped the move", isCancel: true) }
            throw MoveFailure("nobody answered within 10 minutes whether its files may run on this Mac. Move it again when you are back")
        }
        guard mayRun else { throw MoveFailure("you didn't want its files to run on this Mac", isCancel: true) }
    }

    /// Neither copy may have done anything since the conversation was packed: a background command
    /// that ends, say, wakes an agent that was at rest, and its turn would be lost.
    private func stillAsPacked(_ folder: String, _ parcel: MoveParcel, _ history: MoveHistory) async throws {
        let now = try await Task.detached {
            let work = try MoveParcel.work(folder)
            let index = try MoveGit.indexState(folder, commit: work.commit)
            return (work: work, index: CarryParcel.hex(index), talk: history.talk)
        }.value
        guard now.work.commit == parcel.work.commit, now.work.tree == parcel.work.tree, now.index == parcel.localIndex else {
            throw MoveFailure("files in \(abbreviateHome(folder)) changed while it was moving. Stop what is writing there, then move it again")
        }
        guard now.talk == parcel.talk else { throw MoveFailure("the agent went on working while it was moving") }
    }

    private func stillAsPacked(on env: [String: String], at: [String], staged: String, talk: String) async throws {
        let now = try await command(MoveScripts.look, env)
        guard MoveScripts.answer("at", in: now) == at, MoveScripts.answer("staged", in: now) == [staged] else {
            throw MoveFailure("files on the box changed while it was moving. Stop what is writing there, then move it again")
        }
        guard MoveScripts.answer("talk", in: now) == [talk] else { throw MoveFailure("the agent went on working while it was moving") }
    }

    /// A turn that has just begun has written nothing yet.
    private func stillAtRest() throws {
        guard !agent.isAtWork else { throw MoveFailure("the agent went on working while it was moving") }
    }

    private func conversation() throws -> String {
        guard MoveConversation.supports(record.old), let id = record.old.agentSessionId else {
            throw MoveFailure("this agent needs a supported saved conversation to move")
        }
        return id
    }

    // MARK: - To the box

    private func toBox() async throws -> LaunchSpec {
        let old = record.old, folder = old.workPath, project = record.project
        let id = try conversation()
        try enter(.packing, "Connecting to the cloud box")
        defer { leave() }
        let shell = try await reach("Checking \(old.kind.displayName) sign-in")
        try stillAtRest()
        if isCancelled { throw MoveFailure("you stopped the move", isCancel: true) }
        if signIn?.way != .sent { try await places.preflight(old.kind, signIn, nil) }
        try enter(.packing, "Packing work and conversation")
        // Folder discovery and packing have no dependency on each other.
        async let names = command(MoveScripts.names, ["TAKO_REPO_NAME": project.name])
        let history = await places.history(old)
        let parcel = try await Task.detached { try MoveParcel.pack(folder: folder, id: id, items: history.items, root: history.root, database: history.database) }.value
        let taken = Set(try await names.split(separator: "\n").map(String.init))
        let new = Self.onBox(old, project: project, branch: parcel.work.branch, taken: taken)
        var plan = try await places.plan(new)
        if signIn?.way == .sent {
            try enter(.packing, "Checking the shared \(old.kind.displayName) sign-in")
            try await places.preflight(old.kind, signIn, plan)
        }
        try enter(.sending, "Preparing the cloud workspace")
        if old.kind == .claude {
            // A move must never fall back to creating a fresh conversation with the old ID.
            plan.firstCommand = RemoteAgentCommand.line(for: new, resume: true, task: nil, requireResume: true)
        }
        if old.kind == .agy {
            // SessionStart fires on the first prompt. Only the initial launcher gets this.
            plan.firstCommand = plan.command + " -i " + shellQuote(MoveConversation.verification)
        }
        record.new = new
        record.notice = Self.notice(toBox: parcel, from: folder, plan: plan, continues: wasInterrupted)
        record.copied = plan.worktreePath.map {
            .init(path: $0, branch: plan.worktreeBranch ?? "", commit: parcel.work.commit, tree: parcel.work.tree, talk: parcel.talk, claudeHome: signIn?.claudeHome)
        }
        do {
            var env = MoveScripts.environment(plan, signIn, talk: id, sum: CarryParcel.hex(parcel.data))
            if let previous = old.returnedConversation, previous.session == old.id, previous.conversation == id,
               previous.kind == old.kind, previous.box == project.key {
                env["TAKO_PREVIOUS_TALK"] = previous.talk
                env["TAKO_PREVIOUS_ROLLOUT"] = previous.rollout
            }
            if old.kind == .codex, let item = history.items.last {
                let name = (item as NSString).lastPathComponent
                guard name.range(of: "^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-\(id)[.]jsonl$", options: .regularExpression) != nil else {
                    throw MoveFailure("Codex's rollout filename wasn't recognized")
                }
                env["TAKO_ROLLOUT"] = name
                record.copied?.rollout = name
            }
            try enter(.sending, "Syncing project files and approved settings")
            let filled = try await places.fill(plan, parcel.work, signIn)
            guard filled.succeeded, BoxBootstrap.said("carried-work", in: filled.stdout), BoxBootstrap.said("held", in: filled.stdout) else {
                let why = BoxBootstrap.notes(in: filled.stdout).first { $0.contains("work isn't on the box") } ?? filled.stderr.split(separator: "\n").last.map(String.init)
                throw MoveFailure(BoxText.printable(why ?? "its work didn't arrive on the box"))
            }
            agent.show("Sending conversation and staged changes", holdsKeys: true)
            try await Task.detached { try shell.put(parcel.data, session: plan.tmuxSession) }.value
            agent.show("Installing dependencies and checking the cloud copy", holdsKeys: true)
            let answer = try await command(MoveScripts.receive, env)
            guard MoveScripts.answer("at", in: answer) == [parcel.work.commit, parcel.work.tree], MoveScripts.answer("staged", in: answer) == [parcel.staged],
                  MoveScripts.answer("talk", in: answer) == [parcel.talk] else {
                throw MoveFailure("what arrived on the box isn't what this Mac has")
            }
            try await stillAsPacked(folder, parcel, history)
            try journal.remember(MoveLeft(commit: parcel.work.commit, mode: agent.mode ?? old.options?.mode, talk: parcel.talk), of: record.session)
            try stillAtRest()
            try enter(.starting, "Starting it on the box")
            try await places.start(plan, signIn)
            try await waitForCopy(on: plan)
            let live = try await command(MoveScripts.liveCopy, env)
            guard MoveScripts.answer("at", in: live) == [parcel.work.commit, parcel.work.tree],
                  MoveScripts.answer("staged", in: live) == [parcel.staged] else {
                throw MoveFailure("the cloud checkout changed while the agent started")
            }
            try await stillAsPacked(folder, parcel, history)
            try stillAtRest()
            try enter(.switched, "Ending it on this Mac")
        } catch let error as Crash {
            throw error
        } catch {
            places.letGo(record.session)
            await places.end(plan, !isCancelled)
            left = record.words(for: await places.undo(record, MoveScripts.environment(plan, signIn, talk: id)))
            throw error
        }
        // From here on the agent is on the box, whatever happens.
        await agent.endPane()
        if old.isWorktree { await Task.detached { MoveGit.lock(folder) }.value }
        agent.relaunch(as: new)
        return new
    }

    // MARK: - Back to this Mac

    private func toMac() async throws -> LaunchSpec {
        let old = record.old, id = try conversation()
        try enter(.packing, "Packing its work and conversation on the box")
        defer { leave() }
        let shell = try await reach("Packing its work and conversation on the box")
        var plan = try await places.plan(old)
        plan.worktreePath = CloudTransport.worktreeFolder(for: old)
        let env = MoveScripts.environment(plan, signIn, talk: id)
        do { return try await bringHome(plan, env, shell) } catch let error as Crash {
            throw error
        } catch {
            let onBox = record.words(for: await places.undo(record, env))
            left = [onBox, stays].compactMap { $0 }.joined(separator: ". ")
            if left?.isEmpty == true { left = nil }
            throw error
        }
    }

    private func bringHome(_ plan: CloudSessionPlan, _ env: [String: String], _ shell: BoxShell) async throws -> LaunchSpec {
        let old = record.old, project = record.project, id = try conversation()
        let packed = try await command(MoveScripts.pack, env)
        guard let at = MoveScripts.answer("at", in: packed), at.count == 2, let staged = MoveScripts.answer("staged", in: packed)?.first,
              let talk = MoveScripts.answer("talk", in: packed)?.first, let sum = MoveScripts.answer("parcel", in: packed)?.first,
              let sizes = MoveScripts.answer("size", in: packed)?.map({ Int($0) ?? -1 }), sizes.count == 4 else {
            throw MoveFailure("the box didn't say what it packed")
        }

        let limits = limits
        try await Task.detached { try limits.check(zipped: sizes[0], unpacked: sizes[1], entries: sizes[2], files: sizes[3], root: project.root) }.value

        try enter(.sending, "Bringing its work and conversation here")
        let data = try await Task.detached { try shell.get(session: plan.tmuxSession, size: sizes[0]) }.value
        // Not needed there any more. If this fails, the end of the move takes it away.
        _ = try? await places.run(project, MoveScripts.clear, env)
        guard CarryParcel.hex(data) == sum else { throw MoveFailure("what the box sent arrived incomplete") }
        let left = journal.left(of: record.session), known = await Task.detached { MoveTrust.known(root: project.root, left: left?.commit) }.value
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tako-move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try await Task.detached {
            try MoveArchive.unpack(data, into: scratch, limit: sizes[1], entries: sizes[2])
            try MoveLanding.fetchBase(of: at[0], scratch, root: project.root)
        }.value
        let mode = PermissionMode.home(from: agent.mode ?? old.options?.mode, left: left?.mode, usual: usualMode)
        let rollout = MoveScripts.answer("rollout", in: packed)?.first
        var pinned = env
        if old.kind == .codex {
            guard let rollout else { throw MoveFailure("the box did not identify its Codex session file") }
            pinned["TAKO_ROLLOUT"] = rollout
        }
        let new = await Task.detached {
            var local = Self.onMac(old, root: project.root, mode: mode)
            if old.kind != .claude {
                local.returnedConversation = ReturnedConversation(session: old.id, conversation: id, kind: old.kind,
                                                               box: project.key, talk: talk, rollout: rollout)
            }
            return local
        }.value
        let history = await places.history(new), found = try MoveExtra.read(packed)
        let extras = await Task.detached { MoveExtra.placed(found, root: project.root, agent: new) }.value
        let landing = MoveLanding(root: project.root, path: new.workPath, branch: new.worktreeBranch ?? "", commit: at[0], tree: at[1], staged: staged, extras: extras, limits: limits)
        record.new = new
        branches = Self.newBranches(extras)
        record.notice = Self.notice(toMac: packed, extras: extras, from: "~/work/\(project.name)/" + (plan.worktreePath ?? ""), to: new, continues: wasInterrupted)
        record.copied = .init(path: new.workPath, branch: new.worktreeBranch ?? "", commit: at[0], tree: at[1], talk: talk,
                              others: Dictionary(extras.filter { !$0.isHere }.map { ($0.branch, $0.id) }, uniquingKeysWith: { $1 }))
        try enter(.sending, "Bringing its work and conversation here")
        try await Task.detached { try landing.land(scratch) }.value
        var isOut = false
        var placed: MoveHistoryLanding?
        do {
            let foreign = try await Task.detached { try MoveTrust.found(in: landing.aside, known: known, project: project.root, account: history.root) }.value
            if !foreign.isEmpty {
                try await ask(foreign)
                agent.show("Bringing its conversation here", holdsKeys: true)
            }
            placed = try await Task.detached { () throws -> MoveHistoryLanding? in
                try landing.settle()
                try GitPrograms(at: new.workPath).filter(new.workPath)
                if new.kind != .claude {
                    return try MoveHistoryLanding.place(scratch, spec: new, history: history, talk: talk, original: left?.talk, rollout: rollout)
                }
                for copy in MoveTalk.others(id: id, workFolder: new.workPath, root: history.root) { try MoveTalk.setAside(copy) }
                guard try MoveTalk.place(scratch, id: id, workFolder: new.workPath, root: history.root) == talk else {
                    throw MoveFailure("the conversation that arrived isn't what the box has")
                }
                return nil
            }.value
            try await stillAsPacked(on: pinned, at: at, staged: staged, talk: talk)
            try stillAtRest()
            try enter(.starting, "Starting it on this Mac")
            isOut = true
            await agent.endPane()
            places.letGo(record.session)
            agent.relaunch(as: new)
            try await waitForCopy()
            try await stillAsPacked(on: pinned, at: at, staged: staged, talk: talk)
            try enter(.switched, "Ending it on the box")
        } catch let error as Crash {
            throw error
        } catch {
            if isOut {
                await agent.endPane()
                agent.relaunch(as: old)
            }
            // Nobody worked in it: what is there is still on the box. Its conversation is kept aside.
            stays = await Task.detached { [placed] in
                let stays = landing.undo()
                if new.kind != .claude {
                    do { try placed?.rollback() }
                    catch { return [stays, "Local conversation needs recovery: \(error)"].compactMap { $0 }.joined(separator: ". ") }
                    return stays
                }
                for copy in MoveTalk.others(id: id, workFolder: "", root: history.root) { try? MoveTalk.setAside(copy) }
                return stays
            }.value
            throw error
        }
        if let placed { await Task.detached { try? placed.commit() }.value }
        await places.end(plan, false)
        journal.forgetLeft(record.session)
        return new
    }

    // MARK: - Names and words

    /// Every branch this Mac gets besides the agent's own, for the user: each can be checked out or merged
    /// by its name like one of theirs.
    nonisolated static func newBranches(_ extras: [MoveExtra]) -> String? {
        let names = extras.filter { !$0.isHere || (!$0.isStash && $0.title != $0.branch) }.map { extra in
            extra.branch + (extra.isStash ? " (a stash)" : extra.title == extra.branch ? "" : " (\(extra.title) on the box)")
        }
        return names.isEmpty ? nil : BoxText.printable(names.joined(separator: ", "))
    }

    /// The agent as it is on the box: in a worktree of its own, on its own branch if it had one.
    nonisolated static func onBox(_ old: LaunchSpec, project: CloudProject, branch: String?, taken: Set<String>) -> LaunchSpec {
        var new = old
        new.returnedConversation = nil
        new.cloud = true
        new.sessionEnv = true
        new.cloudBox = project.key
        new.asleep = nil
        new.cwd = project.root
        new.forkOf = nil
        let name = MoveGit.fresh(folderName(old), taken: taken)
        new.worktreeName = name
        let kept = old.hasOwnWorktree ? branch.flatMap { CloudTransport.isSafeRef($0) ? $0 : nil } : nil
        new.worktreeBranch = MoveGit.fresh(kept ?? "worktree-" + name, taken: taken)
        if !old.hasOwnWorktree { new.baseBranch = branch }
        // Those belong to the folder it leaves.
        new.port = nil
        new.portSlot = nil
        return new
    }

    /// Carries the session's id, so no two agents ever want the same one.
    nonisolated private static func folderName(_ spec: LaunchSpec) -> String {
        let id = "-" + spec.id.uuidString.lowercased().prefix(4)
        let name = [spec.worktreeName, spec.label].compactMap { $0 }.first(where: CloudTransport.isSafePathPart) ?? "agent"
        return name.hasSuffix(id) ? name : name + id
    }

    /// The agent back on this Mac: always in a new worktree on a new branch, since the folder and
    /// branch it left are still here. Blocking: asks git.
    nonisolated static func onMac(_ old: LaunchSpec, root: String, mode: PermissionMode) -> LaunchSpec {
        var new = old
        new.cloud = false
        new.sessionEnv = nil
        new.cloudBox = nil
        new.options = old.options ?? AgentOptions()
        new.options?.mode = mode
        new.cwd = root
        new.forkOf = nil
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: root + "/.claude/worktrees")) ?? []
        let branches = Git.run(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads"], at: root)?.split(separator: "\n").map(String.init) ?? []
        let name = MoveGit.fresh(folderName(old), taken: Set(folders + branches))
        new.worktreeName = name
        let names = MoveNames(root: root), own = old.worktreeBranch ?? "worktree-" + name
        new.worktreeBranch = names.fresh(own) ?? names.fresh(own.replacingOccurrences(of: "/", with: "-") + "-box") ?? "worktree-" + name
        return new
    }

    private static func ending(_ continues: Bool) -> String {
        continues ? "Your last turn was interrupted for the move. Continue where you left off." : "Nothing to do for now: just note this, and wait for the next message."
    }

    static func notice(toBox parcel: MoveParcel, from folder: String, plan: CloudSessionPlan, continues: Bool) -> String {
        var lines = ["Tako moved you from the user's Mac to a cloud box running Linux, with this whole conversation.",
                     "Your folder is now ~/work/\(plan.projectName)/\(plan.worktreePath ?? "") on branch \(plan.worktreeBranch ?? "") (it was \(folder)). "
                         + "Commits, staged and unstaged changes and new files came along and were checked. Paths from before the move don't exist here."]
        if !parcel.work.leftOut.isEmpty { lines.append("Left on the Mac: \(LeftOut.list(parcel.work.leftOut, limit: 20)).") }
        lines.append("Also not here: files git ignores (node_modules, build output), stashes and other branches, commands and dev servers you had running, and subagents that hadn't finished. "
            + "Check installed dependencies and restart any servers you need.")
        return (lines + [ending(continues)]).joined(separator: " ")
    }

    /// `packed`: what the box said of it.
    static func notice(toMac packed: String, extras: [MoveExtra], from folder: String, to new: LaunchSpec, continues: Bool) -> String {
        var lines = ["Tako moved you from the cloud box back to the user's Mac, with this whole conversation.",
                     "Your folder is now \(new.workPath) on the new branch \(new.worktreeBranch ?? "") (it was \(folder) on the box). "
                         + "Commits, staged and unstaged changes and new files came along and were checked. Paths from the box don't exist here."]
        func list(_ names: [String], of count: Int? = nil) -> String {
            let more = (count ?? names.count) - min(names.count, 20)
            return BoxText.printable(names.prefix(20).joined(separator: ", ")) + (more > 0 ? " and \(more) more" : "")
        }
        let branches = extras.filter { !$0.isStash }, stashes = extras.filter(\.isStash)
        if !branches.isEmpty {
            lines.append("Your other branches with unpushed commits came along: \(list(branches.map { $0.title == $0.branch ? $0.title : "\($0.title) (here \($0.branch))" })).")
        }
        if !stashes.isEmpty {
            lines.append("Your stashes are branches here, to put back with `git stash apply <branch>`: \(list(stashes.map { "\($0.branch) (\($0.title))" })). "
                + "`git stash list` shows the user's own; leave those alone.")
        }
        let stay = MoveScripts.answers("stays", in: packed), ignored = MoveScripts.answers("ignored", in: packed)
        if !stay.isEmpty { lines.append("Left on the box, because other folders there have them checked out: \(list(stay)).") }
        if !ignored.isEmpty {
            lines.append("Left on the box, because git ignores them: \(list(ignored, of: MoveScripts.answer("count-ignored", in: packed)?.first.flatMap { Int($0) })).")
        }
        lines.append("Commands and dev servers you had running, and subagents that hadn't finished, ended.")
        if let mode = new.options?.mode { lines.append("Your permission mode here is \(mode.title), whatever it was on the box: \(mode.detail.prefix(1).lowercased() + mode.detail.dropFirst())") }
        return (lines + [ending(continues)]).joined(separator: " ")
    }
}
