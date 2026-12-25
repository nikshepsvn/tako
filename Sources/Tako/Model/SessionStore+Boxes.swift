import Foundation

extension BoxPlaces {
    static let shared = BoxPlaces(
        machines: { await CloudSessions.shared.boxes.machines },
        agents: { TerminalSessionFactory.store?.agentsByBox(of: $0) ?? [:] },
        limits: { try await CloudSessions.shared.provider.limits() },
        isShort: { CloudSessions.active?.short.contains($0) == true })
}

/// Which box a new cloud agent goes to, and the question when that takes another one.
extension SessionStore {
    /// Settles the box, once and saved with the session: restarting, reattaching and reopening the
    /// agent go back to it. `launch` then puts it among the sessions.
    func finishOnBox(_ prepared: PreparedSessionLaunch, launch: @MainActor (PreparedSessionLaunch) -> TerminalSession) async -> TerminalSession {
        var prepared = prepared, note: String?
        if prepared.spec.cloudBox == nil, let place = await place(prepared.spec) {
            prepared.spec.cloudBox = place.slot.key
            note = place.note
        }
        // Nothing may come between these two: the agent is counted by its place, then by itself.
        if let box = prepared.spec.cloudBox { BoxPlaces.shared.arrived(on: box, agent: prepared.spec.id) }
        let session = launch(prepared)
        if let note { session.record(.note, note) }
        return session
    }

    /// Nil when the folder has no project; the pane then says what is wrong with it.
    func place(_ spec: LaunchSpec, preferred: String? = nil) async -> (slot: BoxSlot, note: String?)? {
        let folder = expandTilde(spec.cwd)
        guard let root = await Task.detached(operation: { GitInspector.query(folder)?.mainRoot }).value else { return nil }
        let project = CloudProject(root: root, name: (root as NSString).lastPathComponent), places = BoxPlaces.shared
        // Settled before: nobody agreed to a box for this one, or the user did for several at once.
        let agreed = CloudSessions.isJoining(spec.id) ? 0 : places.takeAgreed(for: spec.id)
        while true {
            switch await places.place(project, atMost: agreed ?? places.allowance(project), for: spec.id, preferred: preferred) {
            case .box(let slot): return (slot, nil)
            case .unavailable(let why):
                return (await places.crowd(project, for: spec.id), Self.shares(because: why))
            case .full(let count):
                let mayAsk = agreed == nil && !isPhoneModeOn && count < CloudProject.mostBoxes
                // Not when another agent got its yes meanwhile: the box that is in use now is one to go to.
                if mayAsk, let why = await places.refusal(), !places.isAllowed(more: count, project) {
                    return (await places.crowd(project, for: spec.id), Self.shares(because: why))
                }
                guard mayAsk, await userWantsBox(project, beside: count, for: spec.id) else {
                    return (await places.crowd(project, for: spec.id), count > 0 ? "It shares a box that is already full, so it may be slow." : nil)
                }
                places.allow(count + 1, project)
            }
        }
    }

    private static func shares(because why: String) -> String { "It shares a box that is already full: " + why + "." }

    /// Agents that wait for the same answer share one question.
    private func userWantsBox(_ project: CloudProject, beside count: Int, for agent: UUID) async -> Bool {
        // The base box is only ever part of what the user starts themselves.
        let isTheirs = CloudSessions.isStartedByUser(agent)
        let offer = await Task.detached { BoxOffer.read(project, running: count, isTheirs: isTheirs) }.value
        // Another agent's question may have been answered since this one found the boxes full.
        if BoxPlaces.shared.isAllowed(more: count, project) { return true }
        // A question that names the base box and one that doesn't are two questions.
        let key = "another-box|\(project.projectKey)" + (offer.preparesBase ? "|base" : "")
        let isYes = await withCheckedContinuation { done in
            askUserForEach("Start another cloud box for \(project.name)?", offer.message, key: key, call: nil,
                           declined: "no other box") { refusal in done.resume(returning: refusal == nil) }
        }
        if isYes, offer.preparesBase, !isPhoneModeOn { CloudSessions.allowBase(agent) }
        return isYes
    }

    /// How many agents a project has on each of its boxes, by the box's key: those open, and those
    /// still to be brought back from the last run.
    func agentsByBox(of project: String) -> [String: Int] {
        let ended = Set(sessions.filter(\.isExitedProcess).map(\.id))
        return knownSpecs.filter { $0.isCloud && !ended.contains($0.id) }.reduce(into: [:]) { counts, spec in
            let own = CloudRegistry.project(of: spec.id) ?? spec.cloudBox.map(CloudProject.projectKey(of:))
                ?? CloudProject(root: expandTilde(spec.cwd), name: "").projectKey
            guard own == project else { return }
            counts[CloudProject.key(project, box: spec.cloudBox.map(CloudProject.number(of:)) ?? 1), default: 0] += 1
        }
    }
}

/// What one more box costs, for the question.
struct BoxOffer: Equatable, Sendable {
    /// Boxes the project uses now, all full.
    var running: Int
    var dollarsPerHour = BoxLedger.dollarsPerHour
    var limit: Double
    /// What today's limit has left; nil when Tako can't read what boxes cost.
    var left: Double?
    /// A yes also has Tako make the box that later ones are copied from (`GoldenBox`).
    var preparesBase = false

    /// Blocking: reads two small files. `isTheirs`: the user is starting the agent, not another agent.
    static func read(_ project: CloudProject, running: Int, isTheirs: Bool = false, directory: URL = CloudSessions.directory, limits: BoxLimits = .current,
                     now: Date = Date()) -> BoxOffer {
        let ledger = try? CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger())
        let multiplier = limits.sizes[project.projectKey]?.multiplier ?? ledger?.runs.last { $0.project == project.projectKey }?.multiplier ?? 1
        let records = try? CloudFile.read(directory.appendingPathComponent(CloudFile.boxes), empty: [String: BoxRecord]())
        return BoxOffer(running: running, dollarsPerHour: BoxLedger.dollarsPerHour * multiplier, limit: limits.dailyDollars,
                        left: ledger.map { max(0, limits.dailyDollars - $0.spentToday(now: now)) },
                        preparesBase: isTheirs && records.map { GoldenBox.use($0, now: now) == .prepare } == true)
    }

    var message: String {
        let full = running == 1 ? "Its box is full." : "Its \(running) boxes are full."
        let budget = left.map { "\(CloudSettings.dollars($0)) of today's \(CloudSettings.dollars(limit)) limit is left, for all boxes together" }
            ?? "Tako can't read what boxes have cost today, so no box can start until that is fixed"
        return "\(full) Another costs about \(String(format: "$%.3f", dollarsPerHour)) an hour. \(budget)." + (preparesBase ? " " + GoldenBox.offer : "") + "\n\n"
            + "A yes allows this project \(running + 1) boxes at once today. Otherwise the new agent shares a full box, where it may be slow."
    }
}
