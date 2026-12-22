import Foundation

/// What one yes to cloud helpers covers. The user sets the numbers at the Mac, or agrees to the
/// exact ones Sumi names from their phone.
struct SwarmTerms: Codable, Equatable, Sendable {
    /// Started in all, helpers of helpers included: closing one makes no room for another.
    var helpers: Int
    var boxes: Int
    /// What the project's boxes may cost from the yes on.
    var dollars: Double

    static let mostHelpers = 50
    /// The most a cloud agent can write into the question before the user has looked at it.
    static let mostSuggestedByBox = 10
    static let usualDollars = 0.5
    static let leastDollars = 0.05
    static let dollarStep = 0.25

    /// The nearest terms that can be agreed to.
    func within(boxes mostBoxes: Int, dollars mostDollars: Double) -> SwarmTerms {
        let dollars = self.dollars.isFinite ? self.dollars : Self.usualDollars
        return SwarmTerms(helpers: min(max(helpers, 1), Self.mostHelpers), boxes: min(max(boxes, 1), max(mostBoxes, 1)),
                          dollars: (max(min(dollars, mostDollars), Self.leastDollars) * 100).rounded() / 100)
    }

    /// "up to 12 helpers on 1 box, at most $0.50 today".
    var words: String {
        let boxes = boxes == 1 ? "1 box" : "up to \(self.boxes) boxes"
        return "up to \(helpers) helper\(helpers == 1 ? "" : "s") on \(boxes), at most \(CloudSettings.dollars(dollars)) today"
    }
}

/// The dollars a project's boxes may still cost under a yes, counted from when it was given.
struct SpendCap: Equatable, Sendable {
    var dollars: Double
    var since: Date

    var usedUp: String {
        "the \(CloudSettings.dollars(dollars)) allowed today for this project's cloud helpers is used up. Starting more helpers asks again"
    }
}

/// The caps in force by project key, for `BoxLimits.current`: read from any thread, written by `SwarmBook`.
enum SwarmCaps {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var caps: [String: SpendCap] = [:]

    static var current: [String: SpendCap] { lock.withLock { caps } }
    static func replace(_ new: [String: SpendCap]) { lock.withLock { caps = new } }
}

extension BoxLedger {
    /// Dollars a project's boxes have cost since `start`.
    func spent(project: String, since start: Date, now: Date) -> Double {
        runs.filter { $0.project == project }
            .reduce(0) { $0 + max(0, $1.stopped(by: now).timeIntervalSince(max($1.start, start))) * $1.dollarsPerSecond }
    }

    func spent(box: String, since start: Date, now: Date) -> Double {
        runs.filter { $0.box == box }.reduce(0) { $0 + max(0, $1.stopped(by: now).timeIntervalSince(max($1.start, start))) * $1.dollarsPerSecond }
    }

    /// When the cap is reached if the project's boxes that run now keep running.
    func secondsUntil(_ cap: SpendCap, project: String, now: Date) -> TimeInterval {
        let rate = runs.filter { $0.project == project && $0.isOpen(at: now) }.reduce(0) { $0 + $1.dollarsPerSecond }
        guard rate > 0 else { return .infinity }
        return (cap.dollars - spent(project: project, since: cap.since, now: now)) / rate
    }

    /// The seconds `box` may be told to run: what the cap has left once the project's other boxes
    /// have used all the time they were given, as `secondsLeft(for:limit:)` counts the day's limit.
    func secondsLeft(for box: String?, under cap: SpendCap, project: String, multiplier: Double?, now: Date) -> Double {
        let promised = runs.filter { $0.project == project && $0.isOpen(at: now) && $0.box != box }
            .reduce(0) { $0 + $1.deadline.timeIntervalSince(now) * $1.dollarsPerSecond }
        let room = cap.dollars - spent(project: project, since: cap.since, now: now) - promised
        let rate = Self.dollarsPerHour * (multiplier ?? runs.last { $0.box == box }?.multiplier ?? 1) / 3600
        return max(0, room) / rate
    }
}

/// The helpers started under one yes. It holds for one agent's (or Sumi's) task in one project,
/// and ends with the task or the day.
struct Swarm: Codable, Equatable, Sendable {
    let id: UUID
    /// The agent the user said yes to.
    let root: UUID
    let project: String
    var terms: SwarmTerms
    let since: Date
    var started = 0
    /// The helpers, which may start their own under the same yes.
    var members: [UUID] = []
    /// Takes no more helpers; the dollars still hold for those at work.
    var isClosed = false
    /// Since when nobody in it has had anything to do.
    var restingSince: Date?

    func includes(_ agent: UUID) -> Bool { root == agent || members.contains(agent) }
    var left: Int { isClosed ? 0 : max(0, terms.helpers - started) }
}

/// The yeses in force. What may still be started is kept in memory only: after a restart of Tako
/// the next helper asks again. The dollars are saved, so they hold for helpers still at work.
@MainActor
final class SwarmBook {
    static let shared = SwarmBook(file: { CloudSessions.directory.appendingPathComponent("swarms.json") })

