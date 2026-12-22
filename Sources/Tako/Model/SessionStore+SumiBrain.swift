import Foundation

/// Sumi's view of the whole desk in one call (standup), its plan board, its memory, and what it
/// learns from the user's own approvals. The state lives in `SumiBrain`; this is how the store
/// feeds it and acts on it.
extension SessionStore {
    // MARK: - Standup

    /// Above this long idle with uncommitted files, an agent's work counts as at risk.
    static let idleWithWorkAfter: TimeInterval = 20 * 60

    /// One line (plus a short second one) per agent: state and for how long, what it's doing or
    /// was last asked and last reported, todo progress, diff against its base, uncommitted files,
    /// tests, cost, context, blockers and file overlaps. Whatever isn't from this moment carries its
    /// age. Git is read fresh off the main thread, so the numbers are now's.
    /// With `since`, a briefing of what happened from then (see `Briefing`) comes first.
    func standup(only labels: [String]? = nil, since: String? = nil, now: Date = Date(),
                 completion: @escaping @MainActor (String) -> Void) {
        let start = since.map { Briefing.start($0, last: sumiBrain.userWords.lastLeft(now: now), now: now) }
        let live = start.flatMap { $0 }.map { _ in briefingLive() }
        let wanted = labels.map { Set($0.compactMap { find($0)?.id }) }
        let agents = orderedSessions.filter { session in
            !session.isSumi && session.kind != .browser && (wanted?.contains(session.id) ?? true)
        }
        let probes = gitProbes(agents)
        DispatchQueue.global(qos: .userInitiated).async {
            let git = Self.probeGit(probes)
            var briefing: String?
            if let since {
                if let start = start.flatMap({ $0 }), let live {
                    briefing = Briefing.describe(since: start, now: now, events: EventLog.read(since: start), live: live)
                } else {
                    briefing = "since: couldn't read \"\(since)\"; pass \"last\", a duration like \"8h\" or an ISO time"
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let standup = self.describeStandup(agents, git: git, now: now)
                    completion(briefing.map { $0 + "\n\n" + standup } ?? standup)
                }
            }
        }
    }

    typealias GitProbe = (id: UUID, path: String, base: String?)

    /// The agents whose files are on this Mac. A cloud agent's folder here is only the copy it
    /// started from, so its numbers would be about the wrong machine.
    func gitProbes(_ agents: [TerminalSession]) -> [GitProbe] {
        agents.filter { $0.kind.isAgent && !$0.spec.isCloud }.map { (id: $0.id, path: $0.spec.workPath, base: $0.spec.baseBranch) }
    }

    /// Each agent's diff against its base and its uncommitted file count, read fresh and in
    /// parallel. Blocking, for `patience` at most: a workspace git is slow in is left out.
    /// Call it off the main thread.
    nonisolated static func probeGit(_ probes: [GitProbe], patience: TimeInterval = WorkReading.patience) -> [UUID: (stat: DiffStat?, dirty: Int?)] {
        let git = ReadingBox<(stat: DiffStat?, dirty: Int?)>()
        let group = DispatchGroup()
        for probe in probes { DispatchQueue.global(qos: .userInitiated).async(group: group) {
            // Only a worktree has a recorded base. Shares the poll's reading, but looks again.
            let reading = WorkspaceStats.shared.reading(.init(path: probe.path, base: probe.base, isWorktree: probe.base != nil), fresh: true)
            git.set(probe.id, (reading.diff, reading.uncommitted))
        } }
        _ = group.wait(timeout: .now() + patience)
        return git.all
    }

