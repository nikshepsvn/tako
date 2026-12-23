import Foundation

/// The question about a project's env files: which may go to its box. Paths and counts only.
struct EnvQuestion: Equatable, Sendable {
    var project: String
    var files: [EnvFile]
    /// Ticked when the question opens.
    var ticked: Set<String>
    /// The user opened it from the Run menu, to change what was answered before.
    var isReview = false
}

/// Decides what goes along when a cloud agent starts, sends it, and remembers what each box has:
/// the user's own agent setup, this Mac's unpushed work, and the env files the user agreed to.
/// BoxCarry is the box's side. Nothing here stops a start: whatever can't go is said in the pane.
///
/// Env files are the one thing that is asked about, once per project and again for a new file, and
/// only of somebody who is there: the user who has just started the agent. A question nobody
/// answers holds the first start for `patience` seconds; a yes after that still sends the files.
@MainActor
final class CloudCarry {
    typealias Note = @MainActor (String) -> Void

    static let waitsForAnswer = "Waiting for your answer about the env files"

    /// Everything read on this Mac for one start.
    struct Load {
        var starts: Bool
        var env: [EnvFile] = []
        var work: LocalWork?
        var setup: AgentSetup?
    }

    /// What a start put in the box's RAM, until the setup script says it is in place.
    struct Sent {
        var box = ""
        var parcels: [String] = []
        var digests: [CarryParcel.Kind: String] = [:]
        /// Env files and setup, to send once more should the box say they weren't there.
        var again: [CarryParcel] = []
        var notes: [CarryParcel.Kind: String] = [:]
    }

    private let provider: BoxProvider
    private let directory: URL
    var home = NSHomeDirectory()
    var patience = 120.0
    var workLimits = LocalWork.Limits()
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    /// The paths the user picked; nil when they couldn't be asked.
    var ask: @MainActor (EnvQuestion) async -> Set<String>? = EnvFileSheet.ask
    var boxIsUp: @Sendable (CloudProject) async -> Bool = { _ in true }

    /// A start that went on while the question was open, on one of the project's boxes.
    private struct Ahead { var plan: CloudSessionPlan; var box: String; var note: Note }
    /// One upload for the agents that start together, until the last of them has set up.
    private struct Shared { var task: Task<String, Error>; var users: Set<String>; var isDone = false }

    /// Open questions, by project: agents started together wait for the same answer.
    private var asking: [String: Task<Void, Never>] = [:]
    /// By project, then by box: the files follow to each.
    private var wentAhead: [String: [String: Ahead]] = [:]
    /// By box, from here on.
    private var starting: [String: Int] = [:]
    private var late: [String: Ahead] = [:]
    private var uploads: [String: Shared] = [:]
    private var deliveries = 0
    /// What is being read on this Mac, for agents that start together.
    private var findingEnv: [String: Task<(files: [EnvFile], leftOut: [LeftOut])?, Never>] = [:]
    private var collecting: Task<AgentSetup, Never>?
    private var packing: [String: Task<LocalWork.Outcome, Never>] = [:]
    private let refusals = LocalWork.Refusals()

    init(provider: BoxProvider, directory: URL) {
        self.provider = provider
        self.directory = directory
    }

    /// The answer is about the project, whichever of its boxes an agent goes to.
    private func answerKey(_ plan: CloudSessionPlan) -> String { CloudProject(root: plan.projectRoot, name: plan.projectName).key }

    // MARK: - Reading and asking, while the box starts

