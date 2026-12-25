import Foundation

/// What this Mac's boxes cost, counted here rather than asked of boat, so the daily limit holds
/// when boat's API is down. Saved as `cloud/usage.json` before anything that costs money is asked
/// for: a box nobody wrote down is a box nobody stops.
struct BoxLedger: Codable, Equatable {
    /// boat's price for its default machine; others multiply it (`BoxInfo.billingMultiplier`).
    static let dollarsPerHour = 0.036
    static let kept: TimeInterval = 7 * 86_400

    /// One paid stretch of one box.
    struct Run: Codable, Equatable {
        /// The box's id, or the create request's key until boat has answered with one.
        var box: String
        /// The project's key, the same for all its boxes.
        var project: String
        var start: Date
        /// When Tako saw it stop; nil while it runs.
        var end: Date?
        /// The auto-stop last asked of boat: with no word from it, the run ends here.
        var deadline: Date
        var multiplier: Double

        var dollarsPerSecond: Double { BoxLedger.dollarsPerHour * multiplier / 3600 }
        func stopped(by now: Date) -> Date { min(end ?? now, now, max(deadline, start)) }
        func isOpen(at now: Date) -> Bool { end == nil && deadline > now }
    }

    var runs: [Run] = []
    /// Create requests whose outcome isn't known yet, by the box's key, to repeat rather than redo.
    var creating: [String: Pending] = [:]
    /// Starts boat took extra money for. Optional: files from before have none.
    var extraStarts: [ExtraStart]?
    /// When the user last agreed to a day's starts with a key that can't read what they cost.
    var unpricedYes: Date?

    struct Pending: Codable, Equatable {
        var request: BoxCreateRequest
        var at: Date
    }

    // MARK: - Runs

    /// The box runs (or is about to) until `deadline` at the latest. A run nobody saw end is taken
    /// up again, so a box found running past its auto-stop is paid for in full; `close` first when
    /// it is known to have stopped.
    mutating func open(box: String, project: String, until deadline: Date, multiplier: Double?, now: Date) {
        if let index = runs.lastIndex(where: { $0.box == box && $0.end == nil }) {
            runs[index].deadline = max(runs[index].deadline, deadline)
            if let multiplier { runs[index].multiplier = multiplier }
            return
        }
        runs.append(Run(box: box, project: CloudProject.projectKey(of: project), start: now, end: nil, deadline: deadline,
                        multiplier: multiplier ?? runs.last { $0.box == box }?.multiplier ?? 1))
    }

    mutating func close(box: String, now: Date) {
        for index in runs.indices where runs[index].box == box && runs[index].end == nil {
            runs[index].end = runs[index].stopped(by: now)
        }
    }

    /// The box was never started after all: nothing was paid.
    mutating func cancel(box: String, openedAt start: Date) {
        runs.removeAll { $0.box == box && $0.end == nil && $0.start == start }
    }

    mutating func rename(_ old: String, to box: String) {
        for index in runs.indices where runs[index].box == old { runs[index].box = box }
    }

    mutating func prune(now: Date) {
        runs.removeAll { !$0.isOpen(at: now) && $0.stopped(by: now) < now.addingTimeInterval(-Self.kept) }
        extraStarts?.removeAll { $0.at < now.addingTimeInterval(-Self.kept) }
    }

    func hasOpenRun(at now: Date) -> Bool { runs.contains { $0.isOpen(at: now) } }
    func openRun(_ box: String, at now: Date) -> Run? { runs.last { $0.box == box && $0.isOpen(at: now) } }

    // MARK: - Money

    /// Dollars spent since midnight.
    func spentToday(now: Date, calendar: Calendar = .current) -> Double {
        let midnight = calendar.startOfDay(for: now)
        let extra = (extraStarts ?? []).filter { $0.at >= midnight }.reduce(0) { $0 + $1.dollars }
        return runs.reduce(extra) { $0 + max(0, $1.stopped(by: now).timeIntervalSince(max($1.start, midnight))) * $1.dollarsPerSecond }
    }

    /// The seconds `box` may be told to run from now: what is left of today's limit once every
    /// other box has used all the time it was already given. The limit then holds even if this
    /// Mac sleeps or loses boat for the rest of the day.
    func secondsLeft(for box: String?, multiplier: Double? = nil, limit: Double, now: Date, calendar: Calendar = .current) -> Double {
        let own = runs.last { $0.box == box }
        let promised = runs.filter { $0.isOpen(at: now) && $0.box != box }
            .reduce(0) { $0 + $1.deadline.timeIntervalSince(now) * $1.dollarsPerSecond }
        let room = limit - spentToday(now: now, calendar: calendar) - promised
        return max(0, room) / (Self.dollarsPerHour * (multiplier ?? own?.multiplier ?? 1) / 3600)
    }
}

/// Why a box stopped, in the words its panes and the notification use.
enum BoxStop: Equatable, Sendable {
    case idle(minutes: Int)
    /// An agent said it was working, but nothing on the box moved for this long.
    case silent(minutes: Int)
    case dailyLimit(dollars: Double)
    /// What the user allowed for a task's cloud helpers is spent (`SwarmTerms`).
    case swarmLimit(dollars: Double)
    case noPanes
    case byUser
    /// boat stopped it: its auto-stop ran out while Tako couldn't extend it, or someone did.
    case itself

    var note: String {
        switch self {
        case .idle(let minutes): return "This project's box stopped after \(minutes) idle minutes. Cloud edits stay on the box until you bring them back or push them."
        case .silent(let minutes):
            return "This project's box stopped: Tako saw no activity for \(minutes) minutes. Unsynced work stays on the box."
        case .dailyLimit(let dollars):
            return "This project's box stopped: today's limit for cloud boxes (\(CloudSettings.dollars(dollars))) is reached. " + CloudSettings.raiseTodayHint + CloudSettings.raiseLimitHint
        case .swarmLimit(let dollars):
            return "This project's box stopped: the \(CloudSettings.dollars(dollars)) you allowed for its cloud helpers today is spent. Its files are kept."
        case .noPanes: return "This project's box stopped: none of its agents was open."
        case .byUser: return "You stopped this project's box. Its files are kept."
        case .itself: return "This project's box stopped on its own: its auto-stop ran out, or it was stopped outside Tako."
        }
    }

    /// Said a few minutes ahead, while there is still time to do something about it.
    func warning(minutesLeft: Int) -> String {
        let soon = "The cloud box stops in \(max(1, minutesLeft)) min"
        switch self {
        case .idle: return soon + ": its agents are waiting. Answer one to keep it running. Unsynced work stays on the box."
        case .silent(let minutes): return soon + ": nothing on it will have moved for \(minutes) minutes. Send the agent a message to keep it running."
        case .dailyLimit(let dollars): return soon + ": today's limit (\(CloudSettings.dollars(dollars))) is nearly used. " + CloudSettings.raiseTodayHint + CloudSettings.raiseLimitHint
        case .swarmLimit(let dollars): return soon + ": the \(CloudSettings.dollars(dollars)) you allowed for its cloud helpers is nearly spent. Its files are kept."
        case .noPanes, .byUser, .itself: return soon + "."
        }
    }
}