    func describeStandup(_ agents: [TerminalSession], git: [UUID: (stat: DiffStat?, dirty: Int?)], now: Date) -> String {
        var counts: [String: Int] = [:]
        for agent in agents where agent.kind.isAgent { counts[agent.isAsleep ? "asleep" : agent.state.key, default: 0] += 1 }
        var head = agents.isEmpty ? "No terminals." : "\(agents.filter(\.kind.isAgent).count) agents: "
            + counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
        if let limits = rateLimits?.current(at: now), limits.highest > 0 {
            head += " · Claude limits 5h \(Int(limits.fiveHourPercent ?? 0))%, 7d \(Int(limits.sevenDayPercent ?? 0))%"
        }
        let cost = agents.compactMap(\.usage.costUSD).reduce(0, +)
        if cost > 0 { head += String(format: " · $%.2f this session", cost) }
        var lines = [head]
        lines += agents.map { standupLine($0, git: git[$0.id], now: now) }
        if !sumiBrain.plan.tasks.isEmpty { lines.append(sumiBrain.plan.describe(now: now)) }
        let warnings = Steward.shared.escalations.filter { warning in warning.kind == .takoMemory || agents.contains { $0.id.uuidString == warning.sessionID } }
        if !warnings.isEmpty { lines.append("Steward: " + warnings.map(\.message).joined(separator: "; ")) }
        return lines.joined(separator: "\n")
    }

    private func standupLine(_ session: TerminalSession, git: (stat: DiffStat?, dirty: Int?)?, now: Date) -> String {
        let since = stateAge(session, now: now)
        // Someone started an agent by hand in a plain terminal: Tako sees the process, not its turns.
        let kind = session.kind.rawValue + (session.agentCLI.map { ", running \($0)" } ?? "")
        var line = "@\(session.label) [\(kind)] " + (session.isAsleep ? "asleep" : session.state.key) + " \(since)"
        if let branch = session.git?.branch { line += " · \(branch)" }
        if !session.ports.isEmpty { line += " · " + session.ports.map { ":\($0)" }.joined(separator: " ") }
        if !session.boxPorts.isEmpty { line += " · on its box, not open here: " + session.boxPorts.prefix(4).map(\.label).joined(separator: " ") }
        guard session.kind.isAgent else {
            if let cli = session.agentCLI { line += " · \(cli) was started by hand here, so Tako can't tell what it is doing" }
            if case .exited(let code) = session.state, code != 0 { line += " · CRASHED (exit \(code))" }
            return line
        }
        if let doing = session.activity, session.state == .working { line += " · doing: " + Self.clip(doing, 70) }
        if session.tasks.total > 0 {
            line += " · todos \(session.tasks.done)/\(session.tasks.total)"
            if let current = session.tasks.current { line += " (\(Self.clip(current, 40)))" }
        }
        if !session.runningSubagents.isEmpty { line += " · \(session.runningSubagents.count) subagents" }
        if session.state == .idle, let job = ownJob(session, now: now) { line += " · waits on a job it started: \(job.what)" }
        if session.spec.isCloud {
            line += " · diff unknown (cloud)"
        } else if git == nil {
            line += " · diff not read (git was slow)"
        }
        if let stat = git?.stat, !stat.isEmpty { line += " · " + stat.text }
        if let dirty = git?.dirty, dirty > 0 { line += " · \(dirty) uncommitted" }
        if let tests = testNote(session, now: now) { line += " · " + tests }
        if let cost = session.usage.costUSD { line += String(format: " · $%.2f", cost) }
        if let context = session.usage.contextPercent, context >= 50 { line += " · context \(Int(context))%" }
        var notes = [promptNote(session, now: now), reportNote(session, now: now)].compactMap { $0 }
        // Its own word on the current work; at rest, the report says more and has a time.
        if let status = session.agentStatus, session.state != .idle { notes.append("status: " + Self.clip(status, 80)) }
        notes += startupNotes(session, now: now)
        notes += blockers(session, dirty: git?.dirty, now: now)
        return notes.isEmpty ? line : line + "\n    " + notes.joined(separator: " · ")
    }