    /// `attended`: the user started this and is at the Mac. `doing` hears what this waits for, for
    /// the pane. Pair with `finish`, also after a failure.
    func gather(_ plan: CloudSessionPlan, attended: Bool, note: @escaping Note, doing: @escaping Note = { _ in }) async -> Load {
        starting[plan.project.key, default: 0] += 1
        var load = Load(starts: plan.firstStart != false)
        let env = envFiles(plan.projectRoot)
        let setup = CloudSettings.sendsSetup ? agentSetup() : nil
        let work = load.starts && attended ? localWork(plan) : nil

        doing("Looking for this project's env files")
        if let found = await env.value {
            load.env = found.files
            if load.starts, !found.leftOut.isEmpty { note("Env files that stay on this Mac: \(LeftOut.list(found.leftOut)).") }
            await settle(found.files, plan: plan, attended: attended, note: note, doing: doing)
        } else {
            note("Git couldn't list this project's env files, so none were sent.")
        }
        if setup != nil { doing("Reading your agent setup") }
        load.setup = await setup?.value
        if work != nil { doing("Checking this Mac's unpushed work") }
        func sayLeft(_ leftOut: [LeftOut]) {
            let rest = leftOut.filter { out in !load.env.contains { $0.path == out.path } }
            if !rest.isEmpty { note("Left on this Mac, not on the box: \(LeftOut.list(rest)).") }
        }
        switch await work?.value {
        case .work(var packed)?:
            // Env files have their own question.
            packed.leftOut.removeAll { out in load.env.contains { $0.path == out.path } }
            load.work = packed
            if let text = packed.leftOutNote { note(text) }
        case .nothing(let leftOut)?:
            sayLeft(leftOut)
        case .refused(let why, let leftOut)?:
            note("This Mac's unpushed work can't go to the box: \(why). The agent starts from what is on GitHub.")
            sayLeft(leftOut)
        case nil:
            break
        }
        return load
    }

    private func envFiles(_ root: String) -> Task<(files: [EnvFile], leftOut: [LeftOut])?, Never> {
        if let running = findingEnv[root] { return running }
        let task = Task { [home] in
            let found = await Task.detached { EnvFiles.find(in: root, home: home) }.value
            self.findingEnv[root] = nil
            return found
        }
        findingEnv[root] = task
        return task
    }

    private func agentSetup() -> Task<AgentSetup, Never> {
        if let collecting { return collecting }
        let task = Task { [home] in
            let setup = await Task.detached { AgentSetup.collect(home: home) }.value
            self.collecting = nil
            return setup
        }
        collecting = task
        return task
    }

    private func localWork(_ plan: CloudSessionPlan) -> Task<LocalWork.Outcome, Never> {
        let root = plan.localRoot ?? plan.projectRoot, base = plan.worktreePath == nil ? nil : plan.worktreeBase
        let key = root + "\n" + (base ?? "")
        if let running = packing[key] { return running }
        let task = Task { [workLimits, refusals] in
            let outcome = await Task.detached { LocalWork.find(root: root, base: base, limits: workLimits, refusals: refusals) }.value
            self.packing[key] = nil
            return outcome
        }
        packing[key] = task
        return task
    }

    /// Returns once it is known what may go: at once when everything was asked about before.
    private func settle(_ found: [EnvFile], plan: CloudSessionPlan, attended: Bool, note: @escaping Note, doing: Note) async {
        let key = answerKey(plan)
        guard let record = record(note) else { return }
        let choice = record.env[key]
        let new = EnvChoice.sort(found, by: choice).new
        guard !new.isEmpty else { return }
        let names = new.map(\.path).joined(separator: ", ")
        guard attended else {
            if plan.firstStart != false {
                note("Not on the box, because you haven't been asked yet: \(names). Choose in the Run menu (\(CloudSettings.envTitle)); "
                    + "they go with the next agent.")
            }
            return
        }
        if asking[key] == nil {
            let question = EnvQuestion(project: plan.projectName, files: new, ticked: Set(new.filter { !$0.looksLikeProduction }.map(\.path)))
            asking[key] = Task { [weak self] in await self?.put(question, plan: plan, note: note) }
        }
        // A project that has its answer starts with what was agreed; the new file follows. An agent
        // that has run before did so without the files, and may still be running.
        guard choice == nil, plan.firstStart != false, let open = asking[key] else { return }
        note("Tako's window asks which env files may go to the box. The agent waits up to \(Int(patience)) seconds for that.")
        doing(Self.waitsForAnswer)
        if await !answered(open) {
            note("Nobody has said yet whether \(names) may go to the box, so the agent starts without. Say yes and they follow.")
        } else if (try? CarryRecord.read(directory))?.env[key] == nil {
            note("Not on the box, because Tako had no window to ask in: \(names). Choose in the Run menu (\(CloudSettings.envTitle)).")
        }
    }

