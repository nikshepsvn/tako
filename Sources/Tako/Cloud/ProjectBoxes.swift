import Foundation

/// A project may have several boxes. Each has a key: the first the project's own, as it was when
/// there was only one, so files from then still hold; the others that key and their number.
extension CloudProject {
    static let mostBoxes = 10

    static func key(_ project: String, box: Int) -> String { box > 1 ? "\(project)-\(box)" : project }
    static func projectKey(of box: String) -> String { box.firstIndex(of: "-").map { String(box[..<$0]) } ?? box }
    static func number(of box: String) -> Int {
        box.firstIndex(of: "-").flatMap { Int(box[box.index(after: $0)...]) }.map { max(1, $0) } ?? 1
    }

    /// The name its box has at boat.
    var boxName: String { "tako-\(name)" + (box > 1 ? "-\(box)" : "") }
}

/// What `BoxManager` knows of a box when an agent is to be placed.
struct BoxMachine: Equatable, Sendable {
    var id: String?
    /// It runs, or is being started.
    var runs = false
    /// Its disk is gone.
    var isGone = false
    /// Its size, as boat bills it: 1 is the default machine, 4 CPUs and 8 GB.
    var multiplier = 1.0

    /// How many agents fill it: one for each CPU, which leaves each about 2 GB.
    var room: Int { multiplier < 1 ? 2 : multiplier < 2 ? 4 : multiplier < 5 ? 8 : 16 }
}

/// Chooses the box a new cloud agent goes to: one that runs until it is full, then the next. It
/// starts nothing and costs nothing; `atMost` is how many boxes the user agreed to have at once.
@MainActor
final class BoxPlaces {
    enum Answer: Equatable {
        case box(BoxSlot)
        /// So many boxes are in use and full: one more takes the user's yes.
        case full(Int)
        /// No box can be added, whatever the user says.
        case unavailable(String)
    }

    /// A place given to an agent that isn't there yet.
    private struct Claim {
        var box: String
        var at: Date
        /// Whose it is. Nil for a helper, which has no id yet when its box is chosen.
        var agent: UUID?
        /// The agent is among the sessions now; the claim only says that its box is about to start.
        var isTaken = false
    }

    nonisolated static let claimLasts: TimeInterval = 600

    private let machines: @MainActor () async -> [String: BoxMachine]
    private let agents: @MainActor (String) -> [String: Int]
    private let limits: @MainActor () async throws -> BoxAccountLimits?
    private let isShort: @MainActor (String) -> Bool
    private let now: () -> Date
    private var claims: [Claim] = []
    /// What the user agreed to for their own agents, by project: for the day, and until Tako quits.
    private var allowed: [String: (boxes: Int, on: Date)] = [:]
    /// The same for agents about to be launched under a yes to several at once.
    private var agreed: [UUID: Int] = [:]
    private var last: Task<Answer, Never>?

    /// `agents`: how many a project has on each of its boxes. `isShort`: a box, by boat's id, was
    /// last seen short of memory, so it takes nobody whatever its size.
    init(machines: @escaping @MainActor () async -> [String: BoxMachine], agents: @escaping @MainActor (String) -> [String: Int],
         limits: @escaping @MainActor () async throws -> BoxAccountLimits?, isShort: @escaping @MainActor (String) -> Bool = { _ in false },
         now: @escaping () -> Date = Date.init) {
        (self.machines, self.agents, self.limits, self.isShort, self.now) = (machines, agents, limits, isShort, now)
    }

    /// Keeps a place for one agent. With `atMost` 0 only on a box that runs. One at a time, so ten
    /// agents started together don't all take the last place. `agent` has one place at a time: asked
    /// again for it, this gives up the one from before.
    func place(_ project: CloudProject, atMost boxes: Int, for agent: UUID? = nil, preferred: String? = nil) async -> Answer {
        let before = last
        let task = Task { @MainActor in
            _ = await before?.value
            if let agent { self.givenUp(by: agent) }
            return await self.choose(project.projectKey, atMost: boxes, for: agent, preferred: preferred)
        }
        last = task
        return await task.value
    }

    private func choose(_ project: String, atMost: Int, for agent: UUID?, preferred: String?) async -> Answer {
        let machines = await machines()
        claims.removeAll { now().timeIntervalSince($0.at) >= Self.claimLasts || ($0.isTaken && machines[$0.box]?.runs == true) }
        let boxes = spots(project, machines)
        // A move retry can reuse the box the user just signed in to while it still has room.
        if let preferred, let spot = boxes.first(where: { $0.key == preferred && $0.runs && $0.hasRoom }) {
            return claim(spot, for: agent)
        }
        if let spot = boxes.first(where: { ($0.runs || ($0.isClaimed && atMost > 0)) && $0.hasRoom }) { return claim(spot, for: agent) }
        let inUse = boxes.filter(\.isInUse).count
        guard inUse < min(atMost, CloudProject.mostBoxes) else { return .full(inUse) }
        guard let spot = boxes.first(where: { !$0.isInUse && $0.hasRoom && (!$0.isGone || inUse == 0) }) else { return .full(inUse) }
        // The project's first box finds out by itself, with boat's own words in the pane.
        if inUse > 0, let refusal = await accountRefusal(machines) { return .unavailable(refusal) }
        return claim(spot, for: agent)
    }

    private struct Spot {
        var key: String
        var runs: Bool
        var isClaimed: Bool
        var isGone: Bool
        var hasRoom: Bool
        var isInUse: Bool { runs || isClaimed }
    }