    /// What stands between this agent and done that Sumi or the user could act on.
    private func blockers(_ session: TerminalSession, dirty: Int?, now: Date) -> [String] {
        var found: [String] = []
        let idleFor = now.timeIntervalSince(session.stateChangedAt)
        switch session.state {
        case .needsInput(let reason):
            found.append("BLOCKED \(Self.duration(idleFor)): " + Self.clip(waitDescription(session, reason: reason), 200)
                + (session.delegation != nil ? " (you handle it)" : ""))
        case .failed(let reason): found.append("FAILED: " + Self.clip(reason, 120))
        case .idle where (dirty ?? 0) > 0 && idleFor >= Self.idleWithWorkAfter:
            found.append("idle with \(dirty ?? 0) uncommitted files")
        default: break
        }
        let overlaps = session.overlaps.compactMap { id, files in
            sessions.first { $0.id == id }.map { "@\($0.label) (" + files.prefix(3).joined(separator: ", ") + (files.count > 3 ? ", …" : "") + ")" }
        }
        if !overlaps.isEmpty { found.append("same files as " + overlaps.sorted().joined(separator: ", ")) }
        if let task = sumiBrain.plan.tasks.first(where: { owns($0, session) && $0.status == .running }) {
            found.append("plan \(task.id): \(Self.clip(task.title, 50))")
        }
        return found
    }