    private func put(_ question: EnvQuestion, plan: CloudSessionPlan, note: @escaping Note) async {
        let key = answerKey(plan)
        let picked = await ask(question)
        asking[key] = nil
        let ahead = wentAhead.removeValue(forKey: key) ?? [:]
        guard let picked, var record = record(note) else { return }
        record.env[key] = (record.env[key] ?? EnvChoice()).answered(asked: question.files.map(\.path), picked: picked)
        // An answer that can't be kept isn't acted on: it would be asked for and sent again unseen.
        guard save(record, note) else { return }
        guard !picked.isEmpty else { return }
        late.merge(ahead) { $1 }
        for box in ahead.keys { await deliverLate(box) }
    }

    /// False when `patience` ran out first. The question stays open.
    private func answered(_ open: Task<Void, Never>) async -> Bool {
        @MainActor final class Once {
            var waiting: CheckedContinuation<Bool, Never>?
            func end(_ value: Bool) { waiting?.resume(returning: value); waiting = nil }
        }
        let once = Once(), (pause, patience) = (pause, patience)
        return await withCheckedContinuation { continuation in
            once.waiting = continuation
            Task { @MainActor in await open.value; once.end(true) }
            Task { @MainActor in await pause(patience); once.end(false) }
        }
    }

    // MARK: - Sending, once the box is up

    func send(_ load: Load, plan: CloudSessionPlan, to box: String, note: @escaping Note, doing: Note = { _ in }) async -> Sent {
        let key = answerKey(plan)
        // From here on an answer comes too late for this start.
        if asking[key] != nil { wentAhead[key, default: [:]][plan.project.key] = Ahead(plan: plan, box: box, note: note) }
        var sent = Sent(box: box)
        guard let record = record(nil) else { return sent }
        var parcels: [CarryParcel] = []
        if let work = load.work {
            parcels.append(work.parcel)
            sent.notes[.work] = work.arrivedNote
        }
        if let setup = setupParcel(load.setup, box: box, record: record) { parcels.append(setup) }
        if let env = envParcel(load.env, key: key, box: box, record: record) { parcels.append(env.parcel); sent.notes[.env] = env.note }
        guard !parcels.isEmpty else { return sent }
        if !load.starts, await runs(plan, on: box) { return Sent(box: box) }

        for parcel in parcels {
            doing("Sending \(Self.words(parcel.kind)) to the box (\(LocalWork.size(parcel.data.count)))")
            // Said by one of the agents that start together.
            if uploads[Self.uploadKey(parcel, box: box)] == nil, parcel.kind == .setup, let setup = load.setup {
                if record.saidSetup != true, !setup.files.isEmpty { note(setup.firstNote) }
                if let text = setup.leftOutNote { note(text) }
            }
            do {
                sent.parcels.append(try await upload(parcel, plan: plan, box: box))
                sent.digests[parcel.kind] = parcel.digest
                if parcel.kind != .work { sent.again.append(parcel) }
            } catch {
                note("Tako couldn't send \(Self.words(parcel.kind)) to the box, so the agent starts without: \(error).")
            }
        }
        return sent
    }

    private static func uploadKey(_ parcel: CarryParcel, box: String) -> String { "\(box) \(parcel.kind.rawValue) \(parcel.digest)" }