    private func spots(_ project: String, _ machines: [String: BoxMachine]) -> [Spot] {
        let agents = agents(project)
        return (1...CloudProject.mostBoxes).map { number in
            let key = CloudProject.key(project, box: number)
            let machine = machines[key] ?? BoxMachine(), waiting = claims.filter { $0.box == key }
            let count = agents[key, default: 0] + waiting.filter { !$0.isTaken }.count
            let isShort = machine.runs && machine.id.map(isShort) == true
            return Spot(key: key, runs: machine.runs, isClaimed: !waiting.isEmpty, isGone: machine.isGone, hasRoom: count < machine.room && !isShort)
        }
    }

    private func claim(_ spot: Spot, for agent: UUID?) -> Answer {
        claims.append(Claim(box: spot.key, at: now(), agent: agent))
        return .box(BoxSlot(key: spot.key, isRunning: spot.runs))
    }

    /// Asked before the user is: a yes to a box that boat won't start would be for nothing.
    func refusal() async -> String? { await accountRefusal(await machines()) }

    /// Why boat wouldn't start one more, counting those Tako is about to start for any project.
    private func accountRefusal(_ machines: [String: BoxMachine]) async -> String? {
        let limits: BoxAccountLimits?
        do { limits = try await self.limits() } catch { return "boat couldn't be asked whether another box may start: \(error)" }
        guard let limits else { return nil }
        if let most = limits.mostBoxes, let active = limits.activeBoxes {
            let claimed = Set(claims.map(\.box)), ours = Set(machines.filter(\.value.runs).keys).union(claimed)
            // boat doesn't count a box yet that Tako has only just asked for.
            let inUse = max(active + claimed.filter { machines[$0]?.runs != true }.count, ours.count)
            if inUse >= most {
                return "your boat plan runs \(most) box\(most == 1 ? "" : "es") at once, and \(inUse) "
                    + (inUse == 1 ? "is" : "are") + " in use. Stop one, or change the plan at boat"
            }
        }
        return limits.canStart == false ? "boat starts no more boxes for this account now" + (limits.reason.map { ": \($0)" } ?? "") : nil
    }

    /// With no place left and no box to add: the running box with the fewest agents, or the first.
    func crowd(_ project: CloudProject, for agent: UUID? = nil) async -> BoxSlot {
        let machines = await machines(), key = project.projectKey, agents = agents(key)
        let running = (1...CloudProject.mostBoxes).map { CloudProject.key(key, box: $0) }.filter { machines[$0]?.runs == true }
        let count = { (box: String) in agents[box, default: 0] + self.claims.filter { $0.box == box && !$0.isTaken }.count }
        let slot = running.min { count($0) < count($1) }.map { BoxSlot(key: $0, isRunning: true) } ?? BoxSlot(key: key, isRunning: false)
        claims.append(Claim(box: slot.key, at: now(), agent: agent))
        return slot
    }

    /// `agent`, which was given a place on `box`, is among the sessions from here on.
    func arrived(on box: String, agent: UUID? = nil) {
        let open = claims.indices.filter { claims[$0].box == box && !claims[$0].isTaken }
        guard let index = open.first(where: { agent != nil && claims[$0].agent == agent }) ?? open.first(where: { claims[$0].agent == nil }) else { return }
        claims[index].isTaken = true
    }

    /// That agent isn't coming. Said twice, or after its place ran out, this takes nobody else's.
    func givenUp(by agent: UUID) { claims.removeAll { $0.agent == agent && !$0.isTaken } }

    // MARK: - The user's own agents

    /// How many boxes the user's own agents in a project may use today. The first needs no yes of
    /// its own: starting a cloud agent is one.
    func allowance(_ project: CloudProject) -> Int {
        guard let yes = allowed[project.projectKey], Calendar.current.isDate(yes.on, inSameDayAs: now()) else { return 1 }
        return yes.boxes
    }

    /// The user has said yes to more than `count` boxes today, so nobody asks for the next one again.
    func isAllowed(more count: Int, _ project: CloudProject) -> Bool { allowance(project) > count }

    func agree(_ boxes: Int, for agent: UUID) { agreed[agent] = boxes }
    /// For this launch only.
    func takeAgreed(for agent: UUID) -> Int? { agreed.removeValue(forKey: agent) }

    func allow(_ boxes: Int, _ project: CloudProject) { allowed[project.projectKey] = (max(boxes, allowance(project)), now()) }
}

/// Several boxes for a task's helpers, up to what the user agreed to.
struct ProjectBoxPlacing: BoxPlacing {
    let mostBoxes = CloudProject.mostBoxes

    /// How many default boxes that many helpers fill.
    static func boxes(for helpers: Int) -> Int {
        let room = BoxMachine().room
        // Bounded first: the number comes from an agent.
        return (min(max(helpers, 1), CloudProject.mostBoxes * room) + room - 1) / room
    }

    func place(_ project: CloudProject, wanting: Int, atMost boxes: Int) async -> BoxPlacement {
        switch await BoxPlaces.shared.place(project, atMost: boxes) {
        case .box(let slot): return .box(slot)
        case .full(let count):
            let why = Self.refusal(full: count, atMost: boxes)
            return count < mostBoxes ? .full(count, why) : .refused(why)
        case .unavailable(let why): return .refused("no box has room for another agent, and " + why)
        }
    }

    static func refusal(full count: Int, atMost: Int) -> String {
        if count >= CloudProject.mostBoxes { return "all \(count) boxes a project can have are full. Close a helper that is done, then start the next" }
        if atMost == 0 { return "no running box of this project has room for another agent, and starting one costs money, which the user has to agree to" }
        return (count == 1 ? "the project's box is full" : "the project's \(count) boxes are full") + ", and the user agreed to no more than \(atMost). "
            + "Close a helper that is done, or ask the user for another box"
    }
}