    /// A task is over once everyone in it has rested this long: results take a moment to arrive.
    static let restBeforeEnd: TimeInterval = 120
    /// How long a no given to a project's box also answers the next agent on it.
    static let noLasts: TimeInterval = 600

    private let file: () -> URL
    private(set) var swarms: [Swarm] = []
    private var refused: [String: Date] = [:]

    init(file: @escaping () -> URL) {
        self.file = file
        let saved = (try? Data(contentsOf: file())).flatMap { try? JSONDecoder().decode([Swarm].self, from: $0) } ?? []
        swarms = saved.map { swarm in
            var swarm = swarm
            swarm.isClosed = true
            swarm.restingSince = nil
            return swarm
        }
        SwarmCaps.replace(caps)
    }

    // MARK: - Starting

    /// The yes `agent` works under in `project`, open or used up.
    func swarm(for agent: UUID, project: String, now: Date = Date()) -> Swarm? {
        swarms.last { $0.project == project && $0.includes(agent) && Self.isToday($0, now) }
    }

    func open(_ root: UUID, project: String, terms: SwarmTerms, now: Date = Date()) {
        // The new yes is the one that counts from here; what the old one allowed is still owed.
        for index in swarms.indices where swarms[index].project == project && swarms[index].root == root { swarms[index].isClosed = true }
        swarms.append(Swarm(id: UUID(), root: root, project: project, terms: terms, since: now))
        changed()
    }

    /// Places for `count` helpers of `agent`, and the yes they fall under; nil when none covers them.
    func take(_ count: Int = 1, for agent: UUID, project: String, now: Date = Date()) -> UUID? {
        guard count > 0, let id = swarm(for: agent, project: project, now: now)?.id, let index = swarms.firstIndex(where: { $0.id == id }),
              swarms[index].left >= count else { return nil }
        swarms[index].started += count
        swarms[index].restingSince = nil
        changed()
        return id
    }

    /// It never started after all.
    func giveBack(_ id: UUID?) {
        guard let index = swarms.firstIndex(where: { $0.id == id }), swarms[index].started > swarms[index].members.count else { return }
        swarms[index].started -= 1
        changed()
    }

    /// The user allowed one of its helpers another box. Helpers and dollars stay as they were.
    func allow(boxes: Int, _ id: UUID) {
        guard let index = swarms.firstIndex(where: { $0.id == id }), swarms[index].terms.boxes < boxes else { return }
        swarms[index].terms.boxes = boxes
        changed()
    }

    func joined(_ helper: UUID, _ id: UUID?) {
        guard let index = swarms.firstIndex(where: { $0.id == id }) else { return }
        swarms[index].members.append(helper)
        changed()
    }

    func refuse(_ project: String, now: Date = Date()) { refused[project] = now }
    func isRefused(_ project: String, now: Date = Date()) -> Bool {
        refused[project].map { now.timeIntervalSince($0) < Self.noLasts } ?? false
    }

    // MARK: - Ending

    /// The dollars are spent and the box has stopped. Nothing goes on by itself; what the user
    /// starts again is theirs, under the daily limit.
    func spent(_ project: String) {
        swarms.removeAll { $0.project == project }
        changed()
    }

    /// Ends the yeses whose task or day is over. `isBusy` is nil for an agent that is gone.
    func settle(now: Date = Date(), isBusy: (UUID) -> Bool?) {
        guard !swarms.isEmpty else { return }
        var kept: [Swarm] = []
        for var swarm in swarms where Self.isToday(swarm, now) {
            let root = isBusy(swarm.root)
            // The one who was given the yes is gone: its helpers finish, and start no others.
            if root == nil { swarm.isClosed = true }
            let isComing = !swarm.isClosed && swarm.started > swarm.members.count
            guard root != true, !isComing, !swarm.members.contains(where: { isBusy($0) == true }) else {
                swarm.restingSince = nil
                kept.append(swarm)
                continue
            }
            let since = swarm.restingSince ?? now
            swarm.restingSince = since
            if now.timeIntervalSince(since) < Self.restBeforeEnd { kept.append(swarm) }
        }
        guard kept != swarms else { return }
        swarms = kept
        changed()
    }

    private static func isToday(_ swarm: Swarm, _ now: Date) -> Bool { Calendar.current.isDate(swarm.since, inSameDayAs: now) }

    /// Two yeses for one project share its boxes, so their dollars add up.
    var caps: [String: SpendCap] {
        Dictionary(grouping: swarms.filter { Self.isToday($0, Date()) }, by: \.project).mapValues { swarms in
            SpendCap(dollars: swarms.reduce(0) { $0 + $1.terms.dollars }, since: swarms.map(\.since).min() ?? Date())
        }
    }

    private func changed() {
        SwarmCaps.replace(caps)
        do {
            try CloudSettings.makePrivateFolder(file().deletingLastPathComponent())
            try JSONEncoder().encode(swarms).write(to: file(), options: .atomic)
        } catch {
            NSLog("Tako cloud: couldn't save \(file().path): \(error)")
        }
    }
}