    /// The upload this agent shares with those that start beside it. It depends on none of them:
    /// one that another agent began and that failed, or whose parts are gone, is made anew.
    private func upload(_ parcel: CarryParcel, plan: CloudSessionPlan, box: String) async throws -> String {
        let key = Self.uploadKey(parcel, box: box)
        if let joined = uploads[key] {
            uploads[key]?.users.insert(plan.sessionID)
            if let token = try? await joined.task.value {
                guard joined.isDone else { return token }
                let parts = token.split(separator: ":").dropFirst(2).first.map(String.init) ?? "1"
                let answer = try? await provider.run(box, command: BoxCarry.isThere, env: BoxCarry.question(parcel, parts: parts, project: plan.projectName),
                                                     stdin: nil, timeoutSeconds: 20)
                // Without an answer the setup script finds out.
                guard let answer, !answer.succeeded, !answer.timedOut else { return token }
                if uploads[key]?.task == joined.task { uploads[key] = nil }
            }
        }
        return try await shared(parcel, key: key, box: box, session: plan.sessionID).value
    }

    private func shared(_ parcel: CarryParcel, key: String, box: String, session: String) -> Task<String, Error> {
        if let running = uploads[key] {
            uploads[key]?.users.insert(session)
            return running.task
        }
        let upload = CarryUpload(provider: provider, boxID: box, retry: BoxRetry(pause: pause))
        let task = Task {
            // One that failed isn't kept for the next agent.
            do {
                let token = try await upload.share(parcel)
                self.uploads[key]?.isDone = true
                return token
            } catch {
                self.uploads[key] = nil
                throw error
            }
        }
        uploads[key] = Shared(task: task, users: [session])
        return task
    }

    private func release(_ session: String) {
        for key in uploads.keys {
            uploads[key]?.users.remove(session)
            if uploads[key]?.users.isEmpty == true { uploads[key] = nil }
        }
    }

    /// Nil when the box has just this. Turned off, a box that has the setup is given an empty one,
    /// which takes it back.
    private func setupParcel(_ setup: AgentSetup?, box: String, record: CarryRecord) -> CarryParcel? {
        let had = record.sent[CarryRecord.key(box, .setup)]
        let files = setup?.files ?? []
        guard !files.isEmpty || had != nil else { return nil }
        let parcel = CarryParcel(kind: .setup, files: files)
        return parcel.digest == had ? nil : parcel
    }

    private func envParcel(_ found: [EnvFile], key: String, box: String, record: CarryRecord) -> (parcel: CarryParcel, note: String?)? {
        guard let choice = record.env[key] else { return nil }
        let had = record.sent[CarryRecord.key(box, .env)]
        let files = EnvChoice.sort(found, by: choice).send
        guard !files.isEmpty || had != nil else { return nil }
        let parcel = CarryParcel(kind: .env, files: files.map { CarryFile(path: $0.path, contents: $0.contents, mode: 0o600) })
        guard parcel.digest != had else { return nil }
        return (parcel, files.isEmpty ? nil : "Env files sent to the box, as you agreed: \(files.map(\.summary).joined(separator: ", ")).")
    }

    /// An agent that is already running keeps the files it started with.
    private func runs(_ plan: CloudSessionPlan, on box: String) async -> Bool {
        let result = try? await provider.run(box, command: "tmux has-session -t =\(plan.tmuxSession)", env: [:], stdin: nil, timeoutSeconds: 20)
        return result?.succeeded == true
    }

    // MARK: - Afterwards

    /// Notes what the box now has. `output` is what its setup said, nil when the start failed.
    func finish(_ plan: CloudSessionPlan, sent: Sent?, output: String?, note: @escaping Note) {
        let key = plan.project.key
        starting[key] = starting[key].flatMap { $0 > 1 ? $0 - 1 : nil }
        release(plan.sessionID)
        if let sent, let output {
            arrived(sent, output: output, note: note)
            for parcel in sent.again where BoxBootstrap.said("missing-" + parcel.kind.rawValue, in: output) {
                Task { await deliver(parcel, plan: plan, box: sent.box, text: sent.notes[parcel.kind], note: note) }
            }
        }
        // Not waited for: the pane attaches meanwhile.
        if late[key] != nil { Task { await deliverLate(key) } }
    }