    nonisolated static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3600)h\(s % 3600 / 60 > 0 ? "\(s % 3600 / 60)m" : "")" }
        return "\(s / 86_400)d"
    }

    nonisolated static func clip(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }

    // MARK: - Plan

    func owns(_ task: PlanTask, _ session: TerminalSession) -> Bool {
        if let id = task.ownerID { return id == session.id }
        return task.owner.map { find($0)?.id == session.id } ?? false
    }

    private func liveOwner(_ task: PlanTask) -> TerminalSession? {
        if let id = task.ownerID, let session = sessions.first(where: { $0.id == id }) { return session }
        return task.owner.flatMap(find).flatMap { $0.kind.isAgent && !$0.isSumi ? $0 : nil }
    }

    /// The plan tool: show, add (or replace) tasks, update one, remove one, or clear.
    func planCommand(_ args: [String: Any]) -> Result<String, PlanError> {
        let action = args["action"] as? String ?? "show"
        var plan = sumiBrain.plan
        var reply: String
        switch action {
        case "show":
            return .success(plan.describe())
        case "add":
            if let goal = args["goal"] as? String, !goal.isEmpty { plan.goal = goal }
            let incoming = (args["tasks"] as? [[String: Any]] ?? []).map(planTask)
            guard !incoming.isEmpty || args["goal"] != nil else { return .failure(PlanError("pass tasks: [{title, owner?, deps?, brief?, folder?}]")) }
            for task in incoming where task.title.isEmpty { return .failure(PlanError("every task needs a title")) }
            switch plan.upsert(incoming) {
            case .success(let ids): reply = "added \(ids.joined(separator: ", "))"
            case .failure(let error): return .failure(error)
            }
        case "update":
            guard let id = args["id"] as? String, let index = plan.tasks.firstIndex(where: { $0.id == id }) else {
                return .failure(PlanError("no task \(args["id"] as? String ?? "(none)"); plan show lists them"))
            }
            if let raw = args["status"] as? String {
                guard let status = PlanTask.Status(rawValue: raw) else { return .failure(PlanError("status is todo, running, done, failed or blocked")) }
                if plan.tasks[index].status != status { recordPlanTask(PlanTask(id: id, title: "", owner: plan.tasks[index].owner, status: status)) }
                plan.tasks[index].status = status
                if status == .todo { plan.tasks[index].announced = false }
            }
            if let owner = args["owner"] as? String {
                let session = find(owner)
                plan.tasks[index].owner = session?.label ?? normalizeLabel(owner)
                plan.tasks[index].ownerID = session?.id
            }
            if let note = args["note"] as? String { plan.tasks[index].note = note.isEmpty ? nil : Self.clip(note, 200) }
            if let brief = args["brief"] as? String { plan.tasks[index].brief = brief }
            reply = "updated \(id)"
        case "remove":
            guard let id = args["id"] as? String, plan.remove(id) else { return .failure(PlanError("no task \(args["id"] as? String ?? "(none)")")) }
            reply = "removed \(id)"
        case "clear":
            plan = SumiPlan()
            sumiBrain.plan = plan
            return .success("plan cleared")
        default:
            return .failure(PlanError("action is show, add, update, remove or clear"))
        }
        sumiBrain.plan = plan
        let moved = advancePlan()
        return .success(([reply] + moved).joined(separator: "\n") + "\n" + sumiBrain.plan.describe())
    }

    private func planTask(_ object: [String: Any]) -> PlanTask {
        let ownerName = (object["owner"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let owner = ownerName.flatMap(find)
        return PlanTask(
            id: normalizeLabel(object["id"] as? String ?? ""),
            title: Self.clip(object["title"] as? String ?? "", 120),
            owner: owner?.label ?? ownerName.map(normalizeLabel),
            ownerID: owner?.id,
            deps: (object["deps"] as? [String] ?? []).map(normalizeLabel),
            status: (object["status"] as? String).flatMap(PlanTask.Status.init) ?? .todo,
            brief: (object["brief"] as? String).flatMap { $0.isEmpty ? nil : sanitizeMessage($0) },
            folder: (object["folder"] as? String).map { expandTilde($0) },
            kind: object["kind"] as? String)
    }

    /// Starts every task whose dependencies are done: briefs a live owner, or starts an agent in
    /// the task's folder. Returns one line per step, for Sumi.
    @discardableResult
    func advancePlan() -> [String] {
        var plan = sumiBrain.plan
        var moved: [String] = []
        for ready in plan.ready {
            guard let index = plan.tasks.firstIndex(where: { $0.id == ready.id }) else { continue }
            var task = plan.tasks[index]
            if let owner = liveOwner(task) {
                task.owner = owner.label
                task.ownerID = owner.id
                task.status = .running
                task.begunAt = Date()
                // Already at it (it was briefed when it started): its current turn counts.
                task.ownerWorked = owner.state == .working && task.brief == nil
                if let brief = task.brief {
                    _ = owner.deliver(agentMessagePrefix + "sumi (plan task \(task.id)): " + brief + PlanResult.request(task.id), from: "sumi")
                    moved.append("\(task.id) ready: briefed @\(owner.label)")
                } else {
                    moved.append("\(task.id) running on @\(owner.label)" + (owner.state == .idle
                        ? ", which is idle: if its work is already done, plan update \(task.id) status done" : ""))
                }
            } else if let folder = task.folder, FileManager.default.fileExists(atPath: folder) {
                task.status = .running
                task.begunAt = Date()
                task.ownerWorked = false
                startPlanAgent(task, in: folder)
                moved.append("\(task.id) ready: starting an agent in \(abbreviateHome(folder))")
            } else if !task.announced {
                task.announced = true
                moved.append("\(task.id) is ready but has no live owner or folder: plan update it with an owner")
            }
            plan.tasks[index] = task
        }
        if plan != sumiBrain.plan { sumiBrain.plan = plan }
        return moved
    }

    /// A ready task with no one to do it: an agent of its own, briefed with the task, the way
    /// start_agent starts one, through the steward's queue.
    private func startPlanAgent(_ task: PlanTask, in folder: String) {
        let kind = task.kind.flatMap(SessionKind.init(rawValue:)).flatMap { $0.isAgent ? $0 : nil } ?? Self.sumiKind
        let brief = (task.brief ?? task.title) + PlanResult.request(task.id)
        let id = task.id
        Steward.shared.enqueueLaunch { Task { @MainActor [weak self] in
            guard let self else { return }
            var spec = LaunchSpec(label: normalizeLabel(id + "-" + self.labelFromTask(task.title)), kind: kind, cwd: folder)
            spec.labelSource = .agent
            spec.options = AppSettings.defaultMode.map { AgentOptions(mode: $0) }
            // Nobody was asked about a paid box: in a cloud project it joins a running one or waits.
            CloudSessions.startsNoBox(spec.id)
            let briefed = await self.withTeamBoard(brief, folder: folder)
            let child = await self.launch(spec, select: false, isolateIfPossible: true, task: briefed)
            child.record(.note, "Started by Sumi's plan (\(id))")
            self.showOpenedBySumi([child])
            guard let index = self.sumiBrain.plan.tasks.firstIndex(where: { $0.id == id }) else { return }
            self.sumiBrain.plan.tasks[index].owner = child.label
            self.sumiBrain.plan.tasks[index].ownerID = child.id
        } }
    }

    // MARK: - Event feed

    /// The same warning about the same session wakes Sumi again only once it has grown by this
    /// much, or after `stewardQuiet`.
    static let stewardGrowth: UInt64 = 1 << 30
    static let stewardQuiet: TimeInterval = 2 * 60 * 60

    /// Whether a steward warning is worth waking Sumi for: the Mac is short of memory, or this is
    /// a runaway (far beyond any agent's size, or burning CPU while idle). An agent merely bigger
    /// than usual shows in standup, which lists every open warning.
    func stewardWarningIsNews(_ escalation: Escalation, pressure: MemoryPressure = .current(), now: Date = Date()) -> Bool {
        let runaway = escalation.kind == .idleBurning || escalation.footprintBytes >= EscalationRules().runawayFootprint
        guard runaway || pressure >= .warning else { return false }
        let key = escalation.sessionID + "|" + escalation.kind.rawValue
        if let told = sumiBrain.stewardTold[key], now.timeIntervalSince(told.at) < Self.stewardQuiet,
           escalation.kind == .idleBurning || escalation.footprintBytes < told.bytes + Self.stewardGrowth {
            return false
        }
        sumiBrain.stewardTold[key] = (now, escalation.footprintBytes)
        return true
    }

    /// How long an agent Sumi follows may wait on the user before Sumi hears about it.
    static let longWaitAfter: TimeInterval = 5 * 60

    /// What a watch set now won't bring: an agent already at rest may have finished a moment ago,
    /// and then nothing comes until its next turn.
    func watchCaveat(_ session: TerminalSession, now: Date = Date()) -> String {
        guard session.state == .idle else { return "" }
        if let job = ownJob(session, now: now) { return ". Its turn has ended, but a job it started still runs: \(job.what)" }
        return ". It isn't working now: idle for \(Self.duration(now.timeIntervalSince(session.stateChangedAt))), "
            + (reportNote(session, now: now) ?? "no report yet") + ". The message comes only after its next turn"
    }

    /// Agents Sumi watches, plans with, or was told about: it hears their crashes and long waits.
    func sumiFollows(_ session: TerminalSession) -> Bool {
        sumiWatches[session.id] != nil || sumiBrain.repeatWatches[session.id] != nil
            || sumiBrain.plan.tasks.contains { owns($0, session) && $0.status == .running }
    }

    /// Events beyond the watched finish: a server that crashed, and a wait on the user that has
    /// gone on for minutes. Outside Phone Mode the user handles their own waits; Sumi hears only
    /// so it can nudge them or unblock the agent's dependents.
    func extraSumiEvents(_ session: TerminalSession, from previous: AgentState) -> [SumiEvent] {
        var events: [SumiEvent] = []
        if session.kind == .server, case .exited(let code) = session.state, code != 0, previous == .running {
            let tail = session.surface.readText(lastLines: 4).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(2).joined(separator: " / ")
            events.append(SumiEvent(label: session.label, kind: .serverCrashed(code: code, tail: Self.clip(tail, 200))))
        }
        if case .needsInput(let reason) = session.state, !isPhoneModeOn, session.delegation == nil,
           sumiFollows(session), !TerminalSession.isUsersOwn(reason) {
            scheduleLongWaitCheck(session, reason: reason)
        }
        if !session.state.needsAttention { sumiBrain.longWaitsTold[session.id] = nil }
        return events
    }

    private func scheduleLongWaitCheck(_ session: TerminalSession, reason: String) {
        let since = session.stateChangedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longWaitAfter) { [weak self, weak session] in
            guard let self, let session else { return }
            self.checkLongWait(session, reason: reason, since: since)
        }
    }

    /// Still on the same wait, with no one handling it: Sumi hears once per wait.
    func checkLongWait(_ session: TerminalSession, reason: String, since: Date, now: Date = Date()) {
        guard session.state == .needsInput(reason), session.stateChangedAt == since, session.delegation == nil,
              !isPhoneModeOn, sumiBrain.longWaitsTold[session.id] != reason, sumi != nil else { return }
        sumiBrain.longWaitsTold[session.id] = reason
        let minutes = Int(now.timeIntervalSince(since) / 60)
        addToSumiDigest(SumiEvent(label: session.label, kind: .waitingLong(waitDescription(session, reason: reason), minutes: minutes)))
    }

    /// After a finish: what the agent leaves behind that Sumi should know before chaining on.
    /// Its diff is read separately, once the turn is over (`addFinish`).
    func finishFacts(_ session: TerminalSession, now: Date = Date()) -> [String] {
        var facts: [String] = []
        let edited = session.facts.editedAt.map { $0 > session.testEvidence?.date ?? .distantFuture } ?? false
        if let tests = session.testEvidence, !tests.passed || edited, let note = testNote(session, now: now) { facts.append(note) }
        if !session.overlaps.isEmpty {
            facts.append("same files as " + session.overlaps.keys.compactMap { id in sessions.first { $0.id == id }.map { "@" + $0.label } }.sorted().joined(separator: ", "))
        }
        return facts
    }

    // MARK: - Approvals the user taught

    /// Where a session's learned answers live: its repository's main checkout, so worktrees share.
    func approvalProject(_ session: TerminalSession) -> String {
        session.git?.mainRoot ?? session.spec.workPath
    }

    /// The user answered a permission request themselves (or said so on their phone): remember it
    /// for the project. Risky requests aren't learned.
    func learnAnswer(_ session: TerminalSession, approval: PendingApproval, answer: PromptAnswer) {
        guard !sumiBrain.sumiAnswering, !session.isSumi,
              whyLeftToUser(session, approval) == nil,
              let key = ApprovalMemory.key(tool: approval.toolName, request: approval.request) else { return }
        sumiBrain.approvals.learn(project: approvalProject(session), key: key, answer: answer)
    }

    /// A session handed to Sumi asks for something the user always allows in this project, and
    /// it isn't risky: Tako answers as the user did, and Sumi only hears it happened.
    func approveAsUserAlwaysDoes(_ session: TerminalSession) -> String? {
        guard let approval = approvals[session.id],
              whyLeftToUser(session, approval) == nil,
              let key = ApprovalMemory.key(tool: approval.toolName, request: approval.request),
              sumiBrain.approvals.allows(project: approvalProject(session), key: key) else { return nil }
        sumiBrain.sumiAnswering = true
        defer { sumiBrain.sumiAnswering = false }
        guard case .success = answer(session, .approve) else { return nil }
        session.record(.note, "Approved as you always do here: \(key)")
        return key
    }

    /// "the user approved Bash(pnpm test) 3× here" for a wait Sumi is told about.
    func approvalPrecedent(_ session: TerminalSession) -> String? {
        guard let approval = approvals[session.id],
              let key = ApprovalMemory.key(tool: approval.toolName, request: approval.request),
              let record = sumiBrain.approvals.record(project: approvalProject(session), key: key) else { return nil }
        return "the user has \(ApprovalMemory.precedent(record)) \(key) in this project"
    }

    // MARK: - Memory

    /// What Sumi remembers about the project at `folder`, plus the commands Tako finds there, for
    /// start_agent's reply: the brief it writes next can use them without a lookup.
    func projectBrief(for folder: String) -> String {
        let folder = (expandTilde(folder) as NSString).standardizingPath
        var parts: [String] = []
        let key = sumiBrain.memory.projectKey(for: folder)
        if let key, let facts = sumiBrain.memory.describeProject(key) { parts.append(facts) }
        let known = Set((key.flatMap { sumiBrain.memory.projects[$0] } ?? []).compactMap(\.topic))
        if !known.contains("test") || !known.contains("build") {
            let actions = ProjectConfig.load(for: folder)?.actions ?? ProjectAction.detect(at: folder)
            let detected = actions.filter { !$0.isServer }.prefix(4).map { "\($0.name.lowercased()): \($0.command)" }
            if !detected.isEmpty { parts.append("  - detected " + detected.joined(separator: ", ")) }
        }
        guard !parts.isEmpty else { return "" }
        return "\nWhat you know about \(abbreviateHome(key ?? folder)) (put what the agent needs in its brief):\n" + parts.joined(separator: "\n")
    }

    /// The remember tool: add or forget one entry.
    func rememberCommand(_ args: [String: Any]) -> Result<String, PlanError> {
        guard let section = (args["section"] as? String).flatMap(SumiMemory.Section.init) else {
            return .failure(PlanError("section is project, preference or lesson"))
        }
        let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(PlanError("text is empty")) }
        var project: String?
        if section == .project {
            guard let folder = args["project"] as? String, !folder.isEmpty else { return .failure(PlanError("a project fact needs project (its folder)")) }
            let path = (expandTilde(folder) as NSString).standardizingPath
            project = sumiBrain.memory.projectKey(for: path) ?? path
        }
        if args["forget"] as? Bool == true {
            if section == .project, let project, text == "*" {
                let gone = sumiBrain.approvals.forget(project: project, key: nil)
                return .success("forgot \(gone) learned approvals for \(abbreviateHome(project))")
            }
            let gone = sumiBrain.memory.forget(text, section: section, project: project)
            return .success(gone == 0 ? "nothing matched" : "forgot \(gone)")
        }
        let topic = (args["topic"] as? String).flatMap { SumiMemory.topics.contains($0) ? $0 : nil }
        if SessionStore.looksSecret(text) { return .failure(PlanError("that looks like a secret; never store secrets")) }
        sumiBrain.memory.remember(text, section: section, project: project, topic: topic ?? (section == .project ? "note" : nil))
        return .success("remembered" + (project.map { " for \(abbreviateHome($0))" } ?? ""))
    }

    /// The recall tool: preferences, lessons, and one project's facts and learned approvals; with
    /// no project, the projects Sumi knows.
    func recall(project folder: String?) -> String {
        let memory = sumiBrain.memory
        var lines: [String] = []
        if !memory.preferences.isEmpty { lines += ["User preferences:", SumiMemory.describe(memory.preferences)] }
        if !memory.lessons.isEmpty { lines += ["Lessons:", SumiMemory.describe(memory.lessons)] }
        if let folder, !folder.isEmpty {
            let path = (expandTilde(folder) as NSString).standardizingPath
            let brief = projectBrief(for: path)
            lines.append(brief.isEmpty ? "Nothing known about \(abbreviateHome(path)) yet." : brief.trimmingCharacters(in: .newlines))
            let root = sessions.first { $0.spec.workPath.hasPrefix(path) }.map(approvalProject) ?? path
            if let learned = sumiBrain.approvals.describe(project: root) { lines += ["The user's past answers here:", learned] }
        } else if !memory.projects.isEmpty {
            lines.append("Projects: " + memory.projects.keys.sorted().map(abbreviateHome).joined(separator: ", "))
        }
        return lines.isEmpty ? "Nothing remembered yet. Use remember when you learn something durable." : lines.joined(separator: "\n")
    }

    /// Tokens and keys don't belong in a notes file the whole Mac can read.
    static func looksSecret(_ text: String) -> Bool { SecretScan.reason(text) != nil }
}

extension SessionStore {
    /// Whether the request a handed-over session waits on is one the user always allows here.
    func learnedAlways(_ session: TerminalSession) -> Bool {
        guard let approval = approvals[session.id],
              whyLeftToUser(session, approval) == nil,
              let key = ApprovalMemory.key(tool: approval.toolName, request: approval.request) else { return false }
        return sumiBrain.approvals.allows(project: approvalProject(session), key: key)
    }
}