    private func arrived(_ sent: Sent, output: String, note: Note) {
        let kinds = sent.digests.keys.filter { BoxBootstrap.said("carried-" + $0.rawValue, in: output) }
        guard !kinds.isEmpty, var record = record(nil) else { return }
        for kind in kinds {
            if let text = sent.notes[kind] { note(text) }
            // Work goes once, with the start it belongs to.
            if kind != .work { record.sent[CarryRecord.key(sent.box, kind)] = sent.digests[kind] }
            if kind == .setup { record.saidSetup = true }
        }
        _ = save(record, note)
    }

    /// Env files the user agreed to after the agent had started.
    private func deliverLate(_ key: String) async {
        guard starting[key] == nil, let ahead = late.removeValue(forKey: key) else { return }
        let (plan, box, note) = (ahead.plan, ahead.box, ahead.note)
        guard await boxIsUp(plan.project) else { return note("The box has stopped. The env files go along with the next start.") }
        guard let found = await envFiles(plan.projectRoot).value, let record = record(note),
              let env = envParcel(found.files, key: answerKey(plan), box: box, record: record) else { return }
        await deliver(env.parcel, plan: plan, box: box, text: env.note, note: note)
    }

    /// To a box whose agent has started, for this agent alone.
    private func deliver(_ parcel: CarryParcel, plan: CloudSessionPlan, box: String, text: String?, note: @escaping Note) async {
        do {
            // A folder of its own: the script removes it at the end, and another may be on its way.
            deliveries += 1
            let session = "late-\(deliveries)-" + plan.tmuxSession
            let token = try await CarryUpload(provider: provider, boxID: box, retry: BoxRetry(pause: pause)).send(parcel, session: session)
            let variables = ["TAKO_SESSION": session, "TAKO_REPO_NAME": plan.projectName].merging(BoxCarry.environment([token])) { $1 }
            let result = try await provider.run(box, command: BoxCarry.late, env: variables, stdin: nil, timeoutSeconds: 600)
            guard result.succeeded else { throw BoxError.command(String(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))) }
            BoxBootstrap.notes(in: result.stdout).forEach(note)
            guard !BoxBootstrap.said("missing-" + parcel.kind.rawValue, in: result.stdout) else { throw BoxError.command("they arrived incomplete") }
            arrived(Sent(box: box, parcels: [token], digests: [parcel.kind: parcel.digest], notes: text.map { [parcel.kind: $0] } ?? [:]),
                    output: result.stdout, note: note)
        } catch {
            note("Tako couldn't send \(Self.words(parcel.kind)) to the box: \(error). Sent again with the next start.")
        }
    }

    // MARK: - The record

    /// Nil when it is there but can't be read: what the user agreed to isn't known then, so nothing
    /// is sent and nothing is overwritten.
    private func record(_ note: Note?) -> CarryRecord? {
        do { return try CarryRecord.read(directory) } catch {
            note?("Tako can't read \(CarryRecord.file) in its cloud folder, which holds what you agreed to send, so nothing was sent along. "
                + "Delete it to be asked again.")
            return nil
        }
    }

    private func save(_ record: CarryRecord, _ note: Note) -> Bool {
        do { try record.write(directory); return true } catch {
            note("Tako couldn't save what was sent to the box: \(error.localizedDescription)")
            return false
        }
    }

    private static func words(_ kind: CarryParcel.Kind) -> String {
        switch kind {
        case .work: return "this Mac's unpushed work"
        case .setup: return "your agent setup"
        case .env: return "the env files"
        }
    }
}
